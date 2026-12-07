import Foundation
import SwiftAgentKit

/// What the loop does at a steering boundary once any pause there has settled.
enum PauseBoundaryOutcome: Sendable, Equatable {
    /// No pause was requested.
    case carryOn
    /// The run paused here and was resumed; steers sent meanwhile go in before the next model call.
    case resumed
    /// The resume wasn't admitted; the run ends failed with this detail.
    case failed(String)
}

extension AgentRuntimeSessionService {
    // MARK: - Pause and resume

    /// Asks the run to park at its next steering boundary. Anyone who may cancel the run may pause it. A retry under
    /// the request id of an accepted pause changes nothing.
    func pauseRun(
        conversationID: UUID,
        runID: UUID,
        until: Date?,
        requester: InputSubmitter,
        requestId: String? = nil
    ) async throws -> RunControlState {
        let inFlight = try await controllableRun(conversationID: conversationID, runID: runID, requester: requester)
        let now = deps.restartRecovery.now
        if let until, until <= now { throw RunControlError.invalidUntil }
        let request = PauseRequest(at: now, until: until, by: requester.principal)
        switch await deps.inputAdmission.requestPause(conversationID: conversationID, runID: inFlight.runId, request: request, requestId: requestId) {
        case .requested, .alreadyPaused:
            return .pauseRequested
        case .parked:
            throw RunControlError.runParked
        case .notInFlight:
            throw RunControlError.runNotInFlight
        case .requestIdReused:
            throw RunControlError.requestIdReused
        }
    }

    /// Wakes a paused run with its `resume` signal, or clears a pause it hasn't reached yet.
    func resumeRun(conversationID: UUID, runID: UUID, requester: InputSubmitter, requestId: String? = nil) async throws -> RunControlState {
        _ = try await controllableRun(conversationID: conversationID, runID: runID, requester: requester)
        let outcome = await deps.inputAdmission.resumePause(
            conversationID: conversationID,
            runID: runID,
            requestId: requestId,
            principal: requester.principal,
            clearingRequest: true
        )
        switch outcome {
        case .woke:
            await wakePause(conversationID: conversationID, runID: runID)
            return .running
        case .cleared, .alreadyResumed, .replayed:
            return .running
        case .notPaused:
            throw RunControlError.runNotPaused
        case .notInFlight:
            throw RunControlError.runNotInFlight
        case .requestIdReused:
            throw RunControlError.requestIdReused
        }
    }

