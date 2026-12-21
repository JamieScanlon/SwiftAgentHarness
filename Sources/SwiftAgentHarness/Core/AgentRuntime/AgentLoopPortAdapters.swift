import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator

struct SessionRuntimeModelPort: RuntimeModelPort {
    let ensureBoundFn: @Sendable (ModelConversation, SwiftAgentKitOrchestrator) async -> UUID
    let streamLLM: @Sendable (
        [Message],
        SwiftAgentKitOrchestrator,
        [ToolDefinition],
        [String: JSON],
        [String: Bool],
        RuntimeToolChoicePosture,
        Double?
    ) async -> AsyncThrowingStream<ModelStreamEvent, Error>

    func resolve(for conversation: ModelConversation, orchestrator: SwiftAgentKitOrchestrator) async throws -> ResolvedModelHandle {
        let modelID = await ensureBoundFn(conversation, orchestrator)
        return ResolvedModelHandle(modelID: modelID)
    }

    func stream(
        _ messages: [Message],
        orchestrator: SwiftAgentKitOrchestrator,
        handle: ResolvedModelHandle,
        tools: [ToolDefinition],
        toolParameterSchemasByName: [String: JSON],
        toolSchemaStrictByName: [String: Bool],
        toolChoice: RuntimeToolChoicePosture,
        temperatureOverride: Double?
    ) async -> AsyncThrowingStream<ModelStreamEvent, Error> {
        let _ = handle
        return await streamLLM(
            messages,
            orchestrator,
            tools,
            toolParameterSchemasByName,
            toolSchemaStrictByName,
            toolChoice,
            temperatureOverride
        )
    }
}

struct SessionRuntimeContextPort: RuntimeContextPort {
    let bootstrapFn: @Sendable (UUID, UUID?) async -> Void
    let assembleFn: @Sendable (
        UUID,
        ContextTransformInvocationPhase,
        [Message],
        CompactionHint,
        AgentRuntimeTurnConfiguration
    ) async throws -> [Message]
    let projectedMemorySelectionKeysFn: @Sendable (UUID) async -> Set<String>
    var commitSeriesFn: @Sendable (UUID, UUID?, ProviderToolSchemaBatchResult, Bool) async -> ProviderToolSchemaBatchResult = {
        _, _, tools, _ in tools
    }
    let afterTurnFn: @Sendable (UUID, UUID?, ConversationRunTerminalReason?) async -> Void

    func bootstrap(conversationID: UUID, runID: UUID?) async {
        await bootstrapFn(conversationID, runID)
    }

