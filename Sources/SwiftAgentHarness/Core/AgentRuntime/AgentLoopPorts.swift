import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitOrchestrator

enum CompactionHint: Sendable {
    case normal
    case forceCompaction
}

struct ResolvedModelHandle: Sendable {
    let modelID: UUID
}

struct ToolCallRequest: Sendable {
    let id: String?
    let name: String
    let arguments: JSON
    /// Set for a nested call: the model-emitted call it runs under. Nil for a call the model emitted.
    var parent: ToolCallParent? = nil
}

enum ToolDispatchOutcome: Sendable {
    case completed(Message)
    /// Completed, with details stored beside the result.
    case completedWithDetails(Message, ToolResultDetails)
    case pendingHandle(Message)
    case denied(Message)
    /// The harness wrote this result in place of the tool's own; the metadata says what became of the call.
    case abandoned(Message, TranscriptEntryMetadata)
    case approvalRequired(toolName: String, toolCallID: String?)
    /// The tool returned a park instead of a result. The turn loop waits it out with
    /// ``RuntimeToolPort/parkAndWait(call:park:conversationID:runID:)`` before the next group runs.
    case parked(ToolPark)
}

extension ToolDispatchOutcome {
    /// The call's result as it goes into the transcript; `nil` while the call still waits for something.
    var result: (message: Message, metadata: TranscriptEntryMetadata?)? {
        switch self {
        case .completed(let message), .pendingHandle(let message), .denied(let message): (message, nil)
        case .completedWithDetails(let message, let details): (message, TranscriptEntryMetadata(details: details))
        case .abandoned(let message, let metadata): (message, metadata)
        case .approvalRequired, .parked: nil
        }
    }
}

/// How a parked call's wait ended.
enum ParkWaitOutcome: Sendable {
    /// Run the tool again with this wake.
    case rerun(ToolParkWake)
    /// The call couldn't wait: this is its result.
    case settled(Message)
    /// The wait was given up (cancelled, superseded, refused) and the tool doesn't run again: this is its result.
    case abandoned(Message, TranscriptEntryMetadata)
}

typealias ModelStreamEvent = StreamResult<LLMResponse, LLMResponse>

struct AgentLoopPorts: Sendable {
    let model: any RuntimeModelPort
    let context: any RuntimeContextPort
    let tools: any RuntimeToolPort
    let conversation: any RuntimeConversationPort
    let memory: (any RuntimeMemoryPort)?
    let agentHarness: AgentHarnessConfiguration
    let contextCompaction: ContextCompactionConfiguration
    let modeRegistry: any ModeRegistryAccessing
    let logger: Logger?
    /// Optional reconnect hook (tests). Production falls back to `orchestrator.mcpManager.reconnectClient(named:)`.
    let reconnectMCPClient: (@Sendable (_ serverName: String) async -> Bool)?
    /// What the budget gate settled for the last completion on this conversation. `nil` in tests and
    /// in hosts that never wired it; the loop then falls back to the conversation model's rates.
    let settlementSink: ModelCompletionSettlementSink?
    /// Skill pre-filter: a per-turn shortlist note for the first model call, or `nil` to add nothing.
    let skillShortlist: (@Sendable (_ conversation: ModelConversation, _ runID: UUID?) async -> String?)?
    /// The owner's devices, for the first model call, or `nil` to add nothing.
    let deviceNote: (@Sendable (_ conversation: ModelConversation) async -> String?)?
    /// Checks that code mode can work, before a run is offered it. `nil` where code mode isn't wired.
    let prepareCodeMode: (@Sendable (_ conversation: ModelConversation, _ runID: UUID?, _ isResuming: Bool) async -> CodeModeRunStart)?
    /// Mid-run input for the run in flight. `nil` where no input admission is wired; the loop then never steers.
    let steering: (any RuntimeSteeringPort)?
    /// Takes the owner's secrets out of what a reply streams.
    let secretScrubber: @Sendable (_ conversation: ModelConversation) -> SecretScrubber

