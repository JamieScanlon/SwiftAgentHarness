import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator

// MARK: - Outbound (AgentRuntimeSessionService collaborators)

protocol ToolApprovalRuntimeServicing: Sendable {
    /// Whether a question from this run can reach a person: always, except on an automation's run whose owner has no
    /// approval surface.
    func canAskPerson(conversationID: UUID, runID: UUID?) async -> Bool
    func consumeTimedOutToolApprovalsForRuntime(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int?,
        modelID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async
    func configurationApplyingToolApprovals(
        _ configuration: HarnessRuntimeSession.Configuration,
        conversationID: UUID,
        runID: UUID?
    ) async -> HarnessRuntimeSession.Configuration
    func approvalContractSpec(
        toolName: String,
        route: ToolApprovalRoute,
        isElevated: Bool,
        arguments: JSON?
    ) -> ToolApprovalContractSpec
    func placeCall(
        _ call: ToolCallRequest,
        entry: ToolRegistryEntry?,
        isElevated: Bool,
        known: ToolCallPlacement?,
        conversationID: UUID,
        approvalConversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute
    ) async -> PlacedToolCall
    func showOnDevices(
        _ spec: ToolApprovalContractSpec,
        conversationID: UUID,
        runID: UUID?,
        toolCallID: String?,
        requestedAt: Date
    ) async
    func registerPendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute,
        isElevated: Bool,
        requestedAt: Date
    ) async -> Bool
    func registerPendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isElevated: Bool,
        requestedAt: Date
    ) async -> Bool
    func reviewFlaggedCall(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isElevated: Bool,
        risk: RiskClass,
        isHumanOnly: Bool,
        transcript: [Message],
        canAskPerson: Bool,
        iteration: Int?,
        modelID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter?
    ) async -> ApprovalReviewDecision?
    func recordPersonApprovalDecision(conversationID: UUID) async
    @discardableResult
    func recordStandingGrantUse(grantID: String, conversationID: UUID, toolCallID: String?) async -> StandingGrant?
    func automationApprovalContext(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isHumanOnly: Bool
    ) async -> AutomationApprovalContext?
    /// Lists a call denied because nobody could be asked, for the grants ledger.
    func recordUnansweredAutomationCall(_ context: AutomationApprovalContext, conversationID: UUID, call: ToolCallRequest) async
    /// `onQueued` is called when another card holds the slot, before the wait for it.
    func acquireAutomationApprovalSlot(_ reference: AutomationReference, onQueued: @escaping @Sendable () -> Void) async -> Bool
    func releaseAutomationApprovalSlot(_ reference: AutomationReference) async
    func toolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) async -> ToolApprovalResolution?
    func waitForToolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) async throws -> ToolApprovalResolution
    /// The conversation at the top of a sub-agent's chain, whose people decide about its calls.
    func rootConversationID(for conversationID: UUID) async -> UUID
    /// The conversation a tool call's approval is asked and answered in.
    func approvalConversationID(for conversationID: UUID, toolName: String) async -> UUID
    /// Decides a pending approval on the harness's behalf (a superseding steer, a cancel), waking its waiter.
    func resolvePendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute,
        status: ToolApprovalResolutionStatus,
        source: String,
        reason: String?,
        kind: ToolApprovalResolutionKind,
        supersededBy: ParkWaker?
    ) async
    /// Forgets a decided approval once its call has consumed it, so the same call can be asked about again.
    func forgetToolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) async
    /// Uses up an allowance that covers one call. `false` when an identical call already used it.
    func claimAllowance(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding) async -> Bool
}

protocol OrchestratorRuntimeToolPolicyServicing: Sendable {
    /// Skills the conversation's mode and routing policy allow, for the skill pre-filter.
    func skillCandidates(for conversation: ModelConversation) async -> [SkillCandidate]

