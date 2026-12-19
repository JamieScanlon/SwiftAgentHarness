//
//  Typed async forwards on ``ConversationPersistenceDomain`` — callers must not extract
//  ``ConversationManager`` or ``HarnessSessionPersistence`` across isolation boundaries.
//

import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftData

extension ConversationPersistenceDomain {

    // MARK: - Registry

    func modelConversation(id: UUID) -> ModelConversation? {
        stack.conversationManager.modelConversation(id: id)
    }

    func ensureProviderSessionID(conversationID: UUID) -> UUID? {
        stack.conversationManager.ensureProviderSessionID(conversationID: conversationID)
    }

    @discardableResult
    func recordCacheTouch(conversationID: UUID, touch: CacheTouch) -> CacheTouch? {
        stack.conversationManager.recordCacheTouch(conversationID: conversationID, touch: touch)
    }

    func listConversationInfo() -> [ModelConversation] {
        stack.conversationManager.listConversationInfo()
    }

    func listConversationMetadata(visibility: ConversationCatalogVisibilityFilter = .catalogVisible) -> [ConversationMetadata] {
        stack.conversationManager.listConversationMetadata(visibility: visibility)
    }

    func mostRecentConversation() -> ModelConversation? {
        stack.conversationManager.mostRecentConversation()
    }

    var harnessSessionPersistence: any HarnessSessionPersistence {
        stack.harnessSessionPersistence
    }

    func readAttachmentBytes(
        attachmentID: UUID,
        conversationID: UUID
    ) throws -> (ConversationAttachmentDescriptor, Data) {
        guard let conversation = modelConversation(id: conversationID) else {
            throw ConversationAttachmentBlobAccessError.attachmentNotFoundInConversation(attachmentID: attachmentID)
        }
        let descriptor = try ConversationAttachmentBlobAccess.resolve(
            attachmentID: attachmentID,
            catalog: conversation.attachmentsCatalog
        )
        let data = try ConversationAttachmentBlobAccess.loadBytes(
            descriptor: descriptor,
            conversationID: conversationID,
            harness: harnessSessionPersistence
        )
        return (descriptor, data)
    }

    func firstConversation(excluding conversationID: UUID) -> ModelConversation? {
        stack.conversationManager.firstConversation(excluding: conversationID)
    }

    func replaceConversationInRegistry(
        _ conversation: ModelConversation,
        transcript: RegistryTranscriptPolicy = .concurrentUnion
    ) {
        stack.conversationManager.replaceConversationInRegistry(conversation, transcript: transcript)
    }

    /// Changes the registry's current copy of a conversation in one step, and returns the result. Reading a copy,
    /// awaiting, and replacing the conversation with it instead undoes whatever was written in between.
    @discardableResult
    func mutateConversationInRegistry(
        conversationID: UUID,
        _ change: @Sendable (inout ModelConversation) -> Void
    ) -> ModelConversation? {
        guard var conversation = modelConversation(id: conversationID) else { return nil }
        change(&conversation)
        replaceConversationInRegistry(conversation)
        return modelConversation(id: conversationID)
    }

    /// Changes a conversation's metadata in one step and saves it, unless `condition` turns the current metadata down.
    @discardableResult
    func mutateConversationMetadata(
        conversationID: UUID,
        if condition: @Sendable (JSON?) -> Bool = { _ in true },
        _ change: @Sendable (JSON?) -> JSON?
    ) throws -> Bool {
        guard let current = modelConversation(id: conversationID), condition(current.metadata) else { return false }
        let metadata = change(current.metadata)
        mutateConversationInRegistry(conversationID: conversationID) {
            $0.metadata = metadata
            $0.updatedAt = Date()
        }
        if let metadata { try persistConversationMetadataToCache(conversationID: conversationID, metadata: metadata) }
        return true
    }

