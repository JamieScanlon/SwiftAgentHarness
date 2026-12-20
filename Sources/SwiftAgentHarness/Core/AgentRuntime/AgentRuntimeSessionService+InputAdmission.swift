import EasyJSON
import Foundation
import SwiftAgentKit

/// One `appendInput` call as the runtime sees it, after the transport resolved trust and the principal.
public struct AppendInputCommand: Sendable {
    public var conversationID: UUID
    public var kind: InputKind
    public var text: String
    public var images: [Message.Image]
    /// Names the images were submitted under; persisted so a queued input can reload them after a restart.
    public var imageNames: [String]
    public var delivery: InputDelivery?
    public var runOptions: PendingInputRunOptions?
    public var submitter: InputSubmitter
    public var idempotencyKey: String?
    public var bodyDigest: String?
    /// Turn configuration the input runs under if it opens a run.
    public var configuration: AgentRuntimeTurnConfiguration
    /// `If-Match: "run-<runId>"`: holds only while that run is the one in flight.
    public var expectedRunID: UUID?

    public init(
        conversationID: UUID,
        kind: InputKind = .message,
        text: String,
        images: [Message.Image] = [],
        imageNames: [String] = [],
        delivery: InputDelivery? = nil,
        runOptions: PendingInputRunOptions? = nil,
        submitter: InputSubmitter,
        idempotencyKey: String? = nil,
        bodyDigest: String? = nil,
        configuration: AgentRuntimeTurnConfiguration = .init(),
        expectedRunID: UUID? = nil
    ) {
        self.conversationID = conversationID
        self.kind = kind
        self.text = text
        self.images = images
        self.imageNames = imageNames
        self.delivery = delivery
        self.runOptions = runOptions
        self.submitter = submitter
        self.idempotencyKey = idempotencyKey
        self.bodyDigest = bodyDigest
        self.configuration = configuration
        self.expectedRunID = expectedRunID
    }
}

/// What `appendInput` did, plus the run's streams when it started one.
public struct AppendInputOutcome: Sendable {
    public var response: AppendInputResponseBody
    public var stream: ChatStreamResponse?

    public init(response: AppendInputResponseBody, stream: ChatStreamResponse? = nil) {
        self.response = response
        self.stream = stream
    }
}

/// Runtime entry points for admission-aware input, cancel, and the pending queue.
protocol AgentRuntimeInputAdmissionServicing: Sendable {
    func appendInput(_ command: AppendInputCommand) async throws -> AppendInputOutcome
    func pendingElicitations(conversationID: UUID) async -> [ElicitationCard]
    func pendingInputsForAPI(conversationID: UUID) async -> [PendingInput]
    func withdrawPendingInputForAPI(conversationID: UUID, inputID: UUID, requester: InputSubmitter) async throws -> PendingInput
    func cancelActiveRunForAPI(
        conversationID: UUID,
        runID: UUID,
        canceller: InputSubmitter?,
        pending: CancelPendingInputs
    ) async throws -> [UUID]
    func signalRun(conversationID: UUID, runID: UUID, key: String, value: JSON, sender: SignalSender, requestId: String?) async -> SignalDeliveryResult
    func pauseRun(conversationID: UUID, runID: UUID, until: Date?, requester: InputSubmitter, requestId: String?) async throws -> RunControlResponse
    func resumeRun(conversationID: UUID, runID: UUID, requester: InputSubmitter, requestId: String?) async throws -> RunControlState
    func runControlSnapshotForAPI(conversationID: UUID) async -> RunControlSnapshot
    func runRecordsRetryAfterSeconds(conversationID: UUID) async -> Int?
}

extension AgentRuntimeSessionService: AgentRuntimeInputAdmissionServicing {
    // MARK: - appendInput

