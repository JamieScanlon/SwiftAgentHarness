import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

struct AdmissionScriptedFailure: Error {}

/// Answers each user turn through the message tool, then stops. Turns whose text contains `hold` wait for `release()`;
/// turns containing `fail` throw.
actor AdmissionScriptedLLM: LLMProtocol {
    private var released = false
    private(set) var answeredUserTexts: [String] = []

    nonisolated var currentState: LLMRuntimeState { .idle(.ready) }
    nonisolated var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    nonisolated func getModelName() -> String { "admission-model" }
    nonisolated func getCapabilities() -> [LLMCapability] { [.completion, .tools] }

    func release() { released = true }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        _ = config
        guard let last = messages.last(where: { $0.role != .system }), last.role == .user else {
            return MessageOutputTestSupport.emptyTurnStopLLMResponse()
        }
        if last.content.contains("hold") {
            while !released {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        if last.content.contains("fail") {
            throw AdmissionScriptedFailure()
        }
        answeredUserTexts.append(last.content)
        return MessageOutputTestSupport.messageToolLLMResponse(text: "answer: \(last.content)")
    }

    nonisolated func stream(
        _ messages: [Message],
        config: LLMRequestConfig
    ) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        scriptedCompleteStream { try await self.send(messages, config: config) }
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        _ = config
        throw LLMError.unsupportedCapability(.imageGeneration)
    }
}

/// One harness host with a scripted model, plus helpers to drive `appendInput` the way the REST route does.
struct InputAdmissionHost {
    let host: HarnessRuntimeSession
    let runtime: AgentRuntimeSessionService
    let llm: AdmissionScriptedLLM
    let conversationID: UUID
    let publisher: Section6ConversationEventCapture

    static func make(metadata: JSON? = nil) async throws -> InputAdmissionHost {
        let llm = AdmissionScriptedLLM()
        let host = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: llm),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let publisher = Section6ConversationEventCapture()
        await host.setConversationTopicPublisher(publisher)
        _ = try await host.createConversation(
            with: section6Model(),
            userSystemPrompt: "input-admission",
            topic: nil,
            description: nil,
            metadata: metadata,
            interactionMode: .chat
        )
        let conversationID = try #require(await host.currentConversationID)
        return InputAdmissionHost(
            host: host,
            runtime: await host.services.agentRuntimeSessionService,
            llm: llm,
            conversationID: conversationID,
            publisher: publisher
        )
    }

    static func submitter(_ principal: String, owner: Bool? = nil) -> InputSubmitter {
        InputSubmitter(principal: principal, inputTrustRaw: nil, senderIsOwner: owner, origin: .interactive)
    }

    func append(
        _ text: String,
        from submitter: InputSubmitter = InputAdmissionHost.submitter("alice"),
        delivery: InputDelivery? = nil,
        idempotencyKey: String? = nil,
        bodyDigest: String? = nil
    ) async throws -> AppendInputOutcome {
        let outcome = try await runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: text,
                delivery: delivery,
                submitter: submitter,
                idempotencyKey: idempotencyKey,
                bodyDigest: bodyDigest ?? text,
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        if let stream = outcome.stream {
            Task { for await _ in stream.partialContent {} }
        }
        return outcome
    }

    func messages() async -> [Message] {
        (try? await host.listMessages(conversationID: conversationID)) ?? []
    }

    func pending() async -> [PendingInput] {
        await runtime.pendingInputsForAPI(conversationID: conversationID)
    }

    func awaitIdle(timeoutMS: Int = 10_000) async {
        await waitUntil(timeoutMS: timeoutMS) {
            await runtime.inFlightRunID(conversationID: conversationID) == nil
        }
    }

    func inputEvents(_ name: RuntimeLifecycleEventName) async -> [RuntimeLifecycleEventPayload] {
        await publisher.runtimeLifecycleEvents(for: conversationID).filter { $0.name == name }
    }
}

@Suite("Input admission through the agent runtime")
struct AgentRuntimeInputAdmissionTests {
    @Test("input with no run in flight starts a run with a reserved id and anchors its message")
    func startsRunWhenIdle() async throws {
        let fixture = try await InputAdmissionHost.make()
        let outcome = try await fixture.append("hello")
        #expect(outcome.response.disposition == "started")
        let runID = try #require(outcome.response.runId)
        #expect(outcome.stream?.runID == runID)
        #expect(outcome.response.messageId == outcome.stream?.messageID)
        await fixture.awaitIdle()
        let received = await fixture.inputEvents(.inputReceived)
        #expect(received.contains { $0.inputID == outcome.response.inputId && $0.admission == .start && $0.runID == runID })
    }

    @Test("followup queued mid-run opens its own run after the live run completes")
    func followupDrainsAfterRun() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold the first")
        let firstRunID = try #require(first.response.runId)