    func assembleForIteration(
        conversationID: UUID,
        runID: UUID?,
        phase: ContextTransformInvocationPhase,
        ephemeralTail: [Message],
        compaction: CompactionHint,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> [Message] {
        let _ = runID
        return try await assembleFn(conversationID, phase, ephemeralTail, compaction, configuration)
    }

    func projectedMemorySelectionKeys(conversationID: UUID) async -> Set<String> {
        await projectedMemorySelectionKeysFn(conversationID)
    }

    func commitSeries(
        conversationID: UUID, runID: UUID?, tools: ProviderToolSchemaBatchResult, pinsTools: Bool
    ) async -> ProviderToolSchemaBatchResult {
        await commitSeriesFn(conversationID, runID, tools, pinsTools)
    }

    func afterTurn(conversationID: UUID, runID: UUID?, terminal: ConversationRunTerminalReason?) async {
        await afterTurnFn(conversationID, runID, terminal)
    }
}

extension SessionRuntimeContextPort {
    init(
        bootstrapFn: @escaping @Sendable (UUID, UUID?) async -> Void,
        assembleFn: @escaping @Sendable (
            UUID,
            ContextTransformInvocationPhase,
            [Message],
            CompactionHint,
            AgentRuntimeTurnConfiguration
        ) async throws -> [Message],
        afterTurnFn: @escaping @Sendable (UUID, UUID?, ConversationRunTerminalReason?) async -> Void
    ) {
        self.init(
            bootstrapFn: bootstrapFn,
            assembleFn: assembleFn,
            projectedMemorySelectionKeysFn: { _ in [] },
            afterTurnFn: afterTurnFn
        )
    }
}

struct SessionRuntimeToolPort: RuntimeToolPort {
    let consumeApprovalTimeoutsFn: @Sendable (
        UUID,
        UUID?,
        Int,
        UUID,
        AgentRuntimeLifecycleEmitter
    ) async -> Void
    let effectiveToolsFn: @Sendable (UUID, UUID?, AgentRuntimeTurnConfiguration, SwiftAgentKitOrchestrator) async -> RuntimeToolTurnPolicySnapshot
    let dispatchFn: @Sendable (
        ToolCallRequest,
        UUID,
        UUID?,
        SwiftAgentKitOrchestrator,
        RuntimeToolTurnPolicySnapshot,
        AgentRuntimeTurnConfiguration,
        Int,
        UUID,
        ModeProfileRuntimeSlice,
        AgentRuntimeLifecycleEmitter
    ) async -> ToolDispatchOutcome
    let dispatchBatchFn: (@Sendable (
        [ToolCallRequest],
        UUID,
        UUID?,
        SwiftAgentKitOrchestrator,
        RuntimeToolTurnPolicySnapshot,
        AgentRuntimeTurnConfiguration,
        Int,
        UUID,
        ModeProfileRuntimeSlice,
        AgentRuntimeLifecycleEmitter
    ) async -> [ToolDispatchOutcome])?
    let dispatchApprovalFn: @Sendable (
        ToolCallRequest,
        RuntimeToolTurnPolicySnapshot,
        UUID,
        UUID?,
        Int,
        UUID,
        AgentRuntimeLifecycleEmitter
    ) async -> Void
    let isHaltingFn: @Sendable (String, [ToolRegistryEntry]) async -> Bool
    let batchHaltedFn: (@Sendable (String) async -> Bool)?
    var parkAndWaitFn: (@Sendable (ToolCallRequest, ToolPark, UUID, UUID?) async -> ParkWaitOutcome)?
    var takeResumedWakeFn: (@Sendable (UUID, UUID?, String?) async -> ParkWaitOutcome?)?
    var waitForStoredParkFn: (@Sendable (ToolCallRequest, UUID, UUID?) async -> ParkWaitOutcome?)?
    var storedParkToolCallIDsFn: (@Sendable (UUID, UUID?) async -> Set<String>)?
    var takeRunFailureFn: (@Sendable (UUID, UUID?) async -> String?)?

    init(
        consumeApprovalTimeoutsFn: @escaping @Sendable (
            UUID,
            UUID?,
            Int,
            UUID,
            AgentRuntimeLifecycleEmitter
        ) async -> Void,
        effectiveToolsFn: @escaping @Sendable (UUID, UUID?, AgentRuntimeTurnConfiguration, SwiftAgentKitOrchestrator) async -> RuntimeToolTurnPolicySnapshot,
        dispatchFn: @escaping @Sendable (
            ToolCallRequest,
            UUID,
            UUID?,
            SwiftAgentKitOrchestrator,
            RuntimeToolTurnPolicySnapshot,
            AgentRuntimeTurnConfiguration,
            Int,
            UUID,
            ModeProfileRuntimeSlice,
            AgentRuntimeLifecycleEmitter
        ) async -> ToolDispatchOutcome,
        dispatchBatchFn: (@Sendable (
            [ToolCallRequest],
            UUID,
            UUID?,
            SwiftAgentKitOrchestrator,
            RuntimeToolTurnPolicySnapshot,
            AgentRuntimeTurnConfiguration,
            Int,
            UUID,
            ModeProfileRuntimeSlice,
            AgentRuntimeLifecycleEmitter
        ) async -> [ToolDispatchOutcome])? = nil,
        dispatchApprovalFn: @escaping @Sendable (
            ToolCallRequest,
            RuntimeToolTurnPolicySnapshot,
            UUID,
            UUID?,
            Int,
            UUID,
            AgentRuntimeLifecycleEmitter
        ) async -> Void,
        isHaltingFn: @escaping @Sendable (String, [ToolRegistryEntry]) async -> Bool,
        batchHaltedFn: (@Sendable (String) async -> Bool)? = nil
    ) {
        self.consumeApprovalTimeoutsFn = consumeApprovalTimeoutsFn
        self.effectiveToolsFn = effectiveToolsFn
        self.dispatchFn = dispatchFn
        self.dispatchBatchFn = dispatchBatchFn
        self.dispatchApprovalFn = dispatchApprovalFn
        self.isHaltingFn = isHaltingFn
        self.batchHaltedFn = batchHaltedFn
    }

