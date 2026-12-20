import EasyJSON
import Foundation
import SwiftAgentKit

/// The approval-park source names a decision carries when the harness made it rather than a person.
enum ApprovalParkSource {
    static let superseded = "steer.superseded"
    static let cancelled = "run.cancelled"
    static let deadline = "park.deadline"
    /// The source a waiter's own cancellation records.
    static let waitCancelled = "runtime.cancelled"
    /// The source of an ask that ran out of time while its run was live.
    static let timeout = "runtime.approvalTimeout"
    static let harnessDecided: Set<String> = [superseded, cancelled, deadline, waitCancelled, timeout]
}

/// A cancel that arrived while a parked run was being woken; applied once the wake settles.
struct WakeCancelRequest: Sendable {
    var canceller: InputSubmitter?
    var pending: CancelPendingInputs
}

extension AgentRuntimeSessionService {
    static let supersededToolResultText =
        "Superseded: the user sent a new message instead of answering this approval, so this call did not run. "
        + "Read the new message before deciding whether to make it again."

    static let wakeRefusedToolResultText =
        "Cancelled: this call was waiting, and the person the run acts for no longer has authority to resume it "
        + "(wake_refused)."

    /// For a call that never started: one waiting for approval, or one behind a call that waited.
    static let cancelledBeforeStartText = "Not run: the run was cancelled before this call started."

    static let wakeFailedToolResultText =
        "Cancelled: this call was waiting, and its run could not be reopened (wake_failed)."

    // MARK: - Parking on an approval