        let queued = try await fixture.append("second question", delivery: .followup)
        #expect(queued.response.disposition == "followup")
        #expect(queued.response.position == 0)
        #expect(queued.stream == nil)
        let pendingIDs: [UUID] = await fixture.pending().map { $0.inputId }
        #expect(pendingIDs == [queued.response.inputId])

        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("second question")
        }
        await fixture.awaitIdle()

        let pendingAfter = await fixture.pending()
        #expect(pendingAfter.isEmpty)
        let received = await fixture.inputEvents(.inputReceived)
        let followup = try #require(received.first { $0.inputID == queued.response.inputId })
        #expect(followup.admission == .followup)
        #expect(followup.runID != firstRunID)
        let messages = await fixture.messages()
        let userTexts: [String] = messages.filter { $0.role == .user }.map { $0.content }
        #expect(userTexts == ["hold the first", "second question"])
    }

    @Test("reject while a run is in flight refuses with the active run id and queues nothing")
    func rejectRefusesMidRun() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold please")
        let runID = try #require(first.response.runId)
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: runID)) {
            _ = try await fixture.append("nope", delivery: .reject)
        }
        #expect(await fixture.pending().isEmpty)
        await fixture.llm.release()
        await fixture.awaitIdle()
    }

    @Test("withdraw removes the submitter's queued input; another principal is refused")
    func withdrawRules() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold on")
        let queued = try await fixture.append("later", delivery: .followup)
        let inputID = queued.response.inputId

        await #expect(throws: InputAdmissionError.withdrawForbidden(inputID: inputID)) {
            _ = try await fixture.runtime.withdrawPendingInputForAPI(
                conversationID: fixture.conversationID,
                inputID: inputID,
                requester: InputAdmissionHost.submitter("mallory")
            )
        }
        let withdrawn = try await fixture.runtime.withdrawPendingInputForAPI(
            conversationID: fixture.conversationID,
            inputID: inputID,
            requester: InputAdmissionHost.submitter("alice")
        )
        #expect(withdrawn.content.text == "later")
        #expect(await fixture.pending().isEmpty)
        let withdrawnEvents = await fixture.inputEvents(.inputWithdrawn)
        #expect(withdrawnEvents.contains { $0.inputID == inputID && $0.reason == "client" })

        await fixture.llm.release()
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["hold on"])
    }

    @Test("cancel returns the canceller's queued input and still runs everyone else's followup")
    func cancelReturnsCancellersInputs() async throws {
        let fixture = try await InputAdmissionHost.make(
            metadata: JSON.object(["inputQueuePolicy": JSON.object(["collaborativeSteering": JSON.boolean(true)])])
        )
        let first = try await fixture.append("hold for cancel")
        let runID = try #require(first.response.runId)
        let mine = try await fixture.append("mine", delivery: .followup)
        let theirs = try await fixture.append("theirs", from: InputAdmissionHost.submitter("bob"), delivery: .followup)

        let returned = try await fixture.runtime.cancelActiveRunForAPI(
            conversationID: fixture.conversationID,
            runID: runID,
            canceller: InputAdmissionHost.submitter("alice"),
            pending: .return
        )
        #expect(returned == [mine.response.inputId])
        let withdrawn = await fixture.inputEvents(.inputWithdrawn)
        let returnedEvent = try #require(withdrawn.first { $0.inputID == mine.response.inputId })
        #expect(returnedEvent.reason == "run_cancelled")
        #expect(returnedEvent.inputContent?.text == "mine")

        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("theirs")
        }
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts.contains("mine") == false)
        #expect(await fixture.pending().isEmpty)
        _ = theirs
    }

    @Test("a repeated Idempotency-Key replays the original response; a different body is refused")
    func idempotentRetry() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold idem")
        let first = try await fixture.append("queued once", delivery: .followup, idempotencyKey: "k1", bodyDigest: "d1")
        let retry = try await fixture.append("queued once", delivery: .followup, idempotencyKey: "k1", bodyDigest: "d1")
        #expect(retry.response == first.response)
        #expect(await fixture.pending().count == 1)
        await #expect(throws: InputAdmissionError.idempotencyKeyReused) {
            _ = try await fixture.append("other body", delivery: .followup, idempotencyKey: "k1", bodyDigest: "d2")
        }
        await fixture.llm.release()
        await fixture.awaitIdle()
    }

    @Test("a started run's response replays for a retried key without opening a second run")
    func idempotentStartedReplay() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("one run", idempotencyKey: "start-key", bodyDigest: "same")
        await fixture.awaitIdle()
        let retry = try await fixture.append("one run", idempotencyKey: "start-key", bodyDigest: "same")
        #expect(retry.response == first.response)
        #expect(retry.stream == nil)
        #expect(await fixture.llm.answeredUserTexts == ["one run"])
    }

    @Test("followups queued behind an errored run are held, then released by the next new input")
    func erroredRunHoldsQueue() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold then fail")
        let queued = try await fixture.append("queued behind the error", delivery: .followup)
        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            let first = await fixture.pending().first
            return first?.state == PendingInputState.held
        }
        await fixture.awaitIdle()
        let pending = await fixture.pending()
        let heldIDs: [UUID] = pending.map { $0.inputId }
        #expect(heldIDs == [queued.response.inputId])
        #expect(pending.first?.state == PendingInputState.held)
        #expect(pending.first?.heldReason == PendingInputHeldReason.runErrored)
        #expect(await fixture.inputEvents(.inputHeld).contains { $0.inputID == queued.response.inputId })
        #expect(await fixture.llm.answeredUserTexts.isEmpty)

        let fresh = try await fixture.append("fresh input")
        #expect(fresh.response.disposition == "followup")
        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("fresh input")
        }
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["queued behind the error", "fresh input"])
        #expect(await fixture.pending().isEmpty)
    }

    @Test("archiving a conversation withdraws its queue with conversation_closed")
    func archiveWithdrawsQueue() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold archive")
        let queued = try await fixture.append("never delivered", delivery: .followup)
        let revision = try #require(await fixture.host.modelConversation(id: fixture.conversationID)).controlPlaneRevision
        try await (await fixture.host.conversationDomainServices).controlPlane.patchConversation(
            conversationID: fixture.conversationID,
            patch: ConversationPatch(expectedRevision: revision, lifecycle: .archived)
        )
        #expect(await fixture.pending().isEmpty)
        let withdrawn = await fixture.inputEvents(.inputWithdrawn)
        #expect(withdrawn.contains { $0.inputID == queued.response.inputId && $0.reason == "conversation_closed" })
        await fixture.llm.release()
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts.contains("never delivered") == false)
    }
}
