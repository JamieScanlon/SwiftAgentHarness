import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator

extension AgentRuntimeSessionService {
    func bootstrapContextEngineLifecycle(conversationID: UUID, runID: UUID?) async {
        _ = await deps.contextEngine.bootstrap(
            request: ContextEngineBootstrapRequest(
                conversationID: conversationID,
                runID: runID
            )
        )
    }

    func runtimeConversation(id: UUID) async -> ModelConversation? {
        await modelConversation(id: id)
    }

    func consumeTimedOutToolApprovalsForRuntime(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int?,
        modelID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async {
        await toolApproval.consumeTimedOutToolApprovalsForRuntime(
            conversationID: conversationID,
            runID: runID,
            iteration: iteration,
            modelID: modelID,
            lifecycleEmitter: lifecycleEmitter
        )
    }

    func configurationApplyingToolApprovals(
        _ configuration: AgentRuntimeTurnConfiguration,
        conversationID: UUID,
        runID: UUID?
    ) async -> AgentRuntimeTurnConfiguration {
        let applied = await toolApproval.configurationApplyingToolApprovals(
            agentLoopManagerConfiguration(from: configuration),
            conversationID: conversationID,
            runID: runID
        )
        return agentLoopRuntimeConfiguration(from: applied)
    }

    func allToolRegistryEntriesForOrchestration(orchestrator: SwiftAgentKitOrchestrator) async -> [ToolRegistryEntry] {
        await orchestratorRuntime.allToolRegistryEntriesForOrchestration(orchestrator: orchestrator)
    }

    func buildToolTurnPolicySnapshot(
        allEntries: [ToolRegistryEntry],
        conversation: ModelConversation,
        configuration: AgentRuntimeTurnConfiguration
    ) async -> RuntimeToolTurnPolicySnapshot {
        await orchestratorRuntime.buildToolTurnPolicySnapshot(
            allEntries: allEntries,
            conversation: conversation,
            configuration: agentLoopManagerConfiguration(from: configuration)
        )
    }

    /// What a decided approval does to its call: an approval runs it, anything else gives it a denied result.
    func dispatchOutcome(
        for resolution: ToolApprovalResolution,
        call: ToolCallRequest,
        toolCallID: String?,
        toolName: String,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        configuration: AgentRuntimeTurnConfiguration,
        approvalConversationID: UUID,
        route: ToolApprovalRoute
    ) async -> ToolDispatchOutcome {
        // A decision the harness made for a wait it abandoned answers only this call: the model is told it may make
        // the call again, and then a person decides.
        if ApprovalParkSource.harnessDecided.contains(resolution.source) {
            await toolApproval.forgetToolApprovalResolution(
                conversationID: approvalConversationID,
                runID: runID,
                binding: ToolCallApprovalBinding.from(call: call),
                route: route
            )
        }
        switch resolution.status {
        case .approved:
            return await redispatchApprovedToolCall(
                call: call,
                toolCallID: toolCallID,
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                configuration: configuration
            )
        case .denied:
            let denyContent: String
            if resolution.source == ApprovalParkSource.superseded {
                denyContent = Self.supersededToolResultText
            } else if ToolNamePolicyNormalization.canonical(toolName)
                == ModeTransitionToolProvider.exitPlanModeToolName
            {
                denyContent = PlanApprovalFeedback.deniedToolResultContent(reason: resolution.reason)
            } else {
                denyContent = "Tool dispatch denied."
            }
            return .denied(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: denyContent))
        case .pending:
            return .denied(
                AgentLoopToolDispatch.toolResultMessage(
                    toolCallId: toolCallID,
                    content: "Tool dispatch denied: approval pending."
                )
            )
        }
    }

    func approvalContractSpec(
        toolName: String,
        route: ToolApprovalRoute,
        isElevated: Bool,
        arguments: JSON? = nil
    ) async -> ToolApprovalContractSpec {
        toolApproval.approvalContractSpec(
            toolName: toolName,
            route: route,
            isElevated: isElevated,
            arguments: arguments
        )
    }