    func allToolRegistryEntriesForOrchestration(orchestrator: SwiftAgentKitOrchestrator) async -> [ToolRegistryEntry]
    func buildToolTurnPolicySnapshot(
        allEntries: [ToolRegistryEntry],
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration
    ) async -> RuntimeToolTurnPolicySnapshot
    func orchestratorInvocationOptions(
        for conversation: ModelConversation?,
        toolTurnSnapshot: RuntimeToolTurnPolicySnapshot?,
        effectiveToolEntries: [ToolRegistryEntry],
        availabilitySnapshots: [RuntimeToolAvailabilitySnapshot],
        forcedToolChoiceRequired: Bool
    ) async -> OrchestratorInvocationOptions
    func acquireOrchestrator(
        conversation: ModelConversation,
        model: Model
    ) async -> OrchestratorAcquisition?
    func releaseOrchestrator(_ handle: OrchestratorHandle) async
    func buildTransientOrchestratorForCatalog(
        model: Model,
        conversation: ModelConversation?
    ) async -> SwiftAgentKitOrchestrator?
    /// Adds deferred tools to the conversation's loaded set.
    func persistLoadedDeferredTools(
        _ names: [String],
        conversationID: UUID,
        trigger: DeferredToolLoadTrigger,
        queries: [String]
    ) async
}

protocol ContextProjectionTransformServicing: Sendable {
    func transformedContextMessages(
        from originalMessages: [Message],
        conversation: ModelConversation,
        phase: ContextTransformInvocationPhase,
        configuration: HarnessRuntimeSession.Configuration,
        gatingOverride: ContextCompactionGatingOptions?
    ) async -> [Message]
    func cachedProjectedMemorySelectionKeys(conversationID: UUID) async -> Set<String>
    /// Notes why the next request's prefix differs, so the cache miss is explained.
    func recordCacheBreakEvent(conversationID: UUID, reason: CacheBreakEventReason) async
    func commitSeries(
        conversationID: UUID, runID: UUID?, tools: ProviderToolSchemaBatchResult, pinsTools: Bool
    ) async -> ProviderToolSchemaBatchResult
}

extension ContextProjectionTransformServicing {
    func commitSeries(
        conversationID: UUID, runID: UUID?, tools: ProviderToolSchemaBatchResult, pinsTools: Bool
    ) async -> ProviderToolSchemaBatchResult { tools }
}

protocol SlashCommandRuntimeDispatching: Sendable {
    func runSlashCommandIfNeeded(_ text: String, conversationID: UUID) async throws -> ChatStreamResponse?
    func processControlInputBoundary(
        text: String,
        conversationID: UUID,
        trustClass: TrustPolicyClass?,
        senderLabel: String?
    ) async throws -> ControlInputBoundaryOutcome
}

struct AgentRuntimeOutboundCollaborators: Sendable {
    let toolApproval: any ToolApprovalRuntimeServicing
    let orchestratorRuntime: any OrchestratorRuntimeToolPolicyServicing
    let contextProjection: any ContextProjectionTransformServicing
    let lifecycle: any ConversationLifecycleServicing
    let slashCommand: any SlashCommandRuntimeDispatching
}

// MARK: - Inbound (peers calling into agent runtime)

protocol AgentRuntimeOrchestratorBinding: Sendable {
    func orchestrator(for conversationID: UUID) async -> SwiftAgentKitOrchestrator?
    func lifecycleSnapshot(for conversationID: UUID?) async -> ChatRuntimeLifecycle
    func clearOrchestratorBinding() async
    func resetContextTokenSnapshot() async
    func recordContextSnapshot(
        for conversationID: UUID,
        from response: LLMResponse,
        requestConfig: LLMRequestConfig
    ) async
    func acquireOrchestrator(
        conversationID: UUID,
        modelName: String,
        buildIfMissing: @escaping OrchestratorPoolBuildFactory
    ) async -> OrchestratorAcquisition?
    func releaseOrchestrator(_ handle: OrchestratorHandle) async
    func invalidateOrchestrator(for conversationID: UUID) async
}

