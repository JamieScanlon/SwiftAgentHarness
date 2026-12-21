import EasyJSON
import Foundation
import SwiftAgentKit

/// How an in-process wait of a parked tool call ended.
struct ParkWakeEvent: Sendable {
    var reason: ParkWakeReason
    var signal: ToolParkSignal?
    /// Who ended the wait by deciding an approval or by steering. Who sent a signal is stored with the signal.
    var wokenBy: ParkWaker?
}

/// The in-process waits of parked tool calls. A slot is opened before the park is stored, so a wake that lands
/// between the store and the wait is kept rather than lost.
actor ParkWaiters {
    private enum Slot {
        case open
        case woken(ParkWakeEvent)
        case waiting(CheckedContinuation<ParkWakeEvent, Never>)
        /// Waited on together with other keys.
        case waitingAny(UUID)
    }

    private struct Group {
        var keys: [String]
        var continuation: CheckedContinuation<(key: String, event: ParkWakeEvent), Never>
    }

    private var groups: [UUID: Group] = [:]

    private var slots: [String: Slot] = [:]

    static func key(runID: UUID, toolCallID: String) -> String {
        "\(runID.uuidString)/\(toolCallID)"
    }

    func open(_ key: String) {
        slots[key] = .open
    }

    /// Opens a slot that isn't open yet, keeping a wake one already holds.
    func openIfNeeded(_ key: String) {
        if slots[key] == nil { slots[key] = .open }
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
        case .waitingAny(let id)?:
            guard let group = groups.removeValue(forKey: id) else { return false }
            for waited in group.keys { slots[waited] = .open }
            slots[key] = .woken(event)
            group.continuation.resume(returning: (key, event))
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

    /// The first wake on any of `keys`, which must be open. The other keys stay open and keep the wakes they get.
    func waitAny(_ keys: [String]) async -> (key: String, event: ParkWakeEvent) {
        var woken: (key: String, event: ParkWakeEvent)?
        for key in keys {
            guard case .woken(let event)? = slots[key] else { continue }
            if event.reason == .cancelled { return (key, event) }
            if woken == nil { woken = (key, event) }
        }
        if let woken { return woken }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            groups[id] = Group(keys: keys, continuation: continuation)
            for key in keys { slots[key] = .waitingAny(id) }
        }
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
    static let parkNotStoredText = "Not completed: this call's wait could not be stored, so what it had started may or may not have finished. "
        + "Check the current state before making it again."

    static let notRunAfterRunFailureText = "Not run: the run ended before this call started."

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
        if let nested = park.nested {
            return await parkProgramAndWait(nested, programCallID: toolCallID, conversationID: conversationID, runID: runID)
        }
        guard park.hasWakeSource else {
            return .settled(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.parkWithoutWakeSourceText))
        }
        if park.elicitation != nil, !(await toolApproval.canAskPerson(conversationID: conversationID, runID: runID)) {
            return .rerun(ToolParkWake(reason: .deadline, checkpoint: park.checkpoint, nobodyToAsk: true, toolCallID: toolCallID))
        }
        let key = ParkWaiters.key(runID: runID, toolCallID: toolCallID)
        await parkWaiters.open(key)
        guard let record = await storeToolPark(park, call: call, conversationID: conversationID, runID: runID) else {
            await parkWaiters.close(key)
            return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.parkNotStoredText), .interrupted)
        }
        if record.onInput == .supersede {
            await supersedeParksForPendingSteers(conversationID: conversationID, runID: runID)
        }
        return await awaitToolPark(record, toolCallID: toolCallID, conversationID: conversationID)
    }

    /// Waits on a park an earlier process stored, for a run woken in this one. `nil` when the call has no stored park.
    func waitForStoredToolPark(call: ToolCallRequest, conversationID: UUID, runID: UUID?) async -> ParkWaitOutcome? {
        guard let runID, let toolCallID = call.id else { return nil }
        let stored = { [deps] in
            await deps.inputAdmission.parks(conversationID: conversationID).first {
                $0.runId == runID && $0.kind == .tool && $0.nestedCallID == nil && $0.toolCallIds.contains(toolCallID)
            }
        }
        let nested = await nestedParks(programCallID: toolCallID, conversationID: conversationID, runID: runID)
        if !nested.isEmpty {
            return await parkProgramAndWait(
                nested.compactMap { park in
                    park.nestedCallID.map { NestedToolPark(nestedCallID: $0, toolName: park.toolName ?? "", park: nil) }
                },
                programCallID: toolCallID, conversationID: conversationID, runID: runID
            )
        }
        guard await stored() != nil else { return nil }
        let key = ParkWaiters.key(runID: runID, toolCallID: toolCallID)
        await parkWaiters.open(key)
        // Opening the slot first means a wake from here on is kept; one that came before it finds the park again.
        guard let record = await stored() else {
            await parkWaiters.close(key)
            return nil
        }
        if let signal = await committedSignal(for: record, conversationID: conversationID) {
            await parkWaiters.fire(key, ParkWakeEvent(reason: .signal, signal: signal))
        }
        return await awaitToolPark(record, toolCallID: toolCallID, conversationID: conversationID)
    }

    /// Tool calls of `runID` whose parks are stored.
    func storedToolParkCallIDs(conversationID: UUID, runID: UUID?) async -> Set<String> {
        guard let runID else { return [] }
        return Set(
            await deps.inputAdmission.parks(conversationID: conversationID)
                .filter { $0.runId == runID && ($0.kind == .tool || $0.programCallID != nil) }
                .flatMap(\.toolCallIds)
        )
    }

    /// The slot stays woken until the park is consumed, so a second wake source arriving meanwhile is absorbed rather
    /// than taken for a run with no runtime.
    private func awaitToolPark(_ record: ParkRecord, toolCallID: String, conversationID: UUID) async -> ParkWaitOutcome {
        let runID = record.runId
        let key = ParkWaiters.key(runID: runID, toolCallID: toolCallID)
        let waiters = parkWaiters
        var event = await withTaskCancellationHandler {
            await waiters.wait(key)
        } onCancel: {
            Task { await waiters.fire(key, ParkWakeEvent(reason: .cancelled)) }
        }
        if event.reason == .signal, event.signal == nil {
            event.signal = await committedSignal(for: record, conversationID: conversationID)
        }
        let wake = await wakeInProcessPark(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
        await waiters.close(key)
        switch wake {
        case .abortedByShutdown:
            // Shutdown kept the park for the next process; this result is never written.
            return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.cancelledToolResultText), .cancelled(reason: "run_cancelled"))
        case .refused:
            await runParkCancelHook(record, reason: .cancelled)
            return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.wakeRefusedToolResultText), .cancelled(reason: "wake_refused"))
        case .proceed:
            return await outcome(of: event, park: record, toolCallID: toolCallID)
        }
    }

    /// The value committed for one of the park's keys since it parked.
    func committedSignal(for park: ParkRecord, conversationID: UUID) async -> ToolParkSignal? {
        for key in park.wake.signals {
            if let stored = await deps.inputAdmission.storedSignal(conversationID: conversationID, runID: park.runId, key: key),
               let valueJSON = stored.valueJSON, stored.at >= park.parkedAt,
               let opened = openedText(valueJSON, of: park) {
                return ToolParkSignal(key: key, value: Self.decodedArguments(opened))
            }
        }
        return nil
    }

    /// What a woken tool park does next: run the tool again, or (cancelled, superseded) settle without running it.
    private func outcome(of event: ParkWakeEvent, park: ParkRecord, toolCallID: String) async -> ParkWaitOutcome {
        switch event.reason {
        case .cancelled:
            await runParkCancelHook(park, reason: .cancelled)
            return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.cancelledToolResultText), .cancelled(reason: "run_cancelled"))
        case .superseded:
            await runParkCancelHook(park, reason: .superseded)
            return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: Self.toolSupersededResultText), .supersededBySteer)
        case .signal, .until, .children, .deadline:
            await clearElicitation(park, reason: event.reason, signal: event.signal)
            return .rerun(ToolParkWake(reason: event.reason, signal: event.signal, checkpoint: openedCheckpoint(of: park), toolCallID: toolCallID))
        }
    }

    /// `run_parked` first, then the park record, then the timers for its `until` and deadline.
    private func storeToolPark(_ park: ToolPark, call: ToolCallRequest, conversationID: UUID, runID: UUID) async -> ParkRecord? {
        guard let toolCallID = call.id,
              let record = await toolParkRecord(park, toolCallID: toolCallID, toolName: call.name, conversationID: conversationID, runID: runID),
              await storeParks([record], alreadyStored: [], conversationID: conversationID, runID: runID)
        else { return nil }
        return record
    }

    /// The record of a tool's park. `nil` when the park is sealed and no key can encrypt it.
    func toolParkRecord(
        _ park: ToolPark,
        toolCallID: String,
        nestedCallID: String? = nil,
        toolName: String,
        conversationID: UUID,
        runID: UUID
    ) async -> ParkRecord? {
        let parkedAt = deps.restartRecovery.now
        let maxDuration = await parkPolicy(conversationID: conversationID).maxParkDuration
        let deadline = park.until ?? parkedAt.addingTimeInterval(maxDuration)
        let wake = ParkWakeSources(signals: park.signals, until: park.until)
        var checkpointJSON = park.checkpoint.map(Self.encodedArguments)
        var elicitationJSON = park.elicitation.flatMap { card in
            var card = card
            card.conversationID = conversationID
            card.runID = runID
            card.expiresAtMs = Int64(deadline.timeIntervalSince1970 * 1000)
            return (try? JSONEncoder().encode(card)).map { String(decoding: $0, as: UTF8.self) }
        }
        if park.sealed {
            let sealer = deps.restartRecovery.parkSealer
            do {
                checkpointJSON = try checkpointJSON.map { try sealer.seal($0, runID: runID) }
                elicitationJSON = try elicitationJSON.map { try sealer.seal($0, runID: runID) }
            } catch {
                deps.logger?.warning("[Park] sealed park not stored conversationID=\(conversationID.uuidString): no usable key")
                return nil
            }
        }
        return ParkRecord(
            runId: runID,
            toolCallIds: [toolCallID],
            nestedCallID: nestedCallID,
            kind: .tool,
            wake: wake,
            deadline: deadline,
            deadlineIsCap: park.until == nil,
            checkpointJSON: checkpointJSON,
            onInput: park.onInput,
            parkedAt: parkedAt,
            approval: nil,
            toolName: toolName,
            signalRules: park.signalRules.isEmpty ? nil : park.signalRules,
            sealed: park.sealed ? true : nil,
            elicitationJSON: elicitationJSON
        )
    }

    /// Stores parks of one call that begin together: the `run_parked` entry first, then the records, then their
    /// timers. `alreadyStored` are the call's earlier waits, which the entry and the event name too.
    func storeParks(_ records: [ParkRecord], alreadyStored: [ParkRecord], conversationID: UUID, runID: UUID) async -> Bool {
        let all = alreadyStored + records
        guard let toolCallIDs = all.first?.toolCallIds else { return true }
        let wake = ParkWakeSources(signals: all.flatMap(\.wake.signals), until: all.compactMap(\.wake.until).min())
        do {
            try await routingPersistRunLifecycleTranscriptMarker(
                conversationID: conversationID,
                payload: .parked(runId: runID, toolCallIds: toolCallIDs, wake: wake, parkedAt: records.first?.parkedAt ?? deps.restartRecovery.now)
            )
        } catch {
            deps.logger?.warning("[Park] run_parked marker failed conversationID=\(conversationID.uuidString): \(error)")
            return false
        }
        await deps.inputAdmission.addParks(conversationID: conversationID, parks: records)
        await releaseRecoveryLane(runID: runID)
        await setResourceRunStatus(all.contains { $0.kind == .approval } ? .awaitingApproval : .parked, conversationID: conversationID)
        await publishParkEvent(
            .runParked, conversationID: conversationID, runID: runID, toolCallID: toolCallIDs.first, reason: nil,
            park: ParkSummary.summaries(of: all).first
        )
        for record in records where record.kind == .tool {
            await presentElicitation(record, conversationID: conversationID)
            armToolParkTimers(record, conversationID: conversationID)
            if let signal = await takeEarlySignal(for: record, conversationID: conversationID), let waitID = record.waitID {
                await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: waitID), ParkWakeEvent(reason: .signal, signal: signal))
            }
            await awaitDeviceResult(record)
        }
        return true
    }

    // MARK: - Sealed parks and elicitations

    /// Text a park stored, decrypted when the park is sealed. `nil` when the key that sealed it is gone.
    private func openedText(_ text: String, of park: ParkRecord) -> String? {
        guard park.sealed == true else { return text }
        guard let opened = try? deps.restartRecovery.parkSealer.open(text, runID: park.runId) else {
            deps.logger?.warning("[Park] sealed value could not be opened runID=\(park.runId.uuidString)")
            return nil
        }
        return opened
    }

    func openedCheckpoint(of park: ParkRecord) -> JSON? {
        park.checkpointJSON.flatMap { openedText($0, of: park) }.map(Self.decodedArguments)
    }

    private func elicitation(of park: ParkRecord) -> ElicitationCard? {
        park.elicitationJSON.flatMap { openedText($0, of: park) }
            .flatMap { try? JSONDecoder().decode(ElicitationCard.self, from: Data($0.utf8)) }
    }

    /// Shows the park's question where the run's approvals are asked: for a sub-agent, the conversation it was
    /// spawned from.
    private func presentElicitation(_ park: ParkRecord, conversationID: UUID) async {
        guard let card = elicitation(of: park) else { return }
        await publishElicitationIntent(.elicitationRequired(card), park: park, conversationID: conversationID)
    }

    /// Takes the question down and records how it ended, never what was answered.
    func clearElicitation(_ park: ParkRecord, reason: ParkWakeReason, signal: ToolParkSignal? = nil) async {
        guard park.elicitationJSON != nil, let card = elicitation(of: park), let conversationID = card.conversationID else { return }
        let outcome = ElicitationOutcome(reason: reason, signal: signal?.value)
        await publishElicitationIntent(.elicitationCleared(id: card.id, outcome: outcome), park: park, conversationID: conversationID)
    }

    private func publishElicitationIntent(_ intent: ClientSurfaceIntent, park: ParkRecord, conversationID: UUID) async {
        guard let encoded = try? JSONEncoder().encode(intent) else { return }
        let shownIn = await toolApproval.approvalConversationID(for: conversationID, toolName: park.toolName ?? "")
        await topics.publishConversationTopicEventIfConfigured(
            conversationID: shownIn,
            payload: .surfaceIntentJSONUTF8(String(decoding: encoded, as: UTF8.self))
        )
    }

    func pendingElicitations(conversationID: UUID) async -> [ElicitationCard] {
        var shown: [(card: ElicitationCard, parkedAt: Date)] = []
        for id in await conversationAndDescendants(conversationID) {
            for park in await deps.inputAdmission.parks(conversationID: id) {
                if let card = elicitation(of: park) { shown.append((card, park.parkedAt)) }
            }
        }
        return shown.sorted { $0.parkedAt < $1.parkedAt }.map(\.card)
    }

    private func conversationAndDescendants(_ conversationID: UUID) async -> [UUID] {
        let children = Dictionary(grouping: await deps.persistenceDomain.listConversationInfo(), by: \.parentConversationID)
        var found = [conversationID]
        var next = 0
        while next < found.count {
            found += (children[found[next]] ?? []).map(\.id).filter { !found.contains($0) }
            next += 1
        }
        return found
    }

    /// Wakes a tool park at its `until`, and at its deadline if that comes first or there is no `until`.
    func armToolParkTimers(_ park: ParkRecord, conversationID: UUID) {
        guard let toolCallID = park.waitID else { return }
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
                $0.runId == park.runId && $0.waitID == toolCallID && $0.parkedAt == park.parkedAt
            }) else { return }
            await self.wakePark(conversationID: conversationID, runID: park.runId, toolCallID: toolCallID, event: ParkWakeEvent(reason: reason))
        }
    }

    /// Wakes a parked call (or, for a `nil` call, the run's pause) wherever it waits: the in-process wait if this
    /// process holds its runtime, otherwise a wake admitted like a continuation.
    func wakePark(conversationID: UUID, runID: UUID, toolCallID: String?, event: ParkWakeEvent) async {
        if await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: toolCallID ?? ParkRecord.pauseWaitKey), event) { return }
        await deps.restartRecovery.startupFinished.wait()
        await wakeParkedRun(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
    }

    /// The wake a run reopened for a parked tool call carries for it: the signal value committed for one of the
    /// park's keys, and the checkpoint. Stored for the turn loop to take when it reruns the call.
    func stageResumedWake(_ park: ParkRecord, reason: ParkWakeReason, conversationID: UUID) async {
        guard let toolCallID = park.toolCallIds.first else { return }
        let signal = reason == .signal ? await committedSignal(for: park, conversationID: conversationID) : nil
        let wakeKey = ParkWaiters.key(runID: park.runId, toolCallID: toolCallID)
        let event = ParkWakeEvent(reason: reason, signal: signal)
        resumedWakes[wakeKey] = if let nestedCallID = park.programCallID {
            .rerun(CodeToolProvider.wake(
                nestedCallID, reason: reason, action: await programAction(for: event, park: park, conversationID: conversationID), outerCallID: toolCallID
            ))
        } else {
            await outcome(of: event, park: park, toolCallID: toolCallID)
        }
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
        guard let toolCallID = park.waitID else { return }
        armToolParkTimers(await underCurrentPolicy(park, conversationID: conversationID), conversationID: conversationID)
        await presentElicitation(park, conversationID: conversationID)
        _ = await takeEarlySignal(for: park, conversationID: conversationID)
        for key in park.wake.signals {
            if await deps.inputAdmission.storedSignal(conversationID: conversationID, runID: park.runId, key: key)?.valueJSON != nil {
                Task.detached { [weak self] in
                    await self?.wakePark(
                        conversationID: conversationID,
                        runID: park.runId,
                        toolCallID: toolCallID,
                        event: ParkWakeEvent(reason: .signal)
                    )
                }
                return
            }
        }
        await awaitDeviceResult(park)
    }

    /// Has the answer to a device call delivered to the park that waits for it.
    private func awaitDeviceResult(_ park: ParkRecord) async {
        guard park.wake.signals.contains(where: { $0.hasPrefix(DeviceCalls.signalPrefix) }),
              let checkpoint = DeviceCalls.Checkpoint(in: openedCheckpoint(of: park))
        else { return }
        let sender = SignalSender.device(checkpoint.deviceId)
        await deps.deviceCalls.parked(checkpoint) { [weak self] origin, key, settlement in
            guard let self, let value = try? JSON(encoding: settlement) else { return .notFound }
            return await self.signalRun(
                conversationID: origin.conversationID, runID: origin.runID, key: key, value: value, sender: sender
            )
        }
    }

    // MARK: - Signals

    /// Delivers a signal to a parked call. The sender is checked against the key's rule as things stand now, and the
    /// value is committed before this returns. A value for a key no call waits on yet is kept until one does.
    func signalRun(
        conversationID: UUID,
        runID: UUID,
        key: String,
        value: JSON,
        sender: SignalSender,
        requestId: String? = nil
    ) async -> SignalDeliveryResult {
        let admission = deps.inputAdmission
        if key == ParkRecord.resumeSignalKey, await isPausedOrPausing(conversationID: conversationID, runID: runID) {
            // A pause's `resume` takes the same rule as pause and resume themselves: cancel authority.
            guard case .submitter(let submitter) = sender,
                  let inFlight = await admission.inFlightRecord(conversationID: conversationID), inFlight.runId == runID,
                  Self.hasCancelAuthority(submitter, over: inFlight)
            else { return .forbidden }
            return await deliverResume(conversationID: conversationID, runID: runID, requestId: requestId, sender: submitter)
        }
        guard let park = await admission.parks(conversationID: conversationID).first(where: {
            $0.runId == runID && $0.kind == .tool && $0.wake.signals.contains(key)
        }) else {
            if let stored = await admission.storedSignal(conversationID: conversationID, runID: runID, key: key) {
                if stored.valueJSON == nil { return .closed }
                return requestId != nil && stored.requestId == requestId ? .delivered : .duplicate
            }
            guard await admission.inFlightRecord(conversationID: conversationID)?.runId == runID else {
                // A run that ended took its signal state with it; a retry is answered like any late signal.
                let scan = await deps.persistenceDomain.transcriptRecoveryScan(conversationID: conversationID)
                return scan.hasOpened(runID) ? .closed : .notFound
            }
            // A decision carries what a signal can't (the device's grant check, a step-up proof), so it comes through
            // the approval path only.
            if key.hasPrefix(ParkRecord.approvalSignalPrefix) { return .forbidden }
            // Kept, it would end a pause nobody has asked for yet.
            if key == ParkRecord.resumeSignalKey { return .notFound }
            let kept = await admission.keepEarlySignal(
                conversationID: conversationID, runID: runID, key: key, valueJSON: Self.encodedArguments(value),
                requestId: requestId, sender: sender
            )
            guard case .answered(let result) = kept else {
                return await signalRun(
                    conversationID: conversationID, runID: runID, key: key, value: value, sender: sender, requestId: requestId
                )
            }
            return result
        }
        guard let inFlight = await admission.inFlightRecord(conversationID: conversationID), inFlight.runId == runID,
              let conversation = await modelConversation(id: conversationID)
        else { return .notFound }
        let rule = park.signalRules?[key] ?? .cancelAuthority
        guard await isAuthorized(sender, by: rule, over: inFlight, conversation: conversation) else { return .forbidden }
        guard let valueJSON = storableText(Self.encodedArguments(value), for: park) else { return .notFound }
        let delivered = await admission.deliverSignal(
            conversationID: conversationID,
            runID: runID,
            key: key,
            valueJSON: valueJSON,
            requestId: requestId,
            sentBy: sender.person
        )
        guard delivered.result == .delivered, delivered.park != nil, let toolCallID = park.waitID else {
            return delivered.result
        }
        let event = ParkWakeEvent(reason: .signal, signal: ToolParkSignal(key: key, value: value))
        if await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: toolCallID), event) { return .delivered }
        Task.detached { [weak self] in
            await self?.wakePark(conversationID: conversationID, runID: runID, toolCallID: toolCallID, event: event)
        }
        return .delivered
    }

    /// Commits the values that came before the call waited on its keys. Each sender is checked against the key's rule
    /// now, and one the rule doesn't admit is dropped. Returns the value that wakes the call.
    private func takeEarlySignal(for park: ParkRecord, conversationID: UUID) async -> ToolParkSignal? {
        let admission = deps.inputAdmission
        for key in park.wake.signals {
            let early = await admission.earlySignals(conversationID: conversationID, runID: park.runId, key: key)
            guard !early.isEmpty, let conversation = await modelConversation(id: conversationID),
                  let inFlight = await admission.inFlightRecord(conversationID: conversationID), inFlight.runId == park.runId
            else { continue }
            let rule = park.signalRules?[key] ?? .cancelAuthority
            var admitted: StoredSignal?
            for var signal in early {
                guard let sender = signal.earlySender, let value = signal.valueJSON,
                      await isAuthorized(sender, by: rule, over: inFlight, conversation: conversation),
                      let stored = storableText(value, for: park)
                else { continue }
                signal.valueJSON = stored
                admitted = signal
                break
            }
            await admission.settleEarlySignals(conversationID: conversationID, park: park, key: key, admitted: admitted)
        }
        return await committedSignal(for: park, conversationID: conversationID)
    }

    private func isPausedOrPausing(conversationID: UUID, runID: UUID) async -> Bool {
        if let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID),
           inFlight.runId == runID, inFlight.pauseRequested != nil { return true }
        return await deps.inputAdmission.parks(conversationID: conversationID).contains { $0.runId == runID && $0.kind == .pause }
    }

    /// `text` as `park` stores it. `nil` when the park is sealed and no key can encrypt it.
    private func storableText(_ text: String, for park: ParkRecord) -> String? {
        guard park.sealed == true else { return text }
        guard let sealed = try? deps.restartRecovery.parkSealer.seal(text, runID: park.runId) else {
            deps.logger?.warning("[Park] signal refused runID=\(park.runId.uuidString): no usable key to store it encrypted")
            return nil
        }
        return sealed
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
        case (.device(let device), .device(let sent)):
            return device == sent
        case (.webhookRoute, .submitter), (.device, .submitter), (_, .webhook), (_, .device):
            return false
        case (.approvalAuthority, .submitter(let submitter)):
            return await hasApprovalAuthority(submitter, over: inFlight, conversationID: conversation.id, risk: .execute)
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
        await clearElicitation(park, reason: reason)
        for key in park.wake.signals where key.hasPrefix(DeviceCalls.signalPrefix) {
            await deps.deviceCalls.giveUp(String(key.dropFirst(DeviceCalls.signalPrefix.count)))
        }
        guard park.kind == .tool, let toolName = park.toolName, let toolCallID = park.waitID,
              let hook = deps.restartRecovery.parkCancelHook(toolName: toolName)
        else { return }
        let checkpoint = openedCheckpoint(of: park)
        // Often reached from a cancelled run's task; the hook stops external work, which mustn't inherit that.
        await Task.detached { await hook(toolCallID, checkpoint, reason) }.value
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
              await hasApprovalAuthority(submitter, over: inFlight, conversationID: conversationID, risk: .execute)
        else { return }
        let parks = await deps.inputAdmission.parks(conversationID: conversationID).filter {
            $0.runId == inFlight.runId && $0.kind == .tool && $0.onInput == .supersede
        }
        for park in parks {
            guard let toolCallID = park.waitID else { continue }
            let runID = park.runId
            Task.detached { [weak self] in
                await self?.wakePark(
                    conversationID: conversationID,
                    runID: runID,
                    toolCallID: toolCallID,
                    event: ParkWakeEvent(reason: .superseded, wokenBy: ParkWaker(submitter))
                )
            }
        }
    }

    /// Steers that were already waiting when a park that yields to input was stored supersede it now.
    func supersedeParksForPendingSteers(conversationID: UUID, runID: UUID) async {
        for steer in await deps.inputAdmission.pendingSteers(conversationID: conversationID, runID: runID) {
            await supersedeApprovalParkIfAuthorized(conversationID: conversationID, steerBy: steer.submitter)
            await supersedeToolParksIfAuthorized(conversationID: conversationID, steerBy: steer.submitter)
        }
    }

    // MARK: - Run failures noted outside the loop

    /// Ends the run as failed with `detail` at the loop's next check, after the current call's result is written.
    func noteRunFailure(_ detail: String, runID: UUID) {
        runFailures[runID] = detail
    }

    func takeRunFailure(runID: UUID?) -> String? {
        guard let runID else { return nil }
        return runFailures.removeValue(forKey: runID)
    }
}
