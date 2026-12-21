import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator
import Testing
@testable import SwiftAgentHarness

/// Steering admission for one run. Steers added with `arriveDuringFirstModelCall` become pending only after the
/// run-start boundary has looked, so they land mid-run.
actor FakeSteeringPort: RuntimeSteeringPort {
    private let state: TurnLoopConversationState
    private var arriving: [(id: UUID, text: String)] = []
    private var pending: [(id: UUID, text: String)] = []
    private(set) var delivered: [UUID] = []
    private(set) var pinned: [UUID] = []
    private(set) var admissionClosed = false
    private(set) var deliveryChecks = 0

    init(state: TurnLoopConversationState) {
        self.state = state
    }

    func arriveDuringFirstModelCall(_ text: String) -> UUID {
        let id = UUID()
        arriving.append((id, text))
        return id
    }

    func deliverPendingSteers(conversationID: UUID, runID: UUID, closeIfEmpty: Bool) async throws -> Int {
        deliveryChecks += 1
        defer {
            pending.append(contentsOf: arriving)
            arriving = []
        }
        guard !pending.isEmpty else {
            if closeIfEmpty { admissionClosed = true }
            return 0
        }
        for steer in pending {
            await state.append(Message(id: UUID(), role: .user, content: steer.text))
            delivered.append(steer.id)
        }
        let count = pending.count
        pending = []
        return count
    }

    func closeSteering(conversationID: UUID, runID: UUID) async {
        admissionClosed = true
    }

    func hasPendingSteer(conversationID: UUID, runID: UUID) async -> Bool {
        !pending.isEmpty
    }

    func pinPendingSteers(conversationID: UUID, runID: UUID) async -> UUID? {
        pinned.append(contentsOf: pending.map(\.id))
        return pending.first?.id
    }
}

@Suite("Turn loop: steering boundaries")
struct TurnLoopSteeringTests {
    private static let model = Model(
        id: UUID(), protocol: .anthropic, modelName: "claude", serverURL: URL(string: "https://api.anthropic.com")!,
        capabilities: [.completion, .tools], modelProtocol: .anthropic
    )

    private static func conversation() -> ModelConversation {
        ModelConversation(
            id: UUID(), model: model,
            messages: [Message(id: UUID(), role: .user, content: "go", timestamp: Date(), toolCalls: [])],
            turns: [], interactionMode: .chat
        )
    }

