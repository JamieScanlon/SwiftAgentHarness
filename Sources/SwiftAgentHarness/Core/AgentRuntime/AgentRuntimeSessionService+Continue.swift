import Foundation
import SwiftAgentKit

extension AgentRuntimeSessionService {
    /// Model-facing result text for a tool call that never completed before its run stopped.
    static let interruptedToolResultText =
        "This tool call did not complete before the run stopped, so its effects are unknown. "
        + "Check the current state before retrying it."

    /// Opens a new run that resumes the conversation's latest errored, cancelled, or bounded run, without new
    /// content. With nothing to resume it releases held inputs instead, and with none of those it refuses.
    func continueRun(_ command: AppendInputCommand, conversation: ModelConversation) async throws -> AppendInputOutcome {
        let admission = deps.inputAdmission
        let conversationID = conversation.id
        if let replay = try await admission.idempotentReplay(
            conversationID: conversationID,
            principal: command.submitter.principal,
            key: command.idempotencyKey,
            bodyDigest: command.bodyDigest
        ) {
            return AppendInputOutcome(response: replay)
        }
        if let activeRunID = await inFlightRunID(conversationID: conversationID) {
            throw InputAdmissionError.runInProgress(activeRunID: activeRunID)
        }

        let latest = await listRunsForAPI(
            conversationID: conversationID,
            filter: ConversationRunListFilter(limit: 1)
        ).runs.first
        guard let latest,
              Self.continuableOutcomes.contains(latest.outcome),
              Self.headHasWorkToResume(conversation.messages)
        else {
            guard await admission.hasHeldInputs(conversationID: conversationID) else {
                throw InputAdmissionError.nothingToContinue
            }
            return try await releaseHeldInputsForContinue(command, conversationID: conversationID)
        }

        let chain = await admission.runChain(conversationID: conversationID, runID: latest.id)
        let chainOpener = chain?.chainOpener
            ?? InputSubmitter(principal: InputSubmitter.localPrincipal, inputTrustRaw: nil, senderIsOwner: nil, origin: .interactive)
        guard command.submitter.isOwner || command.submitter.principal == chainOpener.principal else {
            throw InputAdmissionError.continueForbidden
        }

        let runOptions = PendingInputRunOptions(continuing: chain?.runOptions, override: command.runOptions)
        let runID = UUID()
        let markerID = UUID()
        let body = AppendInputResponseBody(.started(inputID: UUID(), runID: runID, messageID: markerID))
        let requestBinding = command.idempotencyKey.map {
            RequestIdempotencyBinding(key: $0, principal: command.submitter.principal, bodyDigest: command.bodyDigest ?? "")
        }
        _ = try await admission.reserveContinue(
            conversationID: conversationID,
            chainOpener: chainOpener,
            runOptions: runOptions,
            traits: await admissionRunTraits(for: conversation),
            unregisteredActiveRunID: await unregisteredActiveRunID(conversationID: conversationID),
            reservedRequest: requestBinding.map { ($0, body) },
            runID: runID
        )
        await admission.releaseHeldIntoContinuedRun(
            conversationID: conversationID,
            runID: runID,
            policy: await currentInputQueuePolicy(conversationID: conversationID)
        )
        // Run start is the continued run's first steering boundary: held steers meant for this work land here.
        let heldSteers = await admission.drainSteering(conversationID: conversationID, runID: runID, closeIfEmpty: false)

        let configuration = Self.turnConfiguration(continuing: chainOpener, runOptions: runOptions, request: command)
        let durable = DurableRunOpening(
            inFlight: InFlightRunRecord(
                runId: runID,
                processEpoch: deps.restartRecovery.epoch,
                requester: RequesterCapture(submitter: chainOpener, originSurface: command.configuration.originSurface),
                openedBy: .continue,
                continueCause: .request,
                continuesRunId: latest.id,
                resumeScope: deps.restartRecovery.resumeScope,
                openedAt: deps.restartRecovery.now,
                runOptions: runOptions,
                turnProvenance: PendingInputTurnProvenance(
                    originSurface: configuration.originSurface,
                    originSenderID: configuration.originSenderID,
                    enableTools: configuration.enableTools,
                    enableAgents: configuration.enableAgents
                )
            ),
            request: requestBinding,
            response: body,
            deliveredInputIDs: heldSteers.map(\.inputId)
        )
        let interruptedResults = Self.interruptedToolResults(for: conversation.messages)
        let steerMessages = heldSteers.map { steer in
            (
                message: Message(
                    id: UUID(),
                    role: .user,
                    content: steer.content.text,
                    images: pendingInputImages(for: steer),
                    inputTrustRaw: MessageInputTrustCodec.sanitizedInputTrustRaw(steer.submitter.inputTrustRaw)
                ),
                metadata: TranscriptEntryMetadata.input(.steer, inputId: steer.inputId)
            )
        }
        let stream: ChatStreamResponse
        do {
            stream = try await openRunAndStream(
                conversation: conversation,
                runID: runID,
                configuration: Configuration(runtimeConfiguration: configuration),
                modelSelectionText: conversation.messages.last { $0.role == .user }?.content ?? "",
                shouldTouchCurrentMessagesProjection: false,
                durableOpening: durable
            ) { _ in
                try await routingPersistRunLifecycleTranscriptMarker(
                    conversationID: conversationID,
                    payload: .continued(
                        runId: runID,
                        continuesRunId: latest.id,
                        requestedBy: command.submitter.principal,
                        id: markerID
                    )
                )
                // Never re-dispatched: an unpaired call may already have had side effects.
                for result in interruptedResults {
                    _ = try await saveMessageToCache(
                        result,
                        for: conversationID,
                        expectedPreviousTailHarnessMessageID: nil,
                        transcriptRunID: runID,
                        transcriptMetadata: .interrupted
                    )
                }
                for steer in steerMessages {
                    _ = try await saveMessageToCache(
                        steer.message,
                        for: conversationID,
                        expectedPreviousTailHarnessMessageID: nil,
                        transcriptRunID: runID,
                        transcriptMetadata: steer.metadata
                    )
                }
                try await appendTurnCarrier(conversationID: conversationID, runID: runID)
                return RunOpening(anchorUserMessageID: nil, messageID: markerID)
            }
        } catch {
            await admission.abandonReservation(
                conversationID: conversationID,
                runID: runID,
                returning: heldSteers,
                holdReason: Self.followupHoldReason(for: error)
            )
            throw Self.admissionError(for: error)
        }
        for steer in heldSteers {
            forgetPendingInputImages(inputID: steer.inputId)
            await admission.noteDelivered(steer, admission: .steer, runID: runID)
        }
        return AppendInputOutcome(response: body, stream: stream)
    }