    func batchHalted(afterToolCallID toolCallID: String) async -> Bool {
        await batchHaltedFn?(toolCallID) ?? false
    }

    func parkAndWait(call: ToolCallRequest, park: ToolPark, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome {
        guard let parkAndWaitFn else {
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: call.id, content: AgentLoopToolDispatch.parkUnsupportedText))
        }
        return await parkAndWaitFn(call, park, conversationID, runID)
    }

    func takeResumedWake(conversationID: UUID, runID: UUID?, toolCallID: String?) async -> ParkWaitOutcome? {
        await takeResumedWakeFn?(conversationID, runID, toolCallID)
    }

    func waitForStoredPark(call: ToolCallRequest, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome? {
        await waitForStoredParkFn?(call, conversationID, runID)
    }

    func storedParkToolCallIDs(conversationID: UUID, runID: UUID?) async -> Set<String> {
        await storedParkToolCallIDsFn?(conversationID, runID) ?? []
    }

    func takeRunFailure(conversationID: UUID, runID: UUID?) async -> String? {
        await takeRunFailureFn?(conversationID, runID)
    }

    func consumeApprovalTimeouts(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int,
        modelID: UUID,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async {
        await consumeApprovalTimeoutsFn(conversationID, runID, iteration, modelID, lifecycleEmitter)
    }

    func effectiveTools(
        conversationID: UUID,
        runID: UUID?,
        configuration: AgentRuntimeTurnConfiguration,
        orchestrator: SwiftAgentKitOrchestrator
    ) async -> RuntimeToolTurnPolicySnapshot {
        await effectiveToolsFn(conversationID, runID, configuration, orchestrator)
    }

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
    ) async -> ToolDispatchOutcome {
        await dispatchFn(
            call,
            conversationID,
            runID,
            orchestrator,
            snapshot,
            configuration,
            iteration,
            modelID,
            runtimePolicy,
            lifecycleEmitter
        )
    }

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
    ) async -> [ToolDispatchOutcome] {
        if let dispatchBatchFn {
            return await dispatchBatchFn(
                calls,
                conversationID,
                runID,
                orchestrator,
                snapshot,
                configuration,
                iteration,
                modelID,
                runtimePolicy,
                lifecycleEmitter
            )
        }
        var outcomes: [ToolDispatchOutcome] = []
        outcomes.reserveCapacity(calls.count)
        for call in calls {
            outcomes.append(
                await dispatch(
                    call,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    iteration: iteration,
                    modelID: modelID,
                    runtimePolicy: runtimePolicy,
                    lifecycleEmitter: lifecycleEmitter
                )
            )
        }
        return outcomes
    }

    func handleDispatchApprovalRequired(
        call: ToolCallRequest,
        snapshot: RuntimeToolTurnPolicySnapshot,
        conversationID: UUID,
        runID: UUID?,
        iteration: Int,
        modelID: UUID,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async {
        await dispatchApprovalFn(
            call,
            snapshot,
            conversationID,
            runID,
            iteration,
            modelID,
            lifecycleEmitter
        )
    }

    func isHaltSignal(_ toolName: String, in snapshot: RuntimeToolTurnPolicySnapshot) -> Bool {
        snapshot.effectiveEntries.first { entry in
            snapshot.nameIndex.matchesRegistryName(callName: toolName, entryName: entry.name)
        }?.haltsLoop == true
    }
}

struct SessionRuntimeConversationPort: RuntimeConversationPort {
    let conversationFn: @Sendable (UUID) async -> ModelConversation?
    let appendFn: @Sendable (Message, UUID, UUID?) async throws -> Void
    let markerFn: @Sendable (UUID, UUID?, Int) async -> Void
    let rollbackFn: @Sendable (UUID, UUID) async -> Void
    let stampFinishReasonFn: @Sendable (UUID, UUID, String) async -> Void
    let stopRequestedFn: @Sendable (UUID) async -> Bool
    /// Persists transcript metadata with the message. Without it, metadata is dropped.
    var appendWithMetadataFn: (@Sendable (Message, UUID, UUID?, TranscriptEntryMetadata?) async throws -> Void)? = nil

    func conversation(id: UUID) async -> ModelConversation? {
        await conversationFn(id)
    }

    func append(_ message: Message, conversationID: UUID, runID: UUID?) async throws {
        try await appendFn(message, conversationID, runID)
    }

