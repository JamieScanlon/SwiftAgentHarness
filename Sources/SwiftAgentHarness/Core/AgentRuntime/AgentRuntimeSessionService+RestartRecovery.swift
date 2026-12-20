import Foundation
import SwiftAgentKit

/// What restart recovery decided for one interrupted run.
struct RestartRecoveryDecision: Sendable, Equatable {
    var action: RunRecoveryAction
    var reason: String?
    /// The re-resolved sender verdict a `continued` run acts under.
    var ownerVerdict: Bool?
}

extension AgentRuntimeSessionService {
    // MARK: - Graceful shutdown

    /// Fences admission, notes every running run as stopped on purpose, and aborts running work without ending
    /// those runs: no `run_cancelled`, no tail strip, no queue disposition. The next process continues them.
    func prepareGracefulShutdown(grace: Duration = .seconds(2)) async {
        let environment = deps.restartRecovery
        environment.beginShutdown()
        let now = environment.now
        var running: [Task<Void, Error>] = []
        for info in await deps.persistenceDomain.listConversationInfo() {
            await deps.inputAdmission.markShutdown(conversationID: info.id, epoch: environment.epoch, at: now)
            if let task = await currentLifecycleSnapshot(for: info.id).generationTask {
                running.append(task)
                await cancelGeneration(for: info.id)
            }
        }
        if let task = await currentLifecycleSnapshot().generationTask {
            running.append(task)
            await cancelGeneration()
        }
        await Self.awaitWithinGrace(running, grace: grace)
    }

