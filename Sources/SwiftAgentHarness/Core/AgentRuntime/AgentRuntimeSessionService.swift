import Combine
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitOrchestrator

/// Agent-runtime session state and streaming orchestration (Slice 3 migration).
public actor AgentRuntimeSessionService {
    typealias Configuration = HarnessRuntimeSession.Configuration

    let deps: ConversationRuntimeDependencies
    let messaging: ConversationMessagingPort
    let topics: ConversationTopicPublicationPort
    let orchestratorPort: OrchestratorSessionPort
    let selection: ConversationSelectionAccessing
    let outbound: AgentRuntimeOutboundCollaborators
    let orchestrationCore: AgentRuntimeOrchestrationCore
    var sessionState = AgentRuntimeSessionState()

    var orchestratorListenerTasks = OrchestratorListenerTasks()
    var activeListenerConversationID: UUID?

    private var turnLoopStopRequestedConversationIDs: Set<UUID> = []
    /// Why a run is being cancelled, when its canceller said; read once, when the run ends.
    private var cancellationReasonsByRunID: [UUID: String] = [:]
    private var activeTurnConfigurationsByRunID: [UUID: (conversationID: UUID, configuration: AgentRuntimeTurnConfiguration)] = [:]
    private var activeRunOrchestratorHandles: [UUID: OrchestratorHandle] = [:]
    /// Parked runs between claiming their park and their runtime starting. A cancel in that window waits here and is
    /// applied once the wake settles.
    var wakingRuns: [UUID: WakeCancelRequest?] = [:]
    /// In-process waits of parked tool calls.
    let parkWaiters = ParkWaiters()
    /// The wake a parked call's run was reopened with, taken by the turn loop when it reruns the call.
    var resumedWakes: [String: ParkWaitOutcome] = [:]
    /// Failures a park's wake noted for a run that still holds its runtime; the loop ends the run with them.
    var runFailures: [UUID: String] = [:]
    /// Decisions programs' nested calls wait for, by run and nested call.
    var programApprovals: [String: ProgramApprovalWait] = [:]
    /// Nested calls that can go on at once but whose program was already going back for another one.
    var pendingProgramWakes: [String: PendingProgramWake] = [:]
    /// Consecutive `code` calls whose executor didn't start, for each conversation's latest run that had one.
    var executorStartFailures: [UUID: (runID: UUID, count: Int)] = [:]
    var agentLoopPartialContinuationsByRunID: [UUID: AsyncStream<ChatStreamingPartial>.Continuation] = [:]
    private(set) var testing_clearBindingCallCount = 0

    nonisolated(unsafe) private var subAgentSpawnService: SubAgentSpawnService?
    nonisolated(unsafe) private var controlPlane: (any ConversationControlPlaneServicing)?
    nonisolated(unsafe) private var channelSessionLifecycleCoordinator: ChannelSessionLifecycleCoordinator?
    nonisolated(unsafe) private var channelRegistryForLifecycle: ChannelListenerRegistry?
    let toolSystemGateway: any ToolSystemGatewaying

    init(
        deps: ConversationRuntimeDependencies,
        messaging: ConversationMessagingPort,
        topics: ConversationTopicPublicationPort,
        orchestratorPort: OrchestratorSessionPort,
        selection: ConversationSelectionAccessing,
        outbound: AgentRuntimeOutboundCollaborators,
        orchestrationCore: AgentRuntimeOrchestrationCore
    ) {
        self.deps = deps
        self.messaging = messaging
        self.topics = topics
        self.orchestratorPort = orchestratorPort
        self.selection = selection
        self.outbound = outbound
        self.orchestrationCore = orchestrationCore
        self.toolSystemGateway = DefaultToolSystemGateway(visibilityGrants: deps.visibilityGrants)
        deps.inputAdmission.installPublisher { [weak self] event in
            await self?.publishInputQueueEvent(event)
        }
        deps.devices.observeRevocations { [weak self] revocation in
            await self?.withdrawInputs(after: revocation)
        }
    }

    nonisolated func installSubAgentSpawnService(_ spawnService: SubAgentSpawnService) {
        subAgentSpawnService = spawnService
    }

    nonisolated func installControlPlane(_ controlPlane: any ConversationControlPlaneServicing) {
        self.controlPlane = controlPlane
    }

    nonisolated func installChannelSessionLifecycle(
        coordinator: ChannelSessionLifecycleCoordinator,
        registry: ChannelListenerRegistry
    ) {
        channelSessionLifecycleCoordinator = coordinator
        channelRegistryForLifecycle = registry
    }

    func flushPendingModeTransitionAfterRunTerminal(
        conversationID: UUID,
        runID: UUID,
        terminalCategory: ConversationRunTerminalCategory?
    ) async {
        guard let controlPlane else { return }
        await controlPlane.flushPendingModeTransition(
            conversationID: conversationID,
            runID: runID,
            terminalCategory: terminalCategory
        )
    }

    func subAgentSpawnServiceForRuntime() -> SubAgentSpawnService? {
        subAgentSpawnService
    }

    func clearOrchestratorBinding() async {
        testing_clearBindingCallCount += 1
        orchestratorListenerTasks.cancelAllListeners()
        await orchestrationCore.clearBinding()
    }

    func requestTurnLoopStop(conversationID: UUID) async {
        turnLoopStopRequestedConversationIDs.insert(conversationID)
    }

    func turnLoopStopRequested(for conversationID: UUID) -> Bool {
        turnLoopStopRequestedConversationIDs.contains(conversationID)
    }

    func clearTurnLoopStopRequest(for conversationID: UUID? = nil) {
        if let conversationID {
            turnLoopStopRequestedConversationIDs.remove(conversationID)
        } else {
            turnLoopStopRequestedConversationIDs.removeAll()
        }
    }

    func registerActiveTurnConfiguration(
        conversationID: UUID,
        runID: UUID?,
        configuration: AgentRuntimeTurnConfiguration
    ) {
        guard let runID else { return }
        activeTurnConfigurationsByRunID[runID] = (conversationID, configuration)
    }

    func activeTurnConfiguration(
        conversationID: UUID,
        runID: UUID?
    ) -> AgentRuntimeTurnConfiguration? {
        guard let runID,
              let entry = activeTurnConfigurationsByRunID[runID],
              entry.conversationID == conversationID else {
            return nil
        }
        return entry.configuration
    }

    func clearActiveTurnConfiguration(runID: UUID?) {
        guard let runID else { return }
        activeTurnConfigurationsByRunID.removeValue(forKey: runID)
    }

    private func configurationApplyingInteractiveDefaults(_ configuration: Configuration) -> Configuration {
        let runtimeConfiguration = MessageOutputTurnConfiguration.applyingInteractiveSendDefaults(
            to: AgentRuntimeTurnConfiguration(managerConfiguration: configuration)
        )
        return Configuration(runtimeConfiguration: runtimeConfiguration)
    }

    // MARK: - Runtime streaming API surface

    func serviceRuntimeMessageStream(for conversationID: UUID?) async throws -> AsyncStream<[Message]> {
        try await buildRuntimeMessageStream(for: conversationID)
    }

    func messageStream(for conversationID: UUID? = nil) async throws -> AsyncStream<[Message]> {
        try await buildRuntimeMessageStream(for: conversationID)
    }

    func cancelMessageStream() async {
        await cancelRuntimeMessageStream()
    }

    func serviceRuntimeSendMessageAndStreamResponse(
        _ text: String,
        images: [Message.Image],
        conversationID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> ChatStreamResponse {
        guard let conv = await modelConversation(id: conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        return try await sendMessageAndStreamResponse(
            text,
            images: images,
            forConversation: conv,
            shouldTouchCurrentMessagesProjection: false,
            configuration: Configuration(runtimeConfiguration: configuration)
        )
    }

    /// Starts a run for `text`. `reservedRunID` is the id input admission reserved for it; `additionalUserMessages`
    /// are coalesced followups appended after the opening message, each its own user message. `inboundScreened`
    /// skips the inbound guardrails for queued input, which admission already screened; `blockedInput` says how a
    /// block is answered otherwise.
    func sendMessageAndStreamResponse(
        _ text: String,
        images: [Message.Image],
        conversationID: UUID,
        configuration: Configuration = .init(),
        reservedRunID: UUID? = nil,
        additionalUserMessages: [Message] = [],
        inputMetadata: RunInputMetadata = RunInputMetadata(),
        inboundScreened: Bool = false,
        blockedInput: BlockedInputHandling = .reply,
        durableOpening: DurableRunOpening? = nil
    ) async throws -> ChatStreamResponse {
        guard let conv = await modelConversation(id: conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        return try await sendMessageAndStreamResponse(
            text,
            images: images,
            forConversation: conv,
            shouldTouchCurrentMessagesProjection: false,
            configuration: configuration,
            reservedRunID: reservedRunID,
            additionalUserMessages: additionalUserMessages,
            inputMetadata: inputMetadata,
            inboundScreened: inboundScreened,
            blockedInput: blockedInput,
            durableOpening: durableOpening
        )
    }

    private func sendMessageAndStreamResponse(
        _ text: String,
        images: [Message.Image],
        forConversation initial: ModelConversation,
        shouldTouchCurrentMessagesProjection: Bool,
        configuration: Configuration = .init(),
        reservedRunID: UUID? = nil,
        additionalUserMessages: [Message] = [],
        inputMetadata: RunInputMetadata = RunInputMetadata(),
        inboundScreened: Bool = false,
        blockedInput: BlockedInputHandling = .reply,
        durableOpening: DurableRunOpening? = nil
    ) async throws -> ChatStreamResponse {
        let conversation = initial
        let logger = deps.logger
        logger?.info("[AgentRuntimeSessionService] Sending message: length=\(text.count), images=\(images.count)")

        guard conversation.isModelAvailable else {
            throw ConversationServiceError.modelUnavailable
        }

        let runtimeLifecycle = await currentLifecycleSnapshot(for: conversation.id)
        if runtimeLifecycle.generationTask != nil,
           runtimeLifecycle.activeStreamingConversationID == conversation.id,
           let busyRun = runtimeLifecycle.currentStreamingRunID {
            throw ConversationServiceError.conversationRunInProgress(conversationID: conversation.id, activeRunID: busyRun)
        }
        if let admitted = await deps.inputAdmission.liveRun(conversationID: conversation.id),
           admitted.runID != reservedRunID {
            throw ConversationServiceError.conversationRunInProgress(conversationID: conversation.id, activeRunID: admitted.runID)
        }

        var effectiveText = text
        var effectiveConfiguration = configurationApplyingInteractiveDefaults(configuration)
        var acknowledgement: String?

        switch try await processControlInputBoundary(
            text: text,
            conversationID: conversation.id,
            configuration: effectiveConfiguration
        ) {
        case .shortCircuit(let response):
            return response
        case let .continueTurn(modelText, patch, preTurnAckContent):
            effectiveText = modelText
            effectiveConfiguration.turnThinkingOverride = patch.turnThinkingOverride
            effectiveConfiguration.turnModelSlug = patch.turnModelSlug
            acknowledgement = preTurnAckContent
        case .passthrough:
            break
        }

        // Before anything is written, so a refused input leaves no trace in the transcript.
        if !inboundScreened, let ids = await inboundGuardrailBlockingIDs(text: effectiveText, conversation: conversation) {
            switch blockedInput {
            case .refuse:
                throw InputAdmissionError.inputBlocked(guardrailIDs: ids)
            case .reply:
                return Self.immediateTextResponse(GuardrailDecisionBattery.blockedInboundReply(ids), conversationID: conversation.id)
            }
        }
        if let acknowledgement, !acknowledgement.isEmpty {
            try await savePreTurnAcknowledgement(acknowledgement, conversationID: conversation.id)
        }

        let runID = reservedRunID ?? UUID()
        let openingMessageID = durableOpening?.openingMessageID ?? UUID()
        return try await openRunAndStream(
            conversation: conversation,
            runID: runID,
            configuration: effectiveConfiguration,
            modelSelectionText: effectiveText,
            shouldTouchCurrentMessagesProjection: shouldTouchCurrentMessagesProjection,
            durableOpening: durableOpening
        ) { resolvedConfiguration in
            let trustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(resolvedConfiguration.inputTrustRaw)
            let newMessage = Message(id: openingMessageID, role: .user, content: effectiveText, images: images, inputTrustRaw: trustRaw)
            _ = try await saveMessageToCache(
                newMessage,
                for: conversation.id,
                expectedPreviousTailHarnessMessageID: resolvedConfiguration.expectedPreviousTailHarnessMessageID,
                transcriptRunID: runID,
                transcriptMetadata: inputMetadata.opening
            )
            for additional in additionalUserMessages {
                _ = try await saveMessageToCache(
                    additional,
                    for: conversation.id,
                    expectedPreviousTailHarnessMessageID: nil,
                    transcriptRunID: runID,
                    transcriptMetadata: inputMetadata.additionalByMessageID[additional.id]
                )
            }
            try await appendTurnCarrier(conversationID: conversation.id, runID: runID)
            return RunOpening(anchorUserMessageID: newMessage.id, messageID: newMessage.id)
        }
    }

    /// Stores the run's turn carrier (today's date) after its opening entries.
    func appendTurnCarrier(conversationID: UUID, runID: UUID) async throws {
        guard let carrier = TurnContextCarrier.message(at: Date(), configuration: deps.configurationSet.promptAssembly) else { return }
        _ = try await saveMessageToCache(
            carrier,
            for: conversationID,
            expectedPreviousTailHarnessMessageID: nil,
            transcriptRunID: runID,
            transcriptMetadata: nil
        )
    }

    /// Transcript metadata for the input messages a run opens with: the head message, and the rest by message id.
    struct RunInputMetadata: Sendable {
        var opening: TranscriptEntryMetadata?
        var additionalByMessageID: [UUID: TranscriptEntryMetadata] = [:]
    }

    /// The entries that opened a run: the user message the turn loop anchors on (none for a `continue`) and the id
    /// reported to the caller as the run's `messageId`.
    struct RunOpening: Sendable {
        var anchorUserMessageID: UUID?
        var messageID: UUID
    }

    /// What a run start does with input an inbound guardrail blocks.
    enum BlockedInputHandling: Sendable {
        /// Admission owns the answer: the start throws `InputAdmissionError.inputBlocked`.
        case refuse
        /// The caller has only a reply stream, so the refusal is the reply.
        case reply
    }

    /// What makes a run's opening durable before anything is acknowledged: the in-flight record (with its
    /// requester capture), the request id it answers, and the queue entries it delivers. Written to the catalog
    /// right before the opening entry is appended; the delivered entries leave the queue right after.
    struct DurableRunOpening: Sendable {
        var inFlight: InFlightRunRecord
        var request: RequestIdempotencyBinding?
        var response: AppendInputResponseBody?
        var deliveredInputIDs: [UUID] = []
        /// The id of the opening entry, chosen before it is written so the response can name it.
        var openingMessageID: UUID?
    }

    /// Opens a run once its input is accepted: takes the run lane and an orchestrator, writes the opening entries,
    /// marks the conversation generating, and starts the generation task. Anything that fails before generation
    /// starts releases the lane and orchestrator.
    func openRunAndStream(
        conversation: ModelConversation,
        runID: UUID,
        configuration effectiveConfiguration: Configuration,
        modelSelectionText: String,
        shouldTouchCurrentMessagesProjection: Bool,
        durableOpening: DurableRunOpening? = nil,
        writeOpeningEntries: (Configuration) async throws -> RunOpening
    ) async throws -> ChatStreamResponse {
        let sessionLaneKey = await sessionLaneKey(conversationID: conversation.id)
        if let admission = await acquireRunLane(
            sessionKey: sessionLaneKey,
            runID: runID,
            origin: effectiveConfiguration.runLaneOrigin
        ) {
            throw await runtimeSessionError(for: admission, conversationID: conversation.id, fallbackRunID: runID)
        }

        let resolvedConfiguration = await configurationApplyingTrustPolicy(effectiveConfiguration)
        let sendingConversationID = conversation.id

        do {
            let turnModel = await poolSelectedTurnModel(text: modelSelectionText, conversation: conversation, runID: runID)
            guard let acquisition = await orchestratorRuntime.acquireOrchestrator(
                conversation: conversation,
                model: turnModel
            ) else {
                throw ConversationServiceError.failedToInitialize
            }
            activeRunOrchestratorHandles[runID] = acquisition.handle
            await orchestratorPort.startOrchestratorStateListeners(for: sendingConversationID)
            guard let orchestrator = await orchestrationCore.orchestrator(for: sendingConversationID) else {
                throw ConversationServiceError.failedToInitialize
            }
            await invokeTestingPreRunStateSendHook(for: conversation)

            var inFlight: InFlightRunRecord
            if let recorded = durableOpening?.inFlight {
                inFlight = recorded
            } else {
                inFlight = await defaultInFlightRecord(
                    runID: runID,
                    configuration: resolvedConfiguration,
                    conversation: conversation
                )
            }
            if inFlight.requester?.automation == nil {
                inFlight.requester?.automation = await automationDelegating(to: conversation)
            }
            await deps.inputAdmission.recordRunOpening(
                conversationID: sendingConversationID,
                inFlight: inFlight,
                request: durableOpening?.request,
                response: durableOpening?.response
            )
            let opening: RunOpening
            do {
                opening = try await writeOpeningEntries(resolvedConfiguration)
            } catch {
                await deps.inputAdmission.clearRunOpening(conversationID: sendingConversationID, runID: runID)
                throw error
            }
            if let delivered = durableOpening?.deliveredInputIDs, !delivered.isEmpty {
                await deps.inputAdmission.confirmDelivered(conversationID: sendingConversationID, inputIDs: delivered)
            }
            guard var conversation = await modelConversation(id: sendingConversationID) else {
                throw ConversationServiceError.conversationNotFound
            }
            conversation.turns = await transformedTurns(
                messages: conversation.messages,
                interactionMode: conversation.interactionMode,
                previousTurns: conversation.turns
            )
            conversation.state = .generating
            conversation.agenticPhase = .started
            conversation.llmRequestPhase = .queued
            conversation.currentRunID = runID
            conversation.lastActiveAt = Date()
            await updateConversation(conversation)
            if shouldTouchCurrentMessagesProjection {
                await touchCurrentMessagesProjection(for: conversation)
            }
            await updateLifecycle(for: sendingConversationID) { lifecycle in
                lifecycle.currentStreamingRunID = runID
            }

            let (turnStateStream, turnContinuation) = AsyncStream.makeStream(
                of: ConversationOrchestrationState.self,
                bufferingPolicy: .bufferingNewest(64)
            )
            setTurnStateContinuation(turnContinuation)
            if let initial = await buildOrchestrationSnapshot(
                forStreamingConversation: sendingConversationID,
                isTerminalSnapshotAfterCompletion: false,
                forceStreamingPhases: false
            ) {
                turnContinuation.yield(initial)
            }

            let partialContent = await buildRuntimePartialContentStream(
                orchestrator: orchestrator,
                conversationID: sendingConversationID,
                runID: runID
            )
            await startStreamingOrchestrationTask(
                sendingConversationID: sendingConversationID,
                turnLoopAnchorUserMessageID: opening.anchorUserMessageID,
                configuration: resolvedConfiguration,
                orchestrator: orchestrator
            )
            return ChatStreamResponse(
                partialContent: partialContent,
                orchestrationState: turnStateStream,
                conversationID: sendingConversationID,
                runID: runID,
                messageID: opening.messageID
            )
        } catch {
            await releasePreGenerationStreamingRun(runID: runID)
            throw error
        }
    }

    func serviceRuntimeRevertToUserMessageAndStreamResponse(
        conversationID: UUID,
        messageID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> ChatStreamResponse {
        try await revertToUserMessageAndStreamResponse(
            conversationID: conversationID,
            messageID: messageID,
            configuration: Configuration(runtimeConfiguration: configuration)
        )
    }

    func revertToUserMessageAndStreamResponse(
        conversationID: UUID,
        messageID: UUID,
        configuration: Configuration = .init()
    ) async throws -> ChatStreamResponse {
        await preemptActiveRunToQuiescence(conversationID: conversationID)
        await orchestrationCore.invalidateOrchestrator(for: conversationID)

        guard var conversation = await modelConversation(id: conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        guard conversation.isModelAvailable else {
            throw ConversationServiceError.modelUnavailable
        }
        let sendingConversationID = conversation.id
        let revertRunID = UUID()
        let sessionLaneKey = await sessionLaneKey(conversationID: sendingConversationID)
        let resolvedConfiguration = configurationApplyingInteractiveDefaults(configuration)

        do {
            let prefixMessages = try await routingRevert(
                conversationID: sendingConversationID,
                userMessageID: messageID
            )
            let revertInvalidationKinds = derivedCheckpointInvalidationKinds()
            try await routingAppendCheckpointInvalidation(
                conversationID: sendingConversationID,
                kinds: revertInvalidationKinds
            )
            await publishCheckpointInvalidation(
                conversationID: sendingConversationID,
                invalidatedKinds: revertInvalidationKinds
            )
            await syncConversationTurns(
                conversationID: sendingConversationID,
                interactionMode: conversation.interactionMode,
                preferredTurns: conversation.turns
            )
            conversation.messages = prefixMessages
            conversation.turns = await transformedTurns(
                messages: prefixMessages,
                interactionMode: conversation.interactionMode,
                previousTurns: conversation.turns
            )
            await publishPrunedProjectionAfterRewind(
                conversation: conversation,
                baseMessagesOverride: prefixMessages
            )

            if let admission = await acquireRunLane(
                sessionKey: sessionLaneKey,
                runID: revertRunID,
                origin: .interactive
            ) {
                throw await runtimeSessionError(for: admission, conversationID: sendingConversationID, fallbackRunID: revertRunID)
            }

            conversation.state = .generating
            conversation.agenticPhase = .started
            conversation.llmRequestPhase = .queued
            conversation.updatedAt = Date()
            conversation.currentRunID = revertRunID
            await updateConversation( conversation)
            if await shouldMirrorSelectionToGlobalChatState() {
                await touchCurrentMessagesProjection(for: conversation)
            }
            await updateLifecycle(for: sendingConversationID) { lifecycle in
                lifecycle.currentStreamingRunID = revertRunID
            }

            guard let acquisition = await orchestratorRuntime.acquireOrchestrator(
                conversation: conversation,
                model: conversation.model
            ) else {
                throw ConversationServiceError.failedToInitialize
            }
            activeRunOrchestratorHandles[revertRunID] = acquisition.handle
            await orchestratorPort.startOrchestratorStateListeners(for: sendingConversationID)
            guard let orchestrator = await orchestrationCore.orchestrator(for: sendingConversationID) else {
                throw ConversationServiceError.failedToInitialize
            }

            let (turnStateStream, turnContinuation) = AsyncStream.makeStream(
                of: ConversationOrchestrationState.self,
                bufferingPolicy: .bufferingNewest(64)
            )
            setTurnStateContinuation(turnContinuation)
            if let initial = await buildOrchestrationSnapshot(
                forStreamingConversation: sendingConversationID,
                isTerminalSnapshotAfterCompletion: false,
                forceStreamingPhases: false
            ) {
                turnContinuation.yield(initial)
            }

            let partialContent = await buildRuntimePartialContentStream(
                orchestrator: orchestrator,
                conversationID: sendingConversationID,
                runID: revertRunID
            )
            await startStreamingOrchestrationTask(
                sendingConversationID: sendingConversationID,
                turnLoopAnchorUserMessageID: messageID,
                configuration: resolvedConfiguration,
                orchestrator: orchestrator
            )
            return ChatStreamResponse(
                partialContent: partialContent,
                orchestrationState: turnStateStream,
                conversationID: sendingConversationID,
                runID: revertRunID
            )
        } catch {
            await releasePreGenerationStreamingRun(runID: revertRunID)
            throw error
        }
    }

    func serviceRuntimeSplitConversationAtUserMessage(
        conversationID: UUID,
        messageID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async throws -> ChatStreamResponse {
        try await splitConversationAtUserMessage(
            conversationID: conversationID,
            messageID: messageID,
            configuration: Configuration(runtimeConfiguration: configuration)
        )
    }

    func splitConversationAtUserMessage(
        conversationID: UUID,
        messageID: UUID,
        configuration: Configuration = .init()
    ) async throws -> ChatStreamResponse {
        let (newConversationID, anchorNewId) = try await persistSplit(
            sourceConversationID: conversationID,
            atUserMessageID: messageID
        )

        await cancelGeneration(for: newConversationID)
        await orchestrationCore.invalidateOrchestrator(for: newConversationID)

        guard var conv = await modelConversation(id: newConversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        let sendingConversationID = conv.id
        let splitRunID = UUID()
        await updateLifecycle(for: sendingConversationID) { lifecycle in
            lifecycle.currentStreamingRunID = splitRunID
        }
        conv.state = .generating
        conv.agenticPhase = .started
        conv.llmRequestPhase = .queued
        conv.currentRunID = splitRunID
        conv.lastActiveAt = Date()
        await updateConversation( conv)
        if await shouldMirrorSelectionToGlobalChatState() {
            await touchCurrentMessagesProjection(for: conv)
        }

        do {
            guard let acquisition = await orchestratorRuntime.acquireOrchestrator(
                conversation: conv,
                model: conv.model
            ) else {
                throw ConversationServiceError.failedToInitialize
            }
            activeRunOrchestratorHandles[splitRunID] = acquisition.handle
            await orchestratorPort.startOrchestratorStateListeners(for: sendingConversationID)
            guard let orchestrator = await orchestrationCore.orchestrator(for: sendingConversationID) else {
                throw ConversationServiceError.failedToInitialize
            }

            let resolvedConfiguration = configurationApplyingInteractiveDefaults(configuration)

            let (turnStateStream, turnContinuation) = AsyncStream.makeStream(
                of: ConversationOrchestrationState.self,
                bufferingPolicy: .bufferingNewest(64)
            )
            setTurnStateContinuation(turnContinuation)
            if let initial = await buildOrchestrationSnapshot(
                forStreamingConversation: sendingConversationID,
                isTerminalSnapshotAfterCompletion: false,
                forceStreamingPhases: false
            ) {
                turnContinuation.yield(initial)
            }

            let partialContent = await buildRuntimePartialContentStream(
                orchestrator: orchestrator,
                conversationID: sendingConversationID,
                runID: splitRunID
            )
            await startStreamingOrchestrationTask(
                sendingConversationID: sendingConversationID,
                turnLoopAnchorUserMessageID: anchorNewId,
                configuration: resolvedConfiguration,
                orchestrator: orchestrator
            )
            return ChatStreamResponse(
                partialContent: partialContent,
                orchestrationState: turnStateStream,
                conversationID: sendingConversationID,
                runID: splitRunID
            )
        } catch {
            await releasePreGenerationStreamingRun(runID: splitRunID)
            throw error
        }
    }

    func cancelGeneration() async {
        await cancelGeneration(for: nil)
    }

    func cancelGeneration(for conversationID: UUID) async {
        await cancelGeneration(for: Optional(conversationID))
    }

    func cancelGeneration(for conversationID: UUID?) async {
        if let conversationID,
           let conversation = await modelConversation(id: conversationID),
           TriggerHostConversationMetadata.isChannelTriggerHost(conversation.metadata) {
            await drainChannelSessionLifecycle(conversationID: conversationID)
        }
        let runtimeLifecycle = if let conversationID {
            await currentLifecycleSnapshot(for: conversationID)
        } else {
            await currentLifecycleSnapshot()
        }
        let hadTask = runtimeLifecycle.generationTask != nil
        if let conversationID {
            await updateLifecycle(for: conversationID) { lifecycle in
                lifecycle.generationTask?.cancel()
                lifecycle.generationTask = nil
                lifecycle.isContentStreamingActive = false
            }
        } else {
            await updateLifecycle { lifecycle in
                lifecycle.generationTask?.cancel()
                lifecycle.generationTask = nil
                lifecycle.isContentStreamingActive = false
            }
        }
        let targetConversationID = conversationID ?? runtimeLifecycle.activeStreamingConversationID
        if let targetConversationID,
           let orchestrator = await orchestrationCore.orchestrator(for: targetConversationID) {
            let activeRuns = await orchestrator.recoverableActiveRunsSnapshot()
            for activeRun in activeRuns {
                _ = await orchestrator.cancelRun(runID: activeRun.runID)
            }
        }
        if !hadTask {
            if runtimeLifecycle.activeStreamingConversationID != nil,
               let activeRunID = runtimeLifecycle.currentStreamingRunID {
                Task { [runtimeLaneCoordinator = deps.runtimeLaneCoordinator] in
                    await runtimeLaneCoordinator.release(runID: activeRunID)
                }
            }
            if let conversationID {
                await updateLifecycle(for: conversationID) { lifecycle in
                    lifecycle.currentStreamingRunID = nil
                    lifecycle.activeStreamingConversationID = nil
                    lifecycle.activeAnchorUserMessageID = nil
                    lifecycle.isContentStreamingActive = false
                }
            } else {
                await updateLifecycle { lifecycle in
                    lifecycle.currentStreamingRunID = nil
                    lifecycle.activeStreamingConversationID = nil
                    lifecycle.activeAnchorUserMessageID = nil
                    lifecycle.isContentStreamingActive = false
                }
            }
        }
    }

    private func drainChannelSessionLifecycle(conversationID: UUID) async {
        await channelRegistryForLifecycle?.drainSessionLifecycle(conversationID: conversationID)
    }

    private func releasePreGenerationStreamingRun(runID: UUID) async {
        await releaseRunOrchestrator(runID: runID)
        await releaseRunLane(runID: runID)
    }

    func releaseRunOrchestrator(runID: UUID) async {
        guard let handle = activeRunOrchestratorHandles.removeValue(forKey: runID) else { return }
        await orchestratorRuntime.releaseOrchestrator(handle)
    }

    func storeRunOrchestratorHandle(runID: UUID, handle: OrchestratorHandle) {
        activeRunOrchestratorHandles[runID] = handle
    }

    func cancelActiveRunForAPI(conversationID: UUID, runID: UUID) async throws {
        guard await modelConversation(id: conversationID) != nil else {
            throw ConversationServiceError.conversationNotFound
        }
        let runtimeLifecycle = await currentLifecycleSnapshot(for: conversationID)
        guard runID == runtimeLifecycle.currentStreamingRunID,
              conversationID == runtimeLifecycle.activeStreamingConversationID else {
            throw ConversationServiceError.cancelRunNotActive
        }
        await settleCancelledActiveRun(
            conversationID: conversationID,
            forRunID: runID,
            anchorUserMessageID: runtimeLifecycle.activeAnchorUserMessageID
        )
    }

    /// Cancels any in-flight streaming run for `conversationID` and waits until its
    /// streaming slot and runtime lane are released (cancel-run settle semantics).
    func preemptActiveRunToQuiescence(conversationID: UUID) async {
        let runtimeLifecycle = await currentLifecycleSnapshot(for: conversationID)
        let priorRunID = runtimeLifecycle.currentStreamingRunID
        let ownsActiveStreaming =
            priorRunID != nil &&
            runtimeLifecycle.activeStreamingConversationID == conversationID

        if ownsActiveStreaming, let priorRunID {
            await settleCancelledActiveRun(
                conversationID: conversationID,
                forRunID: priorRunID,
                anchorUserMessageID: runtimeLifecycle.activeAnchorUserMessageID
            )
        } else {
            await cancelGeneration(for: conversationID)
        }

        if let priorRunID {
            await waitUntilStreamingGenerationQuiesced(
                conversationID: conversationID,
                runID: priorRunID
            )
        }
    }

    private func settleCancelledActiveRun(
        conversationID: UUID,
        forRunID: UUID,
        anchorUserMessageID: UUID?
    ) async {
        await cancelGeneration(for: conversationID)
        await subAgentSpawnServiceForRuntime()?.cancelActiveInvocationsForParent(
            parentConversationID: conversationID
        )
        await requestTurnLoopStop(conversationID: conversationID)
        if let anchorUserMessageID {
            await stripRunTailIfBound(
                conversationID: conversationID,
                forRunID: forRunID,
                anchorUserMessageID: anchorUserMessageID
            )
        }
        await applyStreamingUserCancellationIfBound(
            conversationID: conversationID,
            forRunID: forRunID
        )
    }

    func noteCancellationReason(_ reason: String, runID: UUID) {
        cancellationReasonsByRunID[runID] = reason
    }

    func cancellationReason(runID: UUID?) -> String? {
        guard let runID else { return nil }
        return cancellationReasonsByRunID[runID]
    }

    func takeCancellationReason(runID: UUID?) -> String? {
        guard let runID else { return nil }
        return cancellationReasonsByRunID.removeValue(forKey: runID)
    }

    func cancelSubAgentRun(conversationID: UUID, runID: UUID) async {
        let lifecycle = await currentLifecycleSnapshot(for: conversationID)
        if lifecycle.currentStreamingRunID == runID {
            await cancelGeneration(for: conversationID)
        } else if let orchestrator = await orchestrationCore.orchestrator(for: conversationID) {
            let activeRuns = await orchestrator.recoverableActiveRunsSnapshot()
            for activeRun in activeRuns {
                _ = await orchestrator.cancelRun(runID: activeRun.runID)
            }
        }
        await releaseRunOrchestrator(runID: runID)
    }

    func listRunsForAPI(conversationID: UUID, filter: ConversationRunListFilter) async -> ConversationRunListResponse {
        let lifecycle = await currentLifecycleSnapshot(for: conversationID)
        return await listRunsProjectionForAPI(
            conversationID: conversationID,
            filter: filter,
            activeRuntimeRunID: lifecycle.currentStreamingRunID,
            activeRuntimeConversationID: lifecycle.activeStreamingConversationID
        )
    }

    func getRunForAPI(conversationID: UUID, runID: UUID, includeProjectionDetail: Bool) async -> ConversationRunInfo? {
        let lifecycle = await currentLifecycleSnapshot(for: conversationID)
        return await getRunProjectionForAPI(
            conversationID: conversationID,
            runID: runID,
            includeProjectionDetail: includeProjectionDetail,
            activeRuntimeRunID: lifecycle.currentStreamingRunID,
            activeRuntimeConversationID: lifecycle.activeStreamingConversationID
        )
    }
}

extension AgentRuntimeSessionService: AgentRuntimeOrchestratorBinding {
    func orchestrator(for conversationID: UUID) async -> SwiftAgentKitOrchestrator? {
        await orchestrationCore.orchestrator(for: conversationID)
    }
    func lifecycleSnapshot(for conversationID: UUID?) async -> ChatRuntimeLifecycle {
        await currentLifecycleSnapshot(for: conversationID)
    }
    func acquireOrchestrator(
        conversationID: UUID,
        modelName: String,
        buildIfMissing: @escaping OrchestratorPoolBuildFactory
    ) async -> OrchestratorAcquisition? {
        await orchestrationCore.acquireOrchestrator(
            conversationID: conversationID,
            modelName: modelName,
            buildIfMissing: buildIfMissing
        )
    }
    func releaseOrchestrator(_ handle: OrchestratorHandle) async {
        await orchestrationCore.releaseOrchestrator(handle)
    }
    func invalidateOrchestrator(for conversationID: UUID) async {
        await orchestrationCore.invalidateOrchestrator(for: conversationID)
    }
}

extension AgentRuntimeSessionService: AgentRuntimeOrchestrationEmitting {}

extension AgentRuntimeSessionService: AgentRuntimeRunControlling {}

extension AgentRuntimeSessionService: AgentRuntimeSubAgentActivityPublishing {}

extension AgentRuntimeSessionService: AgentRuntimeResidualStateReading {}

extension AgentRuntimeSessionService: AgentRuntimeTokenSnapshotting {}

extension AgentRuntimeSessionService: AgentRuntimeLaneErrorMapping {}

extension AgentRuntimeSessionService: AgentRuntimeStreamingServicing {}

// MARK: - Decision consumers at the turn boundary

extension AgentRuntimeSessionService {
    /// The ids of the inbound guardrails that block `text`, or `nil` when it may go through; `review` lets it through
    /// (the battery logs and records it). Child conversations are skipped because their input is the parent model's
    /// own output.
    func inboundGuardrailBlockingIDs(text: String, conversation: ModelConversation) async -> [String]? {
        guard let battery = deps.decisionConsumers.guardrails, conversation.parentConversationID == nil else { return nil }
        let patches = await DecisionRolePatchLoader.patches(for: conversation, modeRegistry: deps.modeRegistry, logger: deps.logger)
        guard case .block(let ids) = await battery.evaluate(
            .inbound, text: text, conversationID: conversation.id, rolePatches: patches
        ) else { return nil }
        return ids
    }

    /// Asks the Model Pool for this turn's `main` model. Selection is the Pool's job; the runtime only acquires an
    /// orchestrator for what it returns. Without a selector, or for child conversations, the turn uses the
    /// conversation's model. The conversation's stored model is unchanged either way.
    func poolSelectedTurnModel(text: String, conversation: ModelConversation, runID: UUID) async -> Model {
        guard let selector = deps.turnModelSelector, conversation.parentConversationID == nil else {
            return conversation.model
        }
        let patches = await DecisionRolePatchLoader.patches(for: conversation, modeRegistry: deps.modeRegistry, logger: deps.logger)
        return await selector.selectModel(for: TurnModelRequest(
            conversationID: conversation.id,
            runID: runID,
            currentModel: conversation.model,
            request: text,
            hasHistory: conversation.messages.contains { $0.role == .assistant },
            rolePatches: patches
        ))
    }

    static func immediateTextResponse(_ text: String, conversationID: UUID) -> ChatStreamResponse {
        let (partialStream, partialContinuation) = AsyncStream.makeStream(
            of: ChatStreamingPartial.self,
            bufferingPolicy: .bufferingNewest(8)
        )
        partialContinuation.yield(.text(text))
        partialContinuation.finish()
        let (orchestrationStream, orchestrationContinuation) = AsyncStream.makeStream(
            of: ConversationOrchestrationState.self,
            bufferingPolicy: .bufferingNewest(8)
        )
        orchestrationContinuation.yield(
            ConversationOrchestrationState(llmRuntimePhase: .idleReady, agenticPhase: .idle, llmRequestPhase: nil)
        )
        orchestrationContinuation.finish()
        return ChatStreamResponse(
            partialContent: partialStream,
            orchestrationState: orchestrationStream,
            conversationID: conversationID
        )
    }
}
