import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// Runs of `wait_for` per job, shared by every host a test boots.
private actor JobLog {
    private(set) var runs: [String: Int] = [:]
    private(set) var cancelled: [String] = []

    func ran(_ job: String) { runs[job, default: 0] += 1 }
    func cancelled(_ callID: String) { cancelled.append(callID) }
}

/// Waits for the job it is given. Programs may have several of these waiting at once.
private struct JobTool: ToolProvider, ToolDescriptorHinting {
    static let toolName = "wait_for"
    let log: JobLog

    var name: String { "job-tool" }

    static func key(_ job: String) -> String { "job:\(job)" }

    func availableTools() async -> [ToolDefinition] {
        [ToolDefinition(
            name: Self.toolName,
            description: "waits for a job",
            parameters: [ToolDefinition.Parameter(name: "job", description: "the job", type: "string", required: true)],
            type: .function
        )]
    }

    var descriptorHintsByToolName: [String: ToolDescriptorHints] {
        [Self.toolName: ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable)]
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        guard case .object(let arguments) = toolCall.arguments, case .string(let job)? = arguments["job"] else {
            return ToolResult(success: false, content: "no job", toolCallId: toolCall.id, error: "no job")
        }
        await log.ran(job)
        if let signal = ToolParkWake.current?.signal, case .string(let value) = signal.value {
            return ToolResult(success: true, content: "\(job)=\(value)", toolCallId: toolCall.id)
        }
        return ToolPark(signals: [Self.key(job)]).toolResult(toolCallId: toolCall.id)
    }
}

@Suite("Programs whose nested calls wait")
struct ProgramParkTests {
    private static let gatedTool = ApprovalScriptedLLM.toolName
    private static let requester = InputAdmissionHost.submitter("account-alice")

    private static func model(_ code: String, twin: Bool = false) -> ApprovalScriptedLLM {
        ApprovalScriptedLLM(
            callToolName: CodeToolProvider.toolName,
            callArguments: .object(["code": .string(code)]),
            twinCallID: twin ? "call_twin_\(UUID().uuidString.prefix(8))" : nil
        )
    }

    private static func boot(
        _ store: RestartRecoveryStore,
        model: ApprovalScriptedLLM,
        log: JobLog = JobLog(),
        create: Bool = false,
        programNeedsApproval: Bool = false,
        onExecutorFailure: CodeModeConfiguration.ExecutorFailureBehavior = .fail,
        engine: (@Sendable () async -> Result<any ProgramEngine, ProgramEngineError>)? = nil
    ) async throws -> RestartHost {
        var harness = AgentHarnessConfiguration.default
        harness.codeMode.activation = .on
        harness.codeMode.onExecutorFailure = onExecutorFailure
        harness.codeModeEngine = engine.map { CodeModeEngineSource(load: $0) }
        let host = try await store.boot(
            createConversation: create,
            toolPolicy: ToolPolicyConfiguration(
                approvalRequiredToolNames: programNeedsApproval ? [gatedTool, CodeToolProvider.toolName] : [gatedTool], approvalTimeoutMilliseconds: 3_600_000
            ),
            model: model,
            tools: [JobTool(log: log)],
            agentHarness: harness
        )
        await host.host.setToolParkCancelHook(toolName: JobTool.toolName) { callID, _, _ in await log.cancelled(callID) }
        return host
    }

    private static func start(_ host: RestartHost, parks: Int) async throws -> (conversationID: UUID, runID: UUID) {
        let conversationID = try await host.conversationID()
        let runID = try #require(try await host.append("go", conversationID: conversationID, from: requester).response.runId)
        await waitUntil(timeoutMS: 15_000) { (await host.admissionRecord(conversationID)?.parks ?? []).count == parks }
        let stored = await host.admissionRecord(conversationID)?.parks ?? []
        let messages = try await host.host.listMessages(conversationID: conversationID).map(\.content)
        try #require(stored.count == parks, "\(stored) \(messages)")
        return (conversationID, runID)
    }

