import Foundation
import Logging
import SwiftAgentKit
import Synchronization

actor ContextProjectionService {
    struct ProjectionHardeningMetrics: Sendable {
        let staleProjectionDropCount: Int
        let causalityRejectedSummaryCount: Int
        let overlapConflictResolvedCount: Int
        let decodeRejectedSummaryCount: Int
        let invalidStructuralSummaryCount: Int
        let unsuccessfulSummarySkippedCount: Int
        let deduplicatedSummaryEventCount: Int
        let projectionApplyLatencyMsP50: Int
        let projectionApplyLatencyMsP95: Int
    }

    struct ContextTransformSnapshot: Sendable {
        struct MessageEntry: Sendable {
            let message: Message
            let origin: ContextTransformedMessageOrigin
            let sourceMessageIDs: [UUID]
        }

        let conversationID: UUID
        let phase: ContextTransformInvocationPhase
        let diagnostics: String?
        let transformedMessageEntries: [MessageEntry]
        let originalMessagesByID: [UUID: Message]
        let recordedAt: Date
    }

    enum ToolResultMessageOrigin: String, Sendable {
        case original
        case synthesizedWithTransform = "synthesized_with_transform"
    }

    struct PendingToolResultTransformRecord: Sendable {
        let origin: ToolResultMessageOrigin
        let originalContent: String?
    }

    private let deps: ConversationRuntimeDependencies
    private let agentRuntime: any AgentRuntimeTokenSnapshotting
    private let selection: ConversationSelectionAccessing
    private let topics: ConversationTopicPublicationPort

    private var consecutiveCompactionFailuresByConversationID: [UUID: Int] = [:]
    private var consecutiveLowSavingsCompactionsByConversationID: [UUID: Int] = [:]
    private var lastContextCompactionLLMDateByConversationID: [UUID: Date] = [:]
    private var lastAttachmentProjectionByConversationID: [UUID: ContextEngineAttachmentProjectionArtifact] = [:]
    private var pendingCacheBreakEventsByConversationID: [UUID: Set<CacheBreakEventReason>] = [:]
    private var lastSystemPromptAssemblyByConversationID: [UUID: ContextEngineSystemPromptAssemblyArtifact] = [:]
    private var lastProjectedMemorySelectionKeysByConversationID: [UUID: [String]] = [:]
    private var lastContextTransformSnapshotByConversationID: [UUID: ContextTransformSnapshot] = [:]
    /// The pin or update each conversation's last assembled request opens with, stored when that request is sent.
    private var stagedSeriesMessages: [UUID: [Message]] = [:]
    private var loggedToolDrift: [UUID: Set<String>] = [:]
    private var pendingToolResultTransformRecordsByConversationID: [UUID: [String: PendingToolResultTransformRecord]] = [:]
    nonisolated let persistOriginalToolResultsDebugModeEnabled: Bool = true

    private var staleProjectionDropCount: Int = 0
    private var causalityRejectedSummaryCount: Int = 0
    private var overlapConflictResolvedCount: Int = 0
    private var decodeRejectedSummaryCount: Int = 0
    private var invalidStructuralSummaryCount: Int = 0
    private var unsuccessfulSummarySkippedCount: Int = 0
    private var deduplicatedSummaryEventCount: Int = 0
    private var projectionApplyLatencyMs: [Int] = []

    init(
        deps: ConversationRuntimeDependencies,
        agentRuntime: any AgentRuntimeTokenSnapshotting,
        selection: ConversationSelectionAccessing,
        topics: ConversationTopicPublicationPort
    ) {
        self.deps = deps
        self.agentRuntime = agentRuntime
        self.selection = selection
        self.topics = topics
    }

    private func tokenSnapshots(for conversationID: UUID) async -> (lastPromptTokens: Int?, lastContextLimitTokens: Int?) {
        await agentRuntime.tokenSnapshotsForOrchestration(for: conversationID)
    }

    func cachedAttachmentProjection(conversationID: UUID) -> ContextEngineAttachmentProjectionArtifact? {
        lastAttachmentProjectionByConversationID[conversationID]
    }

    func recordCacheBreakEvent(conversationID: UUID, reason: CacheBreakEventReason) {
        var events = pendingCacheBreakEventsByConversationID[conversationID] ?? []
        events.insert(reason)
        pendingCacheBreakEventsByConversationID[conversationID] = events
    }

    private func consumePendingCacheBreakEvents(conversationID: UUID) -> Set<CacheBreakEventReason> {
        let events = pendingCacheBreakEventsByConversationID[conversationID] ?? []
        pendingCacheBreakEventsByConversationID[conversationID] = nil
        return events
    }

    func cachedSystemPromptAssembly(conversationID: UUID) -> ContextEngineSystemPromptAssemblyArtifact? {
        lastSystemPromptAssemblyByConversationID[conversationID]
    }

    /// The last cache touch's request start, warms included, else the pool's last response.
    func lastLLMDate(for conversationID: UUID) async -> Date? {
        if let touch = await deps.persistenceDomain.modelConversation(id: conversationID)?.lastCacheTouch {
            return touch.startedAt
        }
        return await agentRuntime.lastModelRequestAt(for: conversationID)
    }

    /// The conversation with its freshest cache touch, and the anchor expiry inference measures from: the touch's
    /// request start when there is one (it includes warms and survives restarts), else the pool's last response.
    private func cacheTouchContext(
        for conversation: ModelConversation
    ) async -> (conversation: ModelConversation, lastRequestAt: [UUID: Date]) {
        var refreshed = conversation
        let stored = await deps.persistenceDomain.modelConversation(id: conversation.id)?.lastCacheTouch
        refreshed.lastCacheTouch = CacheTouch.latest(conversation.lastCacheTouch, stored)
        if let touch = refreshed.lastCacheTouch {
            return (refreshed, [conversation.id: touch.startedAt])
        }
        guard let at = await agentRuntime.lastModelRequestAt(for: conversation.id) else { return (refreshed, [:]) }
        return (refreshed, [conversation.id: at])
    }

    func seedSystemPromptAssembly(
        conversationID: UUID,
        artifact: ContextEngineSystemPromptAssemblyArtifact
    ) {
        lastSystemPromptAssemblyByConversationID[conversationID] = artifact
    }

    func projectedMemorySelectionKeysSnapshot(conversationID: UUID) -> Set<String> {
        Set(lastProjectedMemorySelectionKeysByConversationID[conversationID] ?? [])
    }

    func makeProjectionContext(
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration? = nil
    ) async -> ContextEngineProjectionContext {
        let tokens = await tokenSnapshots(for: conversation.id)
        let context = await ContextEngineProjectionPolicyBuilder.makeProjectionContext(
            deps: deps,
            conversation: conversation,
            configuration: configuration,
            tokenSnapshots: tokens
        )
        let prior = lastAttachmentProjectionByConversationID[conversation.id]
        let breakEvents = consumePendingCacheBreakEvents(conversationID: conversation.id)
        let enriched = ContextEngineProjectionPolicyInput(
            requestInputTrustRaw: context.projectionPolicy.requestInputTrustRaw,
            safeDefaultTrustClass: context.projectionPolicy.safeDefaultTrustClass,
            downgradeLowTrustContext: context.projectionPolicy.downgradeLowTrustContext,
            deterministicAttachmentHygiene: context.projectionPolicy.deterministicAttachmentHygiene,
            attachmentCatalog: context.projectionPolicy.attachmentCatalog,
            modelSupportsVision: context.projectionPolicy.modelSupportsVision,
            systemPromptAssemblyPolicy: context.projectionPolicy.systemPromptAssemblyPolicy,
            attachmentProjectionPolicy: context.projectionPolicy.attachmentProjectionPolicy,
            attachmentBlobReader: context.projectionPolicy.attachmentBlobReader,
            useSessionTreeProjection: context.projectionPolicy.useSessionTreeProjection,
            sessionTranscriptEntries: context.projectionPolicy.sessionTranscriptEntries,
            contextPruningPolicy: context.projectionPolicy.contextPruningPolicy,
            screenshotRetentionPolicy: context.projectionPolicy.screenshotRetentionPolicy,
            priorAttachmentProjection: prior,
            pendingCacheBreakEvents: breakEvents
        )
        return ContextEngineProjectionContext(
            lastPromptTokens: context.lastPromptTokens,
            lastContextLimitTokens: context.lastContextLimitTokens,
            resolvedMode: context.resolvedMode,
            enableContextTransform: context.enableContextTransform,
            projectionPolicy: enriched
        )
    }

    func contextCompactionGatingResponse(for conversation: ModelConversation) async -> ContextCompactionGatingResponse {
        let config = deps.conversationTransformConfiguration.contextCompaction
        let tokens = await tokenSnapshots(for: conversation.id)
        let modelContextLimit = tokens.lastContextLimitTokens
            ?? conversation.model.maxContextLength
            ?? config.fallbackContextLimitTokens
        let threshold = ContextCompactionPolicy.proactiveThresholdTokens(
            modelContextLimitTokens: modelContextLimit,
            config: config
        )
        let resolved = await ContextEngineProjectionPolicyBuilder.resolvedModeProfile(
            for: conversation,
            modeRegistry: deps.modeRegistry,
            logger: deps.logger
        )
        let enableCT = ContextEngineProjectionPolicyBuilder.shouldEnableContextTransform(
            interactionMode: conversation.interactionMode,
            contextCompactionLevel: resolved.context.compactionLevel,
            transformConfiguration: deps.conversationTransformConfiguration
        )
        return ContextCompactionGatingResponse(
            proactiveThresholdTokens: threshold,
            charactersPerToken: config.charactersPerToken,
            modelContextLimitTokens: modelContextLimit,
            enableContextTransform: enableCT,
            contextCompactionConfigEnabled: config.enabled
        )
    }

    nonisolated func manualRESTEnabled() -> Bool {
        deps.conversationTransformConfiguration.contextCompaction.manualRESTEnabled
    }

    func conversationServerMetadata(for conversation: ModelConversation) async -> ConversationServerMetadata {
        ConversationServerMetadata(contextCompactionGating: await contextCompactionGatingResponse(for: conversation))
    }

    func projectionContextBudgetForState(conversationID: UUID) async -> ConversationContextBudget? {
        guard let conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else { return nil }
        let projectionContext = await makeProjectionContext(conversation: conversation, configuration: nil)
        let messages = await selection.projectedMessages(for: conversation)
        let request = ContextEngineProjectedContextBudgetRequest(
            messages: messages,
            conversation: conversation,
            compactionConfig: deps.conversationTransformConfiguration.contextCompaction,
            lastContextLimitTokens: projectionContext.lastContextLimitTokens,
            lastPromptTokens: projectionContext.lastPromptTokens,
            projectionPolicy: projectionContext.projectionPolicy
        )
        return await deps.contextEngine.projectedContextBudget(request: request)
    }

    func transformedContextMessages(
        from messages: [Message],
        conversation: ModelConversation,
        phase: ContextTransformInvocationPhase,
        configuration: AgentRuntimeTurnConfiguration,
        gatingOverride: ContextCompactionGatingOptions? = nil
    ) async -> [Message] {
        await transformedContextMessages(
            from: messages,
            conversation: conversation,
            phase: phase,
            configuration: HarnessRuntimeSession.Configuration(
                enableTools: configuration.enableTools,
                enableAgents: configuration.enableAgents,
                allowEscalatedTools: configuration.allowEscalatedTools,
                preApprovedToolNames: configuration.preApprovedToolNames,
                expectedPreviousTailHarnessMessageID: configuration.expectedPreviousTailHarnessMessageID,
                inputTrustRaw: configuration.inputTrustRaw,
                resolvedInputTrustClass: configuration.resolvedInputTrustClass
            ),
            gatingOverride: gatingOverride
        )
    }

    func transformedContextMessages(
        from messages: [Message],
        conversation: ModelConversation,
        phase: ContextTransformInvocationPhase,
        configuration: HarnessRuntimeSession.Configuration? = nil,
        gatingOverride: ContextCompactionGatingOptions? = nil
    ) async -> [Message] {
        let projectionContext = await makeProjectionContext(
            conversation: conversation,
            configuration: configuration
        )
        return await transformedContextMessages(
            from: messages,
            conversation: conversation,
            phase: phase,
            projectionContext: projectionContext,
            gatingOverride: gatingOverride
        )
    }

    func transformedContextMessages(
        from messages: [Message],
        conversation: ModelConversation,
        phase: ContextTransformInvocationPhase,
        projectionContext: ContextEngineProjectionContext,
        gatingOverride: ContextCompactionGatingOptions? = nil
    ) async -> [Message] {
        stagedSeriesMessages[conversation.id] = nil
        guard projectionContext.enableContextTransform else {
            return await deps.persistenceDomain.hydrateBlobImages(
                in: messages,
                conversationID: conversation.id
            )
        }
        let compactionCfg = deps.conversationTransformConfiguration.contextCompaction
        let bypassCircuit = gatingOverride?.forceRunCompactionLLM == true
        if compactionCfg.enabled,
           !bypassCircuit,
           consecutiveCompactionFailuresByConversationID[conversation.id, default: 0]
           >= compactionCfg.compactionCircuitBreakerMaxFailures {
            deps.logger?.warning(
                "[ContextProjectionService] auto-compaction circuit open for \(conversation.id) after \(compactionCfg.compactionCircuitBreakerMaxFailures) failures"
            )
            return await deps.persistenceDomain.hydrateBlobImages(
                in: messages,
                conversationID: conversation.id
            )
        }
        if compactionCfg.enabled,
           !bypassCircuit,
           consecutiveLowSavingsCompactionsByConversationID[conversation.id, default: 0]
           >= compactionCfg.compactionCircuitBreakerMaxFailures {
            deps.logger?.warning(
                "[ContextProjectionService] auto-compaction circuit open for \(conversation.id) after \(compactionCfg.compactionCircuitBreakerMaxFailures) low-savings compactions"
            )
            return await deps.persistenceDomain.hydrateBlobImages(
                in: messages,
                conversationID: conversation.id
            )
        }
        if bypassCircuit,
           compactionCfg.enabled,
           consecutiveCompactionFailuresByConversationID[conversation.id, default: 0]
               >= compactionCfg.compactionCircuitBreakerMaxFailures
           || consecutiveLowSavingsCompactionsByConversationID[conversation.id, default: 0]
               >= compactionCfg.compactionCircuitBreakerMaxFailures {
            deps.logger?.info(
                "[ContextProjectionService] bypassing auto-compaction circuit for \(conversation.id) (forceRunCompactionLLM emergency retry)"
            )
        }
        return await withCompactionCriticalSectionIfNeeded(
            conversationID: conversation.id,
            phase: phase,
            persistCompactionCheckpoint: true,
            onLockHeld: messages
        ) { lockHeldByCaller in
            let touchContext = await self.cacheTouchContext(for: conversation)
            let lastModelRequestAtByConversationID = touchContext.lastRequestAt
            let pipelineOutput = await ContextAssemblyPipeline.ingestAndOrchestratorAssemble(
                contextEngine: deps.contextEngine,
                persistenceDomain: deps.persistenceDomain,
                runtimeFacade: deps.contextAssemblyRuntime,
                conversationID: conversation.id,
                messages: messages,
                conversation: touchContext.conversation,
                phase: phase,
                gatingOverride: gatingOverride,
                allowProactiveCompactionTriggers: projectionContext.resolvedMode.allowsProactiveCompactionTriggers,
                compactionLockAlreadyHeldByCaller: lockHeldByCaller,
                projectionPolicy: projectionContext.projectionPolicy,
                lastContextLimitTokens: projectionContext.lastContextLimitTokens,
                lastPromptTokens: projectionContext.lastPromptTokens,
                lastModelRequestAtByConversationID: lastModelRequestAtByConversationID,
                lastContextCompactionLLMDateByConversationID: lastContextCompactionLLMDateByConversationID,
                workspacePolicy: deps.workspacePolicy,
                logger: deps.logger,
                performTransform: { input in
                    try await ContextAssemblyService.runTransformWithTimeout(
                        transformTimeoutSeconds: self.deps.conversationTransformConfiguration.transformTimeoutSeconds
                    ) {
                        try await self.deps.conversationTransformer.transformContext(input)
                    }
                }
            )
            let result = pipelineOutput.result
            let assembleRequest = pipelineOutput.assembleRequest
            stagedSeriesMessages[conversation.id] = result.promptSeriesMessages
            if result.transformFailed {
                consecutiveCompactionFailuresByConversationID[conversation.id, default: 0] += 1
                deps.logger?.warning(
                    "[ContextProjectionService] transformContext failed; using projected payload (hydrated when available)"
                )
                return result.messages
            }
            consecutiveCompactionFailuresByConversationID[conversation.id] = 0
            if result.compactionLowSavings {
                consecutiveLowSavingsCompactionsByConversationID[conversation.id, default: 0] += 1
                deps.logger?.info(
                    "[ContextProjectionService] compaction skipped checkpoint (low savings) conversation=\(conversation.id) count=\(consecutiveLowSavingsCompactionsByConversationID[conversation.id] ?? 0)"
                )
            }
            if let output = result.transformOutput {
                recordContextTransformSnapshot(
                    conversation: conversation,
                    phase: phase,
                    originalMessages: messages,
                    output: output
                )
                await invalidateMemorySnapshotIfStoreVersionDrift(
                    conversationID: conversation.id,
                    events: assembleRequest.events,
                    frontierEventID: assembleRequest.eventLogFrontier,
                    currentMemoryStoreVersion: result.memoryInjectionSnapshot?.memoryStoreVersion
                )
                if output.messages.count != messages.count || output.diagnostics != nil {
                    deps.logger?.info(
                        "[ContextProjectionService] transformContext applied (\(messages.count) -> \(output.messages.count))\(output.diagnostics.map { " \($0)" } ?? "")"
                    )
                }
            }
            let persistenceEffects = pipelineOutput.persistenceEffects
            if result.cacheExpiredHygieneWindow {
                recordCacheBreakEvent(conversationID: conversation.id, reason: .cacheExpiry)
                await clearFrozenMemoryTier1ForBreakEvent(
                    conversationID: conversation.id,
                    reason: .cacheExpiry
                )
            }
            if persistenceEffects.persistedCompactionCheckpoint, let spec = result.checkpointPersistence {
                consecutiveLowSavingsCompactionsByConversationID[conversation.id] = 0
                lastContextCompactionLLMDateByConversationID[conversation.id] = Date()
                await topics.publishContextCompactionCheckpointTopic(spec: spec)
                deps.logger?.debug("[ContextProjectionService] persisted compaction checkpoint for \(spec.conversationID)")
                recordCacheBreakEvent(conversationID: conversation.id, reason: .compactionCommit)
                await clearFrozenMemoryTier1ForBreakEvent(
                    conversationID: conversation.id,
                    reason: .compactionCommit
                )
            }
            if let attachmentProjection = persistenceEffects.attachmentProjectionArtifactForCache {
                lastAttachmentProjectionByConversationID[conversation.id] = attachmentProjection
            }
            if let systemPromptAssembly = persistenceEffects.systemPromptAssemblyArtifactForCache {
                lastSystemPromptAssemblyByConversationID[conversation.id] = systemPromptAssembly
                await persistFrozenSkillsIndexIfNeeded(
                    conversationID: conversation.id,
                    conversation: conversation,
                    frozenSkillsIndexXML: systemPromptAssembly.frozenSkillsIndexXML
                )
                await persistFrozenMemoryTier1IfNeeded(
                    conversationID: conversation.id,
                    conversation: conversation,
                    workspaceSectionContent: systemPromptAssembly.workspaceSectionContent,
                    tier1MemorySectionContent: systemPromptAssembly.tier1MemorySectionContent,
                    memorySnapshotGeneration: systemPromptAssembly.memorySnapshotGeneration
                )
            }
            if let projectedKeys = persistenceEffects.projectedMemorySelectionKeysForCache {
                lastProjectedMemorySelectionKeysByConversationID[conversation.id] = projectedKeys
            } else {
                lastProjectedMemorySelectionKeysByConversationID[conversation.id] = []
            }
            return result.messages
        }
    }

    /// Stores what the last assembly staged for the conversation's series, now that its request is being sent, and
    /// returns the tools to advertise. An assembly whose request never goes out stores nothing.
    func commitSeries(
        conversationID: UUID,
        runID: UUID?,
        tools current: ProviderToolSchemaBatchResult,
        pinsTools: Bool
    ) async -> ProviderToolSchemaBatchResult {
        var toStore = stagedSeriesMessages.removeValue(forKey: conversationID) ?? []
        var advertised = current
        if pinsTools, deps.configurationSet.promptAssembly.pinnedPromptSeries {
            if let index = toStore.firstIndex(where: PromptSeriesPinMessage.isPin),
               var pin = PromptSeriesPinMessage.parse(toStore[index]) {
                pin.tools = PinnedToolList(starting: current).pinned
                loggedToolDrift[conversationID] = nil
                if let message = PromptSeriesPinMessage.message(pin, id: toStore[index].id, at: toStore[index].timestamp) {
                    toStore[index] = message
                }
            } else if let conversation = await deps.persistenceDomain.modelConversation(id: conversationID),
                      let pin = PromptSeries.latestPin(in: conversation.messages)?.pin,
                      pin.modelKey == PromptSeries.modelKey(for: conversation.model) {
                let list = pin.tools.map { PinnedToolList(continuing: $0, current: current) } ?? PinnedToolList(starting: current)
                advertised = list.batch
                logToolChanges(list, conversationID: conversationID)
                if pin.tools == nil || !list.added.isEmpty,
                   let amended = PromptSeries.amendedPin(tools: list.pinned, history: conversation.messages + toStore) {
                    toStore.append(amended)
                }
            }
        }
        await deps.persistenceDomain.storeSeriesMessages(toStore, conversationID: conversationID, runID: runID, logger: deps.logger)
        return advertised
    }

    private func logToolChanges(_ list: PinnedToolList, conversationID: UUID) {
        if !list.added.isEmpty {
            deps.logger?.info("[ToolSeries] appended \(list.added.joined(separator: ", ")) to the pinned tool list conversation=\(conversationID)")
        }
        for name in list.drifted where loggedToolDrift[conversationID, default: []].insert(name).inserted {
            deps.logger?.info("[ToolSeries] \(name) changed mid-series; keeping its pinned definition until the next rebuild point conversation=\(conversationID)")
        }
    }

    /// The slice a compaction of the conversation would summarize right now, without compacting. It runs the same
    /// assembly a request does and stops where the summarizer would be called.
    func plannedCompaction(conversationID: UUID) async -> PlannedCompaction? {
        guard let conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else { return nil }
        let projectionContext = await makeProjectionContext(conversation: conversation, configuration: nil)
        guard projectionContext.enableContextTransform else { return nil }
        let touchContext = await cacheTouchContext(for: conversation)
        let planned = Mutex<ContextTransformInput?>(nil)
        _ = await ContextAssemblyPipeline.ingestAndOrchestratorAssemblePreview(
            contextEngine: deps.contextEngine,
            persistenceDomain: deps.persistenceDomain,
            runtimeFacade: deps.contextAssemblyRuntime,
            conversationID: conversation.id,
            messages: conversation.messages,
            conversation: touchContext.conversation,
            phase: .initial,
            gatingOverride: .forcedReactiveRetry,
            allowProactiveCompactionTriggers: projectionContext.resolvedMode.allowsProactiveCompactionTriggers,
            projectionPolicy: projectionContext.projectionPolicy,
            lastContextLimitTokens: projectionContext.lastContextLimitTokens,
            lastPromptTokens: projectionContext.lastPromptTokens,
            lastModelRequestAtByConversationID: touchContext.lastRequestAt,
            lastContextCompactionLLMDateByConversationID: lastContextCompactionLLMDateByConversationID,
            workspacePolicy: deps.workspacePolicy,
            performTransform: { input in
                planned.withLock { $0 = input }
                throw CancellationError()
            }
        )
        return planned.withLock { $0 }.flatMap {
            PlannedCompaction(
                input: $0,
                config: deps.conversationTransformConfiguration.contextCompaction,
                modelKey: PromptSeries.modelKey(for: conversation.model)
            )
        }
    }

    func projectModelContextPreview(
        conversationID: UUID,
        phase: ContextTransformInvocationPhase = .initial,
        gatingOverride: ContextCompactionGatingOptions? = nil
    ) async throws -> ContextModelContextPreviewResult {
        guard let conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        let messages = conversation.messages
        let projectionContext = await makeProjectionContext(conversation: conversation, configuration: nil)
        guard projectionContext.enableContextTransform else {
            let hydrated = await deps.persistenceDomain.hydrateBlobImages(
                in: messages,
                conversationID: conversation.id
            )
            return ContextModelContextPreviewResult(
                originalMessages: messages,
                projectedMessages: hydrated,
                passthroughReason: "context_transform_disabled",
                transformFailed: false
            )
        }
        let touchContext = await cacheTouchContext(for: conversation)
        let lastModelRequestAtByConversationID = touchContext.lastRequestAt
        let pipelineOutput = await ContextAssemblyPipeline.ingestAndOrchestratorAssemblePreview(
            contextEngine: deps.contextEngine,
            persistenceDomain: deps.persistenceDomain,
            runtimeFacade: deps.contextAssemblyRuntime,
            conversationID: conversation.id,
            messages: messages,
            conversation: touchContext.conversation,
            phase: phase,
            gatingOverride: gatingOverride,
            allowProactiveCompactionTriggers: projectionContext.resolvedMode.allowsProactiveCompactionTriggers,
            projectionPolicy: projectionContext.projectionPolicy,
            lastContextLimitTokens: projectionContext.lastContextLimitTokens,
            lastPromptTokens: projectionContext.lastPromptTokens,
            lastModelRequestAtByConversationID: lastModelRequestAtByConversationID,
            lastContextCompactionLLMDateByConversationID: lastContextCompactionLLMDateByConversationID,
            workspacePolicy: deps.workspacePolicy,
            performTransform: { input in
                try await ContextAssemblyService.runTransformWithTimeout(
                    transformTimeoutSeconds: self.deps.conversationTransformConfiguration.transformTimeoutSeconds,
                    timeoutSecondsOverride: ContextAssemblyService.contextCompactionPreviewTransformTaskTimeoutSeconds
                ) {
                    try await self.deps.conversationTransformer.transformContext(input)
                }
            }
        )
        let result = pipelineOutput.result
        return ContextModelContextPreviewResult(
            originalMessages: messages,
            projectedMessages: result.messages,
            passthroughReason: result.passthroughReason,
            transformFailed: result.transformFailed
        )
    }

    func performContextCompactionPreview(
        conversationID: UUID,
        gating: ContextCompactionGatingOptions,
        summarizerDebugOutputPath: String? = nil
    ) async throws -> ContextCompactionPreviewResult {
        guard let conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        let messages = conversation.messages
        let (compactionInjectedPrefix, compactionTranscript) =
            ContextCompactionCheckpointSupport.partitionForCompaction(messages)
        let projectionContext = await makeProjectionContext(conversation: conversation, configuration: nil)
        guard projectionContext.enableContextTransform else {
            return ContextCompactionPreviewResult(
                originalMessages: messages,
                compactedMessages: nil,
                diagnostics: nil,
                messageProvenance: nil,
                noopReason: "context_transform_disabled"
            )
        }
        let compactionConfig = deps.conversationTransformConfiguration.contextCompaction
        let transformMeta = ContextAssemblyService.conversationTransformMetadata(for: conversation)
        let (events, eventLogFrontier) = await deps.persistenceDomain.loadConversationEventsWithFrontier(conversationID: conversation.id)
        let initial = ContextCompactionInputBuilder.buildInitialPhaseInput(
            messages: compactionTranscript,
            conversation: conversation,
            transformMetadata: transformMeta,
            compactionConfig: compactionConfig,
            enableContextTransform: true,
            lastContextLimitTokens: projectionContext.lastContextLimitTokens,
            lastPromptTokens: projectionContext.lastPromptTokens,
            events: events,
            eventLogFrontier: eventLogFrontier,
            lastCompactionLLMDateByConversationID: lastContextCompactionLLMDateByConversationID,
            gating: gating,
            compactionSummarizerDebugOutputPath: summarizerDebugOutputPath,
            allowProactiveCompactionTriggers: true,
            compactionInjectedPrefix: compactionInjectedPrefix
        )
        switch initial {
        case .passthrough(let reason):
            return ContextCompactionPreviewResult(
                originalMessages: messages,
                compactedMessages: nil,
                diagnostics: nil,
                messageProvenance: nil,
                noopReason: reason
            )
        case .transform(let input):
            do {
                let output = try await ContextAssemblyService.runTransformWithTimeout(
                    transformTimeoutSeconds: deps.conversationTransformConfiguration.transformTimeoutSeconds,
                    timeoutSecondsOverride: ContextAssemblyService.contextCompactionPreviewTransformTaskTimeoutSeconds
                ) {
                    try await self.deps.conversationTransformer.transformContext(input)
                }
                let prov = (output.messageProvenance ?? []).map { p in
                    ContextCompactionProvenanceEntry(
                        transformedMessageID: p.transformedMessageID,
                        origin: p.origin.rawValue,
                        sourceMessageIDs: p.sourceMessageIDs
                    )
                }
                return ContextCompactionPreviewResult(
                    originalMessages: messages,
                    compactedMessages: output.messages,
                    diagnostics: output.diagnostics,
                    messageProvenance: prov.isEmpty ? nil : prov,
                    noopReason: nil
                )
            } catch {
                deps.logger?.warning("[ContextProjectionService] performContextCompactionPreview transform failed: \(error)")
                throw error
            }
        }
    }

    func performManualCompaction(
        conversationID: UUID,
        trigger: ContextCompactionManualTrigger,
        reason: String? = nil
    ) async throws -> ContextCompactionManualResult {
        guard let conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        let messages = conversation.messages
        let compactionConfig = deps.conversationTransformConfiguration.contextCompaction
        let projectionContext = await makeProjectionContext(conversation: conversation, configuration: nil)
        let modelContextLimit = projectionContext.lastContextLimitTokens
            ?? conversation.model.maxContextLength
            ?? compactionConfig.fallbackContextLimitTokens
        let promptTokens = ContextCompactionPolicy.resolvedTotalPromptTokens(
            messages: messages,
            lastActualPromptTokens: projectionContext.lastPromptTokens,
            charactersPerToken: compactionConfig.charactersPerToken
        )
        let thresholdTokens = ContextCompactionPolicy.proactiveThresholdTokens(
            modelContextLimitTokens: modelContextLimit,
            config: compactionConfig
        )

        if trigger == .modelTool {
            let gateTokens = max(0, Int(Double(thresholdTokens) * compactionConfig.manualToolMinUtilization))
            if promptTokens < gateTokens {
                let refusal = "Refused: conversation is below \(Int(compactionConfig.manualToolMinUtilization * 100))% of compaction threshold (\(promptTokens) / \(thresholdTokens) tokens; gate \(gateTokens))."
                deps.logger?.info("[ContextProjectionService] Manual compaction refused (modelTool below gate): \(refusal)")
                return ContextCompactionManualResult(
                    trigger: trigger,
                    conversationID: conversation.id,
                    originalMessages: messages,
                    compactedMessages: nil,
                    diagnostics: nil,
                    messageProvenance: nil,
                    noopReason: nil,
                    refusalReason: refusal,
                    persisted: false,
                    promptTokens: promptTokens,
                    thresholdTokens: thresholdTokens
                )
            }
        }

        guard projectionContext.enableContextTransform else {
            return ContextCompactionManualResult(
                trigger: trigger,
                conversationID: conversation.id,
                originalMessages: messages,
                compactedMessages: nil,
                diagnostics: nil,
                messageProvenance: nil,
                noopReason: "context_transform_disabled",
                refusalReason: nil,
                persisted: false,
                promptTokens: promptTokens,
                thresholdTokens: thresholdTokens
            )
        }

        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let override: String? = {
            guard let trimmedReason, !trimmedReason.isEmpty else { return nil }
            let focus = ContextCompactionPolicy.focusedCompactionInstructionBlock(topic: trimmedReason)
            return "\(focus)\n\n\(trimmedReason)"
        }()
        return await withCompactionCriticalSectionIfNeeded(
            conversationID: conversation.id,
            phase: .initial,
            persistCompactionCheckpoint: true,
            onLockHeld: ContextCompactionManualResult(
                trigger: trigger,
                conversationID: conversation.id,
                originalMessages: messages,
                compactedMessages: nil,
                diagnostics: nil,
                messageProvenance: nil,
                noopReason: "compaction_lock_held",
                refusalReason: nil,
                persisted: false,
                promptTokens: promptTokens,
                thresholdTokens: thresholdTokens
            )
        ) { lockHeldByCaller in
            let touchContext = await self.cacheTouchContext(for: conversation)
            let lastModelRequestAtByConversationID = touchContext.lastRequestAt
            let pipelineOutput = await ContextAssemblyPipeline.ingestAndManualCompact(
                contextEngine: deps.contextEngine,
                persistenceDomain: deps.persistenceDomain,
                runtimeFacade: deps.contextAssemblyRuntime,
                conversationID: conversation.id,
                messages: messages,
                conversation: touchContext.conversation,
                compactionCustomInstructionsOverride: override,
                compactionLockAlreadyHeldByCaller: lockHeldByCaller,
                projectionPolicy: projectionContext.projectionPolicy,
                lastContextLimitTokens: projectionContext.lastContextLimitTokens,
                lastPromptTokens: projectionContext.lastPromptTokens,
                lastModelRequestAtByConversationID: lastModelRequestAtByConversationID,
                lastContextCompactionLLMDateByConversationID: lastContextCompactionLLMDateByConversationID,
                workspacePolicy: deps.workspacePolicy,
                logger: deps.logger,
                performTransform: { input in
                    try await ContextAssemblyService.runTransformWithTimeout(
                        transformTimeoutSeconds: self.deps.conversationTransformConfiguration.transformTimeoutSeconds
                    ) {
                        try await self.deps.conversationTransformer.transformContext(input)
                    }
                }
            )
            let result = pipelineOutput.result
            let assembleRequest = pipelineOutput.assembleRequest
            if result.transformFailed {
                consecutiveCompactionFailuresByConversationID[conversation.id, default: 0] += 1
                deps.logger?.warning("[ContextProjectionService] Manual compaction transform failed")
                return ContextCompactionManualResult(
                    trigger: trigger,
                    conversationID: conversation.id,
                    originalMessages: messages,
                    compactedMessages: nil,
                    diagnostics: nil,
                    messageProvenance: nil,
                    noopReason: "context_compaction_failed",
                    refusalReason: nil,
                    persisted: false,
                    promptTokens: promptTokens,
                    thresholdTokens: thresholdTokens
                )
            }
            consecutiveCompactionFailuresByConversationID[conversation.id] = 0
            if result.compactionLowSavings, trigger == .modelTool {
                consecutiveLowSavingsCompactionsByConversationID[conversation.id, default: 0] += 1
            }
            guard let output = result.transformOutput else {
                return ContextCompactionManualResult(
                    trigger: trigger,
                    conversationID: conversation.id,
                    originalMessages: messages,
                    compactedMessages: nil,
                    diagnostics: nil,
                    messageProvenance: nil,
                    noopReason: result.passthroughReason ?? "context_compaction_noop",
                    refusalReason: nil,
                    persisted: false,
                    promptTokens: promptTokens,
                    thresholdTokens: thresholdTokens
                )
            }
            let prov = (output.messageProvenance ?? []).map { p in
                ContextCompactionProvenanceEntry(
                    transformedMessageID: p.transformedMessageID,
                    origin: p.origin.rawValue,
                    sourceMessageIDs: p.sourceMessageIDs
                )
            }
            await invalidateMemorySnapshotIfStoreVersionDrift(
                conversationID: conversation.id,
                events: assembleRequest.events,
                frontierEventID: assembleRequest.eventLogFrontier,
                currentMemoryStoreVersion: result.memoryInjectionSnapshot?.memoryStoreVersion
            )
            let persisted = pipelineOutput.persistenceEffects.persistedCompactionCheckpoint
            if persisted, let spec = result.checkpointPersistence {
                consecutiveLowSavingsCompactionsByConversationID[conversation.id] = 0
                lastContextCompactionLLMDateByConversationID[conversation.id] = Date()
                await topics.publishContextCompactionCheckpointTopic(spec: spec)
                await clearFrozenMemoryTier1ForBreakEvent(
                    conversationID: conversation.id,
                    reason: .manualCompaction
                )
            }
            deps.logger?.info(
                "[ContextProjectionService] Manual compaction (\(trigger.rawValue)) for \(conversation.id) -> \(messages.count)→\(output.messages.count) messages, persisted=\(persisted)\(output.diagnostics.map { " diag=\($0)" } ?? "")"
            )
            return ContextCompactionManualResult(
                trigger: trigger,
                conversationID: conversation.id,
                originalMessages: messages,
                compactedMessages: output.messages,
                diagnostics: output.diagnostics,
                messageProvenance: prov.isEmpty ? nil : prov,
                noopReason: nil,
                refusalReason: nil,
                persisted: persisted,
                promptTokens: promptTokens,
                thresholdTokens: thresholdTokens
            )
        }
    }

    func recordContextTransformSnapshot(
        conversation: ModelConversation,
        phase: ContextTransformInvocationPhase,
        originalMessages: [Message],
        output: ContextTransformOutput
    ) {
        let originalByID = Dictionary(originalMessages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let provenanceByTransformedID = Dictionary(
            (output.messageProvenance ?? []).map { ($0.transformedMessageID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let entries = output.messages.map { message in
            let provenance = provenanceByTransformedID[message.id]
            return ContextTransformSnapshot.MessageEntry(
                message: message,
                origin: provenance?.origin ?? .original,
                sourceMessageIDs: provenance?.sourceMessageIDs ?? [message.id]
            )
        }
        lastContextTransformSnapshotByConversationID[conversation.id] = ContextTransformSnapshot(
            conversationID: conversation.id,
            phase: phase,
            diagnostics: output.diagnostics,
            transformedMessageEntries: entries,
            originalMessagesByID: originalByID,
            recordedAt: Date()
        )
    }

    func originalMessagesForTransformedContextMessage(
        conversationID: UUID,
        transformedMessageID: UUID
    ) -> [Message] {
        guard let snapshot = lastContextTransformSnapshotByConversationID[conversationID],
              let entry = snapshot.transformedMessageEntries.first(where: { $0.message.id == transformedMessageID }) else {
            return []
        }
        return entry.sourceMessageIDs.compactMap { snapshot.originalMessagesByID[$0] }
    }

    func lastContextTransformSnapshot(conversationID: UUID) -> ContextTransformSnapshot? {
        lastContextTransformSnapshotByConversationID[conversationID]
    }

    func storePendingToolResultTransform(
        conversationID: UUID,
        toolCallID: String,
        record: PendingToolResultTransformRecord
    ) {
        var byToolCallID = pendingToolResultTransformRecordsByConversationID[conversationID] ?? [:]
        byToolCallID[toolCallID] = record
        pendingToolResultTransformRecordsByConversationID[conversationID] = byToolCallID
    }

    func takePendingToolResultTransforms(
        conversationID: UUID
    ) -> [String: PendingToolResultTransformRecord] {
        let records = pendingToolResultTransformRecordsByConversationID[conversationID] ?? [:]
        pendingToolResultTransformRecordsByConversationID[conversationID] = [:]
        return records
    }

    func recordProjectionApplyMetrics(
        metrics: ConversationProjection.ProjectionMetrics,
        projectedFrontierEventID: Int,
        currentFrontierEventID: Int,
        latencyMs: Int? = nil
    ) {
        causalityRejectedSummaryCount += metrics.causalityRejectedSummaryCount
        overlapConflictResolvedCount += metrics.overlapConflictResolvedCount
        decodeRejectedSummaryCount += metrics.decodeRejectedSummaryCount
        invalidStructuralSummaryCount += metrics.invalidStructuralSummaryCount
        unsuccessfulSummarySkippedCount += metrics.unsuccessfulSummarySkippedCount
        deduplicatedSummaryEventCount += metrics.deduplicatedSummaryEventCount
        if projectedFrontierEventID < currentFrontierEventID {
            staleProjectionDropCount += 1
        }
        if let latencyMs {
            projectionApplyLatencyMs.append(latencyMs)
            if projectionApplyLatencyMs.count > 512 {
                projectionApplyLatencyMs.removeFirst(projectionApplyLatencyMs.count - 512)
            }
        }
    }

    func projectionHardeningMetrics() -> ProjectionHardeningMetrics {
        let sorted = projectionApplyLatencyMs.sorted()
        func percentile(_ p: Double) -> Int {
            guard !sorted.isEmpty else { return 0 }
            let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
            return sorted[idx]
        }
        return ProjectionHardeningMetrics(
            staleProjectionDropCount: staleProjectionDropCount,
            causalityRejectedSummaryCount: causalityRejectedSummaryCount,
            overlapConflictResolvedCount: overlapConflictResolvedCount,
            decodeRejectedSummaryCount: decodeRejectedSummaryCount,
            invalidStructuralSummaryCount: invalidStructuralSummaryCount,
            unsuccessfulSummarySkippedCount: unsuccessfulSummarySkippedCount,
            deduplicatedSummaryEventCount: deduplicatedSummaryEventCount,
            projectionApplyLatencyMsP50: percentile(0.50),
            projectionApplyLatencyMsP95: percentile(0.95)
        )
    }

    private func invalidateMemorySnapshotIfStoreVersionDrift(
        conversationID: UUID,
        events: [CachedConversationEvent],
        frontierEventID: Int,
        currentMemoryStoreVersion: Int?
    ) async {
        guard let currentMemoryStoreVersion else { return }
        guard let latest = SuiteCheckpointSupport.latestValidMemoryInjectionSnapshot(
            events: events,
            frontierEventID: frontierEventID
        ) else { return }
        if latest.wire.memoryStoreVersion == currentMemoryStoreVersion {
            return
        }
        do {
            try await deps.persistenceDomain.routingAppendCheckpointInvalidationAsync(
                conversationID: conversationID,
                kinds: [HarnessCheckpointInvalidationKind.memoryInjectionSnapshot]
            )
            await topics.publishCheckpointInvalidationOnTopic(
                conversationID: conversationID,
                invalidatedKinds: [HarnessCheckpointInvalidationKind.memoryInjectionSnapshot]
            )
        } catch {
            deps.logger?.warning("[ContextProjectionService] memory snapshot auto-invalidation failed: \(error)")
        }
    }

    private func withCompactionCriticalSectionIfNeeded<T>(
        conversationID: UUID,
        phase: ContextTransformInvocationPhase,
        persistCompactionCheckpoint: Bool,
        onLockHeld: @autoclosure () -> T,
        operation: (_ lockHeldByCaller: Bool) async -> T
    ) async -> T {
        let requiresLock: Bool
        switch phase {
        case .initial:
            requiresLock = persistCompactionCheckpoint
        case .continuation:
            requiresLock = false
        }
        guard requiresLock else {
            return await operation(false)
        }
        let acquired = await deps.compactionCoordinator.tryAcquire(for: conversationID)
        guard acquired else {
            return onLockHeld()
        }
        let result = await operation(true)
        await deps.compactionCoordinator.release(for: conversationID)
        return result
    }

    private func persistFrozenMemoryTier1IfNeeded(
        conversationID: UUID,
        conversation: ModelConversation,
        workspaceSectionContent: String?,
        tier1MemorySectionContent: String?,
        memorySnapshotGeneration: Int?
    ) async {
        guard ConversationMetadataFrozenMemoryTier1.frozenSlice(from: conversation.metadata) == nil else {
            return
        }
        guard let memorySnapshotGeneration else { return }
        let workspace = workspaceSectionContent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tier1 = tier1MemorySectionContent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !workspace.isEmpty || !tier1.isEmpty else { return }
        guard var updated = await deps.persistenceDomain.modelConversation(id: conversationID) else { return }
        updated.metadata = ConversationMetadataFrozenMemoryTier1.mergingFrozenMemoryTier1(
            workspaceInstructionSection: workspace,
            tier1Content: tier1,
            snapshotGeneration: memorySnapshotGeneration,
            into: updated.metadata
        )
        updated.updatedAt = Date()
        await deps.persistenceDomain.replaceConversationInRegistry(updated)
        if let metadata = updated.metadata {
            try? await deps.persistenceDomain.persistConversationMetadataToCache(
                conversationID: conversationID,
                metadata: metadata
            )
        }
    }

    private func clearFrozenMemoryTier1ForBreakEvent(
        conversationID: UUID,
        reason: CacheBreakEventReason
    ) async {
        guard var updated = await deps.persistenceDomain.modelConversation(id: conversationID) else { return }
        guard ConversationMetadataFrozenMemoryTier1.frozenSlice(from: updated.metadata) != nil else { return }
        updated.metadata = ConversationMetadataFrozenMemoryTier1.clearingFrozenMemoryTier1(from: updated.metadata)
        updated.updatedAt = Date()
        await deps.persistenceDomain.replaceConversationInRegistry(updated)
        if let metadata = updated.metadata {
            try? await deps.persistenceDomain.persistConversationMetadataToCache(
                conversationID: conversationID,
                metadata: metadata
            )
        }
        deps.logger?.info(
            "[ContextProjectionService] cache-breaking event \(reason.rawValue) cleared frozen memory tier1 for \(conversationID)"
        )
    }

    private func persistFrozenSkillsIndexIfNeeded(
        conversationID: UUID,
        conversation: ModelConversation,
        frozenSkillsIndexXML: String?
    ) async {
        guard let frozenSkillsIndexXML,
              ConversationMetadataFrozenSkillsIndex.frozenSkillsIndexXML(from: conversation.metadata) == nil else {
            return
        }
        guard var updated = await deps.persistenceDomain.modelConversation(id: conversationID) else { return }
        updated.metadata = ConversationMetadataFrozenSkillsIndex.mergingFrozenSkillsIndex(
            xml: frozenSkillsIndexXML,
            into: updated.metadata
        )
        updated.updatedAt = Date()
        await deps.persistenceDomain.replaceConversationInRegistry(updated)
        if let metadata = updated.metadata {
            try? await deps.persistenceDomain.persistConversationMetadataToCache(
                conversationID: conversationID,
                metadata: metadata
            )
        }
    }
}
