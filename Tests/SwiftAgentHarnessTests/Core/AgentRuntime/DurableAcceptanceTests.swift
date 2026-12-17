import Foundation
import Testing
import Vapor
@testable import SwiftAgentHarness

@Suite("Durable acceptance and request ids")
struct DurableAcceptanceTests {
    @Test("a run that starts is recorded in flight, with its request id, before the caller hears back")
    func startRecordsInFlightWithRequestID() async throws {
        let store = try RestartRecoveryStore()
        let host = try await store.boot(createConversation: true)
        let conversationID = try await host.conversationID()

        let outcome = try await host.append("hold on", conversationID: conversationID, idempotencyKey: "req-1")
        let runID = try #require(outcome.response.runId)
        let record = try #require(await host.admissionRecord(conversationID))
        let inFlight = try #require(record.inFlight)
        #expect(inFlight.runId == runID)
        #expect(inFlight.inputId == outcome.response.inputId)
        #expect(inFlight.openedBy == .input)
        #expect(inFlight.requester?.principal == "account-alice")
        let epoch = await host.runtime.deps.restartRecovery.epoch
        #expect(inFlight.processEpoch == epoch)
        #expect(record.idempotency.contains { $0.key == "req-1" && $0.response.runId == runID })

        await host.llm.release()
        await host.awaitIdle(conversationID)
        #expect(await host.admissionRecord(conversationID)?.inFlight == nil)
    }

    @Test("a retry after a crash replays the original response instead of starting a second run")
    func retryAfterCrashReplays() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(llm: RestartScriptedLLM(crashing: true), createConversation: true)
        let conversationID = try await first.conversationID()
        let original = try await first.append("work on it", conversationID: conversationID, idempotencyKey: "req-crash")
        await first.awaitModelCall()