    func appendInput(_ command: AppendInputCommand) async throws -> AppendInputOutcome {
        if deps.restartRecovery.isShuttingDown {
            throw InputAdmissionError.shuttingDown(retryAfterSeconds: RestartRecoveryEnvironment.shutdownRetryAfterSeconds)
        }
        guard let conversation = await modelConversation(id: command.conversationID) else {
            throw ConversationServiceError.conversationNotFound
        }
        guard conversation.lifecycle == .active else {
            throw InputAdmissionError.conversationNotActive(lifecycle: conversation.lifecycle)
        }
        if let sessionID = command.submitter.authSource?.deviceSessionID {
            await deps.deviceConnections.noteActivity(sessionID: sessionID)
        }
        if let expectedRunID = command.expectedRunID {
            let current = await inFlightRunID(conversationID: conversation.id)
            guard current == expectedRunID else {
                throw InputAdmissionError.runPreconditionFailed(currentRunID: current)
            }
        }
        switch command.kind {
        case .continue:
            return try await continueRun(command, conversation: conversation)
        case .message:
            guard !command.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !command.images.isEmpty else {
                throw InputAdmissionError.invalidRequest(reason: "message input requires content")
            }
        }

        var request = InputAdmissionRequest(
            conversationID: conversation.id,
            content: PendingInputContent(
                text: command.text,
                attachments: command.imageNames.map { PendingInputAttachment(blobId: $0, name: $0) }
            ),
            requestedDelivery: command.delivery,
            submitter: command.submitter,
            runOptions: command.runOptions,
            turnProvenance: PendingInputTurnProvenance(
                originSurface: command.configuration.originSurface,
                originSenderID: command.configuration.originSenderID,
                enableTools: command.configuration.enableTools,
                enableAgents: command.configuration.enableAgents
            ),
            idempotencyKey: command.idempotencyKey,
            bodyDigest: command.bodyDigest,
            policy: InputQueuePolicy.resolve(metadata: conversation.metadata),
            isChannelConversation: TriggerHostConversationMetadata.isChannelTriggerHost(conversation.metadata),
            startTraits: await admissionRunTraits(for: conversation),
            unregisteredActiveRunID: await unregisteredActiveRunID(conversationID: conversation.id),
            resumeScope: deps.restartRecovery.resumeScope
        )

        var decision = try await deps.inputAdmission.admit(request)
        if decision == .needsScreening {
            // Screening is settled before the input is accepted, so a blocked input never sits in the queue.
            if let ids = await inboundGuardrailBlockingIDs(text: command.text, conversation: conversation) {
                throw InputAdmissionError.inputBlocked(guardrailIDs: ids)
            }
            request.inboundScreened = true
            decision = try await deps.inputAdmission.admit(request)
        }

        switch decision {
        case .needsScreening:
            throw InputAdmissionError.invalidRequest(reason: "input was not screened")
        case .replay(let body):
            return AppendInputOutcome(response: body)
        case let .start(inputID, runID, messageID):
            var configuration = command.configuration
            configuration.applyRunOptions(command.runOptions)
            let response = AppendInputResponseBody(.started(inputID: inputID, runID: runID, messageID: messageID))
            let durable = DurableRunOpening(
                inFlight: InFlightRunRecord(
                    runId: runID,
                    inputId: inputID,
                    processEpoch: deps.restartRecovery.epoch,
                    requester: RequesterCapture(submitter: command.submitter, originSurface: command.configuration.originSurface),
                    openedBy: .input,
                    resumeScope: deps.restartRecovery.resumeScope,
                    openedAt: deps.restartRecovery.now,
                    runOptions: command.runOptions,
                    turnProvenance: request.turnProvenance
                ),
                request: command.idempotencyKey.map {
                    RequestIdempotencyBinding(key: $0, principal: command.submitter.principal, bodyDigest: command.bodyDigest ?? "")
                },
                response: response,
                openingMessageID: messageID
            )
            let stream: ChatStreamResponse
            do {
                stream = try await sendMessageAndStreamResponse(
                    command.text,
                    images: command.images,
                    conversationID: conversation.id,
                    configuration: Configuration(runtimeConfiguration: configuration),
                    reservedRunID: runID,
                    inputMetadata: RunInputMetadata(opening: .input(.start, inputId: inputID)),
                    blockedInput: .refuse,
                    durableOpening: durable
                )
            } catch {
                await deps.inputAdmission.abandonReservation(conversationID: conversation.id, runID: runID)
                throw Self.admissionError(for: error)
            }
            guard stream.runID == runID, let messageID = stream.messageID else {
                // A control input answered without opening a run.
                await deps.inputAdmission.abandonReservation(conversationID: conversation.id, runID: runID)
                let body = AppendInputResponseBody(.started(inputID: inputID, runID: stream.runID ?? runID, messageID: stream.messageID ?? UUID()))
                return AppendInputOutcome(response: body, stream: stream)
            }
            let body = AppendInputResponseBody(.started(inputID: inputID, runID: runID, messageID: messageID))
            await deps.inputAdmission.noteDelivered(
                PendingInput(
                    inputId: inputID,
                    conversationId: conversation.id,
                    delivery: .followup,
                    content: request.content,
                    submitter: command.submitter,
                    turnProvenance: request.turnProvenance
                ),
                admission: .start,
                runID: runID
            )
            return AppendInputOutcome(response: body, stream: stream)
        case let .queued(input, position, startDrain):
            if !command.images.isEmpty {
                rememberPendingInputImages(command.images, inputID: input.inputId)
            }
            if startDrain {
                await startNextFollowupRunIfIdle(conversationID: conversation.id)
            }
            if input.delivery == .steer {
                await supersedeApprovalParkIfAuthorized(conversationID: conversation.id, steerBy: command.submitter)
                await supersedeToolParksIfAuthorized(conversationID: conversation.id, steerBy: command.submitter)
            }
            return AppendInputOutcome(
                response: AppendInputResponseBody(
                    .queued(delivery: input.delivery, inputID: input.inputId, targetRunID: input.targetRunId, position: position)
                )
            )
        }
    }