    init(
        model: any RuntimeModelPort,
        context: any RuntimeContextPort,
        tools: any RuntimeToolPort,
        conversation: any RuntimeConversationPort,
        memory: (any RuntimeMemoryPort)?,
        agentHarness: AgentHarnessConfiguration,
        contextCompaction: ContextCompactionConfiguration,
        modeRegistry: any ModeRegistryAccessing,
        logger: Logger?,
        reconnectMCPClient: (@Sendable (_ serverName: String) async -> Bool)? = nil,
        settlementSink: ModelCompletionSettlementSink? = nil,
        skillShortlist: (@Sendable (_ conversation: ModelConversation, _ runID: UUID?) async -> String?)? = nil,
        deviceNote: (@Sendable (_ conversation: ModelConversation) async -> String?)? = nil,
        prepareCodeMode: (@Sendable (_ conversation: ModelConversation, _ runID: UUID?, _ isResuming: Bool) async -> CodeModeRunStart)? = nil,
        steering: (any RuntimeSteeringPort)? = nil,
        secretScrubber: @escaping @Sendable (_ conversation: ModelConversation) -> SecretScrubber = { _ in .patternsOnly }
    ) {
        self.secretScrubber = secretScrubber
        self.steering = steering
        self.model = model
        self.context = context
        self.tools = tools
        self.conversation = conversation
        self.memory = memory
        self.agentHarness = agentHarness
        self.contextCompaction = contextCompaction
        self.modeRegistry = modeRegistry
        self.logger = logger
        self.reconnectMCPClient = reconnectMCPClient
        self.settlementSink = settlementSink
        self.skillShortlist = skillShortlist
        self.deviceNote = deviceNote
        self.prepareCodeMode = prepareCodeMode
    }
}

protocol RuntimeModelPort: Sendable {
    func resolve(for conversation: ModelConversation, orchestrator: SwiftAgentKitOrchestrator) async throws -> ResolvedModelHandle
    func stream(
        _ messages: [Message],
        orchestrator: SwiftAgentKitOrchestrator,
        handle: ResolvedModelHandle,
        tools: [ToolDefinition],
        toolParameterSchemasByName: [String: JSON],
        toolSchemaStrictByName: [String: Bool],
        toolChoice: RuntimeToolChoicePosture,
        temperatureOverride: Double?
    ) async -> AsyncThrowingStream<ModelStreamEvent, Error>
}