    func append(_ message: Message, conversationID: UUID, runID: UUID?, metadata: TranscriptEntryMetadata?) async throws {
        if let appendWithMetadataFn {
            try await appendWithMetadataFn(message, conversationID, runID, metadata)
        } else {
            try await appendFn(message, conversationID, runID)
        }
    }

    func appendRunCancelledMarker(conversationID: UUID, runID: UUID?, iteration: Int) async {
        await markerFn(conversationID, runID, iteration)
    }

    func rollbackAssistantTurn(messageID: UUID, conversationID: UUID) async {
        await rollbackFn(messageID, conversationID)
    }

    func stampAssistantFinishReason(messageID: UUID, conversationID: UUID, finishReason: String) async {
        await stampFinishReasonFn(messageID, conversationID, finishReason)
    }

    func stopRequested(conversationID: UUID) async -> Bool {
        await stopRequestedFn(conversationID)
    }
}

struct SessionRuntimeMemoryPort: RuntimeMemoryPort {
    let recallFn: @Sendable (UUID, [Message], UUID?, Bool, Set<String>) async -> ActiveMemoryRecallOutcome
    let prefetchFn: @Sendable (UUID, [Message], UUID?, Bool) async -> Void

    func blockingRecallSummary(
        conversationID: UUID,
        messages: [Message],
        anchorUserMessageID: UUID?,
        sessionEnabled: Bool,
        excludedSelectionKeys: Set<String>
    ) async -> ActiveMemoryRecallOutcome {
        await recallFn(conversationID, messages, anchorUserMessageID, sessionEnabled, excludedSelectionKeys)
    }

    func prefetchRecall(
        conversationID: UUID,
        messages: [Message],
        anchorUserMessageID: UUID?,
        sessionEnabled: Bool
    ) async {
        await prefetchFn(conversationID, messages, anchorUserMessageID, sessionEnabled)
    }
}

extension SessionRuntimeMemoryPort {
    init(
        recallFn: @escaping @Sendable (UUID, [Message], UUID?, Bool) async -> ActiveMemoryRecallOutcome,
        prefetchFn: @escaping @Sendable (UUID, [Message], UUID?, Bool) async -> Void
    ) {
        self.init(
            recallFn: { conversationID, messages, anchorUserMessageID, sessionEnabled, _ in
                await recallFn(conversationID, messages, anchorUserMessageID, sessionEnabled)
            },
            prefetchFn: prefetchFn
        )
    }
}

enum AgentLoopLLMStreaming {
    static func toolInvocationPolicy(for toolChoice: RuntimeToolChoicePosture) -> ToolInvocationPolicy {
        toolChoice == .required ? .required : .automatic
    }

    static func stream(
        messages: [Message],
        orchestrator: SwiftAgentKitOrchestrator,
        tools: [ToolDefinition],
        toolParameterSchemasByName: [String: JSON],
        toolSchemaStrictByName: [String: Bool],
        toolChoice: RuntimeToolChoicePosture,
        temperatureOverride: Double?
    ) async -> AsyncThrowingStream<ModelStreamEvent, Error> {
        let orchestratorConfig = await orchestrator.config
        let llm = await orchestrator.llm
        let config = LLMRequestConfig(
            maxTokens: orchestratorConfig.maxTokens,
            temperature: temperatureOverride ?? orchestratorConfig.temperature,
            topP: orchestratorConfig.topP,
            availableTools: tools,
            toolParameterSchemasByName: toolParameterSchemasByName,
            toolSchemaStrictByName: toolSchemaStrictByName,
            additionalParameters: orchestratorConfig.additionalParameters,
            toolInvocationPolicy: toolInvocationPolicy(for: toolChoice)
        )
        return llm.stream(messages, config: config)
    }
}

enum AgentLoopToolDispatch {
    static let approvalPendingToolResultContent = "Tool execution pending user approval."

    static func toolResultMessage(toolCallId: String?, content: String) -> Message {
        Message(
            id: UUID(),
            role: .tool,
            content: content,
            timestamp: Date(),
            toolCalls: [],
            toolCallId: toolCallId
        )
    }

    /// The tool message for a completed result. Images ride along only on success, as SwiftAgentKit's own loops do.
    static func toolResultMessage(for result: ToolResult, fallbackToolCallID: String?) -> Message {
        var message = toolResultMessage(
            toolCallId: result.toolCallId ?? fallbackToolCallID,
            content: result.success ? result.content : (result.error ?? "Tool execution failed.")
        )
        if result.success {
            message.images = result.messageImages
        }
        return message
    }