    // MARK: - Queue reads and withdraw

    func pendingInputsForAPI(conversationID: UUID) async -> [PendingInput] {
        await deps.inputAdmission.pendingInputs(conversationID: conversationID)
    }

    func runControlSnapshotForAPI(conversationID: UUID) async -> RunControlSnapshot {
        guard let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID) else { return .empty }
        let parks = await deps.inputAdmission.parks(conversationID: conversationID)
            .filter { $0.runId == inFlight.runId }
            .sorted { $0.parkedAt < $1.parkedAt }
        return RunControlSnapshot(
            recovery: inFlight.deferral.map(ConversationRecoveryState.init),
            parks: ParkSummary.summaries(of: parks),
            runID: inFlight.runId
        )
    }

    func pendingInputCounts(conversationID: UUID) async -> PendingInputCounts {
        await deps.inputAdmission.counts(conversationID: conversationID)
    }

    func withdrawPendingInputForAPI(conversationID: UUID, inputID: UUID, requester: InputSubmitter) async throws -> PendingInput {
        let withdrawn = try await deps.inputAdmission.withdraw(conversationID: conversationID, inputID: inputID, requester: requester)
        forgetPendingInputImages(inputID: inputID)
        return withdrawn
    }

    // MARK: - Cancel

    func cancelActiveRunForAPI(
        conversationID: UUID,
        runID: UUID,
        canceller: InputSubmitter?,
        pending: CancelPendingInputs
    ) async throws -> [UUID] {
        guard await modelConversation(id: conversationID) != nil else {
            throw ConversationServiceError.conversationNotFound
        }
        let runtimeLifecycle = await currentLifecycleSnapshot(for: conversationID)
        guard runID == runtimeLifecycle.currentStreamingRunID,
              conversationID == runtimeLifecycle.activeStreamingConversationID else {
            // A run in flight with no runtime (recovering, waiting for the recovery lane, or parked) is cancelled
            // where it stands.
            guard await deps.inputAdmission.liveRun(conversationID: conversationID)?.runID == runID else {
                throw ConversationServiceError.cancelRunNotActive
            }
            let returned = await deps.inputAdmission.applyCancel(
                conversationID: conversationID,
                runID: runID,
                canceller: canceller,
                pending: pending
            )
            for input in returned {
                forgetPendingInputImages(inputID: input.inputId)
            }
            if wakingRuns.keys.contains(runID) {
                wakingRuns[runID] = WakeCancelRequest(canceller: canceller, pending: pending)
            } else {
                await cancelRunWithoutRuntime(conversationID: conversationID, runID: runID, canceller: canceller, pending: pending)
            }
            return returned.map(\.inputId)
        }
        let returned = await deps.inputAdmission.applyCancel(
            conversationID: conversationID,
            runID: runID,
            canceller: canceller,
            pending: pending
        )
        for input in returned {
            forgetPendingInputImages(inputID: input.inputId)
        }
        try await cancelActiveRunForAPI(conversationID: conversationID, runID: runID)
        return returned.map(\.inputId)
    }

    // MARK: - Run lifecycle hooks

    /// Records a run that just opened so admission knows who opened it and whether it takes steers.
    func registerRunWithInputAdmission(conversationID: UUID, runID: UUID, configuration: AgentRuntimeTurnConfiguration) async {
        guard let conversation = await modelConversation(id: conversationID) else { return }
        await deps.inputAdmission.registerRun(
            conversationID: conversationID,
            runID: runID,
            opener: InputSubmitter.inProcess(configuration: configuration),
            traits: await admissionRunTraits(for: conversation)
        )
    }

    /// Applies the end-of-run queue disposition and starts the next followup when the outcome allows one.
    func inputAdmissionRunDidEnd(conversationID: UUID, runID: UUID, result: AgentRuntimeRunResult) async {
        await deps.secrets.runEnded(runID)
        let category = result.terminalReason?.category ?? Self.fallbackTerminalCategory(result.terminalState)
        let disposition = RunEndDisposition(terminalCategory: category, canceller: nil, pending: .return)
        let policy = await currentInputQueuePolicy(conversationID: conversationID)
        guard let next = await deps.inputAdmission.runEnded(
            conversationID: conversationID,
            runID: runID,
            disposition: disposition,
            followupDrain: policy.followupDrain
        ) else {
            await deps.deviceCalls.deliverLateOutcomes(conversationID: conversationID, runID: nil)
            await deps.backgroundTasks.announce(conversationID: conversationID, .whenIdle)
            return
        }
        // Detached so the next run is not a child of (or cancelled with) the generation task that just ended.
        Task.detached { [weak self] in
            await self?.startFollowupRun(conversationID: conversationID, start: next)
        }
    }

    func startNextFollowupRunIfIdle(conversationID: UUID) async {
        let policy = await currentInputQueuePolicy(conversationID: conversationID)
        guard await unregisteredActiveRunID(conversationID: conversationID) == nil,
              let next = await deps.inputAdmission.reserveNextFollowupRun(conversationID: conversationID, drain: policy.followupDrain)
        else { return }
        await startFollowupRun(conversationID: conversationID, start: next)
    }

    /// Starts a followup through every gate a fresh `appendInput` passes. A refusing gate holds the queue with its
    /// reason instead of dropping the input. Returns the run's stream when it opened one; with `drainStream` it
    /// is consumed here and the caller must not read it.
    @discardableResult
    func startFollowupRun(
        conversationID: UUID,
        start: FollowupRunStart,
        drainStream: Bool = true,
        request: RequestIdempotencyBinding? = nil,
        response: AppendInputResponseBody? = nil,
        openingMessageID: UUID? = nil
    ) async -> ChatStreamResponse? {
        guard let head = start.inputs.first else {
            await deps.inputAdmission.abandonReservation(conversationID: conversationID, runID: start.runID)
            return nil
        }
        guard let conversation = await modelConversation(id: conversationID) else {
            await deps.inputAdmission.abandonReservation(conversationID: conversationID, runID: start.runID)
            await deps.inputAdmission.conversationClosed(conversationID: conversationID)
            return nil
        }
        guard conversation.lifecycle == .active else {
            await deps.inputAdmission.abandonReservation(
                conversationID: conversationID,
                runID: start.runID,
                returning: start.inputs,
                holdReason: "conversation_\(conversation.lifecycle.rawValue)"
            )
            return nil
        }
        // Being accepted earlier carries no approval forward: the submitter's authority is checked again now.
        let verdict = await checkRequesterAuthority(head.requester, conversation: conversation)
        switch verdict {
        case .revoked(let reason):
            deps.logger?.info("[InputAdmission] followup withdrawn: submitter authority revoked (\(reason)) conversationID=\(conversationID.uuidString)")
            await deps.inputAdmission.withdrawForAuthority(
                conversationID: conversationID,
                runID: start.runID,
                inputs: start.inputs,
                reason: .authorityRevoked
            )
            for input in start.inputs { forgetPendingInputImages(inputID: input.inputId) }
            await startNextFollowupRunIfIdle(conversationID: conversationID)
            return nil
        case .unavailable:
            await deps.inputAdmission.abandonReservation(
                conversationID: conversationID,
                runID: start.runID,
                returning: start.inputs,
                holdReason: PendingInputHeldReason.authorityUnavailable
            )
            return nil
        case .holds:
            break
        }
        var metadata = RunInputMetadata(opening: .input(.followup, inputId: head.inputId))
        let additional = start.inputs.dropFirst().map { input in
            let message = Message(
                id: UUID(),
                role: .user,
                content: input.content.text,
                images: pendingInputImages(for: input),
                inputTrustRaw: MessageInputTrustCodec.sanitizedInputTrustRaw(input.submitter.inputTrustRaw)
            )
            metadata.additionalByMessageID[message.id] = .input(.followup, inputId: input.inputId)
            return message
        }
        let stream: ChatStreamResponse
        do {
            stream = try await sendMessageAndStreamResponse(
                head.content.text,
                images: pendingInputImages(for: head),
                conversationID: conversationID,
                configuration: Configuration(runtimeConfiguration: Self.turnConfiguration(forQueued: head, ownerVerdict: verdict)),
                reservedRunID: start.runID,
                additionalUserMessages: additional,
                inputMetadata: metadata,
                inboundScreened: true,
                durableOpening: DurableRunOpening(
                    inFlight: InFlightRunRecord(
                        runId: start.runID,
                        inputId: head.inputId,
                        processEpoch: deps.restartRecovery.epoch,
                        requester: head.requester,
                        openedBy: .input,
                        resumeScope: head.resumeScope ?? deps.restartRecovery.resumeScope,
                        openedAt: deps.restartRecovery.now,
                        runOptions: head.runOptions,
                        turnProvenance: head.turnProvenance
                    ),
                    request: request,
                    response: response,
                    deliveredInputIDs: start.inputs.map(\.inputId),
                    openingMessageID: openingMessageID
                )
            )
        } catch {
            let holdReason = Self.followupHoldReason(for: error)
            await deps.inputAdmission.abandonReservation(
                conversationID: conversationID,
                runID: start.runID,
                returning: start.inputs,
                holdReason: holdReason
            )
            deps.logger?.warning(
                "[InputAdmission] followup start refused conversationID=\(conversationID.uuidString) runID=\(start.runID.uuidString) hold=\(holdReason ?? "none"): \(error)"
            )
            return nil
        }
        for input in start.inputs {
            forgetPendingInputImages(inputID: input.inputId)
            await deps.inputAdmission.noteDelivered(input, admission: .followup, runID: start.runID)
        }
        guard stream.runID == start.runID else {
            // A control input answered without opening a run: it is consumed and the queue moves on.
            await deps.inputAdmission.confirmDelivered(conversationID: conversationID, inputIDs: start.inputs.map(\.inputId))
            await deps.inputAdmission.abandonReservation(conversationID: conversationID, runID: start.runID)
            Self.drain(stream)
            await startNextFollowupRunIfIdle(conversationID: conversationID)
            return nil
        }
        if drainStream {
            Self.drain(stream)
        }
        return stream
    }

    // MARK: - Events

    func publishInputQueueEvent(_ event: InputQueueEvent) async {
        await publishRuntimeLifecycleEventIfBound(Self.lifecyclePayload(for: event))
        // Queued, withdrawn, and delivered inputs already ride a state refresh from the request or run start that
        // caused them; a hold happens after the run ended and nothing else republishes the counts.
        if event.kind == .held {
            await refreshPendingInputsOnConversationStateTopic(conversationID: event.conversationID)
        }
    }

    func refreshPendingInputsOnConversationStateTopic(conversationID: UUID) async {
        guard let refreshHandler = orchestrationStateTopicRefreshHandler() else { return }
        let isTerminal = await isTerminalSnapshot(conversationID: conversationID)
        guard let snapshot = await buildOrchestrationStateSnapshotFromSwiftAgentKit(
            forStreamingConversation: conversationID,
            isTerminalSnapshotAfterCompletion: isTerminal,
            forceStreamingPhases: false
        ) else { return }
        await refreshHandler(conversationID, snapshot)
    }

    static func lifecyclePayload(for event: InputQueueEvent) -> RuntimeLifecycleEventPayload {
        let input = event.input
        let name: RuntimeLifecycleEventName
        var reason: String?
        var content: PendingInputContent?
        switch event.kind {
        case .queued:
            name = .inputQueued
        case .received:
            name = .inputReceived
        case .withdrawn:
            name = .inputWithdrawn
            reason = event.withdrawReason?.rawValue
            content = input.content
        case .converted:
            name = .inputConverted
        case .held:
            name = .inputHeld
            reason = input.heldReason
        }
        return RuntimeLifecycleEventPayload(
            name: name,
            conversationID: event.conversationID,
            runID: event.runID,
            originTrustLevel: event.kind == .received ? input.submitter.inputTrustRaw : nil,
            inputID: input.inputId,
            delivery: event.kind == .queued || event.kind == .converted ? input.delivery : nil,
            targetRunID: event.kind == .queued ? input.targetRunId : nil,
            position: event.position,
            admission: event.admission,
            reason: reason,
            inputContent: content
        )
    }

    // MARK: - Helpers

    func admissionRunTraits(for conversation: ModelConversation) async -> InputAdmissionRunTraits {
        let profile = await ContextEngineProjectionPolicyBuilder.resolvedModeProfile(
            for: conversation,
            modeRegistry: deps.modeRegistry,
            logger: deps.logger
        )
        return InputAdmissionRunTraits(acceptsSteering: profile.runtime.acceptsSteering ?? true, acceptsImages: true)
    }

    func currentInputQueuePolicy(conversationID: UUID) async -> InputQueuePolicy {
        InputQueuePolicy.resolve(metadata: await modelConversation(id: conversationID)?.metadata)
    }

    /// The run in flight for `conversationID`, whether admission reserved it or the runtime is streaming it.
    func inFlightRunID(conversationID: UUID) async -> UUID? {
        if let live = await deps.inputAdmission.liveRun(conversationID: conversationID) {
            return live.runID
        }
        return await unregisteredActiveRunID(conversationID: conversationID)
    }

    /// A run the runtime is streaming that admission has no record of.
    func unregisteredActiveRunID(conversationID: UUID) async -> UUID? {
        let lifecycle = await currentLifecycleSnapshot(for: conversationID)
        guard lifecycle.generationTask != nil,
              lifecycle.activeStreamingConversationID == conversationID,
              let runID = lifecycle.currentStreamingRunID
        else { return nil }
        if let live = await deps.inputAdmission.liveRun(conversationID: conversationID), live.runID == runID {
            return nil
        }
        return runID
    }

    func rememberPendingInputImages(_ images: [Message.Image], inputID: UUID) {
        sessionState.pendingInputImagesByInputID[inputID] = images
    }

    func forgetPendingInputImages(inputID: UUID) {
        sessionState.pendingInputImagesByInputID.removeValue(forKey: inputID)
    }

    /// Images for a queued input: the in-memory copy from admission, else reloaded from the names it was sent with.
    func pendingInputImages(for input: PendingInput) -> [Message.Image] {
        if let cached = sessionState.pendingInputImagesByInputID[input.inputId] {
            return cached
        }
        guard !input.content.attachments.isEmpty, let logger = deps.logger else { return [] }
        return APILayerImageLoader.loadImages(names: input.content.attachments.map(\.name), logger: logger)
    }

    static func turnConfiguration(forQueued input: PendingInput, ownerVerdict: RequesterAuthorityVerdict? = nil) -> AgentRuntimeTurnConfiguration {
        let senderIsOwner: Bool? = if case .holds(let resolved)? = ownerVerdict { resolved } else { input.submitter.senderIsOwner }
        let trustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(input.submitter.inputTrustRaw)
        var configuration = MessageOutputTurnConfiguration.forAPISend(
            enableTools: input.turnProvenance.enableTools,
            enableAgents: input.turnProvenance.enableAgents,
            expectedPreviousTailHarnessMessageID: nil,
            inputTrustRaw: trustRaw,
            resolvedInputTrustClass: MessageInputTrustCodec.safePolicyClass(raw: trustRaw),
            systemReminder: nil,
            originSurface: input.turnProvenance.originSurface,
            originSenderID: input.turnProvenance.originSenderID,
            originSenderIsOwner: senderIsOwner
        )
        configuration.applyRunOptions(input.runOptions)
        return configuration
    }

    /// Checks a captured requester against current state through the host's authority checker.
    func checkRequesterAuthority(_ capture: RequesterCapture?, conversation: ModelConversation) async -> RequesterAuthorityVerdict {
        guard let capture else { return .revoked(reason: InputAdmissionError.noRequesterCapture) }
        let context = RequesterAuthorityContext(
            conversationID: conversation.id,
            ownerAccountID: conversation.ownerAccountID,
            lifecycle: conversation.lifecycle,
            parentChainState: capture.isDelegation ? await delegationChainState(parentRef: capture.authSource.ref) : nil
        )
        guard let sessionID = capture.authSource.deviceSessionID else {
            return await deps.restartRecovery.authorityChecker.check(capture, context: context)
        }
        let identity: DeviceSessionIdentity
        do {
            switch try await deps.devices.sessionStanding(sessionID) {
            case .revoked(let reason): return .revoked(reason: reason)
            case .active(let active): identity = active
            }
        } catch {
            return .unavailable(reason: "device_records_unavailable")
        }
        // The host's own check still has its say about the person behind the device.
        let verdict = await deps.restartRecovery.authorityChecker.check(capture, context: context)
        if case .holds(nil) = verdict {
            return .holds(ownerVerdict: identity.owns(conversationOwnedBy: conversation.ownerAccountID))
        }
        return verdict
    }

    /// The state of the parent chain a delegated child acts for. The delegation's `ref` is the parent conversation;
    /// its latest run stands for the chain, since a restart gives the parent a new run id in the same chain.
    func delegationChainState(parentRef: String) async -> DelegationChainState? {
        let parts = parentRef.split(separator: "/", maxSplits: 1).map(String.init)
        guard let first = parts.first, let parentID = UUID(uuidString: first) else { return nil }
        guard let parent = await modelConversation(id: parentID) else {
            return .ended(reason: "parent_closed")
        }
        guard parent.lifecycle == .active else {
            return .ended(reason: "parent_\(parent.lifecycle.rawValue)")
        }
        let parentInFlight = await deps.inputAdmission.inFlightRecord(conversationID: parentID)
        guard parts.count == 2, let parentRunID = UUID(uuidString: parts[1]) else {
            return parentInFlight?.deferral != nil ? .deferred : .active
        }
        // Follow the delegating run through its restart continuations: the chain holds only while that run does.
        var cursor: UUID? = parentRunID
        var seen: Set<UUID> = []
        while let runID = cursor, seen.insert(runID).inserted {
            if let parentInFlight, parentInFlight.runId == runID {
                return parentInFlight.deferral != nil ? .deferred : .active
            }
            guard let run = await getRunForAPI(conversationID: parentID, runID: runID, includeProjectionDetail: false) else {
                return .active
            }
            switch run.outcome {
            case .cancelled:
                return .ended(reason: "parent_cancelled")
            case .errored:
                guard let recovery = run.recovery, let action = recovery.action else { return .active }
                if action == .continued, let next = recovery.continuedRunId {
                    cursor = next
                    continue
                }
                return .ended(reason: "parent_\(action.rawValue)")
            default:
                return .active
            }
        }
        return .active
    }

    /// The in-flight record for a run opened without one from admission: its requester is the turn's own provenance.
    func defaultInFlightRecord(runID: UUID, configuration: Configuration, conversation: ModelConversation) async -> InFlightRunRecord {
        let turn = AgentRuntimeTurnConfiguration(managerConfiguration: configuration)
        var submitter = InputSubmitter.inProcess(configuration: turn)
        if let parentID = Self.delegatingParent(of: conversation) {
            // A sub-agent run acts for the parent run that spawned it: its principal is that conversation, and its
            // grant is the delegating run's chain.
            var ref = parentID.uuidString.lowercased()
            if let parentRunID = await inFlightRunID(conversationID: parentID) {
                ref += "/\(parentRunID.uuidString.lowercased())"
            }
            submitter = InputSubmitter(
                principal: "conversation:\(parentID.uuidString.lowercased())",
                inputTrustRaw: submitter.inputTrustRaw,
                senderIsOwner: nil,
                origin: .interactive,
                authSource: InputAuthSource(kind: .delegation, ref: ref)
            )
        } else if submitter.origin == .trigger {
            submitter.authSource = InputAuthSource(kind: .trigger, ref: turn.originSurface ?? "unknown")
        }
        return InFlightRunRecord(
            runId: runID,
            processEpoch: deps.restartRecovery.epoch,
            requester: RequesterCapture(submitter: submitter, originSurface: turn.originSurface),
            openedBy: .input,
            resumeScope: deps.restartRecovery.resumeScope,
            openedAt: deps.restartRecovery.now,
            turnProvenance: PendingInputTurnProvenance(
                originSurface: turn.originSurface,
                originSenderID: turn.originSenderID,
                enableTools: turn.enableTools,
                enableAgents: turn.enableAgents
            )
        )
    }

    /// The automation a sub-agent's run works for: the one whose delegated fire created the conversation, or the one
    /// whose run spawned it. `nil` for any other conversation, and for a sub-agent of an interactive run.
    func automationDelegating(to conversation: ModelConversation) async -> AutomationReference? {
        guard let parentID = Self.delegatingParent(of: conversation) else { return nil }
        if conversation.modeProfileID == TriggerDelegatePrompts.modeProfileID,
           let parent = await modelConversation(id: parentID),
           TriggerHostConversationMetadata.isFullyConfiguredTriggerHost(
               metadata: parent.metadata, lineageKind: parent.lineageKind, origin: parent.origin
           ),
           let sessionKey = TriggerHostConversationMetadata.sessionKey(from: parent.metadata),
           let automation = AutomationReference.delegating(sessionKey: sessionKey) {
            return automation
        }
        return await deps.inputAdmission.inFlightRecord(conversationID: parentID)?.requester?.automation
    }

    /// The parent conversation a sub-agent conversation was spawned by; `nil` for any other conversation.
    static func delegatingParent(of conversation: ModelConversation) -> UUID? {
        guard let parentID = conversation.parentConversationID,
              case .object(let fields)? = conversation.metadata,
              let lifecycle = fields["subAgentLifecycleID"]?.literalValue as? String,
              !lifecycle.isEmpty
        else { return nil }
        return parentID
    }

    /// The transcript the approval reviewer may look for a user's request in. A sub-agent's unstamped messages were
    /// written by the agent that spawned it, so they are left out.
    static func reviewableTranscript(of conversation: ModelConversation?) -> [Message] {
        guard let conversation else { return [] }
        guard delegatingParent(of: conversation) != nil else { return conversation.messages }
        return conversation.messages.filter { $0.role != .user || TrustLevel.decoding(stored: $0.inputTrustRaw) != nil }
    }

    static func fallbackTerminalCategory(_ state: AgentRuntimeTerminalState) -> ConversationRunTerminalCategory {
        switch state {
        case .completed: .naturalStop
        case .cancelled: .externalCancellation
        case .failed: .failure
        }
    }

    /// `nil` puts the inputs back without holding them: another run owns the conversation and its end drains them.
    static func followupHoldReason(for error: Error) -> String? {
        switch error {
        case ConversationServiceError.conversationRunInProgress:
            return nil
        case ConversationServiceError.modelUnavailable:
            return "model_unavailable"
        case ConversationServiceError.runtimeLaneUnavailable:
            return "lane_admission"
        case ConversationServiceError.harnessWorkspaceNotRecorded:
            return "workspace_not_recorded"
        default:
            return "start_failed"
        }
    }

    static func admissionError(for error: Error) -> Error {
        if case let ConversationServiceError.conversationRunInProgress(_, activeRunID) = error {
            return InputAdmissionError.runInProgress(activeRunID: activeRunID)
        }
        return error
    }

    static func drain(_ stream: ChatStreamResponse) {
        Task {
            for await _ in stream.partialContent {}
        }
    }
}

