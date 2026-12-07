import EasyJSON
import Foundation
import SwiftAgentKit

/// How an in-process wait of a parked tool call ended.
struct ParkWakeEvent: Sendable {
    var reason: ParkWakeReason
    var signal: ToolParkSignal?
}

/// The in-process waits of parked tool calls. A slot is opened before the park is stored, so a wake that lands
/// between the store and the wait is kept rather than lost.
actor ParkWaiters {
    private enum Slot {
        case open
        case woken(ParkWakeEvent)
        case waiting(CheckedContinuation<ParkWakeEvent, Never>)
    }

    private var slots: [String: Slot] = [:]

    static func key(runID: UUID, toolCallID: String) -> String {
        "\(runID.uuidString)/\(toolCallID)"
    }

    func open(_ key: String) {
        slots[key] = .open
    }

    /// Wakes the wait. `false` when nothing in this process is waiting on `key`: the run holds no runtime.
    @discardableResult
    func fire(_ key: String, _ event: ParkWakeEvent) -> Bool {
        switch slots[key] {
        case .open?:
            slots[key] = .woken(event)
            return true
        case .waiting(let continuation)?:
            slots[key] = .woken(event)
            continuation.resume(returning: event)
            return true
        case .woken?:
            return true
        case nil:
            return false
        }
    }

    func wait(_ key: String) async -> ParkWakeEvent {
        if case .woken(let event)? = slots[key] { return event }
        return await withCheckedContinuation { slots[key] = .waiting($0) }
    }

    func close(_ key: String) {
        slots[key] = nil
    }
}

extension AgentRuntimeSessionService {
    static let toolSupersededResultText =
        "Superseded: the user sent a new message while this call was waiting, so the wait was abandoned. "
        + "Read the new message before deciding whether to make the call again."
    static let parkWithoutWakeSourceText =
        "Not completed: this call tried to wait with nothing that could wake it (no signal and no time)."
    static let parkNotStoredText = "Not completed: this call's wait could not be stored."

    // MARK: - Parking a tool call in process