    /// Stores the call's approval wait as a park: `run_parked` first, then the park record, so the wait outlives
    /// this process. The prompt was already published.
    func parkForApproval(
        conversationID: UUID,
        runID: UUID,
        call: ToolCallRequest,
        outerCallID: String? = nil,
        approvalConversationID: UUID,
        route: ToolApprovalRoute,
        isElevated: Bool,
        isHumanOnly: Bool = false,
        placement: ToolCallPlacement? = nil,
        timeoutMs: Int?,
        timeoutBehavior: ToolPolicyConfiguration.ApprovalTimeoutBehavior
    ) async {
        guard let toolCallID = call.id else { return }
        let parkedCallID = outerCallID ?? toolCallID
        let parkedAt = deps.restartRecovery.now
        let maxDuration = await parkPolicy(conversationID: conversationID).maxParkDuration
        let timeout = timeoutMs.map { parkedAt.addingTimeInterval(TimeInterval($0) / 1000) }
        let deadline = timeout ?? parkedAt.addingTimeInterval(maxDuration)
        let wake = ParkWakeSources(signals: [ParkRecord.approvalSignalKey(toolCallID: toolCallID, outerCallID: outerCallID)], until: timeout)
        do {
            try await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .parked(runId: runID, toolCallIds: [parkedCallID], wake: wake, parkedAt: parkedAt)
            )
        } catch {
            deps.logger?.warning("[Park] run_parked marker failed conversationID=\(conversationID.uuidString): \(error)")
            return
        }
        let park = ParkRecord(
            runId: runID,
            toolCallIds: [parkedCallID],
            nestedCallID: outerCallID.map { _ in toolCallID },
            nestedCaller: outerCallID.map { _ in .tool },
            kind: .approval,
            wake: wake,
            deadline: deadline,
            deadlineIsCap: timeout == nil,
            onInput: .supersede,
            parkedAt: parkedAt,
            approval: ApprovalParkDetail(
                approvalConversationId: approvalConversationID,
                toolName: call.name,
                argumentsJSON: Self.encodedArguments(call.arguments),
                route: route,
                isElevated: isElevated,
                isHumanOnly: isHumanOnly,
                placement: placement
            )
        )
        await deps.inputAdmission.addPark(conversationID: conversationID, park: park)
        await releaseRecoveryLane(runID: runID)
        await setResourceRunStatus(.awaitingApproval, conversationID: conversationID)
        let parks = outerCallID == nil ? [park] : await deps.inputAdmission.parks(conversationID: conversationID).filter {
            $0.runId == runID && $0.nestedCaller == .tool && $0.toolCallIds == park.toolCallIds
        }
        await publishParkEvent(
            .runParked, conversationID: conversationID, runID: runID, toolCallID: parkedCallID, reason: nil,
            park: ParkSummary.summaries(of: parks).first ?? ParkSummary(park)
        )
        armParkDeadline(
            conversationID: conversationID, runID: runID, toolCallID: toolCallID, parkedAt: parkedAt, deadline: deadline,
            timeoutBehavior: timeoutBehavior, holdsRuntime: true
        )
    }

    /// `park` with the deadline it has under the policy in force, which is stored so the run's state shows it.
    func underCurrentPolicy(_ park: ParkRecord, conversationID: UUID) async -> ParkRecord {
        var park = park
        park.deadline = park.deadline(under: await parkPolicy(conversationID: conversationID))
        await deps.inputAdmission.setDeadline(park.deadline, of: park, conversationID: conversationID)
        return park
    }

    /// Every park ends by its deadline. An approval still pending then resolves by the ask's timeout behavior; a run
    /// with no runtime is woken.
    func armParkDeadline(
        conversationID: UUID,
        runID: UUID,
        toolCallID: String,
        parkedAt: Date,
        deadline: Date,
        timeoutBehavior: ToolPolicyConfiguration.ApprovalTimeoutBehavior,
        holdsRuntime: Bool
    ) {
        let delay = max(0, deadline.timeIntervalSince(deps.restartRecovery.now))
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            guard let park = await self.deps.inputAdmission.parks(conversationID: conversationID).first(where: {
                $0.runId == runID && $0.waitID == toolCallID && $0.parkedAt == parkedAt
            }) else { return }
            await self.resolveParkedApproval(
                park,
                status: timeoutBehavior == .autoApprove ? .approved : .denied,
                source: ApprovalParkSource.deadline,
                reason: "approval_timeout_\(timeoutBehavior.rawValue)",
                kind: .timeoutDefault
            )
            guard !holdsRuntime else { return }
            await self.deps.restartRecovery.startupFinished.wait()
            await self.wakeParkedRun(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: ParkWakeEvent(reason: .deadline))
        }
    }

    enum InProcessWake: Sendable, Equatable {
        case proceed
        /// A graceful shutdown is aborting the run: it keeps its park, so the next process asks again, and the call
        /// must not run now.
        case abortedByShutdown
        /// The requester's authority no longer holds. The park is consumed and the run ends failed once the call's
        /// result is written.
        case refused
    }

    /// The in-process side of a wake: admitted like any wake (except a cancel or a supersede, which act for whoever
    /// sent them), then the park is consumed and `run_woken` appended.
    func wakeInProcessPark(conversationID: UUID, runID: UUID?, toolCallID: String?, event: ParkWakeEvent) async -> InProcessWake {
        guard let runID else { return .proceed }
        if await isAbortedByShutdown(conversationID: conversationID, runID: runID) { return .abortedByShutdown }
        let toolCallIDs = toolCallID.map { [$0] }
        if event.reason != .cancelled, event.reason != .superseded,
           let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID), inFlight.runId == runID,
           let conversation = await modelConversation(id: conversationID) {
            switch await wakeAuthority(inFlight, conversation: conversation) {
            case .admitted:
                break
            case .stayParked:
                return .abortedByShutdown
            case .refused(let detail):
                deps.logger?.info("[Park] in-process wake refused conversationID=\(conversationID.uuidString) runID=\(runID.uuidString): \(detail)")
                noteRunFailure("wake_refused", runID: runID)
                await deps.inputAdmission.removeParks(conversationID: conversationID, runID: runID, toolCallIDs: toolCallIDs, kind: toolCallID == nil ? .pause : nil)
                await cancelSiblingParks(conversationID: conversationID, runID: runID)
                return .refused
            }
        }
        let removed = await deps.inputAdmission.removeParks(
            conversationID: conversationID,
            runID: runID,
            toolCallIDs: toolCallIDs,
            kind: toolCallID == nil ? .pause : nil
        )
        guard let woken = removed.first else { return .proceed }
        await appendWoken(conversationID: conversationID, runID: runID, toolCallIDs: woken.toolCallIds, reason: event.reason)
        if await isNews(event, ending: woken, conversationID: conversationID) {
            await notifyOwner(.woken, conversationID: conversationID, runID: runID)
        }
        let stillParked = await deps.inputAdmission.parks(conversationID: conversationID).contains { $0.runId == runID }
        if !stillParked {
            await setResourceRunStatus(.running, conversationID: conversationID)
        }
        return .proceed
    }

    static func wakeEvent(for resolution: ToolApprovalResolution) -> ParkWakeEvent {
        let decider = resolution.isPersonDecision ? resolution.decidedBy.map { ParkWaker($0) } : nil
        return ParkWakeEvent(reason: wakeReason(for: resolution), wokenBy: resolution.supersededBy ?? decider)
    }

    private static func wakeReason(for resolution: ToolApprovalResolution) -> ParkWakeReason {
        switch resolution.source {
        case ApprovalParkSource.superseded: return .superseded
        case ApprovalParkSource.cancelled, ApprovalParkSource.waitCancelled: return .cancelled
        case ApprovalParkSource.deadline: return .deadline
        default: return resolution.kind == .timeoutDefault ? .deadline : .signal
        }
    }

    // MARK: - Startup: parks stay parked

    /// A run an earlier process left parked is not an orphan. Its approval is asked again and its deadline kept, and
    /// the conversation holds it as the run in flight until the decision wakes it.
    func rearmParkedRun(_ inFlight: InFlightRunRecord, parks: [ParkRecord], conversationID: UUID) async {
        guard let conversation = await modelConversation(id: conversationID) else { return }
        let epoch = deps.restartRecovery.epoch
        await deps.inputAdmission.updateInFlight(conversationID: conversationID, runID: inFlight.runId) {
            $0.processEpoch = epoch
        }
        await deps.inputAdmission.holdParkedRun(
            conversationID: conversationID,
            runID: inFlight.runId,
            chainOpener: inFlight.requester?.submitter() ?? InputSubmitter.inProcess(configuration: AgentRuntimeTurnConfiguration()),
            traits: await admissionRunTraits(for: conversation)
        )
        var latest = conversation
        latest.currentRunID = inFlight.runId
        latest.state = .idle
        latest.resourceRunStatus = parks.contains { $0.kind == .approval } ? .awaitingApproval : .parked
        await updateConversation(latest)
        for park in parks {
            switch park.kind {
            case .approval:
                guard let approval = park.approval, let toolCallID = park.waitID else { continue }
                await rearmApprovalPark(park, approval: approval, toolCallID: toolCallID, conversationID: conversationID)
            case .tool:
                await rearmToolPark(park, conversationID: conversationID)
            case .pause:
                await rearmPausePark(park, conversationID: conversationID)
            }
        }
    }

    private func rearmApprovalPark(
        _ park: ParkRecord,
        approval: ApprovalParkDetail,
        toolCallID: String,
        conversationID: UUID
    ) async {
        let call = ToolCallRequest(id: toolCallID, name: approval.toolName, arguments: Self.decodedArguments(approval.argumentsJSON))
        let automation = await toolApproval.automationApprovalContext(
            conversationID: approval.approvalConversationId,
            runID: park.runId,
            call: call,
            route: approval.route,
            isHumanOnly: approval.isHumanOnly ?? false || approval.placement?.risk == .elevated
        )
        let placed = await toolApproval.placeCall(
            call, entry: nil, isElevated: approval.isElevated, known: approval.placement,
            conversationID: conversationID, approvalConversationID: approval.approvalConversationId, runID: park.runId, route: approval.route
        )
        _ = await toolApproval.registerPendingToolApproval(
            conversationID: approval.approvalConversationId,
            runID: park.runId,
            call: call,
            route: approval.route,
            isElevated: approval.isElevated,
            requestedAt: park.parkedAt
        )
        var spec = await approvalContractSpec(
            toolName: approval.toolName,
            route: approval.route,
            isElevated: approval.isElevated,
            arguments: call.arguments
        )
        spec.place(placed)
        spec.addToCard(
            context: automation.map { [$0.scopeLine] } ?? [],
            offersAllowAlways: automation?.grantable ?? true
        )
        await publishRuntimeLifecycleEventIfBound(
            RuntimeLifecycleEventPayload(
                name: .toolApprovalRequired,
                conversationID: approval.approvalConversationId,
                runID: park.runId,
                toolName: approval.toolName,
                approvalState: .pending,
                policyReason: ToolAvailabilityBlockReason.approvalRequired.rawValue,
                approvalRoute: approval.route,
                approvalTitle: spec.title,
                approvalDescription: spec.description,
                approvalSeverity: spec.severity,
                approvalTimeoutMs: spec.timeoutMs,
                approvalTimeoutBehavior: spec.timeoutBehavior.rawValue,
                approvalResolutionKind: ToolApprovalResolutionKind.runtimeAuto.rawValue,
                approvalPresentation: spec.presentation,
                toolCallID: toolCallID,
                source: "runtime.parkRearmed",
                approvalID: spec.approvalID,
                approvalPlacement: spec.placement
            )
        )
        await toolApproval.showOnDevices(
            spec, conversationID: approval.approvalConversationId, runID: park.runId, toolCallID: toolCallID, requestedAt: park.parkedAt
        )
        let binding = ToolCallApprovalBinding.from(call: call)
        let runID = park.runId
        armParkDeadline(
            conversationID: conversationID,
            runID: runID,
            toolCallID: toolCallID,
            parkedAt: park.parkedAt,
            deadline: await underCurrentPolicy(park, conversationID: conversationID).deadline,
            timeoutBehavior: spec.timeoutBehavior,
            holdsRuntime: false
        )
        Task.detached { [weak self] in
            guard let self else { return }
            let resolution: ToolApprovalResolution
            do {
                resolution = try await self.toolApproval.waitForToolApprovalResolution(
                    conversationID: approval.approvalConversationId,
                    runID: runID,
                    binding: binding,
                    route: approval.route
                )
            } catch {
                // The deadline still wakes the run; until then a decision has nowhere to land.
                self.deps.logger?.warning(
                    "[Park] approval wait failed conversationID=\(conversationID.uuidString) runID=\(runID.uuidString): \(error)"
                )
                return
            }
            await self.wakePark(
                conversationID: conversationID,
                runID: runID,
                toolCallID: toolCallID,
                event: Self.wakeEvent(for: resolution)
            )
        }
    }

    // MARK: - Waking a run with no runtime

    /// Admits a wake like a continuation (the requester is checked again), then reopens the runtime against the
    /// head. The runtime reruns the parked call, which now finds its decision, and settles the rest of the batch.
    func wakeParkedRun(conversationID: UUID, runID: UUID, toolCallID: String?, event: ParkWakeEvent) async {
        let reason = event.reason
        let isThisPark: @Sendable (ParkRecord) -> Bool = { park in
            park.runId == runID && (toolCallID.map { park.waitID == $0 } ?? (park.kind == .pause))
        }
        let parkKind: ParkKind? = toolCallID == nil ? .pause : nil
        guard !deps.restartRecovery.isShuttingDown,
              let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID),
              inFlight.runId == runID,
              await deps.inputAdmission.parks(conversationID: conversationID).contains(where: isThisPark),
              let conversation = await modelConversation(id: conversationID)
        else { return }
        guard reason != .cancelled else { return }
        if await holdsRuntime(conversationID: conversationID, runID: runID) {
            // The run is live in this process but not yet waiting on this park (a sibling's wake reopened it): try
            // again once its wait has begun.
            retryWake(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
            return
        }

        let admission = await wakeAuthority(inFlight, conversation: conversation)
        if case .stayParked = admission { return }
        // Claiming the park is what makes this wake the only one; a cancel or another wake may have taken it while
        // the check ran. Until the runtime starts, a cancel waits in `wakingRuns`.
        guard !deps.restartRecovery.isShuttingDown,
              !wakingRuns.keys.contains(runID),
              await deps.inputAdmission.inFlightRecord(conversationID: conversationID)?.runId == runID,
              let claimed = await deps.inputAdmission.removeParks(
                  conversationID: conversationID,
                  runID: runID,
                  toolCallIDs: toolCallID.map { [$0] },
                  kind: parkKind
              ).first
        else { return }
        let ownerVerdict: Bool?
        switch admission {
        case .stayParked:
            return
        case .refused(let detail):
            await runParkCancelHook(claimed, reason: .cancelled)
            await refuseWake(inFlight, claimed: claimed, detail: detail, conversationID: conversationID)
            return
        case .admitted(let verdict):
            ownerVerdict = verdict
        }
        // Asked before the run goes on, because a run that ends takes its stored signals with it.
        let isNews = await isNews(event, ending: claimed, conversationID: conversationID)
        let parkedCallIDs = claimed.kind == .pause ? [] : claimed.toolCallIds
        if claimed.kind == .tool || claimed.programCallID != nil {
            await stageResumedWake(claimed, reason: reason, conversationID: conversationID)
        }
        // A tool that is called again makes its nested calls again, and those park anew.
        let repeatedCallIDs = claimed.nestedCaller != .tool ? [] : await deps.inputAdmission.parks(conversationID: conversationID).filter {
            $0.runId == runID && $0.nestedCaller == .tool && $0.toolCallIds == claimed.toolCallIds
        }.compactMap(\.nestedCallID)

        wakingRuns[runID] = .some(nil)
        var woken = inFlight
        woken.processEpoch = deps.restartRecovery.epoch
        woken.deferral = nil
        var budgeted = woken
        budgeted.runOptions = Self.remainingBudget(
            of: woken,
            scan: await deps.persistenceDomain.transcriptRecoveryScan(conversationID: conversationID)
        )
        var configuration = Self.turnConfiguration(
            restarting: budgeted,
            capture: inFlight.requester ?? RequesterCapture(submitter: InputSubmitter.inProcess(configuration: AgentRuntimeTurnConfiguration())),
            ownerVerdict: ownerVerdict
        )
        configuration.resumedParkToolCallIDs = parkedCallIDs
        let markerID = UUID()
        let stream: ChatStreamResponse
        do {
            stream = try await openRunAndStream(
                conversation: conversation,
                runID: runID,
                configuration: Configuration(runtimeConfiguration: configuration),
                modelSelectionText: conversation.messages.last { $0.role == .user }?.content ?? "",
                shouldTouchCurrentMessagesProjection: false,
                durableOpening: DurableRunOpening(inFlight: woken)
            ) { _ in
                if case .some(.some) = self.wakingRuns[runID] { throw CancellationError() }
                try await self.routingPersistRunLifecycleTranscriptMarker(
                    conversationID: conversationID,
                    payload: .woken(runId: runID, toolCallIds: parkedCallIDs, reason: reason, id: markerID)
                )
                return RunOpening(anchorUserMessageID: nil, messageID: markerID)
            }
        } catch {
            for callID in parkedCallIDs {
                resumedWakes[ParkWaiters.key(runID: runID, toolCallID: callID)] = nil
            }
            let cancel = wakingRuns.removeValue(forKey: runID) ?? nil
            if let cancel {
                // The claimed park is no longer stored, so the cancel below wouldn't find it.
                await runParkCancelHook(claimed, reason: .cancelled)
                await cancelRunWithoutRuntime(
                    conversationID: conversationID, runID: runID, canceller: cancel.canceller, pending: cancel.pending, claimedPark: claimed
                )
                return
            }
            if case ConversationServiceError.runtimeLaneUnavailable = error {
                // No slot yet: the run stays parked and the wake is tried again.
                await deps.inputAdmission.restorePark(conversationID: conversationID, park: claimed)
                retryWake(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
                return
            }
            deps.logger?.warning("[Park] wake failed conversationID=\(conversationID.uuidString) runID=\(runID.uuidString): \(error)")
            await runParkCancelHook(claimed, reason: .cancelled)
            await cancelParkedApprovals(conversationID: conversationID, runID: runID)
            await cancelParkedTools(conversationID: conversationID, runID: runID, reason: .cancelled)
            await closeWithoutRuntime(
                runID: runID,
                conversationID: conversationID,
                cancelled: CancelledCalls(text: Self.wakeFailedToolResultText, reason: "wake_failed", claimedPark: claimed),
                marker: RunLifecycleTranscriptMarkerPayload(
                    kind: .run_errored,
                    runId: runID,
                    reason: "wake_failed",
                    terminalReason: ConversationRunTerminalReason(category: .failure, detail: "wake_failed")
                ),
                queue: .runEnded(.errored)
            )
            return
        }
        let cancel = wakingRuns.removeValue(forKey: runID) ?? nil
        if !repeatedCallIDs.isEmpty {
            await deps.inputAdmission.removeParks(conversationID: conversationID, runID: runID, toolCallIDs: repeatedCallIDs)
        }
        await setResourceRunStatus(.running, conversationID: conversationID)
        await publishParkEvent(.runWoken, conversationID: conversationID, runID: runID, toolCallID: parkedCallIDs.first, reason: reason.rawValue)
        if isNews { await notifyOwner(.woken, conversationID: conversationID, runID: runID) }
        Self.drain(stream)
        if cancel != nil {
            try? await cancelActiveRunForAPI(conversationID: conversationID, runID: runID)
        }
    }

    private func retryWake(conversationID: UUID, runID: UUID, toolCallID: String?, event: ParkWakeEvent) {
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(Self.wakeRetryDelay))
            // Through the in-process wait first: the run may have reopened and be waiting on this park.
            await self?.wakePark(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
        }
    }

    /// A refused wake ends the whole run: its other parks are cancelled. One waited on in this process settles
    /// itself; one nothing waits on yet is removed here, with its cancel hook.
    private func cancelSiblingParks(conversationID: UUID, runID: UUID) async {
        await cancelParkedApprovals(conversationID: conversationID, runID: runID)
        for park in await deps.inputAdmission.parks(conversationID: conversationID) where park.runId == runID && park.kind == .tool {
            guard let toolCallID = park.waitID else { continue }
            if await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: toolCallID), ParkWakeEvent(reason: .cancelled)) {
                continue
            }
            await deps.inputAdmission.removeParks(conversationID: conversationID, runID: runID, toolCallIDs: [toolCallID])
            await runParkCancelHook(park, reason: .cancelled)
        }
    }

    /// Whether this process is executing `runID` under a runtime.
    func holdsRuntime(conversationID: UUID, runID: UUID) async -> Bool {
        let lifecycle = await currentLifecycleSnapshot(for: conversationID)
        return lifecycle.currentStreamingRunID == runID && lifecycle.activeStreamingConversationID == conversationID
    }

    static let wakeRetryDelay: TimeInterval = 2

    enum WakeAdmission: Sendable {
        case admitted(ownerVerdict: Bool?)
        case refused(detail: String)
        /// The check couldn't finish before shutdown; the park stays and is re-armed by the next process.
        case stayParked
    }

    /// The wake check: the captured requester, re-resolved, and the conversation's lifecycle. An authority service
    /// that can't answer leaves the run parked; the wake is retried until the deferral window runs out.
    func wakeAuthority(_ inFlight: InFlightRunRecord, conversation: ModelConversation) async -> WakeAdmission {
        guard conversation.lifecycle == .active else {
            return .refused(detail: "conversation_\(conversation.lifecycle.rawValue)")
        }
        guard let requester = inFlight.requester else {
            return .refused(detail: "no_requester_capture")
        }
        let policy = RestartRecoveryPolicy.resolve(metadata: conversation.metadata, base: deps.restartRecovery.basePolicy)
        var attempt = 0
        let since = deps.restartRecovery.now
        while true {
            switch await checkRequesterAuthority(requester, conversation: conversation) {
            case .holds(let verdict):
                return .admitted(ownerVerdict: verdict)
            case .revoked:
                return .refused(detail: "wake_refused")
            case .unavailable:
                attempt += 1
                if deps.restartRecovery.now.timeIntervalSince(since) >= policy.authorityRetryWindow {
                    return .refused(detail: "authority_unavailable")
                }
                try? await Task.sleep(for: .seconds(Self.authorityRetryBackoff(attempt: attempt)))
                if deps.restartRecovery.isShuttingDown { return .stayParked }
            }
        }
    }

    /// A refused wake: the parked call is cancelled, the run closes with `run_errored` (`wake_refused`), and the queue
    /// is handled as for a refused restart.
    private func refuseWake(_ inFlight: InFlightRunRecord, claimed: ParkRecord, detail: String, conversationID: UUID) async {
        await cancelParkedApprovals(conversationID: conversationID, runID: inFlight.runId)
        await cancelParkedTools(conversationID: conversationID, runID: inFlight.runId, reason: .cancelled)
        await closeWithoutRuntime(
            runID: inFlight.runId,
            conversationID: conversationID,
            cancelled: CancelledCalls(text: Self.wakeRefusedToolResultText, reason: "wake_refused", claimedPark: claimed),
            marker: RunLifecycleTranscriptMarkerPayload(
                kind: .run_errored,
                runId: inFlight.runId,
                reason: detail,
                terminalReason: ConversationRunTerminalReason(category: .failure, detail: "wake_refused")
            ),
            queue: .restart(.refused, refusedPrincipal: inFlight.requester?.principal)
        )
    }

    // MARK: - Input and cancel while parked

    /// A steer from someone who could approve the parked call abandons the wait: the approval resolves as
    /// superseded, the call gets a denied result, and the steer is delivered after it.
    func supersedeApprovalParkIfAuthorized(conversationID: UUID, steerBy submitter: InputSubmitter) async {
        guard let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID) else { return }
        let parks = await deps.inputAdmission.parks(conversationID: conversationID).filter {
            $0.runId == inFlight.runId && $0.kind == .approval && $0.onInput == .supersede
        }
        for park in parks {
            let risk = park.approval?.placement?.risk ?? (park.approval?.isElevated == true ? .elevated : .execute)
            guard await hasApprovalAuthority(submitter, over: inFlight, conversationID: conversationID, risk: risk) else { continue }
            await resolveParkedApproval(
                park, status: .denied, source: ApprovalParkSource.superseded, reason: "superseded_by_newer_message",
                supersededBy: ParkWaker(submitter)
            )
        }
    }

    /// Whether `submitter` may decide about a run's calls. A sub-agent's calls belong to whoever may decide for the
    /// root run; its own requester is a run, not a person.
    func hasApprovalAuthority(
        _ submitter: InputSubmitter, over inFlight: InFlightRunRecord, conversationID: UUID, risk: RiskClass
    ) async -> Bool {
        var opener = inFlight.requester
        if opener?.isDelegation == true {
            let root = await toolApproval.rootConversationID(for: conversationID)
            opener = await deps.inputAdmission.inFlightRecord(conversationID: root)?.requester
        }
        return ApprovalAuthority(approvers: deps.toolPolicy.approvalApprovers).covers(
            principal: submitter.principal, ownerVerdict: submitter.senderIsOwner, opener: opener, risk: risk
        )
    }

    /// Resolves a run's parked approvals as denied so their waiters stop; the run itself is closed by the caller.
    func cancelParkedApprovals(conversationID: UUID, runID: UUID) async {
        for park in await deps.inputAdmission.parks(conversationID: conversationID) where park.runId == runID && park.kind == .approval {
            await resolveParkedApproval(park, status: .denied, source: ApprovalParkSource.cancelled, reason: "run_cancelled")
        }
    }

    func resolveParkedApproval(
        _ park: ParkRecord,
        status: ToolApprovalResolutionStatus,
        source: String,
        reason: String,
        kind: ToolApprovalResolutionKind = .runtimeAuto,
        supersededBy: ParkWaker? = nil
    ) async {
        guard let approval = park.approval else { return }
        await toolApproval.resolvePendingToolApproval(
            conversationID: approval.approvalConversationId,
            runID: park.runId,
            binding: ToolCallApprovalBinding.from(toolName: approval.toolName, arguments: Self.decodedArguments(approval.argumentsJSON)),
            route: approval.route,
            status: status,
            source: source,
            reason: reason,
            kind: kind,
            supersededBy: supersededBy
        )
    }

    // MARK: - Helpers

    private func appendWoken(conversationID: UUID, runID: UUID, toolCallIDs: [String], reason: ParkWakeReason) async {
        do {
            try await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .woken(runId: runID, toolCallIds: toolCallIDs, reason: reason)
            )
        } catch {
            deps.logger?.warning("[Park] run_woken marker failed conversationID=\(conversationID.uuidString): \(error)")
        }
        await publishParkEvent(.runWoken, conversationID: conversationID, runID: runID, toolCallID: toolCallIDs.first, reason: reason.rawValue)
    }

    func publishParkEvent(
        _ name: RuntimeLifecycleEventName,
        conversationID: UUID,
        runID: UUID,
        toolCallID: String?,
        reason: String?,
        park: ParkSummary? = nil
    ) async {
        await publishRuntimeLifecycleEventIfBound(
            RuntimeLifecycleEventPayload(
                name: name,
                conversationID: conversationID,
                runID: runID,
                toolCallID: toolCallID,
                reason: reason,
                park: park
            )
        )
    }

    func parkPolicy(conversationID: UUID) async -> ParkPolicy {
        ParkPolicy.resolve(
            metadata: await modelConversation(id: conversationID)?.metadata,
            base: deps.restartRecovery.baseParkPolicy
        )
    }

    func setResourceRunStatus(_ status: ConversationResourceRunStatus, conversationID: UUID) async {
        guard var conversation = await modelConversation(id: conversationID), conversation.resourceRunStatus != status else { return }
        conversation.resourceRunStatus = status
        await updateConversation(conversation)
    }

    static func encodedArguments(_ arguments: JSON) -> String {
        guard let data = try? JSONEncoder().encode(arguments), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func decodedArguments(_ text: String) -> JSON {
        (try? JSONDecoder().decode(JSON.self, from: Data(text.utf8))) ?? .object([:])
    }
}