    private static func serialEntry(_ name: String) -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: ToolDefinition(name: name, description: "", parameters: [], type: .function),
            source: .local,
            effectClass: .mutating,
            parallelHint: .serialOnly
        )
    }

    private static func run(
        _ ports: AgentLoopPorts,
        conversation: ModelConversation,
        state: TurnLoopConversationState,
        lifecycle: TurnLoopLifecycleRecorder? = nil
    ) async throws -> ConversationRunTerminalReason {
        let orchestrator = SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false)
        )
        return try await TurnLoop(ports: ports).run(
            conversationID: conversation.id,
            runID: UUID(),
            anchorUserMessageID: await state.anchorUserMessageID(),
            configuration: AgentRuntimeTurnConfiguration(),
            orchestrator: orchestrator,
            lifecycleEmitter: AgentRuntimeLifecycleEmitter { _, payload in
                await lifecycle?.record(payload: payload)
            }
        )
    }

    @Test("a steer pending after a serial call skips the rest of the batch with synthetic results, then is delivered")
    func steerSkipsRestOfSerialBatch() async throws {
        let conversation = Self.conversation()
        let state = TurnLoopConversationState(conversation: conversation)
        let recorder = TurnLoopTranscriptRecorder()
        let lifecycle = TurnLoopLifecycleRecorder()
        let steering = FakeSteeringPort(state: state)
        let steerID = await steering.arriveDuringFirstModelCall("actually use v2")
        let calls = ["a", "b", "c"].map { ToolCall(name: "edit", arguments: .object([:]), id: $0) }
        let ports = TurnLoopTestPorts.make(
            state: state,
            recorder: recorder,
            assistantToolCalls: calls,
            dispatchOutcomes: [
                .completed(AgentLoopToolDispatch.toolResultMessage(toolCallId: "a", content: "edited")),
                .completed(AgentLoopToolDispatch.toolResultMessage(toolCallId: "b", content: "must not run")),
            ],
            effectiveToolEntries: [Self.serialEntry("edit")],
            steering: steering
        )

        let terminal = try await Self.run(ports, conversation: conversation, state: state, lifecycle: lifecycle)
        #expect(terminal.category == .naturalStop)

        let tools = await recorder.appendedToolMessages()
        #expect(tools.map(\.toolCallId) == ["a", "b", "c"])
        #expect(tools.map(\.content) == ["edited", TurnLoop.skippedForSteerText, TurnLoop.skippedForSteerText])
        #expect(await recorder.metadata(for: tools[0].id) == nil)
        for skipped in tools.dropFirst() {
            #expect(await recorder.metadata(for: skipped.id) == .skippedForSteer(inputId: steerID))
        }
        #expect(await steering.pinned == [steerID])
        #expect(await steering.delivered == [steerID])

        let roles: [MessageRole] = await state.snapshot().messages.map(\.role)
        #expect(roles == [.user, .assistant, .tool, .tool, .tool, .user, .assistant])

        let payloads = await lifecycle.recordedPayloads()
        let started = Set(payloads.filter { $0.name == .toolCallStarted }.compactMap(\.toolCallID))
        #expect(!started.contains("b") && !started.contains("c"))
        let skippedEvents = payloads.filter { $0.name == .toolCallCompleted && $0.outcome == "skipped" }
        #expect(skippedEvents.map(\.toolCallID) == ["b", "c"])
        #expect(skippedEvents.allSatisfy { $0.inputID == steerID && $0.reason == "steer" })
        #expect(await steering.admissionClosed)
    }

    @Test("the first call of a batch always runs even when a steer is already pending")
    func firstGroupAlwaysRuns() async throws {
        let conversation = Self.conversation()
        let state = TurnLoopConversationState(conversation: conversation)
        let recorder = TurnLoopTranscriptRecorder()
        let steering = FakeSteeringPort(state: state)
        _ = await steering.arriveDuringFirstModelCall("hold on")
        let ports = TurnLoopTestPorts.make(
            state: state,
            recorder: recorder,
            assistantToolCalls: [ToolCall(name: "edit", arguments: .object([:]), id: "only")],
            dispatchOutcomes: [.completed(AgentLoopToolDispatch.toolResultMessage(toolCallId: "only", content: "ran"))],
            effectiveToolEntries: [Self.serialEntry("edit")],
            steering: steering
        )
        _ = try await Self.run(ports, conversation: conversation, state: state)
        let tools = await recorder.appendedToolMessages()
        #expect(tools.map(\.content) == ["ran"])
        #expect(await steering.pinned.isEmpty)
        #expect(await steering.delivered.count == 1)
    }

    @Test("a steer pending at the natural stop overrides it and is answered in the same run")
    func steerOverridesNaturalStop() async throws {
        let conversation = Self.conversation()
        let state = TurnLoopConversationState(conversation: conversation)
        let steering = FakeSteeringPort(state: state)
        let counter = TurnLoopStreamCallCounter()
        let steerID = await steering.arriveDuringFirstModelCall("one more thing")
        let ports = TurnLoopTestPorts.make(
            state: state,
            streamFactory: {
                AsyncThrowingStream { continuation in
                    continuation.yield(.complete(LLMResponse(content: "answer", toolCalls: [])))
                    continuation.finish()
                }
            },
            steering: steering,
            streamCallCounter: counter
        )
        let terminal = try await Self.run(ports, conversation: conversation, state: state)
        #expect(terminal.category == .naturalStop)
        #expect(await counter.count == 2)
        #expect(await steering.delivered == [steerID])
        let messages = await state.snapshot().messages
        #expect(messages.map(\.role) == [.user, .assistant, .user, .assistant])
        #expect(messages[2].content == "one more thing")
        #expect(await steering.admissionClosed)
    }

    @Test("a run that stops for any other reason closes admission without delivering the pending steer")
    func otherStopsCloseAdmission() async throws {
        let conversation = Self.conversation()
        let state = TurnLoopConversationState(conversation: conversation)
        let steering = FakeSteeringPort(state: state)
        _ = await steering.arriveDuringFirstModelCall("too late")
        let ports = TurnLoopTestPorts.make(
            state: state,
            streamFactory: {
                AsyncThrowingStream { continuation in
                    continuation.yield(.complete(LLMResponse(content: "answer", toolCalls: [])))
                    continuation.finish()
                }
            },
            stopRequestedFn: { _ in true },
            steering: steering
        )
        let terminal = try await Self.run(ports, conversation: conversation, state: state)
        #expect(terminal.category == .externalCancellation)
        #expect(await steering.delivered.isEmpty)
        #expect(await steering.admissionClosed)
    }
}
