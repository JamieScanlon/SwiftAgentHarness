import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

/// What the parking tool saw, shared by every host a test boots so a restart doesn't lose count.
actor ParkingToolLog {
    private(set) var executions = 0
    private(set) var wakes: [ToolParkWake] = []
    private(set) var cancels: [ParkWakeReason] = []
    /// Cancel hooks that ran inside a cancelled task, where stopping external work would fail at its first await.
    private(set) var hooksInCancelledTask = 0

    private var wakesHeld: Bool

    init(gateWakes: Bool = false) {
        wakesHeld = gateWakes
    }

    /// With `gateWakes`, a woken execution waits here, so the run stays open while a test probes it.
    func awaitWakeRelease() async {
        while wakesHeld {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func releaseWakes() {
        wakesHeld = false
    }

    func executed(wake: ToolParkWake?) {
        executions += 1
        if let wake { wakes.append(wake) }
    }

    func cancelled(_ reason: ParkWakeReason, inCancelledTask: Bool = false) {
        cancels.append(reason)
        if inCancelledTask { hooksInCancelledTask += 1 }
    }
}

/// A tool that waits for its job: it parks on `job:<call>:<n>`, and finishes when a signal arrives. Each wake by
/// time parks again on the next key, up to `reparks` times.
struct ParkingTool: ToolProvider {
    static let toolName = "wait_for_job"

    let log: ParkingToolLog
    var until: TimeInterval?
    var onInput: ParkInputPolicy = .wait
    var rule: SignalAuthorizationRule?
    /// Holds each first execution until released, before it parks.
    var gate: PauseGate?

    var name: String { "parking-tool" }

    static func key(_ callID: String, _ attempt: Int) -> String { "job:\(callID):\(attempt)" }

    func availableTools() async -> [ToolDefinition] {
        [ToolDefinition(name: Self.toolName, description: "waits for a job", parameters: [], type: .function)]
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        let wake = ToolParkWake.current
        if wake == nil, let gate {
            try await gate.enter()
        }
        await log.executed(wake: wake)
        if wake != nil {
            await log.awaitWakeRelease()
        }
        let callID = toolCall.id ?? "call"
        if let wake, let signal = wake.signal, case .string(let value) = signal.value {
            return ToolResult(success: true, content: "job finished: \(value)", metadata: .object([:]), toolCallId: toolCall.id)
        }
        let attempt = (await log.wakes.count)
        let key = Self.key(callID, attempt)
        return ToolPark(
            signals: [key],
            until: wake == nil ? until.map { Date().addingTimeInterval($0) } : nil,
            checkpoint: .object(["jobId": .string("job-1")]),
            onInput: onInput,
            signalRules: rule.map { [key: $0] } ?? [:]
        ).toolResult(toolCallId: toolCall.id)
    }
}

@Suite("Tool parks and signals")
struct ToolParkTests {
    private static let requester = InputAdmissionHost.submitter("account-alice")

    private static func boot(
        _ store: RestartRecoveryStore,
        model: ApprovalScriptedLLM,
        tool: ParkingTool,
        createConversation: Bool = false,
        authority: (any RequesterAuthorityChecking)? = nil
    ) async throws -> RestartHost {
        let host = try await store.boot(authority: authority, createConversation: createConversation, model: model, tools: [tool])
        await host.host.setToolParkCancelHook(toolName: ParkingTool.toolName) { _, _, reason in
            let inCancelledTask = Task.isCancelled
            await tool.log.cancelled(reason, inCancelledTask: inCancelledTask)
        }
        return host
    }

    private static func model() -> ApprovalScriptedLLM {
        ApprovalScriptedLLM(callToolName: ParkingTool.toolName)
    }

    private static func start(_ host: RestartHost, model: ApprovalScriptedLLM) async throws -> (conversationID: UUID, runID: UUID) {
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("run the job", conversationID: conversationID, from: requester)
        let runID = try #require(outcome.response.runId)
        await waitUntil(timeoutMS: 10_000) {
            (await host.admissionRecord(conversationID)?.parks ?? []).contains { $0.toolCallIds == [model.toolCallID] }
        }
        return (conversationID, runID)
    }

    private static func awaitParked(_ host: RestartHost, _ conversationID: UUID) async {
        await waitUntil(timeoutMS: 10_000) { (await host.admissionRecord(conversationID))?.parks.isEmpty == false }
    }

    private static func signal(
        _ host: RestartHost,
        _ conversationID: UUID,
        _ runID: UUID,
        key: String,
        value: String = "ok",
        from sender: SignalSender = .submitter(requester)
    ) async -> SignalDeliveryResult {
        await host.host.signalRun(conversationID: conversationID, runID: runID, key: key, value: .string(value), sender: sender)
    }

    private static func result(_ host: RestartHost, _ conversationID: UUID, _ callID: String) async throws -> Message? {
        try await host.host.listMessages(conversationID: conversationID).first { $0.role == .tool && $0.toolCallId == callID }
    }

    @Test("a tool that parks waits for its signal, then runs again with the value and its checkpoint")
    func signalWakesParkedTool() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let host = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(host, model: model)

        let park = try #require(await host.admissionRecord(conversationID)?.parks.first)
        #expect(park.kind == .tool)
        #expect(park.onInput == .wait)
        #expect(park.wake.signals == [ParkingTool.key(model.toolCallID, 0)])
        #expect((await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" && $0.runId == runID })
        #expect((await host.runtime.modelConversation(id: conversationID))?.resourceRunStatus == .parked)

        #expect(await Self.signal(host, conversationID, runID, key: ParkingTool.key(model.toolCallID, 0)) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        let results = await model.toolResults
        #expect(results.count == 1 && results[0].contains("job finished: ok"), "\(results)")
        #expect(await log.executions == 2)
        let wake = try #require(await log.wakes.first)
        #expect(wake.reason == .signal)
        #expect(wake.signal?.key == ParkingTool.key(model.toolCallID, 0))
        if case .object(let checkpoint)? = wake.checkpoint, case .string(let jobID)? = checkpoint["jobId"] {
            #expect(jobID == "job-1")
        } else {
            Issue.record("the rerun got no checkpoint")
        }
        let woken = try #require((await host.transcriptMarkers(conversationID)).first { $0.customType == "run_woken" })
        #expect(woken.reason == ParkWakeReason.signal.rawValue)
        #expect(await host.runs(conversationID).count == 1)
        #expect((await host.admissionRecord(conversationID))?.inFlight == nil)
    }

    @Test("a key whose wait ended by time is closed; the next key takes the signal; a repeat is a duplicate")
    func closedAndDuplicateKeys() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let host = try await Self.boot(store, model: model, tool: ParkingTool(log: log, until: 0.2), createConversation: true)
        let (conversationID, runID) = try await Self.start(host, model: model)
        let second = ParkingTool.key(model.toolCallID, 1)
        await waitUntil(timeoutMS: 10_000) {
            (await host.admissionRecord(conversationID)?.parks ?? []).contains { $0.wake.signals == [second] }
        }
        #expect((await log.wakes.first)?.reason == .until)

        #expect(await Self.signal(host, conversationID, runID, key: ParkingTool.key(model.toolCallID, 0)) == .closed)
        #expect(await Self.signal(host, conversationID, runID, key: ParkRecord.resumeSignalKey) == .notFound)
        #expect(await Self.signal(host, conversationID, runID, key: second) == .delivered)
        #expect(await Self.signal(host, conversationID, runID, key: second, value: "again") == .duplicate)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)
        let results = await model.toolResults
        #expect(results.count == 1 && results[0].contains("job finished: ok"), "\(results)")
    }

    @Test("a sender the key's rule doesn't admit is refused, and the call keeps waiting")
    func unauthorizedSignalRefused() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let tool = ParkingTool(log: log, rule: .webhookRoute("ci"))
        let host = try await Self.boot(store, model: model, tool: tool, createConversation: true)
        let (conversationID, runID) = try await Self.start(host, model: model)
        let key = ParkingTool.key(model.toolCallID, 0)

        #expect(await Self.signal(host, conversationID, runID, key: key) == .forbidden)
        #expect(await Self.signal(host, conversationID, runID, key: key, from: .webhook(route: "deploys")) == .forbidden)
        #expect(await Self.signal(
            host,
            conversationID,
            runID,
            key: key,
            from: .submitter(InputAdmissionHost.submitter("account-mallory"))
        ) == .forbidden)
        #expect((await host.admissionRecord(conversationID))?.parks.count == 1)
        #expect(await Self.signal(host, conversationID, runID, key: key, from: .webhook(route: "ci")) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
    }

    /// Boots a host whose tool has started and is held just before it parks.
    private static func startHeld(
        _ store: RestartRecoveryStore, model: ApprovalScriptedLLM, tool: ParkingTool, gate: PauseGate
    ) async throws -> (host: RestartHost, conversationID: UUID, runID: UUID) {
        let host = try await boot(store, model: model, tool: tool, createConversation: true)
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("run the job", conversationID: conversationID, from: requester)
        await waitUntil(timeoutMS: 10_000) { await gate.entered == 1 }
        return (host, conversationID, try #require(outcome.response.runId))
    }

    @Test("a webhook that beats the park is kept, and the call wakes with its value as soon as it parks")
    func earlySignal() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let gate = PauseGate()
        let tool = ParkingTool(log: log, rule: .webhookRoute("ci"), gate: gate)
        let (host, conversationID, runID) = try await Self.startHeld(store, model: model, tool: tool, gate: gate)
        let key = ParkingTool.key(model.toolCallID, 0)

        #expect(await Self.signal(host, conversationID, runID, key: key, value: "green", from: .webhook(route: "ci")) == .delivered)
        #expect(await Self.signal(host, conversationID, runID, key: key, value: "red", from: .webhook(route: "ci")) == .duplicate)
        #expect((await host.admissionRecord(conversationID))?.signals.first?.valueJSON == #""green""#)
        await gate.release()
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        let results = await model.toolResults
        #expect(results.count == 1 && results[0].contains("job finished: green"), "\(results)")
        #expect((await log.wakes.map(\.reason)) == [.signal])
        #expect((await host.admissionRecord(conversationID))?.signals.isEmpty == true)
    }

    @Test("an early value from someone the key's rule doesn't admit neither wakes the call nor takes the key")
    func earlySignalFromOthers() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let gate = PauseGate()
        let tool = ParkingTool(log: log, gate: gate)
        let (host, conversationID, runID) = try await Self.startHeld(store, model: model, tool: tool, gate: gate)
        let key = ParkingTool.key(model.toolCallID, 0)
        let mallory = SignalSender.submitter(InputAdmissionHost.submitter("account-mallory"))

        _ = await Self.signal(host, conversationID, runID, key: key, value: "forged", from: mallory)
        _ = await Self.signal(host, conversationID, runID, key: key, value: "forged", from: .webhook(route: "ci"))
        await gate.release()
        await waitUntil(timeoutMS: 10_000) {
            guard let record = await host.admissionRecord(conversationID) else { return false }
            return record.parks.count == 1 && record.signals.isEmpty
        }
        #expect(await log.executions == 1)
        #expect(await Self.signal(host, conversationID, runID, key: key, from: mallory) == .forbidden)
        #expect(await Self.signal(host, conversationID, runID, key: key) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        #expect(await model.toolResults.first?.contains("job finished: ok") == true)
    }

    @Test("a forged early value doesn't push out the one the rule admits")
    func earlySignalsFromSeveral() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let gate = PauseGate()
        let tool = ParkingTool(log: log, gate: gate)
        let (host, conversationID, runID) = try await Self.startHeld(store, model: model, tool: tool, gate: gate)
        let key = ParkingTool.key(model.toolCallID, 0)

        _ = await Self.signal(host, conversationID, runID, key: key, value: "forged", from: .webhook(route: "ci"))
        #expect(await Self.signal(host, conversationID, runID, key: key) == .delivered)
        await gate.release()
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        #expect(await model.toolResults.first?.contains("job finished: ok") == true)
    }

    @Test("one sender can keep only so many early values, and an early decision is still refused")
    func earlySignalLimits() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let gate = PauseGate()
        let tool = ParkingTool(log: ParkingToolLog(), gate: gate)
        let (host, conversationID, runID) = try await Self.startHeld(store, model: model, tool: tool, gate: gate)
        for index in 0..<InputAdmissionCoordinator.maxEarlySignalsPerSender {
            #expect(await Self.signal(host, conversationID, runID, key: "other:\(index)") == .delivered)
        }
        #expect(await Self.signal(host, conversationID, runID, key: "other:last") == .notFound)
        #expect(await Self.signal(host, conversationID, runID, key: "other:last", from: .webhook(route: "ci")) == .delivered)
        #expect(await Self.signal(host, conversationID, runID, key: "approval:\(model.toolCallID)") == .forbidden)
        #expect(await Self.signal(host, conversationID, UUID(), key: "other:0") == .notFound)
        await gate.release()
        await Self.awaitParked(host, conversationID)
        #expect(await Self.signal(host, conversationID, runID, key: ParkingTool.key(model.toolCallID, 0)) == .delivered)
        await host.awaitIdle(conversationID)
    }

    @Test("an early value whose park was stored just before the process went away wakes the call after the restart")
    func earlySignalAcrossRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let first = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(first, model: model)
        let catalog = CatalogPendingInputQueueStore(persistence: store.persistence)
        var record = try #require(try catalog.load(conversationID: conversationID))
        record.signals.append(StoredSignal(
            runId: runID, key: ParkingTool.key(model.toolCallID, 0), valueJSON: #""ok""#, at: Date(timeIntervalSince1970: 0),
            earlySender: .submitter(Self.requester)
        ))
        try catalog.save(record)

        let second = try await Self.boot(store, model: model, tool: ParkingTool(log: log))
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)
        #expect(await model.toolResults.first?.contains("job finished: ok") == true)
    }

    @Test("a park survives a restart without running tool code; a signal after it wakes the call")
    func parkSurvivesRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let first = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(first, model: model)
        #expect(await log.executions == 1)

        let second = try await Self.boot(store, model: model, tool: ParkingTool(log: log))
        #expect(await second.inFlightRunIDOnRuntime(conversationID) == runID)
        #expect(await log.executions == 1)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_orphaned" })

        #expect(await Self.signal(second, conversationID, runID, key: ParkingTool.key(model.toolCallID, 0)) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)

        let results = await model.toolResults
        #expect(results.count == 1 && results[0].contains("job finished: ok"), "\(results)")
        #expect(await log.executions == 2)
        #expect((await log.wakes.first)?.reason == .signal)
        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_woken" && $0.runId == runID })
        #expect(!markers.contains { $0.customType == "run_continued" })
        #expect(await second.runs(conversationID).count == 1)
    }

    @Test("a deadline that came from the longest park allowed follows the policy in force; one the call gave is kept")
    func rearmedDeadlines() async throws {
        let parkedAt = Date(timeIntervalSince1970: 1_000)
        func park(_ kind: ParkKind, until: Date? = nil, deadline: TimeInterval, isCap: Bool?) -> ParkRecord {
            ParkRecord(
                runId: UUID(), toolCallIds: ["a"], kind: kind, wake: ParkWakeSources(signals: ["k"], until: until),
                deadline: parkedAt.addingTimeInterval(deadline), deadlineIsCap: isCap, onInput: .wait, parkedAt: parkedAt
            )
        }
        let hour = ParkPolicy(maxParkDuration: 3_600)
        let day = ParkPolicy(maxParkDuration: 86_400)
        #expect(park(.tool, deadline: 86_400, isCap: true).deadline(under: hour) == parkedAt.addingTimeInterval(3_600))
        #expect(park(.pause, deadline: 3_600, isCap: true).deadline(under: day) == parkedAt.addingTimeInterval(86_400))
        #expect(park(.approval, deadline: 7_200, isCap: false).deadline(under: hour) == parkedAt.addingTimeInterval(7_200))
        // Stored before the record said where its deadline came from: the earlier of the two.
        #expect(park(.approval, deadline: 7_200, isCap: nil).deadline(under: hour) == parkedAt.addingTimeInterval(3_600))
        #expect(park(.approval, deadline: 600, isCap: nil).deadline(under: hour) == parkedAt.addingTimeInterval(600))
    }

    @Test("cancelling a parked call runs its cancel hook and gives it a cancelled result")
    func cancelWhileParked() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let host = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(host, model: model)

        _ = try await host.runtime.cancelActiveRunForAPI(
            conversationID: conversationID,
            runID: runID,
            canceller: Self.requester,
            pending: .keep
        )
        await host.awaitIdle(conversationID)
        await waitUntil(timeoutMS: 10_000) { !(await log.cancels).isEmpty }

        #expect(await log.cancels == [.cancelled])
        #expect(await log.hooksInCancelledTask == 0)
        #expect(await log.executions == 1)
        #expect((await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_cancelled" && $0.runId == runID })
        let record = try #require(await host.admissionRecord(conversationID))
        #expect(record.parks.isEmpty)
        #expect(record.inFlight == nil)
    }

    @Test("a parked run left by an earlier process can be cancelled; the hook runs there too")
    func cancelAfterRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let first = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(first, model: model)

        let second = try await Self.boot(store, model: model, tool: ParkingTool(log: log))
        _ = try await second.runtime.cancelActiveRunForAPI(
            conversationID: conversationID,
            runID: runID,
            canceller: Self.requester,
            pending: .keep
        )
        await second.awaitIdle(conversationID)

        #expect(await log.cancels == [.cancelled])
        #expect(await log.executions == 1)
        let result = try #require(try await Self.result(second, conversationID, model.toolCallID))
        #expect(result.content.contains("cancelled"), "\(result.content)")
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == .cancelled(reason: "user_cancelled"))
        #expect(await Self.signal(second, conversationID, runID, key: ParkingTool.key(model.toolCallID, 0)) == .closed)
        #expect(await Self.signal(second, conversationID, UUID(), key: ParkingTool.key(model.toolCallID, 0)) == .notFound)
    }

    @Test("a cancel accepted before the process went away is finished at startup, with the parked call cancelled")
    func acceptedCancelFinishedAtStartup() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let first = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(first, model: model)
        let catalog = CatalogPendingInputQueueStore(persistence: store.persistence)
        var record = try #require(try catalog.load(conversationID: conversationID))
        record.inFlight?.cancelling = InFlightRunRecord.Cancelling(at: Date(), by: "account-alice")
        try catalog.save(record)

        let second = try await Self.boot(store, model: model, tool: ParkingTool(log: log))
        await second.awaitIdle(conversationID)

        #expect((await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_cancelled" && $0.runId == runID })
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == .cancelled(reason: "user_cancelled"))
        #expect((await second.admissionRecord(conversationID))?.parks.isEmpty == true)
    }

    @Test("a steer from the requester supersedes a park that declared it; one from a stranger waits")
    func steerSupersedesToolPark() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let host = try await Self.boot(store, model: model, tool: ParkingTool(log: log, onInput: .supersede), createConversation: true)
        let (conversationID, _) = try await Self.start(host, model: model)

        _ = try await host.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "from someone else",
                delivery: .steer,
                submitter: InputAdmissionHost.submitter("account-bob"),
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        try await Task.sleep(for: .milliseconds(200))
        #expect((await host.admissionRecord(conversationID))?.parks.count == 1)

        _ = try await host.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "never mind the job",
                delivery: .steer,
                submitter: Self.requester,
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        await waitUntil(timeoutMS: 10_000) {
            (try? await Self.result(host, conversationID, model.toolCallID)) != nil
        }
        await host.awaitIdle(conversationID)

        let result = try #require(try await Self.result(host, conversationID, model.toolCallID))
        #expect(result.content.localizedCaseInsensitiveContains("superseded"), "\(result.content)")
        #expect(await log.cancels == [.superseded])
        #expect(await log.executions == 1)
        let messages = try await host.host.listMessages(conversationID: conversationID)
        #expect(messages.contains { $0.role == .user && $0.content == "never mind the job" })
    }

    @Test("a wake in process is admitted like any wake: a revoked requester ends the run failed and the tool never reruns")
    func inProcessWakeRefused() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let authority = ScriptedAuthorityChecker()
        let host = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true, authority: authority)
        let (conversationID, runID) = try await Self.start(host, model: model)

        authority.set(.revoked(reason: "key_revoked"), for: Self.requester.principal)
        #expect(await Self.signal(host, conversationID, runID, key: ParkingTool.key(model.toolCallID, 0)) == .delivered)
        await host.awaitIdle(conversationID)

        #expect(await log.executions == 1)
        #expect(await log.cancels == [.cancelled])
        let result = try #require(try await Self.result(host, conversationID, model.toolCallID))
        #expect(result.content.contains("wake_refused"), "\(result.content)")
        let errored = try #require((await host.transcriptMarkers(conversationID)).first { $0.customType == "run_errored" })
        #expect(errored.runId == runID)
        #expect(errored.terminalReasonDetail == "wake_refused")
        #expect(await model.toolResults.isEmpty)
    }

    @Test("a steer already waiting when a park that yields to input is stored supersedes it at once")
    func steerBeforeParkSupersedes() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog()
        let gate = PauseGate()
        let tool = ParkingTool(log: log, onInput: .supersede, gate: gate)
        let host = try await Self.boot(store, model: model, tool: tool, createConversation: true)
        let conversationID = try await host.conversationID()
        _ = try await host.append("run the job", conversationID: conversationID, from: Self.requester)
        await waitUntil(timeoutMS: 10_000) { await gate.entered == 1 }

        _ = try await host.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "never mind the job",
                delivery: .steer,
                submitter: Self.requester,
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        await gate.release()
        await waitUntil(timeoutMS: 10_000) {
            (try? await Self.result(host, conversationID, model.toolCallID)) != nil
        }
        await host.awaitIdle(conversationID)

        let result = try #require(try await Self.result(host, conversationID, model.toolCallID))
        #expect(result.content.localizedCaseInsensitiveContains("superseded"), "\(result.content)")
        #expect(await log.cancels == [.superseded])
    }

    @Test("a signal retried under the request id that delivered it is answered delivered again")
    func signalRetryUnderRequestID() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model()
        let log = ParkingToolLog(gateWakes: true)
        let host = try await Self.boot(store, model: model, tool: ParkingTool(log: log), createConversation: true)
        let (conversationID, runID) = try await Self.start(host, model: model)
        let key = ParkingTool.key(model.toolCallID, 0)

        let send = { (requestID: String) in
            await host.host.signalRun(
                conversationID: conversationID,
                runID: runID,
                key: key,
                value: .string("ok"),
                sender: .submitter(Self.requester),
                requestId: requestID
            )
        }
        #expect(await send("req-1") == .delivered)
        #expect(await send("req-1") == .delivered)
        #expect(await send("req-2") == .duplicate)
        await log.releaseWakes()
        await host.awaitIdle(conversationID)
    }
}
