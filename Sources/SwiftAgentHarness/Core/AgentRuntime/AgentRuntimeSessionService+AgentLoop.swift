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
        route: ToolApprovalRoute,
        provenanceObserver: ToolProvenanceObserver? = nil
    ) async -> ToolDispatchOutcome {
        await forgetHarnessDecidedApproval(
            resolution,
            call: call,
            approvalConversationID: approvalConversationID,
            runID: runID,
            route: route
        )
        guard resolution.status == .approved else {
            return Self.approvalDeniedOutcome(for: resolution, toolCallID: toolCallID, toolName: toolName)
        }
        return await redispatchApprovedToolCall(
            call: call,
            toolCallID: toolCallID,
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            configuration: configuration.allowing(call, by: resolution),
            provenance: resolution.isPersonDecision
                ? .personDecidedNow
                : .decidedNow(observer: provenanceObserver)
        )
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
        configuration: AgentRuntimeTurnConfiguration,
        provenance: ToolDispatchProvenance = .personDecidedNow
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
            loadDeferredTools: deferredToolLoader(conversationID: conversationID),
            claimAllowance: allowanceClaim(conversationID: conversationID, runID: runID),
            programs: programParkHost(conversationID: conversationID, runID: runID),
            provenance: provenance
        )
    }

    /// Uses up an earlier allowance as the one call it covers starts.
    func allowanceClaim(conversationID: UUID, runID: UUID?) -> ToolAllowanceClaiming {
        { [self] binding in
            await toolApproval.claimAllowance(conversationID: conversationID, runID: runID, binding: binding)
        }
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
            commitSeriesFn: { conversationID, runID, tools, pinsTools in
                await contextProjection.commitSeries(conversationID: conversationID, runID: runID, tools: tools, pinsTools: pinsTools)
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
            dispatchFn: { [self] call, conversationID, runID, orchestrator, snapshot, turnConfiguration, iteration, modelID, runtimePolicy, lifecycleEmitter in
                let conversation = await self.runtimeConversation(id: conversationID)
                // Prior decisions are read at dispatch, so an approval given earlier in this batch counts.
                let configuration = await self.configurationApplyingToolApprovals(
                    turnConfiguration,
                    conversationID: conversationID,
                    runID: runID
                )
                let provenanceObserver = Self.provenanceObserver(
                    toolApproval: await self.toolApproval,
                    lifecycleEmitter: lifecycleEmitter,
                    conversationID: conversationID,
                    runID: runID,
                    iteration: iteration,
                    modelID: modelID
                )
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
                    loadDeferredTools: self.deferredToolLoader(conversationID: conversationID),
                    nestedApproval: self.nestedToolApproval(
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        snapshot: snapshot,
                        configuration: configuration,
                        iteration: iteration,
                        modelID: modelID,
                        runtimePolicy: runtimePolicy,
                        lifecycleEmitter: lifecycleEmitter
                    ),
                    nestedObserver: Self.nestedToolCallObserver(
                        conversationID: conversationID,
                        runID: runID,
                        iteration: iteration,
                        modelID: modelID,
                        lifecycleEmitter: lifecycleEmitter,
                        authorizedObserver: { [toolApproval = await self.toolApproval] parentToolCallID in
                            Self.provenanceObserver(
                                toolApproval: toolApproval,
                                lifecycleEmitter: lifecycleEmitter,
                                conversationID: conversationID,
                                runID: runID,
                                iteration: iteration,
                                modelID: modelID,
                                parentToolCallID: parentToolCallID
                            )
                        }
                    ),
                    claimAllowance: self.allowanceClaim(conversationID: conversationID, runID: runID),
                    programs: self.programParkHost(conversationID: conversationID, runID: runID),
                    provenance: .fromMatch(observer: provenanceObserver)
                )
                guard case .approvalRequired(let toolName, let toolCallID) = initial else {
                    return initial
                }
                let evaluation = snapshot.availabilitySnapshots.first(where: { $0.entry.name == toolName })
                let route = evaluation?.decision.approvalRoute ?? .user
                let (wait, approvalConversationID) = await self.awaitToolApproval(ToolApprovalWaitRequest(
                    call: call,
                    entry: evaluation?.entry,
                    parkCall: call,
                    conversationID: conversationID,
                    runID: runID,
                    route: route,
                    isElevated: evaluation?.decision.isElevated ?? false,
                    isHumanOnly: evaluation?.entry.policyTags.contains(.humanOnly) ?? false,
                    transcript: Self.reviewableTranscript(of: conversation),
                    iteration: iteration,
                    modelID: modelID,
                    runtimePolicy: runtimePolicy,
                    lifecycleEmitter: lifecycleEmitter
                ))
                switch wait {
                case .autoApproved:
                    return await self.redispatchApprovedToolCall(
                        call: call,
                        toolCallID: toolCallID,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        configuration: configuration,
                        provenance: .decidedNow(observer: provenanceObserver)
                    )
                case .stopRequested:
                    return initial
                case .ended(let content):
                    return .denied(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: content))
                case .abandoned(let content, let metadata):
                    return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: content), metadata)
                case .decided(let resolution):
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
                        route: route,
                        provenanceObserver: provenanceObserver
                    )
                }
            },
            dispatchBatchFn: { [self] calls, conversationID, runID, orchestrator, snapshot, turnConfiguration, iteration, modelID, _, lifecycleEmitter in
                let conversation = await self.runtimeConversation(id: conversationID)
                let configuration = await self.configurationApplyingToolApprovals(
                    turnConfiguration,
                    conversationID: conversationID,
                    runID: runID
                )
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
                    loadDeferredTools: self.deferredToolLoader(conversationID: conversationID),
                    claimAllowance: self.allowanceClaim(conversationID: conversationID, runID: runID),
                    provenanceObserver: Self.provenanceObserver(
                    toolApproval: await self.toolApproval,
                    lifecycleEmitter: lifecycleEmitter,
                        conversationID: conversationID,
                        runID: runID,
                        iteration: iteration,
                        modelID: modelID
                    )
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
                let placed = await self.toolApproval.placeCall(
                    call, entry: evaluation?.entry, isElevated: isElevated, known: nil,
                    conversationID: conversationID, approvalConversationID: approvalConversationID, runID: runID, route: route
                )
                _ = await self.registerPendingToolApproval(
                    conversationID: approvalConversationID,
                    runID: runID,
                    call: call,
                    route: route,
                    isElevated: isElevated
                )
                var spec = await self.approvalContractSpec(
                    toolName: toolName,
                    route: route,
                    isElevated: isElevated,
                    arguments: call.arguments
                )
                spec.place(placed)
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
                            source: "runtime.toolDispatch",
                            approvalID: spec.approvalID,
                            placement: spec.placement
                        )
                    ),
                    conversationID: approvalConversationID,
                    runID: runID
                )
                await self.toolApproval.showOnDevices(
                    spec, conversationID: approvalConversationID, runID: runID, toolCallID: toolCallID, requestedAt: Date()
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
            deviceNote: { [deps] conversation in
                await deps.deviceConnections.turnNote(
                    principal: InputSubmitter.ownerPrincipal(accountID: conversation.ownerAccountID),
                    includesAttention: conversation.parentConversationID == nil
                )
            },
            prepareCodeMode: { [self] conversation, runID, isResuming in
                await self.prepareCodeMode(conversation: conversation, runID: runID, isResuming: isResuming)
            },
            steering: InputAdmissionSteeringPort(runtime: self),
            secretScrubber: { [deps] conversation in
                SecretScrubber(registry: deps.secrets.redactor, ownerAccountID: conversation.ownerAccountID)
            }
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