    static let parkUnsupportedText = "Not completed: this call tried to wait for something, and waiting isn't available here."

    static func approvalPendingToolResultMessage(toolCallId: String?) -> Message {
        toolResultMessage(toolCallId: toolCallId, content: approvalPendingToolResultContent)
    }

    static func dispatch(
        call: ToolCallRequest,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration = AgentRuntimeTurnConfiguration(enableTools: true, enableAgents: true),
        conversation: ModelConversation? = nil,
        gateway: (any ToolSystemGatewaying)? = nil,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        spawnService: SubAgentSpawnService? = nil,
        loadDeferredTools: (@Sendable ([String]) async -> Void)? = nil,
        nested: NestedCallHandlers = NestedCallHandlers(),
        claimAllowance: ToolAllowanceClaiming? = nil,
        provenance: ToolDispatchProvenance = .fromMatch
    ) async -> ToolDispatchOutcome {
        let (snapshot, admitted) = snapshot.admittingDeferredTools(named: [call.name])
        if !admitted.isEmpty { await loadDeferredTools?(admitted) }
        let dispatcher = nestedDispatcher(
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation,
            gateway: gateway,
            parentLookup: parentLookup,
            tenancyPolicy: tenancyPolicy,
            handlers: nested,
            claimAllowance: claimAllowance
        )
        return await NestedToolDispatcher.$current.withValue(dispatcher) {
            await dispatchModelCall(
                call: call,
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                snapshot: snapshot,
                configuration: configuration,
                conversation: conversation,
                gateway: gateway,
                parentLookup: parentLookup,
                tenancyPolicy: tenancyPolicy,
                spawnService: spawnService,
                claimAllowance: claimAllowance,
                provenance: provenance
            )
        }
    }

    private static func dispatchModelCall(
        call: ToolCallRequest,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        conversation: ModelConversation?,
        gateway: (any ToolSystemGatewaying)?,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)?,
        tenancyPolicy: TenancyPolicySettings,
        spawnService: SubAgentSpawnService?,
        claimAllowance: ToolAllowanceClaiming?,
        provenance: ToolDispatchProvenance
    ) async -> ToolDispatchOutcome {
        if let spawnService,
           let entry = snapshot.nameIndex.resolveEntry(named: call.name, in: snapshot.effectiveEntries),
           spawnService.subAgentPool.isDelegateTool(entry: entry) {
            // The pool takes a delegate call as permitted, so handing the work over is gated here.
            let match: ToolPriorDecisionMatch?
            let cleared: Bool
            switch await preflightOutcome(
                call: call,
                entries: snapshot.effectiveEntries,
                availabilities: snapshot.availabilitySnapshots,
                snapshot: snapshot,
                configuration: configuration,
                conversation: conversation,
                gateway: gateway,
                parentLookup: parentLookup,
                tenancyPolicy: tenancyPolicy
            ) {
            case .denied(let outcome), .approvalRequired(let outcome): return outcome
            case .invalidArguments(let problem):
                return .completed(toolResultMessage(toolCallId: call.id, content: problem))
            case .ready(let matched):
                guard await provenance.admits(call, under: matched, claim: claimAllowance) else {
                    return .approvalRequired(toolName: call.name, toolCallID: call.id)
                }
                cleared = matched != nil
                match = provenance.labels ? matched : nil
            }
            if let match { await provenance.observer?(call, match) }
            let delegated = await ToolCallClearance.clearing(call, when: cleared) {
                await SubAgentDelegateInvocationService.dispatchModelTurnIfDelegate(
                    call: call,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    spawnService: spawnService,
                    origin: ComputerUseRunOrigin(
                        laneOrigin: configuration.runLaneOrigin,
                        senderIsOwner: configuration.originSenderIsOwner
                    )
                )
            }
            if let outcome = delegated {
                return switch outcome {
                case .completed(let message): .completed(message.appendingProvenance(match))
                case .pendingHandle(let message): .pendingHandle(message.appendingProvenance(match))
                default: outcome
                }
            }
        }
        return await dispatchViaOrchestrator(
            call: call,
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation,
            gateway: gateway,
            parentLookup: parentLookup,
            tenancyPolicy: tenancyPolicy,
            claimAllowance: claimAllowance,
            provenance: provenance
        )
    }

