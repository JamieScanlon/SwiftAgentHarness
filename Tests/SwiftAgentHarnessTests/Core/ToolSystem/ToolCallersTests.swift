import EasyJSON
import Foundation
import Synchronization
import SwiftAgentKit
import SwiftAgentKitOrchestrator
import Testing
@testable import SwiftAgentHarness

@Suite("Tool System — callers: who may invoke a tool")
struct ToolCallersTests {
    private func entry(_ name: String, tags: [ToolPolicyTag] = [], type: ToolDefinition.ToolType = .function, source: ToolRegistrationSource = .local) -> ToolRegistryEntry {
        ToolRegistryEntry(descriptor: RegisteredToolDescriptor(
            definition: ToolDefinition(name: name, description: "\(name) tool", parameters: [], type: type),
            source: source,
            effectClass: .readOnly,
            parallelHint: .parallelizable,
            policyTags: tags,
            normalizedSchema: ToolSchemaNormalizer().normalize(rawSchema: .object([:]), source: source)
        ))
    }

    private func conversation() -> ModelConversation {
        ModelConversation(
            id: UUID(),
            model: Model(
                id: UUID(), protocol: .anthropic, modelName: "m", serverURL: URL(string: "https://example.com")!,
                capabilities: [.completion, .tools], modelProtocol: .anthropic
            ),
            systemPrompt: "sys",
            interactionMode: .agent
        )
    }

    @Test("The builder derives callers from the tool's class")
    func defaultsByClass() {
        #expect(entry("read_file").callers == [.model, .tools])
        #expect(entry("mcp__github__list_issues", source: .mcp).callers == [.model, .tools])
        #expect(entry(DeferredToolLoading.searchToolName).callers == [.model])
        #expect(entry("code").callers == [.model])
        #expect(entry("ask_user").callers == [.model])
        #expect(entry("computer_handoff").callers == [.model])
        #expect(entry("schedule_create").callers == [.model])
        #expect(entry("webhook").callers == [.model])
        #expect(entry("delegate_explore").callers == [.model])
        #expect(entry("remote_agent", type: .a2aAgent, source: .a2a).callers == [.model])
    }

    @Test("A callers tag overrides the class default; an invalid tag is ignored")
    func declaredCallers() {
        #expect(entry("lookup", tags: [ToolCallers.tag([.tools])]).callers == [.tools])
        #expect(entry("delegate_fanout", tags: [ToolCallers.tag([.model, .tools])]).callers == [.model, .tools])
        #expect(entry("lookup", tags: [ToolPolicyTag(rawValue: "callers:model")]).callers == [.model])
        #expect(entry("lookup", tags: [ToolPolicyTag(rawValue: "callers:robots")]).callers == [.model, .tools])
        #expect(ToolCallers.tag([.tools, .model]).rawValue == "callers:model,tools")
    }

    @Test("Copies keep callers and the search hint")
    func copiesKeepFields() {
        let original = entry("lookup", tags: [ToolCallers.tag([.tools]), DeferredToolLoading.searchHintTag("find things")])
        let copy = original.withExecutionEnvironment(original.executionEnvironment)
        #expect(copy.callers == [.tools])
        #expect(copy.searchHint == "find things")
    }

    @Test("The model is offered tools whose callers include it; nested calls reach tools whose callers include tools")
    func offeredAndCallable() {
        let entries = [
            entry("read_file"),
            entry("lookup", tags: [ToolCallers.tag([.tools])]),
            entry("ask_user"),
            entry("cold", tags: [DeferredToolLoading.loadingTag(.deferred)]),
            entry(DeferredToolLoading.searchToolName),
        ]
        let decisions = entries.map { (entry: $0, decision: ToolAvailabilityDecision.allowedDefault) }
        let offered = ToolOfferResolution.offered(decisions, conversation: conversation())
        #expect(offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry.name).sorted() == ["ask_user", "read_file", "tool_search"])
        #expect(offered.first { $0.entry.name == "lookup" }?.decision.blockReason == .modelNotACaller)
        #expect(offered.first { $0.entry.name == "cold" }?.decision.blockReason == .deferredUntilLoaded)
        let callable = ToolOfferResolution.callable(decisions).map(\.entry.name).sorted()
        #expect(callable == ["cold", "lookup", "read_file"], "deferred tools are callable; model-only tools are not")
    }