extension InputSubmitter {
    /// The opener of a run started outside admission, from the turn's own provenance.
    static func inProcess(configuration: AgentRuntimeTurnConfiguration) -> InputSubmitter {
        let senderID = configuration.originSenderID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let principal = senderID.flatMap { $0.isEmpty || $0 == "*" ? nil : "sender:\($0)" } ?? InputSubmitter.localPrincipal
        let trustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(configuration.inputTrustRaw)
        return InputSubmitter(
            principal: principal,
            inputTrustRaw: trustRaw,
            senderIsOwner: configuration.originSenderIsOwner,
            origin: configuration.runLaneOrigin.isTrigger ? .trigger : .interactive
        )
    }
}

extension RunLaneOriginKind {
    var isTrigger: Bool {
        if case .trigger = self { return true }
        return false
    }
}

extension AgentRuntimeTurnConfiguration {
    /// Applies a request's per-run overrides.
    mutating func applyRunOptions(_ options: PendingInputRunOptions?) {
        guard let options else { return }
        if let modelSlug = options.modelSlug, !modelSlug.isEmpty {
            turnModelSlug = modelSlug
        }
        if let maxIterations = options.maxIterations {
            turnMaxIterations = max(1, maxIterations)
        }
        if let toolWhitelist = options.toolWhitelist {
            let narrowed = Set(toolWhitelist)
            turnToolAllowlist = turnToolAllowlist.map { $0.intersection(narrowed) } ?? narrowed
        }
    }
}