    private static func dispatchViaOrchestrator(
        call: ToolCallRequest,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration = AgentRuntimeTurnConfiguration(enableTools: true, enableAgents: true),
        conversation: ModelConversation? = nil,
        gateway: (any ToolSystemGatewaying)? = nil,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        claimAllowance: ToolAllowanceClaiming?,
        provenance: ToolDispatchProvenance = .fromMatch
    ) async -> ToolDispatchOutcome {
        let match: ToolPriorDecisionMatch?
        let cleared: Bool
        switch await preflightOutcome(
            call: call,
            entries: snapshot.effectiveEntries,
            availabilities: snapshot.availabilitySnapshots,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation,
            gateway: gateway,
            parentLookup: parentLookup,
            tenancyPolicy: tenancyPolicy,
            unknownToolText: unknownToolText(snapshot: snapshot)
        ) {
        case .denied(let outcome), .approvalRequired(let outcome):
            return outcome
        case .invalidArguments(let problem):
            return .completed(toolResultMessage(toolCallId: call.id, content: problem))
        case .ready(let matched):
            guard await provenance.admits(call, under: matched, claim: claimAllowance) else {
                return .approvalRequired(toolName: call.name, toolCallID: call.id)
            }
            cleared = matched != nil
            match = provenance.labels ? matched : nil
        }
        if let match { await provenance.observer?(call, match) }
        let request = ToolInvocationRequest(
            toolName: call.name,
            argumentsPayload: call.arguments,
            toolCallID: call.id,
            conversationID: conversationID.uuidString,
            runID: runID?.uuidString,
            source: .model
        )
        let outcome = await ToolCallClearance.clearing(call, when: cleared) { await orchestrator.invokeTool(request) }
        switch outcome {
        case .completed(let result, _):
            if let park = ToolPark(result: result) { return .parked(park) }
            let message = toolResultMessage(for: result, fallbackToolCallID: call.id).appendingProvenance(match)
            if let details = ToolResultDetails(result: result) { return .completedWithDetails(message, details) }
            return .completed(message)
        case .pending(let handle, _):
            return .pendingHandle(
                toolResultMessage(toolCallId: call.id, content: "Pending tool handle: \(handle.handleID)")
                    .appendingProvenance(match)
            )
        case .denied:
            return .denied(toolResultMessage(toolCallId: call.id, content: "Tool dispatch denied."))
        case .approvalRequired:
            return .approvalRequired(toolName: call.name, toolCallID: call.id)
        }
    }

    static let notInAllowListText = "Tool dispatch denied: tool not in effective allow-list."

    /// A call to a tool the model wasn't offered. When deferred tools can still be loaded, point at the search.
    static func unknownToolText(snapshot: RuntimeToolTurnPolicySnapshot) -> String {
        guard snapshot.offersToolSearch else { return notInAllowListText }
        return notInAllowListText + " Some tools must be loaded first: call \(DeferredToolLoading.searchToolName) to find and load them."
    }

    /// Returns true when any call in the batch should force serial per-call dispatch
    /// (approval-gated, deny-gated, or sub-agent delegate).
    static func batchRequiresSerialFallback(
        calls: [ToolCallRequest],
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        conversation: ModelConversation? = nil,
        gateway: (any ToolSystemGatewaying)? = nil,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        spawnService: SubAgentSpawnService? = nil
    ) async -> Bool {
        for call in calls {
            if let entry = snapshot.nameIndex.resolveEntry(named: call.name, in: snapshot.effectiveEntries),
               entry.policyTags.contains(.haltsBatchOnFailure) {
                return true
            }
            if let spawnService,
               let entry = snapshot.nameIndex.resolveEntry(named: call.name, in: snapshot.effectiveEntries),
               spawnService.subAgentPool.isDelegateTool(entry: entry) {
                return true
            }
            let preflight = await preflightOutcome(
                call: call,
                entries: snapshot.effectiveEntries,
                availabilities: snapshot.availabilitySnapshots,
                snapshot: snapshot,
                configuration: configuration,
                conversation: conversation,
                gateway: gateway,
                parentLookup: parentLookup,
                tenancyPolicy: tenancyPolicy
            )
            switch preflight {
            case .approvalRequired, .denied, .invalidArguments, .ready(.some):
                return true
            case .ready(.none):
                continue
            }
        }
        return false
    }