protocol AgentRuntimeOrchestratorSessionAccessing: AgentRuntimeOrchestratorBinding, AgentRuntimeOrchestrationEmitting {
    func snapshotOrchestrationState(for conversationID: UUID) async -> ConversationOrchestrationState?
    func cancelAgenticOrchestrationSnapshotListeners() async
    func cancelAgenticOrchestrationSnapshotListeners(for conversationID: UUID) async
    func installAgenticOrchestrationSnapshotListeners(
        on listener: any OrchestratorListenerServicing,
        conversationID: UUID
    ) async
    func updateLifecycle(_ mutate: @Sendable (inout ChatRuntimeLifecycle) -> Void) async
    func updateLifecycle(
        for conversationID: UUID,
        mutate: @Sendable (inout ChatRuntimeLifecycle) -> Void
    ) async
    func startStreamingOrchestrationTask(
        sendingConversationID: UUID,
        turnLoopAnchorUserMessageID: UUID?,
        configuration: HarnessRuntimeSession.Configuration,
        orchestrator: SwiftAgentKitOrchestrator
    ) async
}

protocol AgentRuntimeOrchestrationEmitting: Sendable {
    func emitOrchestrationStateFromLiveSources(
        swiftAgentKitGeneration: UInt64?,
        preferredConversationID: UUID?
    ) async
    func streamingGenerationSettled(conversationID: UUID, runID: UUID?) async -> Bool
}

protocol AgentRuntimeRunControlling: Sendable {
    /// Records why `runID` is about to be cancelled, for its terminal reason's detail.
    func noteCancellationReason(_ reason: String, runID: UUID) async
    func cancelGeneration(for conversationID: UUID) async
    func cancelGeneration() async
    func cancelActiveRunForAPI(conversationID: UUID, runID: UUID) async throws
    func cancelSubAgentRun(conversationID: UUID, runID: UUID) async
    func listRunsForAPI(
        conversationID: UUID,
        filter: ConversationRunListFilter
    ) async -> ConversationRunListResponse
    func getRunForAPI(
        conversationID: UUID,
        runID: UUID,
        includeProjectionDetail: Bool
    ) async -> ConversationRunInfo?
}

/// Lets the Sub-Agent Pool tell the Agent Runtime that a conversation's delegate activity moved, so
/// the status reaches subscribers of a conversation that has no live turn to ride along with.
protocol AgentRuntimeSubAgentActivityPublishing: Sendable {
    func refreshSubAgentActivityOnConversationStateTopic(conversationID: UUID) async
}

protocol AgentRuntimeResidualStateReading: Sendable {
    func lastOrchestrationEmissionConversationID() async -> UUID?
}

protocol AgentRuntimeTokenSnapshotting: Sendable {
    @available(*, deprecated, message: "Use tokenSnapshotsForOrchestration(for:) with an explicit conversationID.")
    func tokenSnapshotsForOrchestration() async -> (lastPromptTokens: Int?, lastContextLimitTokens: Int?)
    func tokenSnapshotsForOrchestration(for conversationID: UUID) async -> (
        lastPromptTokens: Int?,
        lastContextLimitTokens: Int?
    )
    func lastModelRequestAt(for conversationID: UUID) async -> Date?
}

protocol AgentRuntimeLaneErrorMapping: Sendable {
    func runtimeSessionError(
        for admissionError: RuntimeLaneAdmissionError,
        conversationID: UUID,
        fallbackRunID: UUID
    ) async -> ConversationServiceError
}