    /// Takes a run's changes from `copy`: its messages, turns, run state and activity dates. Every other field keeps
    /// the registry's value, since it may have been written after `copy` was read.
    @discardableResult
    func applyRunChanges(from copy: ModelConversation) -> ModelConversation? {
        mutateConversationInRegistry(conversationID: copy.id) { latest in
            latest.messages = copy.messages
            latest.turns = copy.turns
            latest.state = copy.state
            latest.showError = copy.showError
            latest.errorMessage = copy.errorMessage
            latest.agenticPhase = copy.agenticPhase
            latest.llmRequestPhase = copy.llmRequestPhase
            latest.resourceRunStatus = copy.resourceRunStatus
            latest.currentRunID = copy.currentRunID
            latest.lastActiveAt = [latest.lastActiveAt, copy.lastActiveAt].compactMap { $0 }.max()
            latest.updatedAt = max(latest.updatedAt, copy.updatedAt)
        }
    }

    /// Saves the metadata the registry holds now.
    func persistCurrentConversationMetadata(conversationID: UUID) {
        guard let metadata = modelConversation(id: conversationID)?.metadata else { return }
        try? persistConversationMetadataToCache(conversationID: conversationID, metadata: metadata)
    }

    func reloadRegistryTranscriptFromActiveTip(conversationID: UUID) {
        stack.conversationManager.reloadRegistryTranscriptFromActiveTip(conversationID: conversationID)
    }

    func applyRegistryTranscriptTruncation(_ conversation: ModelConversation) {
        stack.conversationManager.applyRegistryTranscriptTruncation(conversation)
    }

    public func resetConversationsFromCatalog(availableModels: [Model]) throws {
        try stack.conversationManager.resetConversationsFromCatalog(availableModels: availableModels)
    }

    public func refreshTranscriptIntegrityFromMaintenance(report: SessionTranscriptIntegrityReport) throws {
        try stack.conversationManager.refreshTranscriptIntegrityFromMaintenance(report: report)
    }

    func budgetLedgerHydrationSeeds() -> [BudgetLedgerHydrationSeed] {
        stack.conversationManager.budgetLedgerHydrationSeeds()
    }

    func evictRegistryForTesting() {
        stack.conversationManager.evictRegistryForTesting()
    }

    var conversations: [ModelConversation] {
        stack.conversationManager.conversations
    }

    // MARK: - Projection / reads

    func projectedMessagesForUI(conversation: ModelConversation) -> [Message] {
        stack.conversationManager.projectedMessagesForUI(conversation: conversation)
    }

    func transcriptBaseMessages(for conversation: ModelConversation) -> [Message] {
        stack.conversationManager.transcriptBaseMessages(for: conversation)
    }

    func projectUIMessagesWithMetrics(
        conversationID: UUID,
        baseMessages: [Message]
    ) -> (messages: [Message], metrics: ConversationProjection.ProjectionMetrics, frontierEventID: Int) {
        stack.conversationManager.projectUIMessagesWithMetrics(
            conversationID: conversationID,
            baseMessages: baseMessages
        )
    }

    func readConversationWithDerived(
        conversationID: UUID,
        projectedConversation: ModelConversation
    ) -> ConversationReadWithDerivedResponse? {
        stack.conversationManager.readConversationWithDerived(
            conversationID: conversationID,
            projectedConversation: projectedConversation
        )
    }

    func projectConversation(
        conversationID: UUID,
        request: ConversationProjectRequest
    ) throws -> ConversationProjectResponse {
        stack.conversationManager.projectConversation(conversationID: conversationID, request: request)
    }

    func projectedRunsForAPI(
        conversationID: UUID,
        activeRuntimeRunID: UUID?,
        activeRuntimeConversationID: UUID?,
        filter: ConversationRunListFilter,
        includeProjectionDetail: Bool = false
    ) -> ConversationRunListResponse {
        stack.conversationManager.projectedRunsForAPI(
            conversationID: conversationID,
            activeRuntimeRunID: activeRuntimeRunID,
            activeRuntimeConversationID: activeRuntimeConversationID,
            filter: filter,
            includeProjectionDetail: includeProjectionDetail
        )
    }