    static func dispatchBatch(
        calls: [ToolCallRequest],
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration = AgentRuntimeTurnConfiguration(enableTools: true, enableAgents: true),
        conversation: ModelConversation? = nil,
        gateway: (any ToolSystemGatewaying)? = nil,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        spawnService: SubAgentSpawnService? = nil,
        loadDeferredTools: (@Sendable ([String]) async -> Void)? = nil,
        nested: NestedCallHandlers = NestedCallHandlers(),
        claimAllowance: ToolAllowanceClaiming? = nil,
        provenanceObserver: ToolProvenanceObserver? = nil
    ) async -> [ToolDispatchOutcome] {
        guard !calls.isEmpty else { return [] }
        let (snapshot, admitted) = snapshot.admittingDeferredTools(named: calls.map(\.name))
        if !admitted.isEmpty { await loadDeferredTools?(admitted) }
        if calls.count == 1 {
            return [
                await dispatch(
                    call: calls[0],
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    conversation: conversation,
                    gateway: gateway,
                    parentLookup: parentLookup,
                    tenancyPolicy: tenancyPolicy,
                    spawnService: spawnService,
                    nested: nested,
                    claimAllowance: claimAllowance,
                    provenance: .fromMatch(observer: provenanceObserver)
                )
            ]
        }
        if await batchRequiresSerialFallback(
            calls: calls,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation,
            gateway: gateway,
            parentLookup: parentLookup,
            tenancyPolicy: tenancyPolicy,
            spawnService: spawnService
        ) {
            var serialOutcomes: [ToolDispatchOutcome] = []
            serialOutcomes.reserveCapacity(calls.count)
            for call in calls {
                let outcome = await dispatch(
                    call: call,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    conversation: conversation,
                    gateway: gateway,
                    parentLookup: parentLookup,
                    tenancyPolicy: tenancyPolicy,
                    spawnService: spawnService,
                    nested: nested,
                    claimAllowance: claimAllowance,
                    provenance: .fromMatch(observer: provenanceObserver)
                )
                serialOutcomes.append(outcome)
                if case .approvalRequired = outcome {
                    break
                }
            }
            return serialOutcomes
        }

        let contract = snapshot.dispatchContract
        let plannerMode = kitDispatchPlannerMode(contract.dispatchPlannerMode)
        let requests: [ToolInvocationRequest] = calls.map { call in
            ToolInvocationRequest(
                toolName: call.name,
                argumentsPayload: call.arguments,
                toolCallID: call.id,
                conversationID: conversationID.uuidString,
                runID: runID?.uuidString,
                source: .model
            )
        }
        let batchRequest = ToolBatchInvocationRequest(
            requests: requests,
            plannerMode: plannerMode,
            defaultTimeoutSeconds: contract.pendingToolTimeoutSeconds,
            conversationID: conversationID.uuidString,
            runID: runID?.uuidString,
            source: .model,
            parallelToolDispatchEnabled: contract.parallelDispatchEnabled
        )
        let dispatcher = nestedDispatcher(
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation,
            gateway: gateway,
            parentLookup: parentLookup,
            tenancyPolicy: tenancyPolicy,
            handlers: nested,
            claimAllowance: claimAllowance
        )
        let batchOutcome = await NestedToolDispatcher.$current.withValue(dispatcher) {
            await orchestrator.invokeTools(batchRequest)
        }
        return zip(calls, batchOutcome.outcomes).map { call, outcome in
            mapInvocationOutcome(outcome, fallbackCall: call)
        }
    }

    static func kitDispatchPlannerMode(
        _ mode: ToolPolicyConfiguration.DispatchPlannerMode?
    ) -> ToolDispatchPlannerMode? {
        guard let mode else { return nil }
        switch mode {
        case .serial:
            return .serial
        case .allParallel:
            return .allParallel
        case .mixedDeterministic:
            return .mixedDeterministic
        }
    }

    enum PreflightResult: Sendable {
        /// The call may run. Carries the prior decision that covered it when the base rules flagged it.
        case ready(ToolPriorDecisionMatch?)
        case denied(ToolDispatchOutcome)
        /// The arguments don't fit the tool's schema. The text names the field and carries the schema.
        case invalidArguments(String)
        case approvalRequired(ToolDispatchOutcome)
    }