    /// With no run to resume, a `continue` releases held inputs: they drain as followups in acceptance order.
    private func releaseHeldInputsForContinue(_ command: AppendInputCommand, conversationID: UUID) async throws -> AppendInputOutcome {
        let admission = deps.inputAdmission
        await admission.releaseHeld(conversationID: conversationID)
        let policy = await currentInputQueuePolicy(conversationID: conversationID)
        guard let next = await admission.reserveNextFollowupRun(conversationID: conversationID, drain: policy.followupDrain),
              let head = next.inputs.first
        else {
            throw InputAdmissionError.nothingToContinue
        }
        let openingMessageID = UUID()
        let started = AppendInputResponseBody(.started(inputID: head.inputId, runID: next.runID, messageID: openingMessageID))
        let stream = await startFollowupRun(
            conversationID: conversationID,
            start: next,
            drainStream: false,
            request: command.idempotencyKey.map {
                RequestIdempotencyBinding(key: $0, principal: command.submitter.principal, bodyDigest: command.bodyDigest ?? "")
            },
            response: started,
            openingMessageID: openingMessageID
        )
        if let stream, stream.runID == next.runID, stream.messageID != nil {
            return AppendInputOutcome(response: started, stream: stream)
        }
        // A gate refused the start and the queue is held again under that gate's reason.
        if let stream { Self.drain(stream) }
        let body = AppendInputResponseBody(.queued(delivery: .followup, inputID: head.inputId, targetRunID: nil, position: 0))
        await admission.recordIdempotentResponse(
            conversationID: conversationID,
            principal: command.submitter.principal,
            key: command.idempotencyKey,
            bodyDigest: command.bodyDigest,
            response: body
        )
        return AppendInputOutcome(response: body)
    }

    static let continuableOutcomes: Set<ConversationRunOutcome> = [.errored, .cancelled, .bounded]

    /// Whether the transcript head leaves the model something to answer. An assistant message without tool calls
    /// is a finished answer.
    static func headHasWorkToResume(_ messages: [Message]) -> Bool {
        guard let head = messages.last(where: { $0.role != .system }) else { return false }
        return !(head.role == .assistant && head.toolCalls.isEmpty)
    }

    /// Synthetic results for the head assistant message's tool calls that never got one, in call order.
    static func interruptedToolResults(for messages: [Message], text: String = interruptedToolResultText) -> [Message] {
        guard let index = messages.lastIndex(where: { $0.role == .assistant }), !messages[index].toolCalls.isEmpty else {
            return []
        }
        let answered = Set(messages[(index + 1)...].filter { $0.role == .tool }.compactMap(\.toolCallId))
        return messages[index].toolCalls.compactMap { call in
            guard let callID = call.id, !answered.contains(callID) else { return nil }
            return Message(id: UUID(), role: .tool, content: text, toolCallId: callID)
        }
    }

    /// A continued run acts with its chain opener's trust and principal, and with `runOptions` as resolved by
    /// ``PendingInputRunOptions/init(continuing:override:)``.
    static func turnConfiguration(
        continuing chainOpener: InputSubmitter,
        runOptions: PendingInputRunOptions?,
        request: AppendInputCommand
    ) -> AgentRuntimeTurnConfiguration {
        let trustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(chainOpener.inputTrustRaw)
        let senderID = chainOpener.principal.hasPrefix("sender:")
            ? String(chainOpener.principal.dropFirst("sender:".count))
            : nil
        var configuration = MessageOutputTurnConfiguration.forAPISend(
            enableTools: request.configuration.enableTools,
            enableAgents: request.configuration.enableAgents,
            expectedPreviousTailHarnessMessageID: nil,
            inputTrustRaw: trustRaw,
            resolvedInputTrustClass: MessageInputTrustCodec.safePolicyClass(raw: trustRaw),
            systemReminder: nil,
            originSurface: request.configuration.originSurface,
            originSenderID: senderID,
            originSenderIsOwner: chainOpener.senderIsOwner
        )
        configuration.applyRunOptions(runOptions)
        return configuration
    }
}
