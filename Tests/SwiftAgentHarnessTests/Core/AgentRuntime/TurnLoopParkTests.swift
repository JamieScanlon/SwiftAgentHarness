import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator
import Testing
@testable import SwiftAgentHarness

/// What the fake park port saw while the loop settled a batch.
actor ParkPortLog {
    private(set) var parkedCallIDs: [String] = []
    private(set) var toolResultsWhenParked: [[String]] = []
    private var failure: String?

    init(failure: String? = nil) {
        self.failure = failure
    }

    func parked(_ callID: String, toolResults: [String]) {
        parkedCallIDs.append(callID)
        toolResultsWhenParked.append(toolResults)
    }

    func takeFailure() -> String? {
        defer { failure = nil }
        return failure
    }
}

@Suite("Turn loop: parked calls in a batch")
struct TurnLoopParkTests {
    private static let parallelContract = AgentRuntimeToolDispatchContract(
        parallelDispatchEnabled: true,
        dispatchPlannerMode: nil,
        pendingToolTimeoutSeconds: nil,
        toolCallTimeoutSeconds: 300,
        toolCallWatchdogIntervalSeconds: 20,
        onToolTimeout: .continue,
        mcpReconnectOnToolTimeout: false
    )

    private static func entry(_ name: String) -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: ToolDefinition(name: name, description: "", parameters: [], type: .function),
            source: .local,
            effectClass: .readOnly,
            parallelHint: .parallelizable
        )
    }

    private static func conversation() -> ModelConversation {
        ModelConversation(
            id: UUID(),
            model: Model(
                id: UUID(),
                protocol: .openAIAPI,
                modelName: "turn-loop-park",
                serverURL: URL(string: "http://localhost:1234")!,
                capabilities: [.completion, .tools],
                modelProtocol: .openAIAPI
            ),
            messages: [Message(id: UUID(), role: .user, content: "go", timestamp: Date(), toolCalls: [])],
            turns: [],
            interactionMode: .agent
        )
    }

    private static func run(
        calls: [ToolCall],
        parks: Set<String>,
        contract: AgentRuntimeToolDispatchContract,
        log: ParkPortLog,
        waitForSiblings: Int = 1,
        recorder: TurnLoopTranscriptRecorder? = nil
    ) async throws -> (terminal: ConversationRunTerminalReason, tools: [Message]) {
        let conversation = Self.conversation()
        let state = TurnLoopConversationState(conversation: conversation)
        let gate = OnceToolThenDoneStream(toolCalls: calls)
        let ports = TurnLoopTestPorts.make(
            state: state,
            recorder: recorder,
            streamFactory: { await gate.nextStream() },
            effectiveToolEntries: calls.map { Self.entry($0.name) },
            dispatchContract: contract,
            dispatchByCall: { call in
                let id = call.id ?? ""
                if parks.contains(id) {
                    return .parked(ToolPark(signals: ["job:\(id)"]))
                }
                return .completed(AgentLoopToolDispatch.toolResultMessage(toolCallId: id, content: "result-\(id)"))
            },
            configureTools: { tools in
                tools.parkAndWaitFn = { call, _, _, _ in
                    let id = call.id ?? ""
                    let results = await state.snapshot().messages.filter { $0.role == .tool }.compactMap(\.toolCallId)
                    await log.parked(id, toolResults: results)
                    // Each parked call waits until every sibling parked, as a stored park would.
                    await waitUntil(timeoutMS: 2_000) { await log.parkedCallIDs.count >= waitForSiblings }
                    return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: id, content: "settled-\(id)"))
                }
                tools.takeRunFailureFn = { _, _ in await log.takeFailure() }
            }
        )
        let terminal = try await TurnLoop(ports: ports).run(
            conversationID: conversation.id,
            runID: UUID(),
            anchorUserMessageID: conversation.messages.first?.id,
            configuration: AgentRuntimeTurnConfiguration(),
            orchestrator: SwiftAgentKitOrchestrator(
                llm: StubTurnLoopLLM(),
                config: OrchestratorConfig(streamingEnabled: false),
                toolManager: ToolManager(providers: [])
            ),
            lifecycleEmitter: AgentRuntimeLifecycleEmitter { _, _ in }
        )
        return (terminal, await state.snapshot().messages.filter { $0.role == .tool })
    }

    @Test("in a parallel group, the other calls' results are written before a parked call waits")
    func groupResultsDurableBeforeWait() async throws {
        let log = ParkPortLog()
        let calls = ["a", "b", "c"].map { ToolCall(name: "read_\($0)", arguments: .object([:]), id: $0) }
        let (_, tools) = try await Self.run(calls: calls, parks: ["a"], contract: Self.parallelContract, log: log)

        #expect(await log.parkedCallIDs == ["a"])
        #expect(Set((await log.toolResultsWhenParked).first ?? []) == ["b", "c"])
        #expect(tools.map(\.toolCallId) == ["b", "c", "a"])
        #expect(tools.last?.content == "settled-a")
    }

    @Test("every parked call of a parallel group is parked before any of them waits")
    func groupParksTogether() async throws {
        let log = ParkPortLog()
        let calls = ["a", "b", "c"].map { ToolCall(name: "read_\($0)", arguments: .object([:]), id: $0) }
        let (_, tools) = try await Self.run(
            calls: calls,
            parks: ["a", "c"],
            contract: Self.parallelContract,
            log: log,
            waitForSiblings: 2
        )

        #expect(Set(await log.parkedCallIDs) == ["a", "c"])
        #expect(tools.count == 3)
        #expect(Set(tools.map(\.toolCallId)) == ["a", "b", "c"])
    }

    @Test("a wake refused in process ends the run failed; the calls after it don't run")
    func refusedWakeFailsRun() async throws {
        let log = ParkPortLog(failure: "wake_refused")
        let calls = ["a", "b"].map { ToolCall(name: "read_\($0)", arguments: .object([:]), id: $0) }
        let recorder = TurnLoopTranscriptRecorder()
        let (terminal, tools) = try await Self.run(
            calls: calls, parks: ["a"], contract: .conservativeDefault, log: log, recorder: recorder
        )

        #expect(await recorder.metadata(for: try #require(tools.last).id) == .cancelled(reason: "wake_refused"))
        #expect(terminal.category == .failure)
        #expect(terminal.detail == "wake_refused")
        #expect(tools.map(\.toolCallId) == ["a", "b"])
        #expect(tools.last?.content == AgentRuntimeSessionService.notRunAfterRunFailureText)
    }
}