protocol AgentRuntimeStreamingServicing: Sendable {
    func serviceRuntimeMessageStream(for conversationID: UUID?) async throws -> AsyncStream<[Message]>
    func serviceRuntimeSendMessageAndStreamResponse(
        _ text: String,
        images: [Message.Image],
        conversationID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> ChatStreamResponse
    func serviceRuntimeRevertToUserMessageAndStreamResponse(
        conversationID: UUID,
        messageID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> ChatStreamResponse
    func serviceRuntimeSplitConversationAtUserMessage(
        conversationID: UUID,
        messageID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> ChatStreamResponse
    func cancelMessageStreamForAPI() async
    func setOrchestrationStateTopicRefreshHandler(
        _ handler: @escaping @Sendable (UUID, ConversationOrchestrationState) async -> Void
    ) async
    func clearOrchestrationStateTopicRefreshHandler() async
    func requestTurnLoopStop(conversationID: UUID) async
}

// MARK: - Sub-agent cycle

protocol SubAgentSpawnDelegating: Sendable {
    func applySubAgentDelegateEvent(_ event: SubAgentDelegateEvent) async
    func subAgentLifecyclePublisherConfigured() async -> Bool
    func conversationTopicPublisherConfigured() async -> Bool
}

protocol SubAgentSpawnLifecycleServicing: Sendable {
    func stopCompletionHandoffOwner() async
    func rebuildSubAgentLifecycleFromPersistedConversations() async
}

// MARK: - Tool data

protocol ConversationToolDataProviding: Sendable {
    func conversationToolData() async -> ConversationToolDataService
}

protocol SubAgentOrchestratorRuntimeServicing: OrchestratorRuntimeToolPolicyServicing {
    func setupOrchestrator(with selectedModel: Model, activeConversation preferredConversation: ModelConversation?) async
    /// Approval delivery for a conversation, so a sub-agent's approvals reach the user's surfaces.
    func approvalDelivery(for conversation: ModelConversation) async -> (any ExecApprovalDelivering)?
}

extension SubAgentOrchestratorRuntimeServicing {
    func approvalDelivery(for conversation: ModelConversation) async -> (any ExecApprovalDelivering)? {
        nil
    }
}

extension OrchestratorRuntimeToolPolicyServicing {
    func skillCandidates(for conversation: ModelConversation) async -> [SkillCandidate] {
        []
    }

    func persistLoadedDeferredTools(
        _ names: [String],
        conversationID: UUID,
        trigger: DeferredToolLoadTrigger,
        queries: [String]
    ) async {}
}

extension ToolApprovalRuntimeServicing {
    func canAskPerson(conversationID: UUID, runID: UUID?) async -> Bool { true }

    func rootConversationID(for conversationID: UUID) async -> UUID { conversationID }

    func approvalConversationID(for conversationID: UUID, toolName: String) async -> UUID {
        conversationID
    }

    func claimAllowance(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding) async -> Bool { true }

    /// The approval reviewer is off unless the conformer implements it.
    func reviewFlaggedCall(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isElevated: Bool,
        risk: RiskClass,
        isHumanOnly: Bool,
        transcript: [Message],
        canAskPerson: Bool,
        iteration: Int?,
        modelID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter?
    ) async -> ApprovalReviewDecision? {
        nil
    }

    func recordPersonApprovalDecision(conversationID: UUID) async {}

    func placeCall(
        _ call: ToolCallRequest,
        entry: ToolRegistryEntry?,
        isElevated: Bool,
        known: ToolCallPlacement?,
        conversationID: UUID,
        approvalConversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute
    ) async -> PlacedToolCall {
        PlacedToolCall(
            approvalID: "", placement: known ?? ToolCallPlacement(risk: isElevated ? .elevated : .execute), conversationID: conversationID
        )
    }

    func showOnDevices(
        _ spec: ToolApprovalContractSpec,
        conversationID: UUID,
        runID: UUID?,
        toolCallID: String?,
        requestedAt: Date
    ) async {}

    @discardableResult
    func recordStandingGrantUse(grantID: String, conversationID: UUID, toolCallID: String?) async -> StandingGrant? {
        nil
    }

    func automationApprovalContext(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isHumanOnly: Bool
    ) async -> AutomationApprovalContext? {
        nil
    }

    func recordUnansweredAutomationCall(_ context: AutomationApprovalContext, conversationID: UUID, call: ToolCallRequest) async {}

    func acquireAutomationApprovalSlot(_ reference: AutomationReference, onQueued: @escaping @Sendable () -> Void) async -> Bool { true }

    func releaseAutomationApprovalSlot(_ reference: AutomationReference) async {}
}