    func projectedRunForAPI(
        conversationID: UUID,
        runID: UUID,
        activeRuntimeRunID: UUID?,
        activeRuntimeConversationID: UUID?,
        includeProjectionDetail: Bool = false
    ) -> ConversationRunInfo? {
        stack.conversationManager.projectedRunForAPI(
            conversationID: conversationID,
            runID: runID,
            activeRuntimeRunID: activeRuntimeRunID,
            activeRuntimeConversationID: activeRuntimeConversationID,
            includeProjectionDetail: includeProjectionDetail
        )
    }

    // MARK: - Journal / events

    func loadConversationEventsWithFrontier(conversationID: UUID) -> ([CachedConversationEvent], Int) {
        stack.conversationManager.loadConversationEventsWithFrontier(conversationID: conversationID)
    }

    func latestConversationEventID(conversationID: UUID) -> Int {
        stack.conversationManager.latestConversationEventID(conversationID: conversationID)
    }

    func latestRawTailMessageID(conversationID: UUID) -> UUID? {
        stack.conversationManager.latestRawTailMessageID(conversationID: conversationID)
    }

    func eventIDForMessage(conversationID: UUID, messageID: UUID?) -> Int? {
        stack.conversationManager.eventIDForMessage(conversationID: conversationID, messageID: messageID)
    }

    func messagesNeedingTranscriptMessageAppendedJournal(
        conversationID: UUID,
        messages: [Message]
    ) throws -> [Message] {
        try stack.conversationManager.messagesNeedingTranscriptMessageAppendedJournal(
            conversationID: conversationID,
            messages: messages
        )
    }

    // MARK: - Persistence mutations

    func persistConversationResourceFields(
        _ conversation: ModelConversation,
        streamingRunIDOverride: UUID?
    ) throws {
        try stack.conversationManager.persistConversationResourceFields(
            conversation,
            streamingRunIDOverride: streamingRunIDOverride
        )
    }

    func persistConversationMetadataToCache(conversationID: UUID, metadata: JSON) throws {
        try stack.conversationManager.persistConversationMetadataToCache(
            conversationID: conversationID,
            metadata: metadata
        )
    }

    func appendAgentAttachment(conversationID: UUID, blobId: String, name: String, mimeType: String?, byteSize: Int64) throws {
        try stack.conversationManager.appendAgentAttachment(
            conversationID: conversationID, blobId: blobId, name: name, mimeType: mimeType, byteSize: byteSize
        )
    }

    func persistBudgetSnapshot(conversationID: UUID, snapshot: ConversationBudgetSnapshot) throws {
        try stack.conversationManager.persistBudgetSnapshot(conversationID: conversationID, snapshot: snapshot)
    }

    func syncConversationTurnsInCache(
        conversationID: UUID,
        interactionMode: InteractionMode,
        preferredTurns: [ConversationTurn]? = nil
    ) throws {
        try stack.conversationManager.syncConversationTurnsInCache(
            conversationID: conversationID,
            interactionMode: interactionMode,
            preferredTurns: preferredTurns
        )
    }

    func syncConversationCatalogStateToSessionBackend(conversation: ModelConversation) throws {
        try stack.conversationManager.syncConversationCatalogStateToSessionBackend(conversation: conversation)
    }

    func updateConversationMetadata(
        conversationID: UUID,
        topic: String?,
        description: String?,
        metadata: JSON? = nil,
        interactionMode: InteractionMode? = nil,
        modeProfileID: String? = nil,
        skipControlPlaneRevisionBump: Bool = false,
        allowHarnessMetadataKeys: Bool = false
    ) throws -> Bool {
        try stack.conversationManager.updateConversationMetadata(
            conversationID: conversationID,
            topic: topic,
            description: description,
            metadata: metadata,
            interactionMode: interactionMode,
            modeProfileID: modeProfileID,
            skipControlPlaneRevisionBump: skipControlPlaneRevisionBump,
            allowHarnessMetadataKeys: allowHarnessMetadataKeys
        )
    }

    func updateConversationLifecycle(
        conversationID: UUID,
        lifecycle: ConversationLifecycleState
    ) throws {
        try stack.conversationManager.updateConversationLifecycle(
            conversationID: conversationID,
            lifecycle: lifecycle
        )
    }