    /// The run in flight, if `requester` may control it: the run chain's opener or the conversation's owner.
    private func controllableRun(conversationID: UUID, runID: UUID, requester: InputSubmitter) async throws -> InFlightRunRecord {
        if deps.restartRecovery.isShuttingDown {
            throw RunControlError.shuttingDown(retryAfterSeconds: RestartRecoveryEnvironment.shutdownRetryAfterSeconds)
        }
        guard await modelConversation(id: conversationID) != nil else {
            throw ConversationServiceError.conversationNotFound
        }
        guard let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID), inFlight.runId == runID,
              await deps.inputAdmission.liveRun(conversationID: conversationID)?.runID == runID
        else { throw RunControlError.runNotInFlight }
        guard Self.hasCancelAuthority(requester, over: inFlight) else { throw RunControlError.forbidden }
        return inFlight
    }

    /// The signal endpoint's `resume` for a paused run. The caller has checked who sent it.
    func deliverResume(conversationID: UUID, runID: UUID, requestId: String?, principal: String?) async -> SignalDeliveryResult {
        let outcome = await deps.inputAdmission.resumePause(
            conversationID: conversationID,
            runID: runID,
            requestId: requestId,
            principal: principal,
            clearingRequest: false
        )
        switch outcome {
        case .woke:
            await wakePause(conversationID: conversationID, runID: runID)
            return .delivered
        case .replayed:
            return .delivered
        case .alreadyResumed, .requestIdReused:
            return .duplicate
        case .cleared, .notPaused, .notInFlight:
            return .notFound
        }
    }

    /// Wakes a pause whose `resume` is committed: the waiting runtime if this process holds it, else a reopen.
    private func wakePause(conversationID: UUID, runID: UUID) async {
        let event = ParkWakeEvent(reason: .signal)
        if await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: ParkRecord.pauseWaitKey), event) { return }
        Task.detached { [weak self] in
            await self?.wakePark(conversationID: conversationID, runID: runID, toolCallID: nil, event: event)
        }
    }

    // MARK: - The boundary

    /// At a steering boundary: parks the run if a pause was requested and waits for its resume. Cancelling the run
    /// while it waits throws `CancellationError`, as for any cancelled run.
    func parkForPauseIfRequested(conversationID: UUID, runID: UUID) async throws -> PauseBoundaryOutcome {
        guard let request = await deps.inputAdmission.inFlightRecord(conversationID: conversationID)?.pauseRequested,
              await deps.inputAdmission.inFlightRecord(conversationID: conversationID)?.runId == runID
        else { return .carryOn }
        let key = ParkWaiters.key(runID: runID, toolCallID: ParkRecord.pauseWaitKey)
        let waiters = parkWaiters
        await waiters.open(key)
        guard await storePausePark(request, conversationID: conversationID, runID: runID) else {
            await waiters.close(key)
            return .carryOn
        }
        let event = await withTaskCancellationHandler {
            await waiters.wait(key)
        } onCancel: {
            Task { await waiters.fire(key, ParkWakeEvent(reason: .cancelled)) }
        }
        guard event.reason != .cancelled else {
            await waiters.close(key)
            throw CancellationError()
        }
        let wake = await wakeInProcessPark(conversationID: conversationID, runID: runID, toolCallID: nil, reason: event.reason)
        await waiters.close(key)
        switch wake {
        case .proceed:
            return .resumed
        case .abortedByShutdown:
            throw CancellationError()
        case .refused:
            return .failed(takeRunFailure(runID: runID) ?? "wake_refused")
        }
    }

    /// `run_parked` first, then the park record, taken together with the request. `false` when a resume cleared the
    /// request in between (the entry is then closed with `run_woken` at once) or the entry couldn't be written.
    private func storePausePark(_ request: PauseRequest, conversationID: UUID, runID: UUID) async -> Bool {
        let parkedAt = deps.restartRecovery.now
        let cap = parkedAt.addingTimeInterval(await parkPolicy(conversationID: conversationID).maxParkDuration)
        let wake = ParkWakeSources(signals: [ParkRecord.resumeSignalKey], until: request.until)
        do {
            try await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .parked(runId: runID, toolCallIds: [], wake: wake, parkedAt: parkedAt)
            )
        } catch {
            deps.logger?.warning("[Pause] run_parked marker failed conversationID=\(conversationID.uuidString): \(error)")
            _ = await deps.inputAdmission.clearPauseRequest(conversationID: conversationID, runID: runID)
            return false
        }
        let park = ParkRecord(
            runId: runID,
            toolCallIds: [],
            kind: .pause,
            wake: wake,
            deadline: min(request.until ?? cap, cap),
            onInput: .wait,
            parkedAt: parkedAt,
            approval: nil
        )
        guard await deps.inputAdmission.beginPause(conversationID: conversationID, park: park) else {
            try? await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .woken(runId: runID, toolCallIds: [], reason: .signal)
            )
            return false
        }
        await setResourceRunStatus(.parked, conversationID: conversationID)
        await publishRuntimeLifecycleEventIfBound(
            RuntimeLifecycleEventPayload(name: .runParked, conversationID: conversationID, runID: runID, reason: "pause", park: ParkSummary(park))
        )
        armPauseExpiry(park, conversationID: conversationID)
        return true
    }

    // MARK: - Expiry and restart

    /// A pause ends at its `until`, or at the longest park allowed; `onPauseExpiry` then resumes or cancels it.
    private func armPauseExpiry(_ park: ParkRecord, conversationID: UUID) {
        let reason: ParkWakeReason = park.wake.until.map { $0 <= park.deadline } == true ? .until : .deadline
        let delay = max(0, park.deadline.timeIntervalSince(deps.restartRecovery.now))
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            await self.deps.restartRecovery.startupFinished.wait()
            await self.pauseExpired(park, conversationID: conversationID, reason: reason)
        }
    }

    /// Acts only on the pause the expiry was armed for, and never once this process is shutting down: the next
    /// process re-arms the park.
    private func pauseExpired(_ park: ParkRecord, conversationID: UUID, reason: ParkWakeReason) async {
        let policy = await parkPolicy(conversationID: conversationID)
        guard !deps.restartRecovery.isShuttingDown else { return }
        switch policy.onPauseExpiry {
        case .resume:
            guard await deps.inputAdmission.parks(conversationID: conversationID).contains(where: {
                $0.runId == park.runId && $0.kind == .pause && $0.isParked(at: park.parkedAt)
            }) else { return }
            await wakePark(conversationID: conversationID, runID: park.runId, toolCallID: nil, event: ParkWakeEvent(reason: reason))
        case .cancel:
            guard await deps.inputAdmission.claimPausePark(conversationID: conversationID, runID: park.runId, parkedAt: park.parkedAt)
            else { return }
            noteCancellationReason(Self.pauseExpiredReason, runID: park.runId)
            do {
                _ = try await cancelActiveRunForAPI(conversationID: conversationID, runID: park.runId, canceller: nil, pending: .keep)
            } catch {
                deps.logger?.warning("[Pause] expiry cancel failed conversationID=\(conversationID.uuidString): \(error)")
                await deps.inputAdmission.restorePark(conversationID: conversationID, park: park)
            }
        }
    }

    static let pauseExpiredReason = "pause_expired"

    /// A pause left by an earlier process: its expiry runs again, and a resume committed before the process went
    /// away wakes it now.
    func rearmPausePark(_ park: ParkRecord, conversationID: UUID) async {
        let maxDuration = await parkPolicy(conversationID: conversationID).maxParkDuration
        var bounded = park
        bounded.deadline = min(park.deadline, park.parkedAt.addingTimeInterval(maxDuration))
        armPauseExpiry(bounded, conversationID: conversationID)
        if let stored = await deps.inputAdmission.storedSignal(conversationID: conversationID, runID: park.runId, key: ParkRecord.resumeSignalKey),
           stored.valueJSON != nil, stored.at >= park.parkedAt {
            Task.detached { [weak self] in
                await self?.wakePark(conversationID: conversationID, runID: park.runId, toolCallID: nil, event: ParkWakeEvent(reason: .signal))
            }
        }
    }
}