    /// The checks a call passes before it is invoked, against `entries` and `availabilities`: the offered list for
    /// a model call, the callable list for a nested one.
    ///
    /// Floors come first and no earlier approval lifts them: the availability plane's denials, the argument check and
    /// the call-level deny rules run for every call. Only then does a flagged call (the base rules say *ask*) consult prior
    /// decisions, and the match it finds is what the provenance names.
    static func preflightOutcome(
        call: ToolCallRequest,
        entries: [ToolRegistryEntry],
        availabilities: [RuntimeToolAvailabilitySnapshot],
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        conversation: ModelConversation?,
        gateway: (any ToolSystemGatewaying)?,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)?,
        tenancyPolicy: TenancyPolicySettings,
        unknownToolText: String = notInAllowListText
    ) async -> PreflightResult {
        guard let entry = snapshot.nameIndex.resolveEntry(named: call.name, in: entries) else {
            return .denied(.denied(toolResultMessage(toolCallId: call.id, content: unknownToolText)))
        }
        var flagged = false
        var isElevated = false
        if let availability = availabilities.first(where: {
            snapshot.nameIndex.matchesRegistryName(callName: call.name, entryName: $0.entry.name)
        }) {
            if !availability.decision.allowed, availability.decision.blockReason != .approvalRequired {
                let reason = availability.decision.blockReason.map { String(describing: $0) } ?? "blocked"
                return .denied(.denied(toolResultMessage(toolCallId: call.id, content: "Tool dispatch denied: \(reason).")))
            }
            flagged = availability.decision.requiresApproval
                || availability.decision.blockReason == .approvalRequired
            isElevated = availability.decision.isElevated
        }
        // A call that parked passed this check when it started, and its tool has to hear about the wake.
        let isWoken = ToolParkWake.current.map { $0.toolCallID == call.id } ?? false
        if !isWoken, let problem = ToolArgumentValidation.failure(for: call, entry: entry) {
            return .invalidArguments(problem)
        }
        if let gateway, let conversation {
            let gatingDecision = gateway.evaluateCallGating(
                entry: entry,
                call: call,
                conversation: conversation,
                configuration: configuration,
                toolPolicy: .unrestricted,
                modePolicyContext: snapshot.modePolicyContext,
                groupIndex: snapshot.groupIndex,
                durableRules: []
            )
            if gatingDecision.behavior == .deny {
                return .denied(.denied(toolResultMessage(toolCallId: call.id, content: "Tool dispatch denied: call-level policy.")))
            }
        }
        var flaggedByArguments = false
        if let gateway,
           let conversation,
           let parentLookup,
           await gateway.evaluateCallApproval(
               entry: entry,
               call: call,
               conversation: conversation,
               configuration: configuration,
               parentLookup: parentLookup,
               tenancyPolicy: tenancyPolicy
           ) {
            flaggedByArguments = true
        }
        guard flagged || flaggedByArguments else { return .ready(nil) }
        if isWoken { return .ready(nil) }
        let match = ToolPriorDecisionMatcher.match(
            call: call,
            entry: entry,
            configuration: configuration,
            groupIndex: snapshot.groupIndex,
            nameIndex: snapshot.nameIndex,
            options: ToolPriorDecisionMatcher.Options(nameLevelRulesCover: !flaggedByArguments, isElevated: isElevated)
        )
        guard let match else {
            return .approvalRequired(.approvalRequired(toolName: call.name, toolCallID: call.id))
        }
        return .ready(match)
    }

    private static func mapInvocationOutcome(
        _ outcome: ToolInvocationOutcome,
        fallbackCall: ToolCallRequest
    ) -> ToolDispatchOutcome {
        switch outcome {
        case .completed(let result, _):
            if let park = ToolPark(result: result) { return .parked(park) }
            return .completed(toolResultMessage(for: result, fallbackToolCallID: fallbackCall.id))
        case .pending(let handle, _):
            return .pendingHandle(
                toolResultMessage(toolCallId: fallbackCall.id, content: "Pending tool handle: \(handle.handleID)")
            )
        case .denied:
            return .denied(toolResultMessage(toolCallId: fallbackCall.id, content: "Tool dispatch denied."))
        case .approvalRequired:
            return .approvalRequired(toolName: fallbackCall.name, toolCallID: fallbackCall.id)
        }
    }
}