    /// Returns when every task has finished or the grace has passed, whichever is first. A task that ignores
    /// cancellation is left behind rather than waited for.
    static func awaitWithinGrace(_ tasks: [Task<Void, Error>], grace: Duration) async {
        guard !tasks.isEmpty else { return }
        let (signal, continuation) = AsyncStream<Void>.makeStream()
        let waiter = Task {
            for task in tasks { _ = await task.result }
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: grace)
            continuation.finish()
        }
        for await _ in signal {}
        waiter.cancel()
        timer.cancel()
    }

    /// A run stopped by a graceful shutdown rather than by anyone's cancel. A cancel that was already accepted
    /// still ends the run as cancelled.
    func isAbortedByShutdown(conversationID: UUID, runID: UUID) async -> Bool {
        guard deps.restartRecovery.isShuttingDown else { return false }
        return !(await deps.inputAdmission.isCancelling(conversationID: conversationID, runID: runID))
    }

    // MARK: - Startup

    /// Recovers every conversation an earlier process left with a run in flight. Parents are recovered before their
    /// sub-agent children, since a child's authority follows its parent's chain.
    func recoverAfterRestart() async {
        let infos = await deps.persistenceDomain.listConversationInfo()
        let ordered = infos.sorted { lhs, rhs in
            Self.lineageDepth(lhs, in: infos) < Self.lineageDepth(rhs, in: infos)
        }
        for info in ordered {
            await recoverConversation(conversationID: info.id)
        }
        await reportLostBackgroundTasks()
    }

    private static func lineageDepth(_ conversation: ModelConversation, in all: [ModelConversation]) -> Int {
        var depth = 0
        var cursor = conversation.parentConversationID
        var seen: Set<UUID> = [conversation.id]
        while let parent = cursor, seen.insert(parent).inserted {
            depth += 1
            cursor = all.first { $0.id == parent }?.parentConversationID
        }
        return depth
    }

    /// Recovery for one conversation, as startup runs it. Safe to run again: every step it takes is found already
    /// done on a second pass, so a restart in the middle of recovery neither loses a run nor continues it twice.
    func recoverConversation(conversationID: UUID) async {
        let environment = deps.restartRecovery
        let scan = await deps.persistenceDomain.transcriptRecoveryScan(conversationID: conversationID)
        let inFlight = await deps.inputAdmission.reconcileWithTranscript(conversationID: conversationID, scan: scan)
        await deps.inputAdmission.withdrawOutOfScope(conversationID: conversationID, scope: environment.resumeScope)

        let runtime = await currentLifecycleSnapshot(for: conversationID)
        if let inFlight {
            let ending = await environment.lifetimes.ending(of: inFlight.processEpoch)
            // A record of this process's own, or of a run it is streaming, is not an orphan.
            guard ending != .current, runtime.currentStreamingRunID != inFlight.runId else { return }
            let parks = await deps.inputAdmission.parks(conversationID: conversationID).filter { $0.runId == inFlight.runId }
            if !parks.isEmpty, inFlight.cancelling == nil {
                await rearmParkedRun(inFlight, parks: parks, conversationID: conversationID)
                return
            }
            await recoverInFlight(inFlight, ending: ending, scan: scan, conversationID: conversationID)
            return
        }
        await recoverUnrecordedRun(scan: scan, conversationID: conversationID, runtime: runtime)
    }

    /// A run left open in `rawEvents` with no in-flight record: opened by a path that recorded no requester. It is
    /// closed and refused; there is no authority to continue it under.
    private func recoverUnrecordedRun(
        scan: TranscriptRecoveryScan,
        conversationID: UUID,
        runtime: ChatRuntimeLifecycle
    ) async {
        let openRunIDs = await deps.persistenceDomain.runIDsRequiringDurableOrphanRepair(
            conversationID: conversationID,
            activeRuntimeRunID: runtime.currentStreamingRunID,
            activeRuntimeConversationID: runtime.activeStreamingConversationID
        )
        guard !openRunIDs.isEmpty else {
            let policy = await currentInputQueuePolicy(conversationID: conversationID)
            if runtime.generationTask == nil,
               let next = await deps.inputAdmission.reserveNextFollowupRun(conversationID: conversationID, drain: policy.followupDrain) {
                startFollowupRunAfterStartup(conversationID: conversationID, start: next)
            }
            return
        }
        for runID in openRunIDs {
            guard await closeInterruptedRun(
                runID: runID,
                cause: .crash,
                lastSeenAt: scan.lastEntryAtByRunID[runID] ?? deps.restartRecovery.now,
                decision: RestartRecoveryDecision(action: .refused, reason: "no_requester_capture"),
                conversationID: conversationID,
                detail: "stale_running_reconciled"
            ) else { return }
        }
        await finishNotContinued(
            conversationID: conversationID,
            interruptedRunID: openRunIDs[openRunIDs.count - 1],
            decision: RestartRecoveryDecision(action: .refused, reason: "no_requester_capture"),
            refusedPrincipal: nil
        )
    }

    private func recoverInFlight(
        _ inFlight: InFlightRunRecord,
        ending: ProcessLifetimeEnding,
        scan: TranscriptRecoveryScan,
        conversationID: UUID
    ) async {
        let runID = inFlight.runId
        let cause: RunInterruptionCause = ending == .crash ? .crash : .shutdown

        // A restart continuation whose runtime never started: its run is open under the continuation marker and is
        // recovered like any other interrupted run, below.
        if let orphan = scan.orphanedByRunID[runID] {
            // Interrupted before recovery finished with it on an earlier pass.
            if orphan.recovery?.action == .continued, let requester = inFlight.requester {
                let continuation = scan.continuationByContinuedRunID[runID]
                await continueInterruptedRun(
                    inFlight,
                    requester: requester,
                    ownerVerdict: nil,
                    existingContinuationMarker: continuation,
                    conversationID: conversationID
                )
            } else {
                let action = orphan.recovery?.action ?? .refused
                await finishNotContinued(
                    conversationID: conversationID,
                    interruptedRunID: runID,
                    decision: RestartRecoveryDecision(action: action, reason: orphan.recovery?.reason),
                    refusedPrincipal: action == .refused ? inFlight.requester?.principal : nil
                )
            }
            return
        }
        if let terminal = scan.terminalByRunID[runID] {
            // The run ended; only clearing its record was lost.
            let disposition: RunEndDisposition = switch terminal {
            case .run_errored?: .errored
            case .run_cancelled?: .cancelled(canceller: nil, pending: .keep)
            case .run_bounded?: .bounded
            default: .completed
            }
            let policy = await currentInputQueuePolicy(conversationID: conversationID)
            if let next = await deps.inputAdmission.runEnded(
                conversationID: conversationID,
                runID: runID,
                disposition: disposition,
                followupDrain: policy.followupDrain
            ) {
                startFollowupRunAfterStartup(conversationID: conversationID, start: next)
            }
            return
        }

        if inFlight.cancelling != nil {
            await finishCancelAfterRestart(inFlight, conversationID: conversationID)
            return
        }

        let decision = await decideRecovery(inFlight, cause: cause, scan: scan, conversationID: conversationID)
        switch decision {
        case .deferred(let deferral):
            await deferRecovery(inFlight, deferral: deferral, conversationID: conversationID)
        case .decided(let decided):
            await deps.inputAdmission.updateInFlight(conversationID: conversationID, runID: runID) { $0.deferral = nil }
            guard await closeInterruptedRun(
                runID: runID,
                cause: cause,
                lastSeenAt: scan.lastEntryAtByRunID[runID] ?? inFlight.openedAt,
                decision: decided,
                conversationID: conversationID
            ) else { return }
            if decided.action == .continued, let requester = inFlight.requester {
                await continueInterruptedRun(
                    inFlight,
                    requester: requester,
                    ownerVerdict: decided.ownerVerdict,
                    existingContinuationMarker: nil,
                    conversationID: conversationID
                )
            } else {
                await finishNotContinued(
                    conversationID: conversationID,
                    interruptedRunID: runID,
                    decision: decided,
                    refusedPrincipal: decided.action == .refused ? inFlight.requester?.principal : nil
                )
            }
        }
    }

    /// A cancel accepted before the process went away: the run closes as cancelled, never resumed.
    private func finishCancelAfterRestart(
        _ inFlight: InFlightRunRecord,
        conversationID: UUID
    ) async {
        await cancelParkedApprovals(conversationID: conversationID, runID: inFlight.runId)
        await cancelParkedTools(conversationID: conversationID, runID: inFlight.runId, reason: .cancelled)
        await closeWithoutRuntime(
            runID: inFlight.runId,
            conversationID: conversationID,
            cancelled: CancelledCalls(text: Self.cancelledToolResultText, reason: "user_cancelled"),
            marker: RunLifecycleTranscriptMarkerPayload(
                kind: .run_cancelled,
                runId: inFlight.runId,
                reason: "user_cancelled",
                terminalReason: ConversationRunTerminalReason(category: .externalCancellation, detail: "user_cancelled")
            ),
            queue: .runEnded(.cancelled(canceller: nil, pending: .keep))
        )
    }

    /// Cancels a run that holds no runtime: one whose recovery is deferred, a continuation still waiting for the
    /// recovery lane, or a parked run.
    func cancelRunWithoutRuntime(
        conversationID: UUID,
        runID: UUID,
        canceller: InputSubmitter?,
        pending: CancelPendingInputs,
        claimedPark: ParkRecord? = nil
    ) async {
        await cancelParkedApprovals(conversationID: conversationID, runID: runID)
        await cancelParkedTools(conversationID: conversationID, runID: runID, reason: .cancelled)
        let reason = takeCancellationReason(runID: runID) ?? "user_cancelled"
        await closeWithoutRuntime(
            runID: runID,
            conversationID: conversationID,
            cancelled: CancelledCalls(text: Self.cancelledToolResultText, reason: reason, claimedPark: claimedPark),
            marker: RunLifecycleTranscriptMarkerPayload(
                kind: .run_cancelled,
                runId: runID,
                reason: reason,
                terminalReason: ConversationRunTerminalReason(category: .externalCancellation, detail: reason)
            ),
            queue: .runEnded(.cancelled(canceller: canceller?.principal, pending: pending))
        )
    }

    static let cancelledToolResultText = "Not completed: the run was cancelled before this call finished."

    enum CloseQueueDisposition: Sendable {
        /// The end-of-run disposition, as for a run that ended under its runtime.
        case runEnded(RunEndDisposition)
        /// The disposition restart recovery applies for `action`.
        case restart(RunRecoveryAction, refusedPrincipal: String?)
    }

    /// The result for calls a closing run leaves that never started, or were parked and told to stop.
    struct CancelledCalls: Sendable {
        var text: String
        var reason: String
        /// A park already taken from the store to wake it.
        var claimedPark: ParkRecord?
    }

    /// Ends a run no runtime is executing: every unpaired call gets a result, then `marker` closes the run and the
    /// queue takes `queue`. Nothing is written if the marker can't be, so the next pass retries.
    ///
    /// The batch runs in order, so a parked call and those behind it are `cancelled`. A call the process lost before
    /// any park had started, and is `interrupted` whatever closes the run.
    func closeWithoutRuntime(
        runID: UUID,
        conversationID: UUID,
        cancelled: CancelledCalls,
        marker: RunLifecycleTranscriptMarkerPayload,
        queue: CloseQueueDisposition
    ) async {
        if let conversation = await modelConversation(id: conversationID) {
            var parked = await deps.inputAdmission.parks(conversationID: conversationID).filter { $0.runId == runID }
            if let claimed = cancelled.claimedPark { parked.append(claimed) }
            let parkedCallIDs = Set(parked.flatMap(\.toolCallIds))
            let unpaired = Self.interruptedToolResults(for: conversation.messages)
            let firstParked = unpaired.firstIndex { $0.toolCallId.map(parkedCallIDs.contains) ?? false } ?? unpaired.endIndex
            for (index, var result) in unpaired.enumerated() {
                let wasLost = index < firstParked
                if !wasLost { result.content = cancelled.text }
                var metadata = wasLost ? TranscriptEntryMetadata.interrupted : .cancelled(reason: cancelled.reason)
                if let callID = result.toolCallId {
                    metadata.details = await settledProgramDetails(
                        programCallID: callID, conversationID: conversationID, outcome: wasLost ? .interrupted : .cancelled
                    )
                }
                _ = try? await saveMessageToCache(
                    result,
                    for: conversationID,
                    expectedPreviousTailHarnessMessageID: nil,
                    transcriptRunID: runID,
                    transcriptMetadata: metadata
                )
            }
        }
        do {
            try await routingPersistRunLifecycleTranscriptMarker(conversationID: conversationID, payload: marker)
        } catch {
            deps.logger?.warning(
                "[RestartRecovery] \(marker.customType) marker failed conversationID=\(conversationID.uuidString) runID=\(runID.uuidString): \(error)"
            )
            return
        }
        await releaseRecoveryLane(runID: runID)
        await setConversationIdleAfterRecovery(conversationID: conversationID, runID: runID)
        let policy = await currentInputQueuePolicy(conversationID: conversationID)
        let next: FollowupRunStart?
        switch queue {
        case .runEnded(let disposition):
            next = await deps.inputAdmission.runEnded(
                conversationID: conversationID,
                runID: runID,
                disposition: disposition,
                followupDrain: policy.followupDrain
            )
        case .restart(let action, let refusedPrincipal):
            next = await deps.inputAdmission.applyRestartDisposition(
                conversationID: conversationID,
                interruptedRunID: runID,
                action: action,
                refusedPrincipal: refusedPrincipal,
                followupDrain: policy.followupDrain
            )
        }
        if let next {
            startFollowupRunAfterStartup(conversationID: conversationID, start: next)
        }
    }

    enum RecoveryVerdict: Sendable {
        case decided(RestartRecoveryDecision)
        case deferred(RecoveryDeferral)
    }

    /// The recovery action for an interrupted run: trigger chains go back to their trigger; everything else is
    /// continued only if policy, scope, the crash-loop limit, the requester's authority, and the gates all allow it,
    /// checked in that order.
    func decideRecovery(
        _ inFlight: InFlightRunRecord,
        cause: RunInterruptionCause,
        scan: TranscriptRecoveryScan,
        conversationID: UUID
    ) async -> RecoveryVerdict {
        let environment = deps.restartRecovery
        guard let conversation = await modelConversation(id: conversationID) else {
            return .decided(RestartRecoveryDecision(action: .refused, reason: "conversation_closed"))
        }
        guard let requester = inFlight.requester else {
            return .decided(RestartRecoveryDecision(action: .refused, reason: "no_requester_capture"))
        }
        if requester.isTriggerChain {
            return .decided(RestartRecoveryDecision(action: .triggerPolicy))
        }
        let policy = RestartRecoveryPolicy.resolve(metadata: conversation.metadata, base: environment.basePolicy)
        guard policy.autoContinue else {
            return .decided(RestartRecoveryDecision(action: .manual, reason: "auto_continue_off"))
        }
        if let scope = environment.resumeScope, inFlight.resumeScope != scope {
            return .decided(RestartRecoveryDecision(action: .scopeChanged, reason: "resume_scope_changed"))
        }
        if scan.crashRestarts(endingAt: inFlight.runId, currentCause: cause) >= policy.restartLimit, cause == .crash {
            return .decided(RestartRecoveryDecision(action: .restartLimit, reason: "crash_loop"))
        }
        switch await checkRequesterAuthority(requester, conversation: conversation) {
        case .revoked(let reason):
            return .decided(RestartRecoveryDecision(action: .refused, reason: reason))
        case .unavailable(let reason):
            let now = environment.now
            let since = inFlight.deferral?.since ?? now
            if now.timeIntervalSince(since) >= policy.authorityRetryWindow {
                return .decided(RestartRecoveryDecision(action: .refused, reason: "authority_unavailable"))
            }
            let attempts = (inFlight.deferral?.attempts ?? 0) + 1
            let backoff = min(Self.authorityRetryBackoff(attempt: attempts), max(1, since.addingTimeInterval(policy.authorityRetryWindow).timeIntervalSince(now)))
            return .deferred(RecoveryDeferral(reason: reason, since: since, nextAttemptAt: now.addingTimeInterval(backoff), attempts: attempts))
        case .holds(let ownerVerdict):
            guard conversation.lifecycle == .active else {
                return .decided(RestartRecoveryDecision(action: .refused, reason: "conversation_\(conversation.lifecycle.rawValue)"))
            }
            return .decided(RestartRecoveryDecision(action: .continued, ownerVerdict: ownerVerdict))
        }
    }

    static func authorityRetryBackoff(attempt: Int) -> TimeInterval {
        min(15 * pow(2, Double(max(0, attempt - 1))), 120)
    }

    /// Gives every unpaired tool call an `interrupted` result and appends `run_orphaned`, recording the action.
    /// Returns `false` when the marker could not be written; the caller then leaves the run for the next pass.
    @discardableResult
    private func closeInterruptedRun(
        runID: UUID,
        cause: RunInterruptionCause,
        lastSeenAt: Date,
        decision: RestartRecoveryDecision,
        conversationID: UUID,
        detail: String? = nil
    ) async -> Bool {
        if let conversation = await modelConversation(id: conversationID) {
            for result in Self.interruptedToolResults(for: conversation.messages) {
                _ = try? await saveMessageToCache(
                    result,
                    for: conversationID,
                    expectedPreviousTailHarnessMessageID: nil,
                    transcriptRunID: runID,
                    transcriptMetadata: await interruptedMetadata(for: result, conversationID: conversationID)
                )
            }
        }
        do {
            try await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .orphaned(
                    runId: runID,
                    cause: cause,
                    lastSeenAt: lastSeenAt,
                    recoveredAt: deps.restartRecovery.now,
                    action: decision.action,
                    reason: decision.reason,
                    detail: detail
                )
            )
        } catch {
            deps.logger?.warning("[RestartRecovery] run_orphaned marker failed conversationID=\(conversationID.uuidString) runID=\(runID.uuidString): \(error)")
            return false
        }
        if decision.action == .restartLimit {
            let suspects = await inFlightToolNames(conversationID: conversationID)
            deps.logger?.error(
                "[RestartRecovery] crash-loop limit reached conversationID=\(conversationID.uuidString) runID=\(runID.uuidString); in-flight tool calls: \(suspects)"
            )
        }
        return true
    }

    private func inFlightToolNames(conversationID: UUID) async -> [String] {
        guard let messages = await modelConversation(id: conversationID)?.messages,
              let head = messages.last(where: { $0.role == .assistant })
        else { return [] }
        return head.toolCalls.map(\.name)
    }

    /// Sets the conversation idle, applies the queue disposition, and publishes `run.recovered`.
    private func finishNotContinued(
        conversationID: UUID,
        interruptedRunID: UUID,
        decision: RestartRecoveryDecision,
        refusedPrincipal: String?
    ) async {
        await setConversationIdleAfterRecovery(conversationID: conversationID, runID: interruptedRunID)
        let policy = await currentInputQueuePolicy(conversationID: conversationID)
        let next = await deps.inputAdmission.applyRestartDisposition(
            conversationID: conversationID,
            interruptedRunID: interruptedRunID,
            action: decision.action,
            refusedPrincipal: refusedPrincipal,
            followupDrain: policy.followupDrain
        )
        await publishRunRecovered(conversationID: conversationID, runID: interruptedRunID, decision: decision, continuedRunID: nil)
        if let next {
            startFollowupRunAfterStartup(conversationID: conversationID, start: next)
        }
    }

    private func setConversationIdleAfterRecovery(conversationID: UUID, runID: UUID) async {
        guard var conversation = await modelConversation(id: conversationID) else { return }
        guard conversation.currentRunID == runID || conversation.currentRunID == nil || conversation.state != .idle else { return }
        conversation.currentRunID = nil
        conversation.state = .idle
        conversation.agenticPhase = .idle
        conversation.llmRequestPhase = nil
        if conversation.resourceRunStatus == .recovering {
            conversation.resourceRunStatus = .idle
        }
        await updateConversation(conversation)
    }

    private func deferRecovery(_ inFlight: InFlightRunRecord, deferral: RecoveryDeferral, conversationID: UUID) async {
        await deps.inputAdmission.updateInFlight(conversationID: conversationID, runID: inFlight.runId) {
            $0.deferral = deferral
        }
        if let requester = inFlight.requester, let conversation = await modelConversation(id: conversationID) {
            await deps.inputAdmission.holdForDeferredRecovery(
                conversationID: conversationID,
                runID: inFlight.runId,
                chainOpener: requester.submitter(),
                traits: await admissionRunTraits(for: conversation)
            )
        }
        if var conversation = await modelConversation(id: conversationID) {
            conversation.resourceRunStatus = .recovering
            await updateConversation(conversation)
        }
        deps.logger?.info(
            "[RestartRecovery] deferred conversationID=\(conversationID.uuidString) runID=\(inFlight.runId.uuidString) reason=\(deferral.reason) nextAttemptAt=\(deferral.nextAttemptAt)"
        )
        scheduleDeferredRecoveryRetry(conversationID: conversationID, at: deferral.nextAttemptAt)
    }

    private func scheduleDeferredRecoveryRetry(conversationID: UUID, at date: Date) {
        let delay = max(0, date.timeIntervalSince(deps.restartRecovery.now))
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !self.deps.restartRecovery.isShuttingDown else { return }
            await self.retryDeferredRecovery(conversationID: conversationID)
        }
    }

    /// Checks a deferred recovery's requester again; decides it once the check completes or the window runs out.
    func retryDeferredRecovery(conversationID: UUID) async {
        guard let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID),
              inFlight.deferral != nil
        else { return }
        let ending = await deps.restartRecovery.lifetimes.ending(of: inFlight.processEpoch)
        guard ending != .current else { return }
        let scan = await deps.persistenceDomain.transcriptRecoveryScan(conversationID: conversationID)
        await recoverInFlight(inFlight, ending: ending, scan: scan, conversationID: conversationID)
    }

    // MARK: - Continuation

    /// Appends the continuation's `run_continued` marker (cause `restart`), swaps in its in-flight record, reserves
    /// it in admission, and starts its runtime once the recovery lane has room.
    private func continueInterruptedRun(
        _ interrupted: InFlightRunRecord,
        requester: RequesterCapture,
        ownerVerdict: Bool?,
        existingContinuationMarker: RunLifecycleTranscriptMarkerPayload?,
        conversationID: UUID
    ) async {
        let environment = deps.restartRecovery
        guard let conversation = await modelConversation(id: conversationID) else { return }
        let runID = existingContinuationMarker?.runId ?? UUID()
        let markerID = existingContinuationMarker?.id ?? UUID()
        if existingContinuationMarker == nil {
            do {
                try await routingPersistRunLifecycleTranscriptMarker(
                    conversationID: conversationID,
                    payload: .restartContinued(
                        runId: runID,
                        continuesRunId: interrupted.runId,
                        actingAs: requester.principal,
                        id: markerID,
                        createdAt: environment.now
                    )
                )
            } catch {
                deps.logger?.warning("[RestartRecovery] run_continued marker failed conversationID=\(conversationID.uuidString): \(error)")
                await finishNotContinued(
                    conversationID: conversationID,
                    interruptedRunID: interrupted.runId,
                    decision: RestartRecoveryDecision(action: .refused, reason: "continuation_failed"),
                    refusedPrincipal: nil
                )
                return
            }
        }
        let scan = await deps.persistenceDomain.transcriptRecoveryScan(conversationID: conversationID)
        let runOptions = Self.remainingBudget(of: interrupted, scan: scan)
        let continuation = InFlightRunRecord(
            runId: runID,
            processEpoch: environment.epoch,
            requester: requester,
            openedBy: .continue,
            continueCause: .restart,
            continuesRunId: interrupted.runId,
            resumeScope: interrupted.resumeScope,
            openedAt: environment.now,
            runOptions: runOptions,
            turnProvenance: interrupted.turnProvenance
        )
        await deps.inputAdmission.replaceInFlight(conversationID: conversationID, with: continuation)

        let verdict: Bool?
        if let ownerVerdict {
            verdict = ownerVerdict
        } else if case .holds(let resolved) = await checkRequesterAuthority(requester, conversation: conversation) {
            verdict = resolved
        } else {
            verdict = nil
        }
        let chainOpener = requester.submitter(ownerVerdict: .some(verdict))
        let authority = environment.authorityChecker
        let context = RequesterAuthorityContext(
            conversationID: conversationID,
            ownerAccountID: conversation.ownerAccountID,
            lifecycle: conversation.lifecycle
        )
        // Steer checks run synchronously inside admission, so each steer's own authority is resolved first.
        var steerAuthority: [UUID: Bool] = [:]
        for steer in await deps.inputAdmission.pendingInputs(conversationID: conversationID)
        where steer.delivery == .steer && steer.targetRunId == interrupted.runId {
            if case .holds = await authority.check(steer.requester, context: context) {
                steerAuthority[steer.inputId] = true
            }
        }
        let held = steerAuthority
        await deps.inputAdmission.reserveRestartContinuation(
            conversationID: conversationID,
            interruptedRunID: interrupted.runId,
            runID: runID,
            chainOpener: chainOpener,
            traits: await admissionRunTraits(for: conversation),
            policy: await currentInputQueuePolicy(conversationID: conversationID),
            recheck: { held[$0.inputId] == true }
        )
        if var latest = await modelConversation(id: conversationID) {
            latest.currentRunID = runID
            if latest.resourceRunStatus == .recovering {
                latest.resourceRunStatus = .running
            }
            await updateConversation(latest)
        }
        await publishRunRecovered(
            conversationID: conversationID,
            runID: interrupted.runId,
            decision: RestartRecoveryDecision(action: .continued),
            continuedRunID: runID
        )

        let configuration = Self.turnConfiguration(
            restarting: continuation,
            capture: requester,
            ownerVerdict: verdict
        )
        Task.detached { [weak self] in
            await self?.startRestartContinuation(
                conversationID: conversationID,
                record: continuation,
                markerID: markerID,
                configuration: configuration
            )
        }
    }

    /// Opens the continuation's runtime on the recovery lane. Held steers land at its first boundary.
    func startRestartContinuation(
        conversationID: UUID,
        record: InFlightRunRecord,
        markerID: UUID,
        configuration: AgentRuntimeTurnConfiguration
    ) async {
        let environment = deps.restartRecovery
        await environment.startupFinished.wait()
        // A sub-agent child's continuation runs on the sub-agent lane like any child run. Its parent may be a
        // continuation waiting on it, so making it queue behind other continuations could deadlock.
        if record.requester?.isDelegation != true {
            await environment.recoveryLane.acquire()
            environment.noteRecoveryRun(record.runId)
        }
        // Cancelled, or the process began shutting down, while it waited.
        guard !environment.isShuttingDown,
              await deps.inputAdmission.inFlightRecord(conversationID: conversationID)?.runId == record.runId,
              let conversation = await modelConversation(id: conversationID)
        else {
            await releaseRecoveryLane(runID: record.runId)
            return
        }
        let admission = deps.inputAdmission
        let steers = await admission.drainSteering(conversationID: conversationID, runID: record.runId, closeIfEmpty: false)
        let steerMessages = steers.map { steer in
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
                runID: record.runId,
                configuration: Configuration(runtimeConfiguration: configuration),
                modelSelectionText: conversation.messages.last { $0.role == .user }?.content ?? "",
                shouldTouchCurrentMessagesProjection: false,
                durableOpening: DurableRunOpening(inFlight: record, deliveredInputIDs: steers.map(\.inputId))
            ) { _ in
                for steer in steerMessages {
                    _ = try await saveMessageToCache(
                        steer.message,
                        for: conversationID,
                        expectedPreviousTailHarnessMessageID: nil,
                        transcriptRunID: record.runId,
                        transcriptMetadata: steer.metadata
                    )
                }
                try await appendTurnCarrier(conversationID: conversationID, runID: record.runId)
                return RunOpening(anchorUserMessageID: nil, messageID: markerID)
            }
        } catch {
            deps.logger?.warning(
                "[RestartRecovery] continuation start failed conversationID=\(conversationID.uuidString) runID=\(record.runId.uuidString): \(error)"
            )
            await releaseRecoveryLane(runID: record.runId)
            // Its `run_continued` entry is written, so this run did open: someone may still `continue` it.
            await admission.retireInFlight(conversationID: conversationID, runID: record.runId)
            await admission.abandonReservation(
                conversationID: conversationID,
                runID: record.runId,
                returning: steers,
                holdReason: Self.followupHoldReason(for: error) ?? "start_failed"
            )
            if (try? await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: RunLifecycleTranscriptMarkerPayload(
                    kind: .run_errored,
                    runId: record.runId,
                    reason: "continuation_start_failed",
                    terminalReason: ConversationRunTerminalReason(category: .failure, detail: "continuation_start_failed")
                )
            )) == nil {
                deps.logger?.warning("[RestartRecovery] run_errored marker failed conversationID=\(conversationID.uuidString)")
            }
            await setConversationIdleAfterRecovery(conversationID: conversationID, runID: record.runId)
            return
        }
        for steer in steers {
            forgetPendingInputImages(inputID: steer.inputId)
            await admission.noteDelivered(steer, admission: .steer, runID: record.runId)
        }
        Self.drain(stream)
    }

    /// Starts a followup the queue disposition reserved, once startup has finished.
    func startFollowupRunAfterStartup(conversationID: UUID, start: FollowupRunStart) {
        let gate = deps.restartRecovery.startupFinished
        Task.detached { [weak self] in
            await gate.wait()
            await self?.startFollowupRun(conversationID: conversationID, start: start)
        }
    }

    func releaseRecoveryLane(runID: UUID) async {
        if deps.restartRecovery.finishRecoveryRun(runID) {
            await deps.restartRecovery.recoveryLane.release()
        }
    }

    /// A restart continuation inherits what is left of its chain's iteration budget.
    static func remainingBudget(of interrupted: InFlightRunRecord, scan: TranscriptRecoveryScan) -> PendingInputRunOptions? {
        guard var options = interrupted.runOptions, let budget = options.maxIterations else {
            return interrupted.runOptions
        }
        options.maxIterations = max(1, budget - scan.assistantTurns(of: interrupted.runId))
        return options
    }

    /// The continuation acts with its requester's trust and provenance, under the sender verdict as resolved now.
    static func turnConfiguration(
        restarting record: InFlightRunRecord,
        capture: RequesterCapture,
        ownerVerdict: Bool?
    ) -> AgentRuntimeTurnConfiguration {
        let provenance = record.turnProvenance ?? PendingInputTurnProvenance()
        let trustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(capture.trustLevel)
        var configuration = MessageOutputTurnConfiguration.forAPISend(
            enableTools: provenance.enableTools,
            enableAgents: provenance.enableAgents,
            expectedPreviousTailHarnessMessageID: nil,
            inputTrustRaw: trustRaw,
            resolvedInputTrustClass: MessageInputTrustCodec.safePolicyClass(raw: trustRaw),
            systemReminder: nil,
            originSurface: provenance.originSurface,
            originSenderID: provenance.originSenderID,
            originSenderIsOwner: ownerVerdict
        )
        configuration.applyRunOptions(record.runOptions)
        return configuration
    }

    private func publishRunRecovered(
        conversationID: UUID,
        runID: UUID,
        decision: RestartRecoveryDecision,
        continuedRunID: UUID?
    ) async {
        await publishRuntimeLifecycleEventIfBound(
            RuntimeLifecycleEventPayload(
                name: .runRecovered,
                conversationID: conversationID,
                runID: runID,
                reason: decision.reason,
                recoveryAction: decision.action,
                continuedRunID: continuedRunID
            )
        )
    }
}
