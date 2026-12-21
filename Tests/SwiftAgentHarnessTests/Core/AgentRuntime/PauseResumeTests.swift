import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

struct GatedTool: ToolProvider {
    static let toolName = "slow_step"

    let gate: PauseGate

    var name: String { "gated-tool" }

    func availableTools() async -> [ToolDefinition] {
        [ToolDefinition(name: Self.toolName, description: "does one slow step", parameters: [], type: .function)]
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        try await gate.enter()
        return ToolResult(success: true, content: "step done", metadata: .object([:]), toolCallId: toolCall.id)
    }
}

/// Answers with plain text and no tool call, so the run ends without reaching another steering boundary. Each call
/// waits for `release()`.
actor HeldTextLLM: LLMProtocol {
    private var released = false
    private(set) var isInModelCall = false

    nonisolated var currentState: LLMRuntimeState { .idle(.ready) }
    nonisolated var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    nonisolated func getModelName() -> String { "held-text-model" }
    nonisolated func getCapabilities() -> [LLMCapability] { [.completion, .tools] }

    func release() { released = true }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        _ = (messages, config)
        isInModelCall = true
        defer { isInModelCall = false }
        while !released {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return LLMResponse(content: "done", toolCalls: [])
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

@Suite("Deliberate pause and resume")
struct PauseResumeTests {
    private static let requester = InputAdmissionHost.submitter("account-alice")
    private static let stranger = InputAdmissionHost.submitter("account-mallory")

    private static func model() -> ApprovalScriptedLLM {
        ApprovalScriptedLLM(callToolName: GatedTool.toolName)
    }

    private static func boot(
        _ store: RestartRecoveryStore,
        model: ApprovalScriptedLLM,
        gate: PauseGate,
        createConversation: Bool = false,
        parkPolicy: ParkPolicy? = nil
    ) async throws -> RestartHost {
        try await store.boot(
            createConversation: createConversation,
            model: model,
            parkPolicy: parkPolicy,
            tools: [GatedTool(gate: gate)]
        )
    }

    /// Starts a run and waits until its tool call is running.
    private static func start(_ host: RestartHost, gate: PauseGate) async throws -> (conversationID: UUID, runID: UUID) {
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("do the step", conversationID: conversationID, from: requester)
        let runID = try #require(outcome.response.runId)
        await waitUntil(timeoutMS: 10_000) { await gate.entered == 1 }
        return (conversationID, runID)
    }

    private static func pausePark(_ host: RestartHost, _ conversationID: UUID) async -> ParkRecord? {
        await host.admissionRecord(conversationID)?.parks.first { $0.kind == .pause }
    }

    private static func awaitPaused(_ host: RestartHost, _ conversationID: UUID) async {
        await waitUntil(timeoutMS: 10_000) { await Self.pausePark(host, conversationID) != nil }
    }

    @Test("a pause parks the run at its next boundary, after the running call finishes; resume carries on from there")
    func pauseParksAtBoundaryAndResumes() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        #expect(try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester).state == .pauseRequested)
        #expect((await host.admissionRecord(conversationID))?.inFlight?.pauseRequested != nil)
        await gate.release()
        await Self.awaitPaused(host, conversationID)

        let park = try #require(await Self.pausePark(host, conversationID))
        #expect(park.runId == runID)
        #expect(park.toolCallIds.isEmpty)
        #expect(park.wake.signals == [ParkRecord.resumeSignalKey])
        #expect((await host.admissionRecord(conversationID))?.inFlight?.pauseRequested == nil)
        let parked = try #require((await host.transcriptMarkers(conversationID)).first { $0.customType == "run_parked" })
        #expect(parked.wake?.signals == [ParkRecord.resumeSignalKey])
        #expect((await host.runtime.modelConversation(id: conversationID))?.resourceRunStatus == .parked)
        // The event goes out after the park is stored.
        await waitUntil(timeoutMS: 10_000) { await !host.lifecycleEvents(conversationID, .runParked).isEmpty }
        let parkedEvent = try #require(await host.lifecycleEvents(conversationID, .runParked).last)
        // The catalog stores dates to the second; the event carries the exact deadline.
        #expect(abs((parkedEvent.park?.deadline ?? .distantPast).timeIntervalSince(park.deadline)) < 1)
        #expect(parkedEvent.park?.kind == .pause)
        #expect(parkedEvent.park?.toolCallIds == [])
        #expect(parkedEvent.park?.signals == [ParkRecord.resumeSignalKey])
        let snapshot = await host.runtime.runControlSnapshotForAPI(conversationID: conversationID)
        #expect(snapshot.parks == [ParkSummary(park)])
        #expect(snapshot.recovery == nil)
        // The call finished before the run parked; no model call was made after it.
        let toolResult = try #require(try await host.host.listMessages(conversationID: conversationID).first {
            $0.role == .tool && $0.toolCallId == model.toolCallID
        })
        #expect(toolResult.content.contains("step done"), "\(toolResult.content)")
        #expect(await model.toolResults.isEmpty)

        #expect(try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester) == .running)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        let markers = await host.transcriptMarkers(conversationID)
        let woken = try #require(markers.first { $0.customType == "run_woken" })
        #expect(woken.reason == ParkWakeReason.signal.rawValue)
        #expect(await host.runs(conversationID).count == 1)
        let record = try #require(await host.admissionRecord(conversationID))
        #expect(record.parks.isEmpty)
        #expect(record.inFlight == nil)
        #expect(await host.runtime.runControlSnapshotForAPI(conversationID: conversationID).parks.isEmpty)
    }

    @Test("a resume before the run reaches its boundary just clears the request")
    func resumeBeforeBoundaryClearsRequest() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        #expect(try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester) == .running)
        #expect((await host.admissionRecord(conversationID))?.inFlight?.pauseRequested == nil)
        await gate.release()
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        #expect(!(await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" })
    }

    @Test("pause and resume refuse a run that isn't in flight, a stranger, a parked run and a run that isn't paused")
    func pauseAndResumeErrors() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        await #expect(throws: RunControlError.runNotInFlight) {
            try await host.host.pauseRun(conversationID: conversationID, runID: UUID(), requester: Self.requester)
        }
        await #expect(throws: RunControlError.forbidden) {
            try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.stranger)
        }
        await #expect(throws: RunControlError.runNotPaused) {
            try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        }
        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await #expect(throws: RunControlError.forbidden) {
            try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.stranger)
        }
        await gate.release()
        await Self.awaitPaused(host, conversationID)
        // Pausing a paused run asks for what it already has.
        #expect(try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester).state == .pauseRequested)
        #expect(try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester) == .running)
        await host.awaitIdle(conversationID)
        await #expect(throws: RunControlError.runNotInFlight) {
            try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        }
    }

    @Test("pausing a run parked on a tool's wait is a conflict")
    func pauseOfParkedRun() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: ParkingTool.toolName)
        let log = ParkingToolLog()
        let host = try await store.boot(createConversation: true, model: model, tools: [ParkingTool(log: log)])
        let conversationID = try await host.conversationID()
        let runID = try #require(try await host.append("run the job", conversationID: conversationID, from: Self.requester).response.runId)
        await waitUntil(timeoutMS: 10_000) { !((await host.admissionRecord(conversationID))?.parks ?? []).isEmpty }

        await #expect(throws: RunControlError.runParked) {
            try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        }
    }

    @Test("a pause nobody resumes ends at the longest park allowed: cancelled by default, resumed when the policy says so")
    func expiredPauseFollowsPolicy() async throws {
        for behavior in [PauseExpiryBehavior.cancel, .resume] {
            let store = try RestartRecoveryStore()
            let model = Self.model()
            let gate = PauseGate()
            let host = try await Self.boot(
                store, model: model, gate: gate, createConversation: true,
                parkPolicy: ParkPolicy(maxParkDuration: 0.4, onPauseExpiry: behavior)
            )
            let (conversationID, runID) = try await Self.start(host, gate: gate)
            _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
            await gate.release()
            await Self.awaitPaused(host, conversationID)
            await host.awaitIdle(conversationID)

            let markers = await host.transcriptMarkers(conversationID)
            #expect(markers.contains { $0.customType == "run_parked" && $0.runId == runID })
            #expect((await host.admissionRecord(conversationID))?.parks.isEmpty == true)
            switch behavior {
            case .cancel:
                let cancelled = try #require(markers.first { $0.customType == "run_cancelled" })
                #expect(cancelled.runId == runID)
                #expect(cancelled.terminalReasonDetail == "pause_expired")
                #expect(await model.toolResults.isEmpty)
            case .resume:
                #expect(markers.first { $0.customType == "run_woken" }?.reason == ParkWakeReason.deadline.rawValue)
                #expect(await model.toolResults.count == 1)
            }
        }
    }

    @Test("a timed pause resumes at its time, whatever onPauseExpiry says; its deadline stays the longest park allowed")
    func timedPauseResumes() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(
            store, model: model, gate: gate, createConversation: true,
            parkPolicy: ParkPolicy(maxParkDuration: 3_600, onPauseExpiry: .cancel)
        )
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        let until = Date(unixMilliseconds: Double(Date().addingTimeInterval(1).unixMilliseconds))
        let accepted = try await host.host.pauseRun(conversationID: conversationID, runID: runID, until: until, requester: Self.requester)
        #expect(accepted.until == until)
        await gate.release()
        await waitUntil(timeoutMS: 10_000) { !(await host.lifecycleEvents(conversationID, .runParked)).isEmpty }
        let park = try #require(await host.lifecycleEvents(conversationID, .runParked).first?.park)
        #expect(park.until == until)
        #expect(park.deadline.timeIntervalSince(until) > 3_000)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        let markers = await host.transcriptMarkers(conversationID)
        #expect(markers.first { $0.customType == "run_woken" }?.reason == ParkWakeReason.until.rawValue)
        #expect(!markers.contains { $0.customType == "run_cancelled" })
    }

    @Test("a timed pause whose time passes before the run reaches a boundary never parks it")
    func timedPausePassedBeforeBoundary() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        let until = Date().addingTimeInterval(0.2)
        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, until: until, requester: Self.requester)
        await waitUntil(timeoutMS: 10_000) { Date() > until }
        await gate.release()
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)
        #expect(!(await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" })
    }

    @Test("a second pause answers with the until in force and changes nothing, before and after the run parks")
    func secondPauseKeepsUntil() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)
        let first = Date().addingTimeInterval(600)
        let pause = { (until: Date?) in
            try await host.host.pauseRun(conversationID: conversationID, runID: runID, until: until, requester: Self.requester)
        }

        _ = try await pause(first)
        #expect(try await pause(Date().addingTimeInterval(60)).until == first)
        await gate.release()
        await Self.awaitPaused(host, conversationID)
        let again = try await pause(nil)
        #expect(again.state == .pauseRequested)
        #expect(abs((again.until ?? .distantPast).timeIntervalSince(first)) < 1)
        _ = try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await host.awaitIdle(conversationID)
    }

    @Test("a pause asked for before a crash carries over to the continuation, which parks before its first model call")
    func pauseCarriesOverToContinuation() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let first = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(first, gate: gate)
        _ = try await first.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)

        let second = try await Self.boot(store, model: model, gate: gate)
        await Self.awaitPaused(second, conversationID)
        let park = try #require(await Self.pausePark(second, conversationID))
        #expect(park.runId != runID)
        #expect(await model.toolResults.isEmpty)

        _ = try await second.host.resumeRun(conversationID: conversationID, runID: park.runId, requester: Self.requester)
        await second.awaitIdle(conversationID)
        #expect((await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_woken" && $0.runId == park.runId })
        await gate.release()
    }

    @Test("pause and resume work from the stored record while a run's recovery waits")
    func pauseWhileRecoveryDeferred() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let first = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(first, gate: gate)

        let authority = ScriptedAuthorityChecker(fallback: .unavailable(reason: "directory_down"))
        let second = try await store.boot(authority: authority, model: model, tools: [GatedTool(gate: gate)])
        #expect(try await second.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester).state == .pauseRequested)
        #expect(try await second.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester) == .running)
        #expect(try await second.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester).state == .pauseRequested)

        authority.set(.holds(ownerVerdict: nil), for: "account-alice")
        await second.runtime.retryDeferredRecovery(conversationID: conversationID)
        await Self.awaitPaused(second, conversationID)
        #expect(await model.toolResults.isEmpty)
        await gate.release()
    }

    @Test("a resume signal that beats the pause's boundary clears the request, and the run never parks")
    func resumeSignalBeforeBoundary() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)
        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        let stranger = SignalSender.submitter(InputAdmissionHost.submitter("account-mallory"))
        func resume(_ sender: SignalSender) async -> SignalDeliveryResult {
            await host.host.signalRun(
                conversationID: conversationID, runID: runID, key: ParkRecord.resumeSignalKey, value: .object([:]), sender: sender
            )
        }
        #expect(await resume(stranger) == .forbidden)
        #expect(await resume(.submitter(Self.requester)) == .delivered)
        #expect((await host.admissionRecord(conversationID))?.inFlight?.pauseRequested == nil)
        await gate.release()
        await host.awaitIdle(conversationID)
        #expect(!(await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" })
    }

    @Test("a resume committed before startup re-arms the pause wakes the run once startup is done")
    func resumeBeforeRearm() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let first = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(first, gate: gate)
        _ = try await first.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await gate.release()
        await Self.awaitPaused(first, conversationID)
        let catalog = CatalogPendingInputQueueStore(persistence: store.persistence)
        var record = try #require(try catalog.load(conversationID: conversationID))
        record.signals.append(StoredSignal(runId: runID, key: ParkRecord.resumeSignalKey, valueJSON: "{}", at: Date()))
        try catalog.save(record)

        let second = try await Self.boot(store, model: model, gate: gate)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)
        #expect((await second.transcriptMarkers(conversationID)).filter { $0.customType == "run_woken" }.count == 1)
    }

    @Test("while startup can't read the records yet, pause and resume say try again, never that the run isn't in flight")
    func recordsNotReadable() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let conversationID = try await host.conversationID()
        let environment = await host.runtime.deps.restartRecovery
        let retry = RunControlError.recordsUnavailable(retryAfterSeconds: RestartRecoveryEnvironment.shutdownRetryAfterSeconds)

        environment.setLoadingRecords(true)
        await #expect(throws: retry) {
            try await host.host.pauseRun(conversationID: UUID(), runID: UUID(), requester: Self.requester)
        }
        await #expect(throws: retry) {
            try await host.host.resumeRun(conversationID: conversationID, runID: UUID(), requester: Self.requester)
        }
        environment.setLoadingRecords(false)
        await #expect(throws: RunControlError.runNotInFlight) {
            try await host.host.resumeRun(conversationID: conversationID, runID: UUID(), requester: Self.requester)
        }
    }

    @Test("a shorter longest park applies to a pause already open")
    func shorterCapAppliesToOpenPause() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let first = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(first, gate: gate)
        _ = try await first.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await gate.release()
        await Self.awaitPaused(first, conversationID)

        let second = try await Self.boot(store, model: model, gate: gate, parkPolicy: ParkPolicy(maxParkDuration: 0.1))
        await second.awaitIdle(conversationID)
        #expect((await second.transcriptMarkers(conversationID)).contains { $0.terminalReasonDetail == "pause_expired" })
    }

    @Test("steers sent during a pause are delivered first when it resumes")
    func steersDuringPauseDeliveredOnResume() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await gate.release()
        await Self.awaitPaused(host, conversationID)
        _ = try await host.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "also check the logs",
                delivery: .steer,
                submitter: Self.requester,
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        #expect(await host.runtime.pendingInputsForAPI(conversationID: conversationID).count == 1)
        #expect(await Self.pausePark(host, conversationID) != nil)

        _ = try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await host.awaitIdle(conversationID)

        // The steer goes in after the tool's result and before the run's next model answer.
        let messages = try await host.host.listMessages(conversationID: conversationID).filter { $0.role != .system }
        let toolIndex = try #require(messages.firstIndex { $0.role == .tool && $0.toolCallId == model.toolCallID })
        let steerIndex = try #require(messages.firstIndex { $0.role == .user && $0.content == "also check the logs" })
        let answerIndex = try #require(messages.lastIndex { $0.role == .assistant })
        #expect(toolIndex < steerIndex)
        #expect(steerIndex < answerIndex)
        #expect(await host.runs(conversationID).count == 1)
    }

    @Test("a paused run survives a restart and resumes in the next process")
    func pausedRunSurvivesRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let first = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(first, gate: gate)
        _ = try await first.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await gate.release()
        await Self.awaitPaused(first, conversationID)

        let second = try await Self.boot(store, model: model, gate: gate)
        #expect(await second.inFlightRunIDOnRuntime(conversationID) == runID)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_orphaned" })

        #expect(try await second.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester) == .running)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)

        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_woken" && $0.runId == runID })
        #expect(!markers.contains { $0.customType == "run_continued" })
        #expect(await second.runs(conversationID).count == 1)
    }

    @Test("a paused run can be cancelled, in process and after a restart")
    func cancelWhilePaused() async throws {
        for restarts in [false, true] {
            let store = try RestartRecoveryStore()
            let model = Self.model()
            let gate = PauseGate()
            let first = try await Self.boot(store, model: model, gate: gate, createConversation: true)
            let (conversationID, runID) = try await Self.start(first, gate: gate)
            _ = try await first.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
            await gate.release()
            await Self.awaitPaused(first, conversationID)
            let host = restarts ? try await Self.boot(store, model: model, gate: gate) : first

            _ = try await host.runtime.cancelActiveRunForAPI(
                conversationID: conversationID,
                runID: runID,
                canceller: Self.requester,
                pending: .keep
            )
            await host.awaitIdle(conversationID)

            #expect((await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_cancelled" && $0.runId == runID })
            let record = try #require(await host.admissionRecord(conversationID))
            #expect(record.parks.isEmpty)
            #expect(record.inFlight == nil)
            #expect(await model.toolResults.isEmpty)
        }
    }

    @Test("a resume retried under its request id is answered the same and wakes the run once")
    func resumeRetriedUnderRequestID() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)
        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester, requestId: "p1")
        await gate.release()
        await Self.awaitPaused(host, conversationID)

        for _ in 0..<2 {
            #expect(try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester, requestId: "r1") == .running)
        }
        await host.awaitIdle(conversationID)
        #expect((await host.transcriptMarkers(conversationID)).filter { $0.customType == "run_woken" }.count == 1)
        #expect(await model.toolResults.count == 1)
    }

    @Test("a pause retried under its request id after a resume doesn't pause the run again")
    func pauseRetriedAfterResume() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        let pause = { try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester, requestId: "p1") }
        #expect(try await pause().state == .pauseRequested)
        #expect(try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester) == .running)
        #expect(try await pause().state == .pauseRequested)
        #expect((await host.admissionRecord(conversationID))?.inFlight?.pauseRequested == nil)
        await gate.release()
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)
        #expect(!(await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" })
    }

    @Test("a pause until a time already past, or past the longest park allowed, is refused")
    func untilOutOfRangeRefused() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)

        for offset in [-1, ParkPolicy.defaultMaxParkDuration + 60] {
            await #expect(throws: RunControlError.invalidUntil) {
                try await host.host.pauseRun(
                    conversationID: conversationID, runID: runID, until: Date().addingTimeInterval(offset), requester: Self.requester
                )
            }
        }
        #expect((await host.admissionRecord(conversationID))?.inFlight?.pauseRequested == nil)
        await gate.release()
        await host.awaitIdle(conversationID)
    }

    @Test("a pause the run never reaches a boundary for lapses when the run ends")
    func pauseLapsesWithRun() async throws {
        let store = try RestartRecoveryStore()
        let model = HeldTextLLM()
        let host = try await store.boot(createConversation: true, model: model)
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("hold on", conversationID: conversationID, from: Self.requester)
        let runID = try #require(outcome.response.runId)
        await waitUntil(timeoutMS: 10_000) { await model.isInModelCall }

        #expect(try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester).state == .pauseRequested)
        await model.release()
        await host.awaitIdle(conversationID)

        #expect(!(await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" })
        #expect((await host.admissionRecord(conversationID))?.inFlight == nil)
        await #expect(throws: RunControlError.runNotInFlight) {
            try await host.host.resumeRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        }
    }

    @Test("a shutdown while paused keeps the park, and its expiry never fires into the stopped process")
    func shutdownWhilePaused() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)
        _ = try await host.host.pauseRun(
            conversationID: conversationID,
            runID: runID,
            until: Date().addingTimeInterval(0.5),
            requester: Self.requester
        )
        await gate.release()
        await Self.awaitPaused(host, conversationID)

        await host.host.shutdown()
        try await Task.sleep(for: .milliseconds(800))
        let markers = await host.transcriptMarkers(conversationID)
        #expect(!markers.contains { $0.customType == "run_cancelled" })
        #expect(await Self.pausePark(host, conversationID) != nil)
        #expect((await host.admissionRecord(conversationID))?.inFlight?.runId == runID)
    }

    @Test("the signal endpoint's resume key resumes a paused run, for whoever may cancel it")
    func resumeSignal() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let host = try await Self.boot(store, model: model, gate: gate, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, gate: gate)
        _ = try await host.host.pauseRun(conversationID: conversationID, runID: runID, requester: Self.requester)
        await gate.release()
        await Self.awaitPaused(host, conversationID)

        let signal = { (sender: InputSubmitter) in
            await host.host.signalRun(
                conversationID: conversationID,
                runID: runID,
                key: ParkRecord.resumeSignalKey,
                value: .object([:]),
                sender: .submitter(sender)
            )
        }
        #expect(await signal(Self.stranger) == .forbidden)
        #expect(await signal(Self.requester) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)
        #expect(await host.runs(conversationID).count == 1)
    }
}