    private static func decide(_ host: RestartHost, _ conversationID: UUID, _ runID: UUID, _ status: ToolApprovalResolutionStatus, tool: String = gatedTool) async throws {
        try await host.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
            conversationID: conversationID, runID: runID, toolName: tool, route: .user, status: status, source: "test", reason: nil
        )
    }

    private static func signal(_ host: RestartHost, _ conversationID: UUID, _ runID: UUID, job: String) async -> SignalDeliveryResult {
        await host.host.signalRun(
            conversationID: conversationID, runID: runID, key: JobTool.key(job), value: .string("done"), sender: .submitter(requester)
        )
    }

    private static func receipt(_ host: RestartHost, _ conversationID: UUID, _ callID: String) async -> CodeReceipt? {
        await host.resultMetadata(conversationID, callID: callID)?.details?.codeReceipt
    }

    private static func journal(_ store: RestartRecoveryStore, _ conversationID: UUID) throws -> String? {
        try store.persistence.getStateMetaValue(key: CatalogCodeModeJournalStore.key(for: conversationID))
    }

    private static let askOnce = "const r = await tools.\(gatedTool)({}); return typeof r;"

    // MARK: - Approvals

    @Test("A nested call that needs approval parks the program, and the decision lets it finish")
    func nestedApproval() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.askOnce)
        let host = try await Self.boot(store, model: model, create: true)
        let (conversationID, runID) = try await Self.start(host, parks: 1)

        let park = try #require(await host.admissionRecord(conversationID)?.parks.first)
        let nestedID = "\(model.toolCallID).c1"
        #expect(park.kind == .approval)
        #expect(park.toolCallIds == [model.toolCallID])
        #expect(park.nestedCallID == nestedID)
        #expect(park.wake.signals == ["approval:\(model.toolCallID):c1"])
        #expect((await host.runtime.modelConversation(id: conversationID))?.resourceRunStatus == .awaitingApproval)
        await waitUntil(timeoutMS: 10_000) { !(await host.lifecycleEvents(conversationID, .runParked)).isEmpty }
        let summary = try #require(await host.lifecycleEvents(conversationID, .runParked).first?.park)
        #expect(summary.toolCallIds == [model.toolCallID])
        #expect(summary.kind == .approval)
        #expect(summary.nested?.map(\.toolCallId) == [nestedID])
        #expect(summary.nested?.map(\.tool) == [Self.gatedTool])

        try await Self.decide(host, conversationID, runID, .approved)
        await host.awaitIdle(conversationID)

        #expect(await model.toolResults.count == 1)
        let receipt = try #require(await Self.receipt(host, conversationID, model.toolCallID))
        #expect(receipt.outcome == .completed)
        #expect(receipt.attempts == 2)
        #expect(receipt.nestedCalls.map(\.outcome) == [.ok])
        #expect(receipt.nestedCalls.first?.approvalId != nil)
        #expect((await host.admissionRecord(conversationID))?.parks.isEmpty ?? true)
        #expect(try Self.journal(store, conversationID) == nil)
        #expect((await host.lifecycleEvents(conversationID, .toolApprovalRequired)).filter { $0.toolName == Self.gatedTool }.count == 1)
    }

    @Test("A program that was approved itself can still ask about its nested calls, also after a restart", arguments: [false, true])
    func approvedProgramAsks(restarts: Bool) async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.askOnce)
        var host = try await Self.boot(store, model: model, create: true, programNeedsApproval: true)
        let (conversationID, runID) = try await Self.start(host, parks: 1)
        #expect(await host.admissionRecord(conversationID)?.parks.first?.nestedCallID == nil)
        try await Self.decide(host, conversationID, runID, .approved, tool: CodeToolProvider.toolName)

        let nestedID = "\(model.toolCallID).c1"
        await waitUntil(timeoutMS: 15_000) { await host.admissionRecord(conversationID)?.parks.first?.nestedCallID == nestedID }
        try #require(await host.admissionRecord(conversationID)?.parks.map(\.nestedCallID) == [nestedID])
        let started = await host.lifecycleEvents(conversationID, .toolCallStarted)
        #expect(started.contains { $0.toolCallID == nestedID && $0.parentToolCallID == model.toolCallID })

        if restarts {
            host = try await Self.boot(store, model: model, programNeedsApproval: true)
            await waitUntil(timeoutMS: 10_000) { [host] in !(await host.lifecycleEvents(conversationID, .toolApprovalRequired)).isEmpty }
        }
        try await Self.decide(host, conversationID, runID, .approved)
        await waitUntil(timeoutMS: 15_000) { await !model.toolResults.isEmpty }
        await host.awaitIdle(conversationID)
        #expect(await Self.receipt(host, conversationID, model.toolCallID)?.nestedCalls.map(\.outcome) == [.ok])
        let asked = await host.lifecycleEvents(conversationID, .toolApprovalRequired).map(\.toolName)
        #expect(asked == (restarts ? [Self.gatedTool] : [CodeToolProvider.toolName, Self.gatedTool]))
    }

    @Test("A denied nested call is an error the program can catch")
    func nestedDenial() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model("try { await tools.\(Self.gatedTool)({}); return 'ran'; } catch (error) { return 'caught'; }")
        let host = try await Self.boot(store, model: model, create: true)
        let (conversationID, runID) = try await Self.start(host, parks: 1)
        try await Self.decide(host, conversationID, runID, .denied)
        await host.awaitIdle(conversationID)
        #expect(await model.toolResults.first?.contains("caught") == true)
        #expect(await Self.receipt(host, conversationID, model.toolCallID)?.nestedCalls.map(\.outcome) == [.denied])
    }

    @Test("A nested approval outlives the process: the next one asks again, and the decision resumes the program")
    func nestedApprovalAcrossRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model("const r = await tools.\(Self.gatedTool)({}); return 'finished';")
        let first = try await Self.boot(store, model: model, create: true)
        let (conversationID, runID) = try await Self.start(first, parks: 1)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) {
            !(await second.lifecycleEvents(conversationID, .toolApprovalRequired)).isEmpty
        }
        try await Self.decide(second, conversationID, runID, .approved)
        await waitUntil(timeoutMS: 10_000) { await !model.toolResults.isEmpty }
        await second.awaitIdle(conversationID)

        let results = await model.toolResults
        #expect(results.first?.contains("finished") == true, "\(results)")
        let receipt = try #require(await Self.receipt(second, conversationID, model.toolCallID))
        #expect(receipt.outcome == .completed)
        #expect(receipt.attempts == 2)
        #expect(await second.runs(conversationID).count == 1)
    }

    @Test("A steer supersedes a nested approval: the program is told, and the call doesn't run")
    func nestedApprovalSuperseded() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model("try { await tools.\(Self.gatedTool)({}); return 'ran'; } catch (error) { return 'caught ' + error.message; }")
        let host = try await Self.boot(store, model: model, create: true)
        let (conversationID, _) = try await Self.start(host, parks: 1)
        _ = try await host.runtime.appendInput(AppendInputCommand(
            conversationID: conversationID, text: "never mind", delivery: .steer, submitter: Self.requester,
            configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
        ))
        await host.awaitIdle(conversationID)
        let receipt = try #require(await Self.receipt(host, conversationID, model.toolCallID))
        #expect(receipt.nestedCalls.map(\.outcome) == [.denied])
        #expect((await host.admissionRecord(conversationID))?.parks.isEmpty ?? true)
    }

    // MARK: - Tools that park themselves

    private static let twoJobs = """
    const results = await Promise.all([tools.wait_for({ job: "a" }), tools.wait_for({ job: "b" })]);
    return results;
    """

    @Test("Two nested waits are stored as one program's park; each wake runs only its own call again")
    func twoNestedParks() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.twoJobs)
        let log = JobLog()
        let host = try await Self.boot(store, model: model, log: log, create: true)
        let (conversationID, runID) = try await Self.start(host, parks: 2)
        let parkedA = try #require(await host.admissionRecord(conversationID)?.parks.first { $0.wake.signals == [JobTool.key("a")] })
        let parks = try #require(await host.admissionRecord(conversationID)?.parks)
        let summaries = ParkSummary.summaries(of: parks)
        #expect(summaries.count == 1)
        #expect(summaries.first?.nested?.count == 2)
        #expect(Set(summaries.first?.signals ?? []) == [JobTool.key("a"), JobTool.key("b")])

        #expect(await Self.signal(host, conversationID, runID, job: "b") == .delivered)
        await waitUntil(timeoutMS: 10_000) {
            let markers = await host.transcriptMarkers(conversationID)
            return markers.filter { $0.customType == "run_parked" }.count == 2
        }
        #expect(await log.runs == ["a": 1, "b": 2])
        let remaining = try #require(await host.admissionRecord(conversationID)?.parks)
        #expect(remaining.map(\.nestedCallID) == [parkedA.nestedCallID])
        #expect(remaining.first?.parkedAt == parkedA.parkedAt)

        #expect(await Self.signal(host, conversationID, runID, job: "a") == .delivered)
        await host.awaitIdle(conversationID)
        #expect(await log.runs == ["a": 2, "b": 2])
        let text = try #require(await model.toolResults.first)
        #expect(text.contains("a=done") && text.contains("b=done"), "\(text)")
        #expect(await Self.receipt(host, conversationID, model.toolCallID)?.attempts == 3)
    }

    @Test("Nested waits survive a restart and wake one by one in the new process")
    func twoNestedParksAcrossRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.twoJobs)
        let log = JobLog()
        let first = try await Self.boot(store, model: model, log: log, create: true)
        let (conversationID, runID) = try await Self.start(first, parks: 2)

        let second = try await Self.boot(store, model: model, log: log)
        #expect(await Self.signal(second, conversationID, runID, job: "a") == .delivered)
        await waitUntil(timeoutMS: 10_000) { (await second.admissionRecord(conversationID)?.parks ?? []).count == 1 }
        #expect(await Self.signal(second, conversationID, runID, job: "b") == .delivered)
        await waitUntil(timeoutMS: 15_000) { await !model.toolResults.isEmpty }
        await second.awaitIdle(conversationID)
        #expect(await log.runs == ["a": 2, "b": 2])
        let text = try #require(await model.toolResults.first)
        #expect(text.contains("a=done") && text.contains("b=done"), "\(text)")
    }

    @Test("Cancelling the run gives up every nested wait and leaves a cancelled receipt")
    func cancelNestedParks() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.twoJobs)
        let log = JobLog()
        let host = try await Self.boot(store, model: model, log: log, create: true)
        let (conversationID, runID) = try await Self.start(host, parks: 2)
        _ = try await host.runtime.cancelActiveRunForAPI(
            conversationID: conversationID, runID: runID, canceller: Self.requester, pending: .keep
        )
        await host.awaitIdle(conversationID)
        #expect(Set(await log.cancelled) == ["\(model.toolCallID).c1", "\(model.toolCallID).c2"])
        #expect(await log.cancelled.count == 2)
        #expect((await host.admissionRecord(conversationID))?.parks.isEmpty ?? true)
        let receipt = try #require(await Self.receipt(host, conversationID, model.toolCallID))
        #expect(receipt.outcome == .cancelled)
        #expect(receipt.nestedCalls.map(\.outcome) == [.cancelled, .cancelled])
        #expect(try Self.journal(store, conversationID) == nil)
    }

    @Test("Cancelling a parked program after a restart leaves the same receipt")
    func cancelAfterRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.twoJobs)
        let log = JobLog()
        let first = try await Self.boot(store, model: model, log: log, create: true)
        let (conversationID, runID) = try await Self.start(first, parks: 2)
        let second = try await Self.boot(store, model: model, log: log)
        _ = try await second.runtime.cancelActiveRunForAPI(
            conversationID: conversationID, runID: runID, canceller: Self.requester, pending: .keep
        )
        await second.awaitIdle(conversationID)
        #expect(await log.cancelled.count == 2)
        #expect(await Self.receipt(second, conversationID, model.toolCallID)?.outcome == .cancelled)
        #expect(try Self.journal(store, conversationID) == nil)
    }

    @Test("Deleting a conversation deletes its journals")
    func journalsGoWithTheConversation() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model(Self.twoJobs)
        let host = try await Self.boot(store, model: model, create: true)
        let (conversationID, runID) = try await Self.start(host, parks: 2)
        #expect(try Self.journal(store, conversationID) != nil)
        _ = runID
        try await host.host.deleteConversation(conversationID: conversationID)
        #expect(try Self.journal(store, conversationID) == nil)
    }

    // MARK: - The executor doesn't start

    private static let broken: @Sendable () async -> Result<any ProgramEngine, ProgramEngineError> = { .failure(.engine("module missing")) }

    @Test("A run whose executor doesn't start fails before the model is called")
    func executorMissingFailsRun() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model("return 1;")
        let host = try await Self.boot(store, model: model, create: true, engine: Self.broken)
        let conversationID = try await host.conversationID()
        _ = try await host.append("go", conversationID: conversationID, from: Self.requester)
        await waitUntil(timeoutMS: 10_000) {
            (await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_errored" }
        }
        let errored = try #require((await host.transcriptMarkers(conversationID)).first { $0.customType == "run_errored" })
        #expect(errored.terminalReasonDetail == "code_executor_unavailable")
        #expect(await model.requestCount == 0)
    }

    @Test("Set to fall back, the run uses the direct catalog to its end and the model is told")
    func executorMissingFallsBack() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: JobTool.toolName, callArguments: .object(["job": .string("a")]))
        let log = JobLog()
        let host = try await Self.boot(store, model: model, log: log, create: true, onExecutorFailure: .direct, engine: Self.broken)
        let (conversationID, runID) = try await Self.start(host, parks: 1)
        #expect((await host.admissionRecord(conversationID))?.inFlight?.usesDirectCatalog == true)
        let offered = await model.offeredTools
        #expect(offered.first?.contains(JobTool.toolName) == true)
        #expect(offered.allSatisfy { !$0.contains(CodeToolProvider.toolName) })
        #expect(await model.sawText(CodeModeExecutorCheck.fallbackNotice))
        #expect(await Self.signal(host, conversationID, runID, job: "a") == .delivered)
        await host.awaitIdle(conversationID)
        let text = try #require(await model.toolResults.first)
        #expect(text.contains("a=done"), "\(text)")
        #expect(await model.offeredTools.allSatisfy { !$0.contains(CodeToolProvider.toolName) })
    }

    @Test("Two code calls in a row whose executor doesn't start end the run")
    func twoStartFailures() async throws {
        let store = try RestartRecoveryStore()
        let model = Self.model("return 1;", twin: true)
        let loads = Mutex(0)
        let host = try await Self.boot(store, model: model, create: true) {
            let load = loads.withLock { $0 += 1; return $0 }
            // The check at run start succeeds; the calls themselves fail.
            guard load == 1, let engine = QuickJSWasmProgramEngineTests.engine else { return .failure(.engine("module missing")) }
            return .success(engine)
        }
        let conversationID = try await host.conversationID()
        _ = try await host.append("go", conversationID: conversationID, from: Self.requester)
        await waitUntil(timeoutMS: 10_000) {
            (await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_errored" }
        }
        let results = try await host.host.listMessages(conversationID: conversationID).filter { $0.role == .tool }
        let markers = await host.transcriptMarkers(conversationID)
        let errored = try #require(markers.first { $0.customType == "run_errored" }, "\(results.map(\.content)) \(loads.withLock { $0 })")
        #expect(errored.terminalReasonDetail == "code_executor_unavailable")
        #expect(results.count == 2)
        #expect(results.allSatisfy { $0.content.contains("executor_unavailable") })
        #expect(await model.requestCount == 1)
    }
}