    func readPlanMarkdown(for conversationID: UUID) throws -> String {
        try stack.conversationManager.readPlanMarkdown(for: conversationID)
    }

    func createConversation(
        with model: Model,
        userSystemPrompt: String,
        topic: String?,
        description: String?,
        metadata: JSON?,
        interactionMode: InteractionMode,
        modeProfileID: String? = nil,
        ownerAccountID: UUID? = nil,
        workspace: WorkspaceRef? = nil,
        originTrust: TrustLevel = .userDirect,
        lineageKind: ConversationLineageKind = .root,
        origin: ConversationOrigin = .user
    ) throws -> ModelConversation {
        try stack.conversationManager.createConversation(
            with: model,
            userSystemPrompt: userSystemPrompt,
            topic: topic,
            description: description,
            metadata: metadata,
            interactionMode: interactionMode,
            modeProfileID: modeProfileID,
            ownerAccountID: ownerAccountID,
            workspace: workspace,
            originTrust: originTrust,
            lineageKind: lineageKind,
            origin: origin
        )
    }

    func runIDsRequiringDurableOrphanRepair(
        conversationID: UUID,
        activeRuntimeRunID: UUID?,
        activeRuntimeConversationID: UUID?
    ) -> [UUID] {
        stack.conversationManager.runIDsRequiringDurableOrphanRepair(
            conversationID: conversationID,
            activeRuntimeRunID: activeRuntimeRunID,
            activeRuntimeConversationID: activeRuntimeConversationID
        )
    }

    // MARK: - Harness I/O (no harness reference escapes)

    func readTranscriptEntries(
        conversationID: UUID,
        request: SessionTranscriptReadRequest
    ) throws -> [SessionTranscriptEntry] {
        try stack.conversationManager.harnessSessionPersistence.readTranscriptEntries(
            conversationID: conversationID,
            request: request
        )
    }

    func latestTranscriptSequence(conversationID: UUID) throws -> Int? {
        try stack.conversationManager.harnessSessionPersistence.latestTranscriptSequence(
            conversationID: conversationID
        )
    }

    func stampAssistantFinishReasonOnTranscript(
        conversationID: UUID,
        messageID: UUID,
        finishReason: String
    ) throws {
        let harness = stack.conversationManager.harnessSessionPersistence
        let entries = try harness.readTranscriptEntries(conversationID: conversationID, request: .full)
        guard var entry = entries.first(where: { entry in
            guard entry.type == .message || entry.type == .system else { return false }
            guard let payload = try? MessageTranscriptPayloadCodec.decode(entry.payloadJSON) else { return false }
            return payload.id == messageID
        }) else {
            throw SessionPersistenceError.transcriptPayloadInvalid(reason: "assistant entry not found for finishReason stamp")
        }
        let wire = try MessageTranscriptPayloadCodec.decode(entry.payloadJSON)
        guard let message = try SessionTranscriptMapping.messageForReplay(from: entry) else {
            throw SessionPersistenceError.transcriptPayloadInvalid(reason: "assistant message replay failed")
        }
        entry.payloadJSON = try MessageTranscriptPayloadCodec.encodePayloadJSON(
            from: message,
            transcriptRunID: wire.transcriptRunID,
            finishReason: finishReason
        )
        try updateTranscriptEntryPayload(conversationID: conversationID, entry: entry)
    }

    func updateTranscriptMessagePayload(
        conversationID: UUID,
        message: Message
    ) throws {
        let harness = stack.conversationManager.harnessSessionPersistence
        let entries = try harness.readTranscriptEntries(conversationID: conversationID, request: .full)
        guard var entry = entries.first(where: { entry in
            guard entry.type == .message || entry.type == .system else { return false }
            guard let payload = try? MessageTranscriptPayloadCodec.decode(entry.payloadJSON) else { return false }
            return payload.id == message.id
        }) else {
            throw SessionPersistenceError.transcriptPayloadInvalid(reason: "message entry not found for payload update")
        }
        let wire = try MessageTranscriptPayloadCodec.decode(entry.payloadJSON)
        entry.payloadJSON = try MessageTranscriptPayloadCodec.encodePayloadJSON(
            from: message,
            transcriptRunID: wire.transcriptRunID,
            finishReason: wire.finishReason
        )
        try updateTranscriptEntryPayload(conversationID: conversationID, entry: entry)
    }