    /// Stores the call's park and waits for its wake. The runtime stays with the run while this process lives; a
    /// restart re-arms the stored park instead.
    func parkToolCallAndWait(
        call: ToolCallRequest,
        park: ToolPark,
        conversationID: UUID,
        runID: UUID?
    ) async -> ParkWaitOutcome {
        guard let runID, let toolCallID = call.id else {
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: call.id, content: AgentLoopToolDispatch.parkUnsupportedText))
        }
        guard park.hasWakeSource else {
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.parkWithoutWakeSourceText))
        }
        let key = ParkWaiters.key(runID: runID, toolCallID: toolCallID)
        let waiters = parkWaiters
        await waiters.open(key)
        guard let record = await storeToolPark(park, call: call, conversationID: conversationID, runID: runID) else {
            await waiters.close(key)
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.parkNotStoredText))
        }
        let event = await withTaskCancellationHandler {
            await waiters.wait(key)
        } onCancel: {
            Task { await waiters.fire(key, ParkWakeEvent(reason: .cancelled)) }
        }
        await waiters.close(key)
        guard await wakeInProcessPark(conversationID: conversationID, runID: runID, toolCallID: toolCallID, reason: event.reason) else {
            // Shutdown kept the park for the next process; this result is never written.
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.cancelledToolResultText))
        }
        return await outcome(of: event, park: record, toolCallID: toolCallID)
    }

    /// What a woken tool park does next: run the tool again, or (cancelled, superseded) settle without running it.
    private func outcome(of event: ParkWakeEvent, park: ParkRecord, toolCallID: String) async -> ParkWaitOutcome {
        switch event.reason {
        case .cancelled:
            await runParkCancelHook(park, reason: .cancelled)
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.cancelledToolResultText))
        case .superseded:
            await runParkCancelHook(park, reason: .superseded)
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.toolSupersededResultText))
        case .signal, .until, .children, .deadline:
            return .rerun(ToolParkWake(reason: event.reason, signal: event.signal, checkpoint: park.checkpointJSON.map(Self.decodedArguments)))
        }
    }

    /// `run_parked` first, then the park record, then the timers for its `until` and deadline.
    private func storeToolPark(_ park: ToolPark, call: ToolCallRequest, conversationID: UUID, runID: UUID) async -> ParkRecord? {
        guard let toolCallID = call.id else { return nil }
        let parkedAt = deps.restartRecovery.now
        let maxDuration = await parkPolicy(conversationID: conversationID).maxParkDuration
        let deadline = park.until ?? parkedAt.addingTimeInterval(maxDuration)
        let wake = ParkWakeSources(signals: park.signals, until: park.until)
        do {
            try await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .parked(runId: runID, toolCallIds: [toolCallID], wake: wake, parkedAt: parkedAt)
            )
        } catch {
            deps.logger?.warning("[Park] run_parked marker failed conversationID=\(conversationID.uuidString): \(error)")
            return nil
        }
        let record = ParkRecord(
            runId: runID,
            toolCallIds: [toolCallID],
            kind: .tool,
            wake: wake,
            deadline: deadline,
            checkpointJSON: park.checkpoint.map(Self.encodedArguments),
            onInput: park.onInput,
            parkedAt: parkedAt,
            approval: nil,
            toolName: call.name,
            signalRules: park.signalRules.isEmpty ? nil : park.signalRules
        )
        await deps.inputAdmission.addPark(conversationID: conversationID, park: record)
        await setResourceRunStatus(.parked, conversationID: conversationID)
        await publishRuntimeLifecycleEventIfBound(
            RuntimeLifecycleEventPayload(name: .runParked, conversationID: conversationID, runID: runID, toolCallID: toolCallID)
        )
        armToolParkTimers(record, conversationID: conversationID)
        return record
    }

    /// Wakes a tool park at its `until`, and at its deadline if that comes first or there is no `until`.
    func armToolParkTimers(_ park: ParkRecord, conversationID: UUID) {
        guard let toolCallID = park.toolCallIds.first else { return }
        if let until = park.wake.until, until <= park.deadline {
            scheduleToolParkWake(park, toolCallID: toolCallID, conversationID: conversationID, at: until, reason: .until)
        } else {
            scheduleToolParkWake(park, toolCallID: toolCallID, conversationID: conversationID, at: park.deadline, reason: .deadline)
        }
    }

    private func scheduleToolParkWake(
        _ park: ParkRecord,
        toolCallID: String,
        conversationID: UUID,
        at time: Date,
        reason: ParkWakeReason
    ) {
        let delay = max(0, time.timeIntervalSince(deps.restartRecovery.now))
        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            guard await self.deps.inputAdmission.parks(conversationID: conversationID).contains(where: {
                $0.runId == park.runId && $0.toolCallIds.contains(toolCallID) && $0.parkedAt == park.parkedAt
            }) else { return }
            await self.wakeToolPark(conversationID: conversationID, runID: park.runId, toolCallID: toolCallID, event: ParkWakeEvent(reason: reason))
        }
    }

    /// Wakes a parked tool call wherever it waits: the in-process wait if this process holds its runtime, otherwise
    /// a wake admitted like a continuation.
    func wakeToolPark(conversationID: UUID, runID: UUID, toolCallID: String, event: ParkWakeEvent) async {
        if await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: toolCallID), event) { return }
        await deps.restartRecovery.startupFinished.wait()
        await wakeParkedRun(conversationID: conversationID, runID: runID, toolCallID: toolCallID, reason: event.reason)
    }

    /// The wake a run reopened for a parked tool call carries for it: the signal value committed for one of the
    /// park's keys, and the checkpoint. Stored for the turn loop to take when it reruns the call.
    func stageResumedWake(_ park: ParkRecord, toolCallID: String, reason: ParkWakeReason, conversationID: UUID) async {
        var signal: ToolParkSignal?
        if reason == .signal {
            for key in park.wake.signals {
                if let stored = await deps.inputAdmission.storedSignal(conversationID: conversationID, runID: park.runId, key: key),
                   let valueJSON = stored.valueJSON {
                    signal = ToolParkSignal(key: key, value: Self.decodedArguments(valueJSON))
                    break
                }
            }
        }
        let wakeKey = ParkWaiters.key(runID: park.runId, toolCallID: toolCallID)
        resumedWakes[wakeKey] = await outcome(of: ParkWakeEvent(reason: reason, signal: signal), park: park, toolCallID: toolCallID)
    }

    func takeResumedWake(conversationID: UUID, runID: UUID?, toolCallID: String?) -> ParkWaitOutcome? {
        _ = conversationID
        guard let runID, let toolCallID else { return nil }
        return resumedWakes.removeValue(forKey: ParkWaiters.key(runID: runID, toolCallID: toolCallID))
    }

    // MARK: - Restart

    /// A tool park left by an earlier process: its timers run again, and a signal committed before the process went
    /// away wakes it now.
    func rearmToolPark(_ park: ParkRecord, conversationID: UUID) async {
        guard let toolCallID = park.toolCallIds.first else { return }
        let maxDuration = await parkPolicy(conversationID: conversationID).maxParkDuration
        var bounded = park
        if park.wake.until == nil {
            bounded.deadline = min(park.deadline, park.parkedAt.addingTimeInterval(maxDuration))
        }
        armToolParkTimers(bounded, conversationID: conversationID)
        for key in park.wake.signals {
            if await deps.inputAdmission.storedSignal(conversationID: conversationID, runID: park.runId, key: key)?.valueJSON != nil {
                Task.detached { [weak self] in
                    await self?.wakeToolPark(
                        conversationID: conversationID,
                        runID: park.runId,
                        toolCallID: toolCallID,
                        event: ParkWakeEvent(reason: .signal)
                    )
                }
                return
            }
        }
    }

    // MARK: - Signals

    /// Delivers a signal to a parked call. The sender is checked against the key's rule as things stand now, and the
    /// value is committed before this returns.
    func signalRun(
        conversationID: UUID,
        runID: UUID,
        key: String,
        value: JSON,
        sender: SignalSender
    ) async -> SignalDeliveryResult {
        let admission = deps.inputAdmission
        guard let park = await admission.parks(conversationID: conversationID).first(where: {
            $0.runId == runID && $0.kind == .tool && $0.wake.signals.contains(key)
        }) else {
            if let stored = await admission.storedSignal(conversationID: conversationID, runID: runID, key: key) {
                return stored.valueJSON == nil ? .closed : .duplicate
            }
            return .notFound
        }
        guard let inFlight = await admission.inFlightRecord(conversationID: conversationID), inFlight.runId == runID,
              let conversation = await modelConversation(id: conversationID)
        else { return .notFound }
        let rule = park.signalRules?[key] ?? .cancelAuthority
        guard await isAuthorized(sender, by: rule, over: inFlight, conversation: conversation) else { return .forbidden }
        let delivered = await admission.deliverSignal(
            conversationID: conversationID,
            runID: runID,
            key: key,
            valueJSON: Self.encodedArguments(value)
        )
        guard delivered.result == .delivered, let toolCallID = park.toolCallIds.first else { return delivered.result }
        let event = ParkWakeEvent(reason: .signal, signal: ToolParkSignal(key: key, value: value))
        if await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: toolCallID), event) { return .delivered }
        Task.detached { [weak self] in
            await self?.wakeToolPark(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
        }
        return .delivered
    }

    private func isAuthorized(
        _ sender: SignalSender,
        by rule: SignalAuthorizationRule,
        over inFlight: InFlightRunRecord,
        conversation: ModelConversation
    ) async -> Bool {
        switch (rule, sender) {
        case (.webhookRoute(let route), .webhook(let sent)):
            return route == sent
        case (.webhookRoute, .submitter), (_, .webhook):
            return false
        case (.approvalAuthority, .submitter(let submitter)):
            return Self.hasApprovalAuthority(submitter, over: inFlight)
        case (.cancelAuthority, .submitter(let submitter)):
            return Self.hasCancelAuthority(submitter, over: inFlight)
        case (.principals(let allowed), .submitter(let submitter)):
            guard allowed.contains(submitter.principal) else { return false }
            if case .holds = await checkRequesterAuthority(RequesterCapture(submitter: submitter), conversation: conversation) {
                return true
            }
            return false
        }
    }

    /// Who may cancel a run, and so pause, resume or signal it by default: the run chain's opener or the owner.
    static func hasCancelAuthority(_ submitter: InputSubmitter, over inFlight: InFlightRunRecord) -> Bool {
        submitter.senderIsOwner == true || submitter.principal == inFlight.requester?.principal
    }

    // MARK: - Cancel and supersede

    func runParkCancelHook(_ park: ParkRecord, reason: ParkWakeReason) async {
        guard park.kind == .tool, let toolName = park.toolName, let toolCallID = park.toolCallIds.first,
              let hook = deps.restartRecovery.parkCancelHook(toolName: toolName)
        else { return }
        await hook(toolCallID, park.checkpointJSON.map(Self.decodedArguments), reason)
    }

    /// Runs the cancel hooks of a run's parked tool calls; the run itself is closed by the caller.
    func cancelParkedTools(conversationID: UUID, runID: UUID, reason: ParkWakeReason) async {
        for park in await deps.inputAdmission.parks(conversationID: conversationID) where park.runId == runID && park.kind == .tool {
            await runParkCancelHook(park, reason: reason)
        }
    }

    /// A steer from someone with approval authority abandons a tool park that declared `onInput: supersede`.
    func supersedeToolParksIfAuthorized(conversationID: UUID, steerBy submitter: InputSubmitter) async {
        guard let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID),
              Self.hasApprovalAuthority(submitter, over: inFlight)
        else { return }
        let parks = await deps.inputAdmission.parks(conversationID: conversationID).filter {
            $0.runId == inFlight.runId && $0.kind == .tool && $0.onInput == .supersede
        }
        for park in parks {
            guard let toolCallID = park.toolCallIds.first else { continue }
            let runID = park.runId
            Task.detached { [weak self] in
                await self?.wakeToolPark(
                    conversationID: conversationID,
                    runID: runID,
                    toolCallID: toolCallID,
                    event: ParkWakeEvent(reason: .superseded)
                )
            }
        }
    }
}