    func registerPendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isElevated: Bool
    ) async -> Bool {
        await toolApproval.registerPendingToolApproval(
            conversationID: conversationID,
            runID: runID,
            call: call,
            route: route,
            isElevated: isElevated,
            requestedAt: Date()
        )
    }

    /// Re-dispatches a call after an approval resolution, with the approval folded into a fresh policy snapshot.
    func redispatchApprovedToolCall(
        call: ToolCallRequest,
        toolCallID: String?,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        configuration: AgentRuntimeTurnConfiguration
    ) async -> ToolDispatchOutcome {
        let approvalConfig = await configurationApplyingToolApprovals(
            configuration,
            conversationID: conversationID,
            runID: runID
        )
        guard let conversation = await runtimeConversation(id: conversationID) else {
            return .denied(
                AgentLoopToolDispatch.toolResultMessage(
                    toolCallId: toolCallID,
                    content: "Tool dispatch denied: conversation not found."
                )
            )
        }
        let entries = await allToolRegistryEntriesForOrchestration(orchestrator: orchestrator)
        let refreshedSnapshot = await buildToolTurnPolicySnapshot(
            allEntries: entries,
            conversation: conversation,
            configuration: approvalConfig
        )
        return await AgentLoopToolDispatch.dispatch(
            call: call,
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            snapshot: refreshedSnapshot,
            configuration: approvalConfig,
            conversation: conversation,
            gateway: toolSystemGateway,
            parentLookup: { [deps] id in
                await deps.persistenceDomain.modelConversation(id: id)
            },
            spawnService: subAgentSpawnServiceForRuntime(),
            loadDeferredTools: deferredToolLoader(conversationID: conversationID)
        )
    }

    /// Loads deferred tools the model called directly, so later requests offer them.
    func deferredToolLoader(conversationID: UUID) -> @Sendable ([String]) async -> Void {
        { [orchestratorRuntime] names in
            await orchestratorRuntime.persistLoadedDeferredTools(names, conversationID: conversationID, trigger: .directCall, queries: [])
        }
    }

    func waitForToolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) async throws -> ToolApprovalResolution {
        try await toolApproval.waitForToolApprovalResolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
    }

    func runtimeIsHaltingToolCall(toolName: String, effectiveEntries: [ToolRegistryEntry]) async -> Bool {
        await orchestratorPort.isHaltingToolCallForRuntime(toolName: toolName, effectiveEntries: effectiveEntries)
    }

    func rollbackLatestStalledAssistantTurn(conversationID: UUID, assistantMessageID: UUID?) async {
        await messaging.rollbackLatestAssistantTurnForRuntime(
            conversationID: conversationID,
            assistantMessageID: assistantMessageID
        )
    }

    func stampAssistantFinishReason(
        conversationID: UUID,
        messageID: UUID,
        finishReason: String
    ) async {
        do {
            try await deps.persistenceDomain.stampAssistantFinishReasonOnTranscript(
                conversationID: conversationID,
                messageID: messageID,
                finishReason: finishReason
            )
        } catch {
            deps.logger?.warning("[AgentLoop] stampAssistantFinishReason failed: \(error)")
        }
    }

    private func agentLoopManagerConfiguration(from runtime: AgentRuntimeTurnConfiguration) -> Configuration {
        Configuration(runtimeConfiguration: runtime)
    }

    private func agentLoopRuntimeConfiguration(from manager: Configuration) -> AgentRuntimeTurnConfiguration {
        AgentRuntimeTurnConfiguration(managerConfiguration: manager)
    }

    func beginAgentLoopPartialStream(runID: UUID) -> AsyncStream<ChatStreamingPartial> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: ChatStreamingPartial.self,
            bufferingPolicy: .unbounded
        )
        agentLoopPartialContinuationsByRunID.removeValue(forKey: runID)?.finish()
        agentLoopPartialContinuationsByRunID[runID] = continuation
        return stream
    }

    func finishAgentLoopPartialStream(runID: UUID?) {
        guard let runID else { return }
        agentLoopPartialContinuationsByRunID.removeValue(forKey: runID)?.finish()
    }

    func publishAgentLoopDelta(
        _ partial: ChatStreamingPartial,
        conversationID: UUID,
        runID: UUID?
    ) async {
        if let runID {
            agentLoopPartialContinuationsByRunID[runID]?.yield(partial)
        }
        if let payload = Self.agentLoopConversationTopicPayload(for: partial, runID: runID) {
            await publishConversationTopicIfBound(conversationID: conversationID, payload: payload)
        }
    }

    func buildRuntimePartialContentStream(
        orchestrator: SwiftAgentKitOrchestrator,
        conversationID: UUID,
        runID: UUID?
    ) async -> AsyncStream<ChatStreamingPartial> {
        let _ = orchestrator
        return agentLoopPartialContentStream(conversationID: conversationID, runID: runID)
    }

    func agentLoopPartialContentStream(
        conversationID: UUID,
        runID: UUID?
    ) -> AsyncStream<ChatStreamingPartial> {
        guard let runID else {
            return AsyncStream { $0.finish() }
        }
        let base = beginAgentLoopPartialStream(runID: runID)
        return AsyncStream { continuation in
            Task {
                for await partial in base {
                    continuation.yield(partial)
                }
                await self.publishConversationTopicIfBound(
                    conversationID: conversationID,
                    payload: .streamDone
                )
                continuation.finish()
            }
        }
    }

    private static func agentLoopConversationTopicPayload(
        for partial: ChatStreamingPartial,
        runID: UUID?
    ) -> ConversationTopicEventPayload? {
        switch partial {
        case .text(let text):
            guard !text.isEmpty else { return nil }
            return ConversationTopicWireEncoding.contentDeltaTextFragmentPayload(
                text: text,
                blockIndex: nil,
                runId: runID,
                callId: nil
            )
        case .reasoning(let text, let blockIndex):
            guard !text.isEmpty else { return nil }
            return ConversationTopicWireEncoding.contentDeltaReasoningFragmentPayload(
                text: text,
                blockIndex: blockIndex,
                runId: runID,
                callId: nil
            )
        case .toolCall(let toolName, let toolCallId, let argumentsFragment, let blockIndex):
            return ConversationTopicWireEncoding.contentDeltaToolCallFragmentPayload(
                toolName: toolName,
                toolCallId: toolCallId,
                argumentsFragment: argumentsFragment,
                blockIndex: blockIndex,
                runId: runID,
                callId: nil
            )
        case .toolCallStarted(let toolName, let toolCallId, let contentIndex):
            return ConversationTopicWireEncoding.contentDeltaToolCallFragmentPayload(
                toolName: toolName,
                toolCallId: toolCallId,
                argumentsFragment: nil,
                blockIndex: contentIndex,
                runId: runID,
                callId: nil
            )
        case .toolCallCompleted(let toolName, let toolCallId, let arguments, let blockIndex):
            return ConversationTopicWireEncoding.contentDeltaToolCallFragmentPayload(
                toolName: toolName,
                toolCallId: toolCallId,
                argumentsFragment: arguments,
                blockIndex: blockIndex,
                runId: runID,
                callId: nil
            )
        case .surfaceIntent(let intent):
            return ConversationTopicWireEncoding.surfaceIntentPayload(intent: intent)
        }
    }

    func makeAgentLoopPorts() -> AgentLoopPorts {
        let contextProjection = outbound.contextProjection
        let modelPort = SessionRuntimeModelPort(
            ensureBoundFn: { conversation, orchestrator in
                let _ = orchestrator
                return conversation.model.id
            },
            streamLLM: AgentLoopLLMStreaming.stream
        )
        let contextPort = SessionRuntimeContextPort(
            bootstrapFn: { [self] conversationID, runID in
                await self.bootstrapContextEngineLifecycle(conversationID: conversationID, runID: runID)
                let _ = runID
            },
            assembleFn: { conversationID, phase, ephemeralTail, compaction, configuration in
                guard let conversation = await self.runtimeConversation(id: conversationID) else {
                    throw ConversationServiceError.conversationNotFound
                }
                let base = conversation.messages + ephemeralTail
                let managerConfig = HarnessRuntimeSession.Configuration(
                    enableTools: configuration.enableTools,
                    enableAgents: configuration.enableAgents,
                    allowEscalatedTools: configuration.allowEscalatedTools,
                    preApprovedToolNames: configuration.preApprovedToolNames,
                    expectedPreviousTailHarnessMessageID: configuration.expectedPreviousTailHarnessMessageID,
                    inputTrustRaw: configuration.inputTrustRaw,
                    resolvedInputTrustClass: configuration.resolvedInputTrustClass,
                    ephemeralSystemReminder: configuration.ephemeralSystemReminder
                )
                let gatingOverride: ContextCompactionGatingOptions? = compaction == .forceCompaction
                    ? .forcedReactiveRetry
                    : nil
                return await contextProjection.transformedContextMessages(
                    from: base,
                    conversation: conversation,
                    phase: phase,
                    configuration: managerConfig,
                    gatingOverride: gatingOverride
                )
            },
            projectedMemorySelectionKeysFn: { conversationID in
                await contextProjection.cachedProjectedMemorySelectionKeys(conversationID: conversationID)
            },
            afterTurnFn: { [self] conversationID, runID, terminal in
                await self.afterTurnContextEngineLifecycle(
                    conversationID: conversationID,
                    runID: runID,
                    terminalReason: terminal,
                    anchorUserMessageID: nil
                )
            }
        )
        var toolPort = SessionRuntimeToolPort(
            consumeApprovalTimeoutsFn: { [self] conversationID, runID, iteration, modelID, lifecycleEmitter in
                await self.consumeTimedOutToolApprovalsForRuntime(
                    conversationID: conversationID,
                    runID: runID,
                    iteration: iteration,
                    modelID: modelID,
                    lifecycleEmitter: lifecycleEmitter
                )
            },
            effectiveToolsFn: { [self] conversationID, runID, configuration, orchestrator in
                let approvalConfig = await self.configurationApplyingToolApprovals(
                    configuration,
                    conversationID: conversationID,
                    runID: runID
                )
                guard let conversation = await self.runtimeConversation(id: conversationID) else {
                    return RuntimeToolTurnPolicySnapshot(
                        availabilitySnapshots: [],
                        effectiveEntries: [],
                        dispatchContract: .conservativeDefault
                    )
                }
                let entries = await self.allToolRegistryEntriesForOrchestration(orchestrator: orchestrator)
                return await self.buildToolTurnPolicySnapshot(
                    allEntries: entries,
                    conversation: conversation,
                    configuration: approvalConfig
                )
            },
            dispatchFn: { [self] call, conversationID, runID, orchestrator, snapshot, configuration, iteration, modelID, runtimePolicy, lifecycleEmitter in
                let conversation = await self.runtimeConversation(id: conversationID)
                let initial = await AgentLoopToolDispatch.dispatch(
                    call: call,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    conversation: conversation,
                    gateway: self.toolSystemGateway,
                    parentLookup: { [deps = self.deps] id in
                        await deps.persistenceDomain.modelConversation(id: id)
                    },
                    spawnService: self.subAgentSpawnServiceForRuntime(),
                    loadDeferredTools: self.deferredToolLoader(conversationID: conversationID)
                )
                guard case .approvalRequired(let toolName, let toolCallID) = initial else {
                    return initial
                }
                let evaluation = snapshot.availabilitySnapshots.first(where: { $0.entry.name == toolName })
                let route = evaluation?.decision.approvalRoute ?? .user
                let isElevated = evaluation?.decision.isElevated ?? false
                let approvalConversationID = await self.toolApproval.approvalConversationID(
                    for: conversationID,
                    toolName: toolName
                )
                // Rules already resolved this call to *ask* (deny rules and the killswitch won earlier), so the
                // classifier can only turn it into allow-once before the human is asked or the run parks.
                if await self.toolApproval.classifierAutoApproval(
                    conversationID: approvalConversationID,
                    runID: runID,
                    call: call,
                    route: route,
                    isElevated: isElevated,
                    transcript: conversation?.messages ?? [],
                    iteration: iteration,
                    modelID: modelID,
                    lifecycleEmitter: lifecycleEmitter
                ) {
                    return await self.redispatchApprovedToolCall(
                        call: call,
                        toolCallID: toolCallID,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        configuration: configuration
                    )
                }
                if runtimePolicy.stopOnApprovalRequest == true {
                    return initial
                }
                let binding = ToolCallApprovalBinding.from(call: call)
                // A run woken from its approval park finds the decision already made: no second prompt.
                if let decided = await self.toolApproval.toolApprovalResolution(
                    conversationID: approvalConversationID,
                    runID: runID,
                    binding: binding,
                    route: route
                ), decided.status != .pending {
                    return await self.dispatchOutcome(
                        for: decided,
                        call: call,
                        toolCallID: toolCallID,
                        toolName: toolName,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        configuration: configuration,
                        approvalConversationID: approvalConversationID,
                        route: route
                    )
                }
                _ = await self.registerPendingToolApproval(
                    conversationID: approvalConversationID,
                    runID: runID,
                    call: call,
                    route: route,
                    isElevated: isElevated
                )
                let spec = await self.approvalContractSpec(
                    toolName: toolName,
                    route: route,
                    isElevated: isElevated,
                    arguments: call.arguments
                )
                await lifecycleEmitter.emit(
                    .toolApprovalRequired(
                        ToolApprovalRequiredInfo(
                            iteration: iteration,
                            modelID: modelID,
                            toolName: toolName,
                            toolCallID: toolCallID,
                            route: route,
                            title: spec.title,
                            description: spec.description,
                            severity: spec.severity,
                            timeoutMs: spec.timeoutMs,
                            timeoutBehavior: spec.timeoutBehavior.rawValue,
                            resolutionKind: ToolApprovalResolutionKind.runtimeAuto.rawValue,
                            presentation: spec.presentation,
                            source: "runtime.toolDispatch"
                        )
                    ),
                    conversationID: approvalConversationID,
                    runID: runID
                )
                if let runID {
                    await self.parkForApproval(
                        conversationID: conversationID,
                        runID: runID,
                        call: call,
                        approvalConversationID: approvalConversationID,
                        route: route,
                        isElevated: isElevated,
                        timeoutMs: spec.timeoutMs
                    )
                    await self.supersedeParksForPendingSteers(conversationID: conversationID, runID: runID)
                }
                let resolution: ToolApprovalResolution
                do {
                    resolution = try await self.waitForToolApprovalResolution(
                        conversationID: approvalConversationID,
                        runID: runID,
                        binding: binding,
                        route: route
                    )
                } catch {
                    if let runID, let callID = call.id {
                        _ = await self.wakeInProcessPark(conversationID: conversationID, runID: runID, toolCallID: callID, reason: .cancelled)
                    }
                    return .denied(
                        AgentLoopToolDispatch.toolResultMessage(
                            toolCallId: toolCallID,
                            content: "Tool dispatch denied: denied-cancelled."
                        )
                    )
                }
                if let callID = call.id {
                    switch await self.wakeInProcessPark(
                        conversationID: conversationID,
                        runID: runID,
                        toolCallID: callID,
                        reason: Self.wakeReason(for: resolution)
                    ) {
                    case .proceed:
                        break
                    case .abortedByShutdown:
                        // Shutdown kept the park for the next process, which asks again; the call must not run now.
                        return .denied(
                            AgentLoopToolDispatch.toolResultMessage(
                                toolCallId: toolCallID,
                                content: "Tool dispatch denied: denied-cancelled."
                            )
                        )
                    case .refused:
                        return .denied(
                            AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.wakeRefusedToolResultText)
                        )
                    }
                }
                if resolution.kind == .timeoutDefault {
                    let approvalState: RuntimeLifecycleApprovalState = resolution.status == .approved ? .approved : .denied
                    await lifecycleEmitter.emit(
                        .toolApprovalResolved(
                            ToolApprovalResolvedInfo(
                                iteration: iteration,
                                modelID: modelID,
                                toolName: toolName,
                                toolCallID: toolCallID,
                                approvalState: approvalState,
                                policyReason: ToolAvailabilityBlockReason.approvalRequired.rawValue,
                                approvalSource: resolution.source,
                                approvalReason: resolution.reason,
                                route: route,
                                title: spec.title,
                                description: spec.description,
                                severity: spec.severity,
                                timeoutMs: spec.timeoutMs,
                                timeoutBehavior: spec.timeoutBehavior.rawValue,
                                resolutionKind: resolution.kind.rawValue,
                                presentation: spec.presentation,
                                source: "runtime.approvalTimeout"
                            )
                        ),
                        conversationID: approvalConversationID,
                        runID: runID
                    )
                }
                return await self.dispatchOutcome(
                    for: resolution,
                    call: call,
                    toolCallID: toolCallID,
                    toolName: toolName,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    configuration: configuration,
                    approvalConversationID: approvalConversationID,
                    route: route
                )
            },
            dispatchBatchFn: { [self] calls, conversationID, runID, orchestrator, snapshot, configuration, _, _, _, _ in
                let conversation = await self.runtimeConversation(id: conversationID)
                return await AgentLoopToolDispatch.dispatchBatch(
                    calls: calls,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    conversation: conversation,
                    gateway: self.toolSystemGateway,
                    parentLookup: { [deps = self.deps] id in
                        await deps.persistenceDomain.modelConversation(id: id)
                    },
                    spawnService: self.subAgentSpawnServiceForRuntime(),
                    loadDeferredTools: self.deferredToolLoader(conversationID: conversationID)
                )
            },
            dispatchApprovalFn: { [self] call, snapshot, conversationID, runID, iteration, modelID, lifecycleEmitter in
                let toolName = call.name
                let toolCallID = call.id
                let evaluation = snapshot.availabilitySnapshots.first(where: { $0.entry.name == toolName })
                let route = evaluation?.decision.approvalRoute ?? .user
                let isElevated = evaluation?.decision.isElevated ?? false
                let approvalConversationID = await self.toolApproval.approvalConversationID(
                    for: conversationID,
                    toolName: toolName
                )
                _ = await self.registerPendingToolApproval(
                    conversationID: approvalConversationID,
                    runID: runID,
                    call: call,
                    route: route,
                    isElevated: isElevated
                )
                let spec = await self.approvalContractSpec(
                    toolName: toolName,
                    route: route,
                    isElevated: isElevated,
                    arguments: call.arguments
                )
                await lifecycleEmitter.emit(
                    .toolApprovalRequired(
                        ToolApprovalRequiredInfo(
                            iteration: iteration,
                            modelID: modelID,
                            toolName: toolName,
                            toolCallID: toolCallID,
                            route: route,
                            title: spec.title,
                            description: spec.description,
                            severity: spec.severity,
                            timeoutMs: spec.timeoutMs,
                            timeoutBehavior: spec.timeoutBehavior.rawValue,
                            resolutionKind: ToolApprovalResolutionKind.runtimeAuto.rawValue,
                            presentation: spec.presentation,
                            source: "runtime.toolDispatch"
                        )
                    ),
                    conversationID: approvalConversationID,
                    runID: runID
                )
            },
            isHaltingFn: { [self] toolName, entries in
                await self.runtimeIsHaltingToolCall(toolName: toolName, effectiveEntries: entries)
            },
            batchHaltedFn: { [deps] toolCallID in
                await deps.computerUse.nativeFailures.takeFailure(toolCallID: toolCallID)
            }
        )
        let conversationPort = SessionRuntimeConversationPort(
            conversationFn: { [self] id in await self.runtimeConversation(id: id) },
            appendFn: { [self] (message: Message, conversationID: UUID, runID: UUID?) in
                try await self.appendAgentLoopMessage(message, conversationID: conversationID, runID: runID, metadata: nil)
            },
            markerFn: { [self] (conversationID: UUID, runID: UUID?, iteration: Int) in
                guard let runID else { return }
                // A graceful shutdown aborts the run without ending it: restart recovery continues it.
                if await self.isAbortedByShutdown(conversationID: conversationID, runID: runID) { return }
                await self.subAgentSpawnServiceForRuntime()?.cancelActiveInvocationsForParent(
                    parentConversationID: conversationID
                )
                // Peek, not take: the run result applies the same reason once the loop returns.
                let notedReason = await self.cancellationReason(runID: runID)
                do {
                    try await self.routingPersistRunLifecycleTranscriptMarker(
                        conversationID: conversationID,
                        payload: .cancelled(
                            runId: runID,
                            fallbackReason: "task_cancelled_iter_\(iteration)",
                            terminalReason: ConversationRunTerminalReason(
                                category: .externalCancellation,
                                detail: notedReason ?? "task_cancelled"
                            )
                        )
                    )
                } catch {
                    self.deps.logger?.warning("[AgentLoop] run_cancelled marker failed: \(error)")
                }
            },
            rollbackFn: { [self] messageID, conversationID in
                await self.rollbackLatestStalledAssistantTurn(
                    conversationID: conversationID,
                    assistantMessageID: messageID
                )
            },
            stampFinishReasonFn: { [self] messageID, conversationID, finishReason in
                await self.stampAssistantFinishReason(
                    conversationID: conversationID,
                    messageID: messageID,
                    finishReason: finishReason
                )
            },
            stopRequestedFn: { [self] conversationID in
                await self.turnLoopStopRequested(for: conversationID)
            },
            appendWithMetadataFn: { [self] message, conversationID, runID, metadata in
                try await self.appendAgentLoopMessage(message, conversationID: conversationID, runID: runID, metadata: metadata)
            }
        )
        let memoryPort = SessionRuntimeMemoryPort(
            recallFn: { [self] conversationID, messages, anchorUserMessageID, sessionEnabled, excludedSelectionKeys in
                guard let memoryService = (self.deps.contextEngine as? DefaultContextEngine)?.memoryService,
                      let session = await memoryService.sessionContext(for: conversationID) else {
                    return .skipped(
                        reason: "no_session",
                        queryMode: MemoryConfiguration.default.activeMemoryQueryMode
                    )
                }
                return await memoryService.activeRecallSummary(
                    session: session,
                    messages: messages,
                    anchorUserMessageID: anchorUserMessageID,
                    sessionEnabled: sessionEnabled,
                    excludedSelectionKeys: excludedSelectionKeys
                )
            },
            prefetchFn: { [self] conversationID, messages, anchorUserMessageID, sessionEnabled in
                guard let memoryService = (self.deps.contextEngine as? DefaultContextEngine)?.memoryService,
                      let session = await memoryService.sessionContext(for: conversationID) else {
                    return
                }
                await memoryService.prefetchSituationalRecall(
                    session: session,
                    messages: messages,
                    anchorUserMessageID: anchorUserMessageID,
                    sessionEnabled: sessionEnabled
                )
            }
        )
        toolPort.parkAndWaitFn = { [self] call, park, conversationID, runID in
            await self.parkToolCallAndWait(call: call, park: park, conversationID: conversationID, runID: runID)
        }
        toolPort.takeResumedWakeFn = { [self] conversationID, runID, toolCallID in
            await self.takeResumedWake(conversationID: conversationID, runID: runID, toolCallID: toolCallID)
        }
        toolPort.waitForStoredParkFn = { [self] call, conversationID, runID in
            await self.waitForStoredToolPark(call: call, conversationID: conversationID, runID: runID)
        }
        toolPort.storedParkToolCallIDsFn = { [self] conversationID, runID in
            await self.storedToolParkCallIDs(conversationID: conversationID, runID: runID)
        }
        toolPort.takeRunFailureFn = { [self] _, runID in
            await self.takeRunFailure(runID: runID)
        }
        return AgentLoopPorts(
            model: modelPort,
            context: contextPort,
            tools: toolPort,
            conversation: conversationPort,
            memory: memoryPort,
            agentHarness: deps.agentHarness,
            contextCompaction: deps.conversationTransformConfiguration.contextCompaction,
            modeRegistry: deps.modeRegistry,
            logger: deps.logger,
            settlementSink: deps.modelCompletionSettlementSink,
            skillShortlist: makeSkillShortlistPort(),
            steering: InputAdmissionSteeringPort(runtime: self)
        )
    }

    private func makeSkillShortlistPort() -> (@Sendable (ModelConversation, UUID?) async -> String?)? {
        guard let gate = deps.decisionConsumers.skillFilter else { return nil }
        return { [self] conversation, runID in
            await self.skillShortlistNote(gate: gate, conversation: conversation, runID: runID)
        }
    }

    /// The skill-filter shortlist for the turn's latest user request, as an injected note.
    func skillShortlistNote(gate: SkillFilterDecisionGate, conversation: ModelConversation, runID: UUID?) async -> String? {
        guard let request = conversation.messages.last(where: {
            $0.role == .user && !HarnessInjectedMessageMetadata.isHarnessInjected($0)
        })?.content else { return nil }
        let candidates = await orchestratorRuntime.skillCandidates(for: conversation)
        let patches = await DecisionRolePatchLoader.patches(
            for: conversation, modeRegistry: deps.modeRegistry, logger: deps.logger
        )
        guard let shortlist = await gate.shortlist(
            userRequest: request, skills: candidates, conversationID: conversation.id, runID: runID, rolePatches: patches
        ) else { return nil }
        return SkillFilterDecisionGate.reminder(for: shortlist)
    }
}

/// Per-`makeAgentLoopPorts()` cache; a single turn accesses this sequentially from one loop task.
private final class BoundModelIDCache: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: UUID?

    var value: UUID? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storedValue = newValue
        }
    }
}