    private func updateTranscriptEntryPayload(conversationID: UUID, entry: SessionTranscriptEntry) throws {
        let harness = stack.conversationManager.harnessSessionPersistence
        switch harness {
        case let local as LocalHarnessSessionPersistence:
            try local.updateTranscriptEntryPayload(conversationID: conversationID, entry: entry)
        case let inMemory as InMemoryHarnessSessionPersistence:
            try inMemory.updateTranscriptEntryPayload(conversationID: conversationID, entry: entry)
        default:
            return
        }
    }

    func conversationEventsWithFrontier(conversationID: UUID) -> ([CachedConversationEvent], Int) {
        stack.conversationManager.loadConversationEventsWithFrontier(conversationID: conversationID)
    }

    func activeTranscriptMessages(conversationID: UUID) throws -> [Message] {
        try ConversationTranscriptLineage.activeMessages(
            conversationID: conversationID,
            harness: stack.conversationManager.harnessSessionPersistence
        )
    }

    func recordExecDenialHygieneSideEffects(
        conversationID: UUID,
        coveredMessageIDs: [UUID],
        trimmedToolCallIDs: [String],
        logger: Logger?
    ) throws {
        persistToolResultTrimCheckpointIfNeeded(
            conversationID: conversationID,
            coveredMessageIDs: coveredMessageIDs,
            trimmedToolCallIDs: trimmedToolCallIDs,
            logger: logger
        )
        try stack.appendCheckpointInvalidation(
            conversationID: conversationID,
            kinds: [
                HarnessCheckpointInvalidationKind.contextCompaction,
                HarnessCheckpointInvalidationKind.toolResultTrim,
            ]
        )
    }

    func hydrateBlobImages(in messages: [Message], conversationID: UUID) -> [Message] {
        SessionBlobMessageHydration.hydrateBlobImages(
            in: messages,
            harness: stack.conversationManager.harnessSessionPersistence,
            conversationID: conversationID
        )
    }

    func dedupeCheckAndSet(key: String, ttlSeconds: Int) throws -> Bool {
        try stack.conversationManager.harnessSessionPersistence.dedupeCheckAndSet(key: key, ttlSeconds: ttlSeconds)
    }

    func dedupePeek(key: String) throws -> Bool {
        try stack.conversationManager.harnessSessionPersistence.dedupePeek(key: key)
    }

    func appendTaskRun(jobId: String, payload: Data, idempotencyKey: String?) throws -> UUID {
        try stack.conversationManager.sessionBackend.appendTaskRun(jobId: jobId, payload: payload, idempotencyKey: idempotencyKey)
    }

    func latestUndeliveredTaskRun(jobId: String) throws -> SessionHarnessTaskRunRecord? {
        try stack.conversationManager.sessionBackend.latestUndeliveredTaskRun(jobId: jobId)
    }

    func markTaskRunDelivered(runId: UUID) throws {
        try stack.conversationManager.sessionBackend.markTaskRunDelivered(runId: runId)
    }

    func resolveConversationByTitle(_ title: String) throws -> UUID? {
        try stack.conversationManager.sessionBackend.resolveSessionByTitle(
            title,
            lifecycleState: ConversationLifecycleState.active.rawValue
        )
    }

    func stampTriggerHostConversation(
        conversationID: UUID,
        trigger: HarnessTrigger,
        sessionKey: String
    ) throws {
        try stack.conversationManager.stampTriggerHostConversation(
            conversationID: conversationID,
            trigger: trigger,
            sessionKey: sessionKey
        )
    }

    func softDeleteConversation(conversationID: UUID) throws {
        try stack.conversationManager.softDeleteConversation(conversationID: conversationID)
    }

    func deleteConversation(conversationID: UUID) throws {
        try stack.conversationManager.deleteConversation(conversationID: conversationID)
    }

