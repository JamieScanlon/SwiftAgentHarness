//
//  composition-root persistence handle: owns ``ConversationPersistenceStack`` end-to-end.
//  Implemented as an **`actor`** so registry, harness I/O, and journal routing share one serialization point.
//

import Foundation
import Logging
import SwiftAgentKit
import SwiftData

public actor ConversationPersistenceDomain {
    let stack: ConversationPersistenceStack
    nonisolated let deviceWorkspaces = LateBound<DeviceWorkspaces>()
    /// The folder that holds the catalog, for state that has to outlive a restart together with it. `nil` when the
    /// catalog is in memory.
    nonisolated let stateDirectory: URL?

    init(stack: ConversationPersistenceStack) {
        self.stack = stack
        self.stateDirectory = (stack.harnessSessionPersistence as? LocalHarnessSessionPersistence)?.harnessStoreRoot
    }

    public static func makeProduction(
        logger: Logger?,
        dataStoreURL: URL?,
        allowsSwiftDataSave: Bool
    ) -> ConversationPersistenceDomain {
        ConversationPersistenceDomain(
            stack: ConversationPersistenceStack.makeProduction(
                logger: logger,
                dataStoreURL: dataStoreURL,
                allowsSwiftDataSave: allowsSwiftDataSave
            )
        )
    }

    static func makeForTesting(
        container: ModelContainer,
        logger: Logger?,
        derivedEventStore: (any DerivedEventStore)? = nil,
        harnessSessionPersistenceOverride: (any HarnessSessionPersistence)? = nil
    ) -> ConversationPersistenceDomain {
        ConversationPersistenceDomain(
            stack: ConversationPersistenceStack.makeForTesting(
                container: container,
                logger: logger,
                derivedEventStore: derivedEventStore,
                harnessSessionPersistenceOverride: harnessSessionPersistenceOverride
            )
        )
    }

    func applyContextAssemblyPersistence(
        result: ContextEngineAssembleResult,
        assembleRequest: ContextEngineAssembleRequest,
        logger: Logger?,
        scope: ContextAssemblyDerivedCheckpointScope,
        persistMemoryAndFlushCheckpoints: Bool
    ) -> ContextAssemblyPersistenceSideEffects {
        ContextAssemblyPersistenceApplicator.apply(
            result: result,
            assembleRequest: assembleRequest,
            persistence: stack,
            logger: logger,
            scope: scope,
            persistMemoryAndFlushCheckpoints: persistMemoryAndFlushCheckpoints
        )
    }

    /// Appends a prompt series' pins and updates to the history as rendered.
    func storeSeriesMessages(_ messages: [Message], conversationID: UUID, runID: UUID?, logger: Logger?) {
        for message in messages {
            do {
                _ = try stack.saveMessage(
                    message, for: conversationID, resourceManager: nil, logger: logger, transcriptRunID: runID
                )
            } catch {
                logger?.warning("[PromptSeries] could not store \(PromptSeriesPinMessage.isPin(message) ? "pin" : "update"): \(error)")
            }
        }
    }

    func persistSystemPromptAssemblyCheckpointIfNeeded(
        conversationID: UUID,
        fingerprint: String,
        assembledPromptDigest: String? = nil
    ) throws {
        try ContextCheckpointWriter.persistSystemPromptAssemblyCheckpointIfNeeded(
            conversationID: conversationID,
            fingerprint: fingerprint,
            assembledPromptDigest: assembledPromptDigest,
            persistence: stack
        )
    }

    func persistToolResultTrimCheckpointIfNeeded(
        conversationID: UUID,
        coveredMessageIDs: [UUID],
        trimmedToolCallIDs: [String],
        logger: Logger?
    ) {
        ContextCheckpointWriter.persistToolResultTrimCheckpointIfNeeded(
            conversationID: conversationID,
            coveredMessageIDs: coveredMessageIDs,
            trimmedToolCallIDs: trimmedToolCallIDs,
            persistence: stack,
            logger: logger
        )
    }

    func applyBackgroundCompactionIfEligible(conversationID: UUID) {
        stack.applyBackgroundCompactionIfEligible(conversationID: conversationID)
    }

    func makeContextEngineAssembleRequest(
        messages: [Message],
        conversation: ModelConversation,
        phase: ContextTransformInvocationPhase,
        gatingOverride: ContextCompactionGatingOptions?,
        compactionCustomInstructionsOverride: String?,
        enableContextTransform: Bool,
        persistCompactionCheckpoint: Bool,
        allowProactiveCompactionTriggers: Bool,
        compactionLockAlreadyHeldByCaller: Bool,
        projectionPolicy: ContextEngineProjectionPolicyInput?,
        lastContextLimitTokens: Int?,
        lastPromptTokens: Int?,
        lastModelRequestAtByConversationID: [UUID: Date],
        lastContextCompactionLLMDateByConversationID: [UUID: Date],
        conversationTransformConfiguration: ConversationTransformConfiguration,
        workspacePolicy: HarnessWorkspacePolicy = .default
    ) -> ContextEngineAssembleRequest {
        let (events, frontier) = stack.conversationManager.loadConversationEventsWithFrontier(conversationID: conversation.id)
        let derivedTailAtProjectionStart = events
            .filter { $0.journalStreamRaw == ConversationJournalStream.derived.rawValue }
            .map(\.streamSequence)
            .max() ?? 0
        let preCompactionMemoryFlushPolicy = ContextCompactionPolicy.resolvedPreCompactionMemoryFlushPolicy(
            config: conversationTransformConfiguration.contextCompaction
        )
        return ContextEngineAssembleRequest(
            messages: messages,
            conversation: conversation,
            phase: phase,
            gatingOverride: gatingOverride,
            compactionCustomInstructionsOverride: compactionCustomInstructionsOverride,
            enableContextTransform: enableContextTransform,
            compactionConfig: conversationTransformConfiguration.contextCompaction,
            transformMetadata: ContextAssemblyService.conversationTransformMetadata(for: conversation),
            lastContextLimitTokens: lastContextLimitTokens,
            lastPromptTokens: lastPromptTokens,
            events: events,
            eventLogFrontier: frontier,
            lastModelRequestAtByConversationID: lastModelRequestAtByConversationID,
            lastCompactionLLMDateByConversationID: lastContextCompactionLLMDateByConversationID,
            persistCompactionCheckpoint: persistCompactionCheckpoint,
            allowProactiveCompactionTriggers: allowProactiveCompactionTriggers,
            compactionLockAlreadyHeldByCaller: compactionLockAlreadyHeldByCaller,
            derivedTailAtProjectionStart: derivedTailAtProjectionStart,
            projectionPolicy: projectionPolicy,
            preCompactionMemoryFlushPolicy: preCompactionMemoryFlushPolicy,
            workspacePolicy: workspacePolicy
        )
    }

    // MARK: - Routing aliases (orchestrator persistence)

    func routingSaveMessage(
        _ message: Message,
        for conversationID: UUID,
        resourceManager: ResourceManager?,
        logger: Logger?,
        expectedPreviousTailHarnessMessageID: UUID?,
        transcriptRunID: UUID?,
        transcriptMetadata: TranscriptEntryMetadata? = nil
    ) throws -> Message {
        try stack.routingSaveMessage(
            message,
            for: conversationID,
            resourceManager: resourceManager,
            logger: logger,
            expectedPreviousTailHarnessMessageID: expectedPreviousTailHarnessMessageID,
            transcriptRunID: transcriptRunID,
            transcriptMetadata: transcriptMetadata
        )
    }

    func routingAppendMessageJournalEntries(
        conversationID: UUID,
        messages: [Message],
        expectedLastMessageId: UUID? = nil
    ) throws {
        try stack.routingAppendMessageJournalEntries(
            conversationID: conversationID,
            messages: messages,
            expectedLastMessageId: expectedLastMessageId
        )
    }

    func appendDeferredToolsLoadedEvent(conversationID: UUID, payload: DeferredToolsLoadedEventPayload) throws {
        try TranscriptConversationJournalWriter.appendRawJournalEntry(
            harness: stack.conversationManager.harnessSessionPersistence,
            conversationID: conversationID,
            kind: .deferredToolsLoaded,
            innerPayloadJSON: ConversationEventCodec.encode(payload),
            createdAt: Date(),
            expectedRawSequence: nil
        )
    }

    func appendCodeStoreCommittedEvent(conversationID: UUID, payload: CodeModeStoreCommittedEventPayload) throws {
        try TranscriptConversationJournalWriter.appendRawJournalEntry(
            harness: stack.conversationManager.harnessSessionPersistence,
            conversationID: conversationID,
            kind: .codeStoreCommitted,
            innerPayloadJSON: ConversationEventCodec.encode(payload),
            createdAt: Date(),
            expectedRawSequence: nil
        )
    }

    func codeStoreCommits(conversationID: UUID) -> [CodeModeStoreCommittedEventPayload] {
        TranscriptConversationJournalWriter.loadEventsWithFrontier(
            harness: stack.conversationManager.harnessSessionPersistence,
            conversationID: conversationID
        ).0.compactMap { event in
            guard event.kind == ConversationEventKind.codeStoreCommitted.rawValue else { return nil }
            return ConversationEventCodec.decode(CodeModeStoreCommittedEventPayload.self, from: event.payloadJSON)
        }
    }

    func routingAppendInteractionModeChangedEvent(
        conversationID: UUID,
        payload: InteractionModeChangedEventPayload,
        expectedRawSequence: Int?
    ) throws {
        try stack.routingAppendInteractionModeChangedEvent(
            conversationID: conversationID,
            payload: payload,
            expectedRawSequence: expectedRawSequence
        )
    }

    func routingAppendCheckpointInvalidation(
        conversationID: UUID,
        kinds: [String],
        expectedDerivedSequence: Int? = nil
    ) throws {
        try stack.routingAppendCheckpointInvalidation(
            conversationID: conversationID,
            kinds: kinds,
            expectedDerivedSequence: expectedDerivedSequence
        )
    }

    func routingRevertConversationPreservingPrefixThroughUserMessage(
        conversationID: UUID,
        userMessageID: UUID
    ) throws -> [Message] {
        try stack.routingRevertConversationPreservingPrefixThroughUserMessage(
            conversationID: conversationID,
            userMessageID: userMessageID
        )
    }

    func routingRevertConversationPreservingPrefixThroughMessage(
        conversationID: UUID,
        messageID: UUID
    ) throws -> [Message] {
        try stack.routingRevertConversationPreservingPrefixThroughMessage(
            conversationID: conversationID,
            messageID: messageID
        )
    }

    func routingRevertActiveBranchRemovingAssistantMessage(
        conversationID: UUID,
        assistantMessageID: UUID
    ) throws -> [Message] {
        try stack.routingRevertActiveBranchRemovingAssistantMessage(
            conversationID: conversationID,
            assistantMessageID: assistantMessageID
        )
    }

    func routingPersistRunLifecycleTranscriptMarker(conversationID: UUID, payload: RunLifecycleTranscriptMarkerPayload) throws {
        try stack.routingPersistRunLifecycleTranscriptMarker(conversationID: conversationID, payload: payload)
    }

    func routingPersistToolAuditLifecycleEvent(
        conversationID: UUID,
        payload: ToolAuditLifecycleEventPayload,
        expectedDerivedSequence: Int? = nil
    ) throws {
        try stack.routingPersistToolAuditLifecycleEvent(
            conversationID: conversationID,
            payload: payload,
            expectedDerivedSequence: expectedDerivedSequence
        )
    }

    func routingPersistToolUsageSummaryEvent(
        conversationID: UUID,
        payload: ToolUsageSummaryEventPayload,
        expectedDerivedSequence: Int? = nil
    ) throws {
        try stack.routingPersistToolUsageSummaryEvent(
            conversationID: conversationID,
            payload: payload,
            expectedDerivedSequence: expectedDerivedSequence
        )
    }

    func routingAppendTurnSummaryEvent(
        conversationID: UUID,
        payloadJSON: String,
        basedOnEventID: Int?,
        coversStartEventID: Int?,
        coversEndEventID: Int?,
        createdAt: Date,
        expectedDerivedSequence: Int? = nil
    ) throws {
        try stack.routingAppendTurnSummaryEvent(
            conversationID: conversationID,
            payloadJSON: payloadJSON,
            basedOnEventID: basedOnEventID,
            coversStartEventID: coversStartEventID,
            coversEndEventID: coversEndEventID,
            createdAt: createdAt,
            expectedDerivedSequence: expectedDerivedSequence
        )
    }

    func routingAppendTurnFinalizedEvent(
        conversationID: UUID,
        payloadJSON: String,
        basedOnEventID: Int?,
        createdAt: Date,
        expectedDerivedSequence: Int? = nil
    ) throws {
        try stack.routingAppendTurnFinalizedEvent(
            conversationID: conversationID,
            payloadJSON: payloadJSON,
            basedOnEventID: basedOnEventID,
            createdAt: createdAt,
            expectedDerivedSequence: expectedDerivedSequence
        )
    }

    func routingPersistCompletionAnnounceEvent(
        conversationID: UUID,
        payload: CompletionAnnounceEventPayload,
        expectedDerivedSequence: Int? = nil
    ) throws {
        try stack.routingPersistCompletionAnnounceEvent(
            conversationID: conversationID,
            payload: payload,
            expectedDerivedSequence: expectedDerivedSequence
        )
    }

    // MARK: - Persisted queries & maintenance (orchestration peel)

    func listConversationSummaries(query: ConversationListQuery) -> PagedConversationsResponse {
        stack.conversationManager.listConversationSummaries(query: query)
    }

    /// The catalog-backed home of every conversation's pending-input queue.
    func pendingInputQueueStore() -> CatalogPendingInputQueueStore {
        CatalogPendingInputQueueStore(persistence: stack.conversationManager.harnessSessionPersistence)
    }

    private var codeModeJournals: CatalogCodeModeJournalStore {
        CatalogCodeModeJournalStore(persistence: stack.conversationManager.harnessSessionPersistence)
    }

    func codeModeJournal(conversationID: UUID, outerCallID: String) -> CodeModeJournal? {
        codeModeJournals.journal(conversationID: conversationID, outerCallID: outerCallID)
    }

    func saveCodeModeJournal(_ journal: CodeModeJournal, conversationID: UUID) throws {
        try codeModeJournals.save(journal, conversationID: conversationID)
    }

    func removeCodeModeJournal(conversationID: UUID, outerCallID: String) {
        codeModeJournals.remove(conversationID: conversationID, outerCallID: outerCallID)
    }

    func processLifetimeStore() -> CatalogProcessLifetimeStore {
        CatalogProcessLifetimeStore(persistence: stack.conversationManager.harnessSessionPersistence)
    }

    func backgroundTaskStore() -> CatalogBackgroundTaskStore {
        CatalogBackgroundTaskStore(persistence: stack.conversationManager.harnessSessionPersistence)
    }

    /// What restart recovery needs from a conversation's transcript.
    func transcriptRecoveryScan(conversationID: UUID) -> TranscriptRecoveryScan {
        let entries = (try? readTranscriptEntries(conversationID: conversationID, request: .full)) ?? []
        return TranscriptRecoveryScan(entries: entries)
    }

    func searchConversations(request: ConversationSearchRequest) -> ConversationSearchResponse {
        stack.conversationManager.searchConversations(request: request)
    }

    func runDerivedArtifactRetentionSweep(policy: DerivedArtifactRetentionPolicy) throws -> DerivedArtifactRetentionSweepResult {
        let catalogIDs = Set(
            (try? stack.conversationManager.sessionBackend.listCatalogConversations())?.map(\.id) ?? []
        )
        return try DerivedArtifactRetentionWorker(
            harness: stack.conversationManager.harnessSessionPersistence
        ).runSweep(
            policy: policy,
            knownConversationIDs: catalogIDs.isEmpty ? nil : catalogIDs
        )
    }

    func pruneDerivedArtifactsForConversation(
        conversationID: UUID,
        policy: DerivedArtifactRetentionPolicy = DerivedArtifactRetentionPolicy(
            supersededOnly: true,
            pruneOrphans: false,
            batchLimit: 1
        )
    ) throws -> DerivedArtifactRetentionSweepResult {
        try DerivedArtifactRetentionWorker(
            harness: stack.conversationManager.harnessSessionPersistence
        ).runSweep(
            policy: policy,
            knownConversationIDs: [conversationID]
        )
    }
}