        let second = try await store.boot()
        let retried = try await second.append("work on it", conversationID: conversationID, idempotencyKey: "req-crash")
        #expect(retried.stream == nil)
        #expect(retried.response == original.response)
    }

    @Test("a followup whose run never wrote its opening entry is still queued after a restart, and then runs")
    func followupNeverOpenedStaysQueued() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(createConversation: true)
        let conversationID = try await first.conversationID()
        let queued = PendingInput(
            conversationId: conversationID,
            delivery: .followup,
            content: PendingInputContent(text: "queued work"),
            submitter: InputAdmissionHost.submitter("account-alice")
        )
        var withMark = queued
        let runID = UUID()
        withMark.deliveringToRunId = runID
        let catalog = await first.runtime.deps.persistenceDomain.pendingInputQueueStore()
        try catalog.save(
            PendingInputQueueRecord(
                conversationId: conversationID,
                inputs: [withMark],
                idempotency: [],
                runChains: [],
                inFlight: InFlightRunRecord(
                    runId: runID,
                    inputId: queued.inputId,
                    processEpoch: "dead-epoch",
                    requester: queued.requester,
                    openedBy: .input
                )
            )
        )

        let second = try await store.boot()
        await waitUntil(timeoutMS: 10_000) { await second.llm.answeredUserTexts == ["queued work"] }
        #expect(await second.llm.answeredUserTexts == ["queued work"])
        await second.awaitIdle(conversationID)
        let record = try #require(await second.admissionRecord(conversationID))
        #expect(record.inFlight == nil)
        #expect(record.inputs.isEmpty)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_orphaned" })
    }

    @Test("a queue entry whose input message was written is delivered, not run again, after a restart")
    func deliveredEntryIsRemovedAtStartup() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(createConversation: true)
        let conversationID = try await first.conversationID()
        let outcome = try await first.append("hello", conversationID: conversationID)
        await first.awaitIdle(conversationID)
        let inputID = try #require(outcome.response.inputId)

        let catalog = await first.runtime.deps.persistenceDomain.pendingInputQueueStore()
        var record = try #require(try catalog.load(conversationID: conversationID))
        var stale = PendingInput(
            inputId: inputID,
            conversationId: conversationID,
            delivery: .followup,
            content: PendingInputContent(text: "hello"),
            submitter: InputAdmissionHost.submitter("account-alice")
        )
        stale.deliveringToRunId = outcome.response.runId
        record.inputs = [stale]
        try catalog.save(record)

        let second = try await store.boot()
        #expect(await second.admissionRecord(conversationID)?.inputs.isEmpty ?? true)
        #expect(await second.llm.requestCount == 0)
    }

    @Test("the header and body spellings of a request id must agree")
    func requestIDSpellings() throws {
        var headers = HTTPHeaders()
        #expect(try APIInputAdmissionHTTP.requestID(headers: headers, bodyRequestID: "abc") == "abc")
        headers.replaceOrAdd(name: APIInputAdmissionHTTP.idempotencyKeyHeader, value: "abc")
        #expect(try APIInputAdmissionHTTP.requestID(headers: headers, bodyRequestID: nil) == "abc")
        #expect(try APIInputAdmissionHTTP.requestID(headers: headers, bodyRequestID: "abc") == "abc")
        #expect(throws: InputAdmissionError.requestIdMismatch) {
            try APIInputAdmissionHTTP.requestID(headers: headers, bodyRequestID: "xyz")
        }
    }

    @Test("a request id spelled in the header or the body digests the same")
    func requestIDDoesNotChangeDigest() {
        func request(_ requestID: String?) -> ChatRequest {
            ChatRequest(
                conversationID: "c1",
                message: "hi",
                imageNames: [],
                includeTools: nil,
                includeAgents: nil,
                expectedPreviousTailHarnessMessageID: nil,
                inputTrust: nil,
                originSurface: nil,
                originSenderID: nil,
                originSenderIsNonOwner: nil,
                requestId: requestID
            )
        }
        let base = request(nil)
        let withBodyID = request("abc")
        #expect(APIInputAdmissionHTTP.bodyDigest(base, requestID: "abc") == APIInputAdmissionHTTP.bodyDigest(withBodyID, requestID: "abc"))
    }

    @Test("a trigger's request id comes from the event's own identity")
    func triggerDerivedRequestID() {
        let fire = HarnessTrigger(
            id: "task-1:1700000000000",
            source: .cron,
            sourceMetadata: [:],
            receivedAt: 0,
            payload: "",
            payloadFormat: .text,
            initiator: TriggerInitiator(kind: .system, id: "scheduler"),
            trust: .userDeferred,
            enableTools: true,
            enableAgents: true,
            routingMode: .isolated
        )
        #expect(fire.derivedRequestID == "trigger:cron:task-1:1700000000000")
    }
}

@Suite("Process lifetimes")
struct ProcessLifetimeRegistryTests {
    @Test("an unclosed predecessor crashed; a closed one shut down cleanly; an unknown one counts as a crash")
    func endings() async throws {
        let store = InMemoryProcessLifetimeStore()
        try store.save([
            ProcessLifetimeRecord(epoch: "crashed", startedAt: Date()),
            ProcessLifetimeRecord(epoch: "graceful", startedAt: Date(), closedAt: Date()),
        ])
        let registry = ProcessLifetimeRegistry(epoch: "now")
        await registry.open(store: store)
        #expect(await registry.ending(of: "crashed") == .crash)
        #expect(await registry.ending(of: "graceful") == .graceful)
        #expect(await registry.ending(of: "now") == .current)
        #expect(await registry.ending(of: "forgotten") == .crash)
        #expect(try store.load().map(\.epoch) == ["crashed", "graceful", "now"])
    }

    @Test("a clean stop closes this process's lifetime")
    func closeMarksLifetime() async throws {
        let store = InMemoryProcessLifetimeStore()
        let registry = ProcessLifetimeRegistry(epoch: "p1")
        await registry.open(store: store)
        await registry.close()
        let next = ProcessLifetimeRegistry(epoch: "p2")
        await next.open(store: store)
        #expect(await next.ending(of: "p1") == .graceful)
    }
}