    func copyConversation(from sourceConversationID: UUID, to model: Model, systemPrompt: String) throws -> ModelConversation {
        try stack.conversationManager.copyConversation(
            from: sourceConversationID,
            to: model,
            systemPrompt: systemPrompt
        )
    }

    func latestCheckpointResponse(
        conversationID: UUID,
        compactionConfig: ContextCompactionConfiguration,
        harnessCheckpointKind: String? = nil
    ) -> LatestCheckpointResponse? {
        stack.conversationManager.latestCheckpointResponse(
            conversationID: conversationID,
            compactionConfig: compactionConfig,
            harnessCheckpointKind: harnessCheckpointKind
        )
    }

    func persistSplitSelectingNewThread(
        sourceConversation: ModelConversation,
        atUserMessageID messageID: UUID,
        childLineageKind: ConversationLineageKind = .branch
    ) throws -> (newConversationID: UUID, anchorNewUserMessageID: UUID, newConversation: ModelConversation) {
        try stack.conversationManager.persistSplitSelectingNewThread(
            sourceConversation: sourceConversation,
            atUserMessageID: messageID,
            childLineageKind: childLineageKind
        )
    }

    func devices() throws -> [DeviceRecord] {
        try stack.conversationManager.harnessSessionPersistence.devices()
    }

    func saveDevice(_ device: DeviceRecord) throws {
        try stack.conversationManager.harnessSessionPersistence.saveDevice(device)
    }

    func deviceSessions() throws -> [DeviceSessionRecord] {
        try stack.conversationManager.harnessSessionPersistence.deviceSessions()
    }

    func saveDeviceSession(_ session: DeviceSessionRecord) throws {
        try stack.conversationManager.harnessSessionPersistence.saveDeviceSession(session)
    }

    func deviceCapabilities() throws -> [DeviceCapabilitiesRecord] {
        try stack.conversationManager.harnessSessionPersistence.deviceCapabilities()
    }

    func saveDeviceCapabilities(_ capabilities: DeviceCapabilitiesRecord) throws {
        try stack.conversationManager.harnessSessionPersistence.saveDeviceCapabilities(capabilities)
    }

    func deviceCallRecords() throws -> [DeviceCallRecord] {
        try stack.conversationManager.harnessSessionPersistence.deviceCallRecords()
    }

    func saveDeviceCallRecord(_ record: DeviceCallRecord) throws {
        try stack.conversationManager.harnessSessionPersistence.saveDeviceCallRecord(record)
    }

    func deleteDeviceCallRecord(_ callId: String) throws {
        try stack.conversationManager.harnessSessionPersistence.deleteDeviceCallRecord(callId)
    }

    func deviceInstructions(key: String) throws -> DeviceInstructionRecord? {
        try stack.conversationManager.harnessSessionPersistence.deviceInstructions(key: key)
    }

    func saveDeviceInstructions(_ record: DeviceInstructionRecord) throws {
        try stack.conversationManager.harnessSessionPersistence.saveDeviceInstructions(record)
    }

    func projectLocations() throws -> [ProjectLocationRecord] {
        try stack.conversationManager.harnessSessionPersistence.projectLocations()
    }

    func assignProject(projectID: String?, deviceID: String, root: String) throws -> ProjectsService.Assignment {
        try stack.conversationManager.assignProject(projectID: projectID, deviceID: deviceID, root: root)
    }

    func bumpControlPlaneRevision(conversationID: UUID) throws {
        try stack.conversationManager.bumpControlPlaneRevision(conversationID: conversationID)
    }

    func updateConversationModelAndUserPrompt(
        conversationID: UUID,
        model: Model?,
        userSystemPrompt: String?,
        skipControlPlaneRevisionBump: Bool = false
    ) throws -> ModelConversation {
        try stack.conversationManager.updateConversationModelAndUserPrompt(
            conversationID: conversationID,
            model: model,
            userSystemPrompt: userSystemPrompt,
            skipControlPlaneRevisionBump: skipControlPlaneRevisionBump
        )
    }