    @Test("Callable never includes a tool the availability plane removed")
    func callableWithinPolicy() {
        let blocked = ToolAvailabilityDecision.blocked(.promptConfigDenylist, facts: AvailabilityFacts(
            isSensitive: false, requiresEscalation: false, requiresApproval: false, isElevated: false,
            approvalGranted: false, approvalRoute: nil, delegationPermissionPolicy: nil, delegationTrustLevel: nil
        ))
        let decisions = [(entry: entry("lookup", tags: [ToolCallers.tag([.tools])]), decision: blocked)]
        #expect(ToolOfferResolution.callable(decisions).isEmpty)
    }

    @Test("A model-only tools-list narrowing leaves the callable list intact")
    func narrowingKeepsCallable() {
        let read = entry("read_file")
        let lookup = entry("lookup", tags: [ToolCallers.tag([.tools])])
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: [RuntimeToolAvailabilitySnapshot(entry: read, decision: .allowedDefault)],
            effectiveEntries: [read],
            callableSnapshots: [read, lookup].map { RuntimeToolAvailabilitySnapshot(entry: $0, decision: .allowedDefault) },
            dispatchContract: .conservativeDefault
        )
        let narrowed = snapshot.restricted(to: [])
        #expect(narrowed.effectiveEntries.isEmpty)
        #expect(narrowed.callableEntries.map(\.name) == ["read_file", "lookup"])
    }

    @Test("The pre-dispatch gate enforces callers in both directions")
    func preDispatchEnforcement() {
        typealias Evaluator = OrchestratorRuntimeService.ToolSystemLivePreDispatchPolicyEvaluator
        let parent = ToolCallParent(toolCallID: "outer-1", toolName: "code", callerKind: .program)
        let toolsOnly = entry("lookup", tags: [ToolCallers.tag([.tools])])
        let modelOnly = entry("ask_user")
        #expect(Evaluator.callerRefusal(entry: toolsOnly, source: .model, parent: nil)?.reasonCode == "tool_not_available")
        #expect(Evaluator.callerRefusal(entry: toolsOnly, source: .direct, parent: parent) == nil)
        let refusal = Evaluator.callerRefusal(entry: modelOnly, source: .direct, parent: parent)
        #expect(refusal?.reasonCode == "tool_caller_not_permitted")
        #expect(refusal?.reasonText?.contains("outer-1") == true)
        #expect(Evaluator.callerRefusal(entry: modelOnly, source: .model, parent: nil) == nil)
        #expect(Evaluator.callerRefusal(entry: entry("read_file"), source: .direct, parent: parent) == nil)
    }

    @Test("The parent round-trips through the invocation policy context")
    func parentRoundTrip() {
        let parent = ToolCallParent(toolCallID: "outer-1", toolName: "code", callerKind: .program)
        #expect(ToolCallParent(policyContext: parent.policyContext) == parent)
        #expect(ToolCallParent(policyContext: nil) == nil)
        #expect(ToolCallParent(policyContext: .object(["caller": .string("model")])) == nil)
        #expect(parent.callerProvenance == "tool-call:outer-1")
    }

    // MARK: - Nested dispatch

    @Test("A tool's nested calls reach tools-only tools, are refused model-only ones, and carry the parent to the gate")
    func nestedDispatch() async throws {
        let recorder = PreDispatchRecorder()
        let provider = CompositeToolProvider()
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false, preDispatchPolicyEvaluator: recorder),
            toolManager: ToolManager(providers: [provider])
        )
        let entries = [
            entry("outer"),
            entry("inner", tags: [ToolCallers.tag([.tools])]),
            entry("ask_user"),
        ]
        let decisions = entries.map { (entry: $0, decision: ToolAvailabilityDecision.allowedDefault) }
        let conversation = conversation()
        let offered = ToolOfferResolution.offered(decisions, conversation: conversation)
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: offered.map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            effectiveEntries: offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry),
            callableSnapshots: ToolOfferResolution.callable(decisions).map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            dispatchContract: .conservativeDefault
        )

        let outcome = await AgentLoopToolDispatch.dispatch(
            call: ToolCallRequest(id: "outer-1", name: "outer", arguments: .object([:])),
            conversationID: conversation.id,
            runID: nil,
            orchestrator: orchestrator,
            snapshot: snapshot,
            conversation: conversation
        )
        guard case .completed(let message) = outcome else {
            Issue.record("expected completion, got \(outcome)")
            return
        }
        #expect(message.content.contains("inner: inner ran"))
        #expect(message.content.contains("ask_user: refused: ask_user can only be called by the model"))
        #expect(message.content.contains("missing: refused: Unknown tool: missing."))

        let innerContext = try #require(recorder.contexts.first { $0.request.toolName == "inner" })
        #expect(ToolCallParent(policyContext: innerContext.request.policyContext)
            == ToolCallParent(toolCallID: "outer-1", toolName: "outer", callerKind: .tool))
        #expect(innerContext.request.callerProvenance == "tool-call:outer-1")
        #expect(!recorder.contexts.contains { $0.request.toolName == "ask_user" }, "refused before reaching the orchestrator")
    }

    @Test("A nested call that needs approval goes to the approval handler, with its parent, instead of failing")
    func nestedApproval() async throws {
        let recorder = PreDispatchRecorder(requiringApprovalFor: ["inner"])
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false, preDispatchPolicyEvaluator: recorder),
            toolManager: ToolManager(providers: [CompositeToolProvider()])
        )
        let entries = [entry("outer"), entry("inner", tags: [ToolCallers.tag([.tools])]), entry("ask_user")]
        let decisions = entries.map { (entry: $0, decision: ToolAvailabilityDecision.allowedDefault) }
        let conversation = conversation()
        let offered = ToolOfferResolution.offered(decisions, conversation: conversation)
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: offered.map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            effectiveEntries: offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry),
            callableSnapshots: ToolOfferResolution.callable(decisions).map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            dispatchContract: .conservativeDefault
        )
        let asked = Mutex<[(String, ToolCallParent)]>([])
        let outcome = await AgentLoopToolDispatch.dispatch(
            call: ToolCallRequest(id: "outer-1", name: "outer", arguments: .object([:])),
            conversationID: conversation.id,
            runID: nil,
            orchestrator: orchestrator,
            snapshot: snapshot,
            conversation: conversation,
            nested: NestedCallHandlers(approval: { call, parent in
                asked.withLock { $0.append((call.name, parent)) }
                return .completed(ToolResult(success: true, content: "approved and ran", toolCallId: call.id))
            })
        )
        guard case .completed(let message) = outcome else {
            Issue.record("expected completion, got \(outcome)")
            return
        }
        #expect(message.content.contains("inner: approved and ran"))
        let requests = asked.withLock { $0 }
        #expect(requests.map(\.0) == ["inner"])
        #expect(requests.first?.1 == ToolCallParent(toolCallID: "outer-1", toolName: "outer", callerKind: .tool))
    }

    @Test("Nested calls are observed from start to outcome, with their parent")
    func nestedObserver() async throws {
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false),
            toolManager: ToolManager(providers: [CompositeToolProvider()])
        )
        let entries = [entry("outer"), entry("inner", tags: [ToolCallers.tag([.tools])]), entry("ask_user")]
        let decisions = entries.map { (entry: $0, decision: ToolAvailabilityDecision.allowedDefault) }
        let conversation = conversation()
        let offered = ToolOfferResolution.offered(decisions, conversation: conversation)
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: offered.map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            effectiveEntries: offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry),
            callableSnapshots: ToolOfferResolution.callable(decisions).map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            dispatchContract: .conservativeDefault
        )
        let seen = Mutex<[String]>([])
        _ = await AgentLoopToolDispatch.dispatch(
            call: ToolCallRequest(id: "outer-1", name: "outer", arguments: .object([:])),
            conversationID: conversation.id,
            runID: nil,
            orchestrator: orchestrator,
            snapshot: snapshot,
            conversation: conversation,
            nested: NestedCallHandlers(observer: { call, parent, phase in
                let label: String
                switch phase {
                case .started: label = "start"
                case .authorized: label = "authorized"
                case .finished(.completed, _): label = "completed"
                case .finished(.refused, _): label = "refused"
                case .finished: label = "other"
                }
                let hasID = call.id?.hasPrefix("outer-1.") == true
                seen.withLock { $0.append("\(call.name):\(label):\(parent.toolCallID):\(hasID)") }
            })
        )
        #expect(seen.withLock { $0 } == [
            "inner:start:outer-1:true", "inner:completed:outer-1:true",
            "ask_user:start:outer-1:true", "ask_user:refused:outer-1:true",
            "missing:start:outer-1:true", "missing:refused:outer-1:true",
        ])
    }

    @Test("Calls in a batch, parallel or one by one, give their nested calls the same approval and events", arguments: [false, true])
    func nestedCallsInBatch(isSerial: Bool) async throws {
        let recorder = PreDispatchRecorder(requiringApprovalFor: ["inner"])
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false, preDispatchPolicyEvaluator: recorder),
            toolManager: ToolManager(providers: [CompositeToolProvider()])
        )
        let entries = [entry("outer"), entry("inner", tags: [ToolCallers.tag([.tools])]), entry("ask_user")]
        let decisions = entries.map { (entry: $0, decision: ToolAvailabilityDecision.allowedDefault) }
        let conversation = conversation()
        let offered = ToolOfferResolution.offered(decisions, conversation: conversation)
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: offered.map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            effectiveEntries: offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry),
            callableSnapshots: ToolOfferResolution.callable(decisions).map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            dispatchContract: .conservativeDefault
        )
        let asked = Mutex<Set<String>>([])
        let started = Mutex<Set<String>>([])
        var calls = ["outer-1", "outer-2"].map { ToolCallRequest(id: $0, name: "outer", arguments: .object([:])) }
        // A call the gate refuses makes the batch run one call at a time.
        if isSerial { calls.append(ToolCallRequest(id: "unknown-1", name: "unknown", arguments: .object([:]))) }
        let outcomes = await AgentLoopToolDispatch.dispatchBatch(
            calls: calls,
            conversationID: conversation.id,
            runID: nil,
            orchestrator: orchestrator,
            snapshot: snapshot,
            conversation: conversation,
            nested: NestedCallHandlers(
                approval: { call, parent in
                    _ = asked.withLock { $0.insert(parent.toolCallID) }
                    return .completed(ToolResult(success: true, content: "approved and ran", toolCallId: call.id))
                },
                observer: { call, parent, phase in
                    if case .started = phase { _ = started.withLock { $0.insert("\(parent.toolCallID):\(call.name)") } }
                }
            )
        )
        #expect(outcomes.compactMap(\.result?.0.content).filter { $0.contains("inner: approved and ran") }.count == 2, "\(outcomes)")
        #expect(asked.withLock { $0 } == ["outer-1", "outer-2"])
        #expect(started.withLock { $0 }.isSuperset(of: ["outer-1:inner", "outer-2:inner"]))
    }

    @Test("Nested call events are tool events carrying the parent call")
    func nestedLifecycleEvents() async throws {
        let published = Mutex<[RuntimeLifecycleEventPayload]>([])
        let emitter = AgentRuntimeLifecycleEmitter { _, payload in published.withLock { $0.append(payload) } }
        let modelID = UUID()
        let observer = AgentRuntimeSessionService.nestedToolCallObserver(
            conversationID: UUID(),
            runID: UUID(),
            iteration: 2,
            modelID: modelID,
            lifecycleEmitter: emitter
        )
        let call = ToolCallRequest(id: "toolu_1.c1", name: "read_file", arguments: .object([:]))
        let parent = ToolCallParent(toolCallID: "toolu_1", toolName: "code", callerKind: .program)
        await observer(call, parent, .started)
        await observer(call, parent, .finished(.refused("Unknown tool: read_file."), elapsedMilliseconds: 4))
        let events = published.withLock { $0 }
        #expect(events.map(\.name) == [.toolCallStarted, .toolCallFailed])
        #expect(events.allSatisfy { $0.parentToolCallID == "toolu_1" && $0.toolCallID == "toolu_1.c1" && $0.toolName == "read_file" })
        #expect(events.last?.errorClass == "refused")
        #expect(events.last?.elapsedMs == 4)

        let encoded = try JSONEncoder().encode(events[0])
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "parentToolCallID")
        let older = try JSONDecoder().decode(RuntimeLifecycleEventPayload.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.parentToolCallID == nil, "payloads written before the field still decode")
    }

    @Test("A model call to a tools-only tool fails as if the tool were unknown")
    func modelCallToToolsOnly() async {
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false),
            toolManager: ToolManager(providers: [CompositeToolProvider()])
        )
        let inner = entry("inner", tags: [ToolCallers.tag([.tools])])
        let offered = ToolOfferResolution.offered([(entry: inner, decision: .allowedDefault)], conversation: conversation())
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: offered.map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) },
            effectiveEntries: offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry),
            dispatchContract: .conservativeDefault
        )
        let outcome = await AgentLoopToolDispatch.dispatch(
            call: ToolCallRequest(id: "c1", name: "inner", arguments: .object([:])),
            conversationID: UUID(),
            runID: nil,
            orchestrator: orchestrator,
            snapshot: snapshot
        )
        guard case .denied(let message) = outcome else {
            Issue.record("expected denial, got \(outcome)")
            return
        }
        #expect(message.content == "Tool dispatch denied: tool not in effective allow-list.")
    }
}

