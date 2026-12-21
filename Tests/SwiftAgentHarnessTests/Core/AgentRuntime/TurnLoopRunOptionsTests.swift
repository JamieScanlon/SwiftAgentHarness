import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator
import Testing
@testable import SwiftAgentHarness

@Suite("Turn loop: per-run options")
struct TurnLoopRunOptionsTests {
    @Test("a per-run maxIterations caps the loop below the mode's limit")
    func perRunIterationCap() async throws {
        let model = Model(
            id: UUID(), protocol: .anthropic, modelName: "claude", serverURL: URL(string: "https://api.anthropic.com")!,
            capabilities: [.completion, .tools], modelProtocol: .anthropic
        )
        let conversation = ModelConversation(
            id: UUID(), model: model,
            messages: [Message(id: UUID(), role: .user, content: "go", timestamp: Date(), toolCalls: [])],
            turns: [], interactionMode: .agent
        )
        let state = TurnLoopConversationState(conversation: conversation)
        let counter = TurnLoopStreamCallCounter()
        let calls = [ToolCall(name: "edit", arguments: .object([:]), id: "x")]
        let ports = TurnLoopTestPorts.make(
            state: state,
            dispatchOutcomes: [.completed(AgentLoopToolDispatch.toolResultMessage(toolCallId: "x", content: "ok"))],
            streamFactory: {
                AsyncThrowingStream { continuation in
                    continuation.yield(.complete(LLMResponse(content: "", toolCalls: calls)))
                    continuation.finish()
                }
            },
            streamCallCounter: counter
        )
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false)
        )
        let terminal = try await TurnLoop(ports: ports).run(
            conversationID: conversation.id,
            runID: UUID(),
            anchorUserMessageID: await state.anchorUserMessageID(),
            configuration: AgentRuntimeTurnConfiguration(turnMaxIterations: 2),
            orchestrator: orchestrator,
            lifecycleEmitter: AgentRuntimeLifecycleEmitter { _, _ in }
        )
        #expect(terminal.category == ConversationRunTerminalCategory.boundedStop)
        #expect(terminal.boundedReason == ConversationRunBoundedReason.maxAgentIterations)
        #expect(await counter.count == 2)
    }

    @Test("a per-run tool whitelist keeps only the named tools, leaving name resolution intact")
    func toolWhitelistRestrictsSnapshot() {
        func entry(_ name: String) -> ToolRegistryEntry {
            ToolRegistryEntry(
                definition: ToolDefinition(name: name, description: "", parameters: [], type: .function),
                source: .local
            )
        }
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: [],
            effectiveEntries: [entry("read"), entry("write"), entry("search")],
            dispatchContract: .conservativeDefault
        )
        let restricted = snapshot.restricted(to: ["read", "search", "absent"])
        #expect(restricted.effectiveTools.map(\.name) == ["read", "search"])
        #expect(restricted.nameIndex.resolveEntry(named: "write", in: snapshot.effectiveEntries)?.name == "write")
    }

    @Test("run options apply the model, narrow the whitelist by intersection, and set the iteration cap")
    func applyRunOptions() {
        var configuration = AgentRuntimeTurnConfiguration(turnToolAllowlist: ["read", "write"])
        configuration.applyRunOptions(PendingInputRunOptions(modelSlug: "fast", maxIterations: 0, toolWhitelist: ["write", "exec"]))
        #expect(configuration.turnModelSlug == "fast")
        #expect(configuration.turnMaxIterations == 1)
        #expect(configuration.turnToolAllowlist == ["write"])

        let bridged = AgentRuntimeTurnConfiguration(
            managerConfiguration: HarnessRuntimeSession.Configuration(runtimeConfiguration: configuration)
        )
        #expect(bridged.turnMaxIterations == 1)
        #expect(bridged.turnToolAllowlist == ["write"])
    }
}