    func updateConversationThinkingConfig(
        conversationID: UUID,
        thinkingConfig: ThinkingConfig?,
        skipControlPlaneRevisionBump: Bool = false
    ) throws {
        try stack.conversationManager.updateConversationThinkingConfig(
            conversationID: conversationID,
            thinkingConfig: thinkingConfig,
            skipControlPlaneRevisionBump: skipControlPlaneRevisionBump
        )
    }

    func updateConversationRolePatches(
        conversationID: UUID,
        roles: [ModelRole: RoleBindingPatch],
        skipControlPlaneRevisionBump: Bool = false
    ) throws {
        try stack.conversationManager.updateConversationRolePatches(
            conversationID: conversationID,
            roles: roles,
            skipControlPlaneRevisionBump: skipControlPlaneRevisionBump
        )
    }

    @discardableResult
    func recordWorkspace(
        conversationID: UUID,
        workspace: WorkspaceRef,
        initiatedBy: String
    ) throws -> ModelConversation {
        try stack.recordWorkspace(conversationID: conversationID, workspace: workspace, initiatedBy: initiatedBy)
    }

    /// The conversation's workspace with its project id filled in.
    ///
    /// Only the device that holds a workspace can say which project it is, so one on a device that is away keeps no id
    /// for now and is asked about again next time.
    func attachedWorkspace(conversationID: UUID) async throws -> WorkspaceRef? {
        let workspace = stack.conversationManager.modelConversation(id: conversationID)?.workspace
        var checkout: DeviceCheckout?
        if let workspace, !workspace.isOnGateway, workspace.projectId == nil {
            checkout = await deviceWorkspaces.value?.checkout(of: workspace)
        }
        return try stack.conversationManager.ensureWorkspaceAttached(conversationID: conversationID, checkout: checkout)
    }

    func resolveGatewayWorkspaceRoot(conversationID: UUID, policy: HarnessWorkspacePolicy) throws -> String {
        try stack.resolveGatewayWorkspaceRoot(conversationID: conversationID, policy: policy)
    }

    func createIsolatedSubAgent(
        parentConversationID: UUID,
        selectedModel: Model,
        userSystemPrompt: String,
        topic: String? = nil,
        description: String? = nil,
        metadata: JSON? = nil,
        interactionMode: InteractionMode,
        modeProfileID: String? = nil
    ) throws -> ModelConversation {
        try stack.conversationManager.createIsolatedSubAgent(
            parentConversationID: parentConversationID,
            selectedModel: selectedModel,
            userSystemPrompt: userSystemPrompt,
            topic: topic,
            description: description,
            metadata: metadata,
            interactionMode: interactionMode,
            modeProfileID: modeProfileID
        )
    }

    func listEngineArtifactKeys(conversationID: UUID) throws -> [String] {
        try stack.conversationManager.harnessSessionPersistence.listEngineArtifactKeys(conversationID: conversationID)
    }

    func getEngineArtifact(conversationID: UUID, key: String) throws -> Data? {
        try stack.conversationManager.harnessSessionPersistence.getEngineArtifact(conversationID: conversationID, key: key)
    }

    func putEngineArtifact(conversationID: UUID, key: String, data: Data) throws {
        try stack.conversationManager.harnessSessionPersistence.putEngineArtifact(
            conversationID: conversationID,
            key: key,
            data: data
        )
    }

    func evictEngineArtifacts(conversationID: UUID, key: String?) throws {
        try stack.conversationManager.harnessSessionPersistence.evictEngineArtifacts(
            conversationID: conversationID,
            key: key
        )
    }

    func catalogConversation(id: UUID) throws -> SessionCatalogRecord? {
        try stack.conversationManager.sessionBackend.catalogConversation(id: id)
    }

    func sessionTreeTranscriptEntries(conversationID: UUID) throws -> [SessionTranscriptEntry] {
        try ConversationTranscriptLineage.activeLineageEntriesWithRestartMarkers(
            conversationID: conversationID,
            harness: stack.conversationManager.harnessSessionPersistence
        )
    }
}