protocol RuntimeContextPort: Sendable {
    func bootstrap(conversationID: UUID, runID: UUID?) async
    func assembleForIteration(
        conversationID: UUID,
        runID: UUID?,
        phase: ContextTransformInvocationPhase,
        ephemeralTail: [Message],
        compaction: CompactionHint,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> [Message]
    func projectedMemorySelectionKeys(conversationID: UUID) async -> Set<String>
    /// Stores the pin or update the assembled request opens with, now that the request is being sent, and returns the
    /// tools to advertise: the series' pinned list when `pinsTools`, otherwise the turn's own.
    func commitSeries(
        conversationID: UUID, runID: UUID?, tools: ProviderToolSchemaBatchResult, pinsTools: Bool
    ) async -> ProviderToolSchemaBatchResult
    func afterTurn(conversationID: UUID, runID: UUID?, terminal: ConversationRunTerminalReason?) async
}

protocol RuntimeToolPort: Sendable {
    func consumeApprovalTimeouts(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int,
        modelID: UUID,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async
    func effectiveTools(
        conversationID: UUID,
        runID: UUID?,
        configuration: AgentRuntimeTurnConfiguration,
        orchestrator: SwiftAgentKitOrchestrator
    ) async -> RuntimeToolTurnPolicySnapshot
    func dispatch(
        _ call: ToolCallRequest,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async -> ToolDispatchOutcome
    /// Dispatches an ordered batch via Kit `invokeTools` when eligible; otherwise falls back to per-call `dispatch`.
    func dispatchBatch(
        _ calls: [ToolCallRequest],
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async -> [ToolDispatchOutcome]
    func handleDispatchApprovalRequired(
        call: ToolCallRequest,
        snapshot: RuntimeToolTurnPolicySnapshot,
        conversationID: UUID,
        runID: UUID?,
        iteration: Int,
        modelID: UUID,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async
    func isHaltSignal(_ toolName: String, in snapshot: RuntimeToolTurnPolicySnapshot) -> Bool
    /// Whether this call's failure halts the rest of the model's batch, as vendor computer-use toolsets require.
    func batchHalted(afterToolCallID toolCallID: String) async -> Bool
    /// Stores the call's park and waits for its wake, without holding a dispatch slot or a watchdog.
    func parkAndWait(call: ToolCallRequest, park: ToolPark, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome
    /// The wake a run reopened by a parked call's wake carries for that call, taken once.
    func takeResumedWake(conversationID: UUID, runID: UUID?, toolCallID: String?) async -> ParkWaitOutcome?
    /// Waits on the park an earlier process stored for this call; `nil` when it has none.
    func waitForStoredPark(call: ToolCallRequest, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome?
    /// The run's calls whose parks are stored.
    func storedParkToolCallIDs(conversationID: UUID, runID: UUID?) async -> Set<String>
    /// A failure a wake noted for the run (`wake_refused`), taken once; the loop ends the run with it.
    func takeRunFailure(conversationID: UUID, runID: UUID?) async -> String?
}

extension RuntimeToolPort {
    func batchHalted(afterToolCallID toolCallID: String) async -> Bool { false }

    func parkAndWait(call: ToolCallRequest, park: ToolPark, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome {
        _ = (park, conversationID, runID)
        return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: call.id, content: AgentLoopToolDispatch.parkUnsupportedText))
    }

    func takeResumedWake(conversationID: UUID, runID: UUID?, toolCallID: String?) async -> ParkWaitOutcome? { nil }

    func waitForStoredPark(call: ToolCallRequest, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome? { nil }

    func storedParkToolCallIDs(conversationID: UUID, runID: UUID?) async -> Set<String> { [] }

    func takeRunFailure(conversationID: UUID, runID: UUID?) async -> String? { nil }
}

protocol RuntimeConversationPort: Sendable {
    func conversation(id: UUID) async -> ModelConversation?
    func append(_ message: Message, conversationID: UUID, runID: UUID?) async throws
    func append(_ message: Message, conversationID: UUID, runID: UUID?, metadata: TranscriptEntryMetadata?) async throws
    func appendRunCancelledMarker(conversationID: UUID, runID: UUID?, iteration: Int) async
    func rollbackAssistantTurn(messageID: UUID, conversationID: UUID) async
    func stampAssistantFinishReason(messageID: UUID, conversationID: UUID, finishReason: String) async
    func stopRequested(conversationID: UUID) async -> Bool
}

extension RuntimeConversationPort {
    func append(_ message: Message, conversationID: UUID, runID: UUID?, metadata: TranscriptEntryMetadata?) async throws {
        try await append(message, conversationID: conversationID, runID: runID)
    }
}

/// Steering admission for the run in flight: the boundaries where pending steers enter the run, and the
/// atomic close that keeps a steer from being accepted into a run that can no longer deliver it.
protocol RuntimeSteeringPort: Sendable {
    /// Appends the run's pending steers as input messages and returns how many. With `closeIfEmpty`, closes steer
    /// admission when none are pending, in the same locked step.
    func deliverPendingSteers(conversationID: UUID, runID: UUID, closeIfEmpty: Bool) async throws -> Int
    /// Closes steer admission unconditionally; pending steers go to the end-of-run disposition.
    func closeSteering(conversationID: UUID, runID: UUID) async
    func hasPendingSteer(conversationID: UUID, runID: UUID) async -> Bool
    /// Commits the pending steers to delivery so they can no longer be withdrawn; returns the earliest one's id.
    func pinPendingSteers(conversationID: UUID, runID: UUID) async -> UUID?
    /// At a boundary: parks the run if a pause was requested, and returns once it resumed (or was refused).
    func parkIfPauseRequested(conversationID: UUID, runID: UUID) async throws -> PauseBoundaryOutcome
}

extension RuntimeSteeringPort {
    func parkIfPauseRequested(conversationID: UUID, runID: UUID) async throws -> PauseBoundaryOutcome { .carryOn }
}

protocol RuntimeMemoryPort: Sendable {
    func blockingRecallSummary(
        conversationID: UUID,
        messages: [Message],
        anchorUserMessageID: UUID?,
        sessionEnabled: Bool,
        excludedSelectionKeys: Set<String>
    ) async -> ActiveMemoryRecallOutcome
    func prefetchRecall(
        conversationID: UUID,
        messages: [Message],
        anchorUserMessageID: UUID?,
        sessionEnabled: Bool
    ) async
}