/// `outer` calls `inner`, `ask_user` and `missing` through the nested dispatcher and reports what happened.
private struct CompositeToolProvider: ToolProvider {
    var name: String { "Composite" }

    func availableTools() async -> [ToolDefinition] {
        ["outer", "inner", "ask_user"].map { ToolDefinition(name: $0, description: $0, parameters: [], type: .function) }
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        switch toolCall.name {
        case "inner":
            return ToolResult(success: true, content: "inner ran", toolCallId: toolCall.id)
        case "ask_user":
            return ToolResult(success: true, content: "asked", toolCallId: toolCall.id)
        default:
            guard let dispatcher = NestedToolDispatcher.current else {
                return ToolResult(success: false, content: "", toolCallId: toolCall.id, error: "no dispatcher")
            }
            let parent = ToolCallParent(toolCallID: toolCall.id ?? "", toolName: toolCall.name, callerKind: .tool)
            var lines: [String] = []
            for name in ["inner", "ask_user", "missing"] {
                switch await dispatcher.dispatch(ToolCallRequest(id: nil, name: name, arguments: .object([:])), parent: parent) {
                case .completed(let result): lines.append("\(name): \(result.content)")
                case .refused(let reason): lines.append("\(name): refused: \(reason)")
                case .approvalRequired: lines.append("\(name): approval")
                case .parked: lines.append("\(name): parked")
                }
            }
            return ToolResult(success: true, content: lines.joined(separator: "\n"), toolCallId: toolCall.id)
        }
    }
}

private final class PreDispatchRecorder: ToolPreDispatchPolicyEvaluating {
    private let recorded = Mutex<[ToolPreDispatchPolicyContext]>([])
    private let approvalTools: Set<String>

    init(requiringApprovalFor approvalTools: Set<String> = []) {
        self.approvalTools = approvalTools
    }

    var contexts: [ToolPreDispatchPolicyContext] { recorded.withLock { $0 } }

    func decide(_ context: ToolPreDispatchPolicyContext) async -> ToolPreDispatchPolicyDecision {
        recorded.withLock { $0.append(context) }
        return ToolPreDispatchPolicyDecision(decision: approvalTools.contains(context.request.toolName) ? .requireApproval : .allow)
    }
}
