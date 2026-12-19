import EasyJSON
import Foundation
import SwiftAgentKit

/// What a program needs from the runtime about the nested calls it waits for.
struct ProgramParkHost: Sendable {
    /// Nested calls of this program that still wait, by id. Dispatching one again would ask, or run, twice.
    var waitingCalls: @Sendable (_ programCallID: String) async -> Set<String>
    /// The program settled: gives up whatever it left waiting. `false` when a shutdown stopped it instead, so the
    /// next process needs its waits and its journal.
    var close: @Sendable (_ programCallID: String) async -> Bool
    /// Whether the executor started for a call. Two failures in a row end the run.
    var recordExecutorStart: @Sendable (_ started: Bool) async -> Void
}

/// Someone's decision about a program's nested call, waited for while the program isn't running.
struct ProgramApprovalWait {
    enum State {
        /// The rules and the reviewer are still deciding.
        case asking
        /// Another card has to be answered before this one is shown.
        case queued
        case asked(ToolPark)
        case settled(ToolApprovalWait, approvalConversationID: UUID)
    }

    var request: ToolApprovalWaitRequest
    var state: State = .asking
    var task: Task<Void, Never>?
    /// The nested call, until it learns whether it waits.
    var firstAnswer: CheckedContinuation<Void, Never>?
}

struct PendingProgramWake: Sendable {
    var nestedCallID: String
    var reason: ParkWakeReason
    var action: CodeModeResume.Action
}

enum ProgramApprovalAnswer: Sendable {
    case settled(ToolApprovalWait, approvalConversationID: UUID)
    case waiting(ToolPark)
}

extension AgentRuntimeSessionService {
    func programParkHost(conversationID: UUID, runID: UUID?) -> ProgramParkHost {
        ProgramParkHost(
            waitingCalls: { [weak self] in await self?.waitingNestedCalls(programCallID: $0, conversationID: conversationID, runID: runID) ?? [] },
            close: { [weak self] in
                await self?.closeProgramParks(programCallID: $0, conversationID: conversationID, runID: runID) ?? true
            },
            recordExecutorStart: { [weak self] in await self?.recordExecutorStart($0, conversationID: conversationID, runID: runID) }
        )
    }

    private func recordExecutorStart(_ started: Bool, conversationID: UUID, runID: UUID?) {
        guard let runID else { return }
        let earlier = executorStartFailures.removeValue(forKey: conversationID)
        guard !started else { return }
        let failures = (earlier?.runID == runID ? earlier?.count ?? 0 : 0) + 1
        guard failures >= CodeModeExecutorCheck.maxConsecutiveFailures else {
            executorStartFailures[conversationID] = (runID, failures)
            return
        }
        noteRunFailure(CodeModeExecutorCheck.runFailureDetail, runID: runID)
    }

    // MARK: - Asking about a nested call

    /// Asks about a program's nested call without holding the program: once someone has to decide, the call waits and
    /// the program goes on with whatever else it can do.
    func askAboutNestedCall(_ request: ToolApprovalWaitRequest) async -> ProgramApprovalAnswer {
        guard let runID = request.runID, let callID = request.call.id else {
            let (wait, approvalConversationID) = await awaitToolApproval(request)
            return .settled(wait, approvalConversationID: approvalConversationID)
        }
        let key = ParkWaiters.key(runID: runID, toolCallID: callID)
        if programApprovals[key] == nil {
            var request = request
            request.onWaiting = { [weak self] park in await self?.advanceProgramApproval(key, to: park.isQueued == true ? .queued : .asked(park)) }
            programApprovals[key] = ProgramApprovalWait(request: request)
            await parkWaiters.openIfNeeded(key)
            let asking = request
            programApprovals[key]?.task = Task {
                let (wait, approvalConversationID) = await self.awaitToolApproval(asking)
                self.advanceProgramApproval(key, to: .settled(wait, approvalConversationID: approvalConversationID))
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if case .asking? = programApprovals[key]?.state {
                        programApprovals[key]?.firstAnswer = continuation
                    } else {
                        continuation.resume()
                    }
                }
            } onCancel: {
                Task { await self.programApprovals[key]?.task?.cancel() }
            }
        }
        switch programApprovals[key]?.state {
        case .settled(let wait, let approvalConversationID)?:
            programApprovals[key] = nil
            await parkWaiters.close(key)
            return .settled(wait, approvalConversationID: approvalConversationID)
        case .asked(let park)?:
            return .waiting(park)
        case .queued?:
            return .waiting(.queued)
        case .asking?, nil:
            return .settled(
                .abandoned(content: Self.cancelledBeforeStartText, metadata: .cancelled(reason: "run_cancelled")),
                approvalConversationID: request.conversationID
            )
        }
    }

    /// Records how far an ask got: tells the nested call if it hasn't heard yet, otherwise wakes its program.
    private func advanceProgramApproval(_ key: String, to state: ProgramApprovalWait.State) {
        guard let current = programApprovals[key] else { return }
        if case .queued = state {
            guard case .asking = current.state else { return }
        }
        programApprovals[key]?.state = state
        if let firstAnswer = current.firstAnswer {
            programApprovals[key]?.firstAnswer = nil
            firstAnswer.resume()
        } else if case .asking = current.state {
            // The nested call reads the state as soon as it resumes.
        } else {
            let event = Self.wakeEvent(for: state)
            Task { await parkWaiters.fire(key, event) }
        }
    }

    private static func wakeEvent(for state: ProgramApprovalWait.State) -> ParkWakeEvent {
        switch state {
        case .settled(.decided(let resolution), _): wakeEvent(for: resolution)
        case .settled(.abandoned(_, let metadata), _): ParkWakeEvent(reason: metadata.outcome == .cancelled ? .cancelled : .superseded)
        case .settled, .asking, .queued, .asked: ParkWakeEvent(reason: .signal)
        }
    }

    // MARK: - Parking a program

    func nestedParks(programCallID: String, conversationID: UUID, runID: UUID) async -> [ParkRecord] {
        await deps.inputAdmission.parks(conversationID: conversationID).filter {
            $0.runId == runID && $0.nestedCallID != nil && $0.toolCallIds.contains(programCallID)
        }
    }

    private func waitingNestedCalls(programCallID: String, conversationID: UUID, runID: UUID?) async -> Set<String> {
        guard let runID else { return [] }
        let stored = await nestedParks(programCallID: programCallID, conversationID: conversationID, runID: runID)
        let prefix = ParkWaiters.key(runID: runID, toolCallID: programCallID) + ".c"
        let pending = pendingProgramWakes.filter { $0.key.hasPrefix(prefix) }.map(\.value.nestedCallID)
        return Set(stored.compactMap(\.nestedCallID) + pending)
    }

    /// Parks a program on every nested call it waits for and returns when the first of them wakes. The others stay
    /// stored with their timers and cards, so nothing is asked or run twice when the program parks on them again.
    func parkProgramAndWait(
        _ nested: [NestedToolPark],
        programCallID: String,
        conversationID: UUID,
        runID: UUID
    ) async -> ParkWaitOutcome {
        let stored = await nestedParks(programCallID: programCallID, conversationID: conversationID, runID: runID)
        var records: [ParkRecord] = []
        var deadlines: [(record: ParkRecord, behavior: ToolPolicyConfiguration.ApprovalTimeoutBehavior)] = []
        // A call that can't wait goes on at once, after the others are stored.
        var immediate = nested.compactMap {
            pendingProgramWakes.removeValue(forKey: ParkWaiters.key(runID: runID, toolCallID: $0.nestedCallID))
        }
        for entry in nested {
            await parkWaiters.openIfNeeded(ParkWaiters.key(runID: runID, toolCallID: entry.nestedCallID))
            guard let park = entry.park, park.isQueued != true else { continue }
            if let approval = park.approval {
                let record = await approvalParkRecord(approval, entry: entry, programCallID: programCallID, conversationID: conversationID, runID: runID)
                records.append(record)
                deadlines.append((record, approval.timeoutBehavior))
            } else if !park.hasWakeSource {
                immediate.append(PendingProgramWake(
                    nestedCallID: entry.nestedCallID, reason: .cancelled, action: .fail(Self.parkWithoutWakeSourceText)
                ))
            } else if park.elicitation != nil, !(await toolApproval.canAskPerson(conversationID: conversationID, runID: runID)) {
                let wake = ToolParkWake(reason: .deadline, checkpoint: park.checkpoint, nobodyToAsk: true, toolCallID: entry.nestedCallID)
                immediate.append(PendingProgramWake(nestedCallID: entry.nestedCallID, reason: .deadline, action: .wake(wake)))
            } else if let record = await toolParkRecord(
                park, toolCallID: programCallID, nestedCallID: entry.nestedCallID, toolName: entry.toolName,
                conversationID: conversationID, runID: runID
            ) {
                records.append(record)
            } else {
                immediate.append(PendingProgramWake(
                    nestedCallID: entry.nestedCallID, reason: .cancelled, action: .fail(Self.parkNotStoredText)
                ))
            }
        }
        guard await storeParks(records, alreadyStored: stored, conversationID: conversationID, runID: runID) else {
            return await abandonProgram(
                programCallID, content: Self.parkNotStoredText, metadata: .interrupted, conversationID: conversationID, runID: runID
            )
        }
        for (record, behavior) in deadlines {
            guard let waitID = record.waitID else { continue }
            armParkDeadline(
                conversationID: conversationID, runID: runID, toolCallID: waitID, parkedAt: record.parkedAt,
                deadline: record.deadline, timeoutBehavior: behavior, holdsRuntime: true
            )
        }
        await supersedeParksForPendingSteers(conversationID: conversationID, runID: runID)
        if let first = immediate.first {
            for later in immediate.dropFirst() {
                pendingProgramWakes[ParkWaiters.key(runID: runID, toolCallID: later.nestedCallID)] = later
            }
            await parkWaiters.close(ParkWaiters.key(runID: runID, toolCallID: first.nestedCallID))
            return .rerun(CodeToolProvider.wake(
                first.nestedCallID, reason: first.reason, action: first.action, outerCallID: programCallID
            ))
        }
        for park in stored where park.kind == .tool {
            guard let waitID = park.waitID, let signal = await committedSignal(for: park, conversationID: conversationID) else { continue }
            await parkWaiters.fire(ParkWaiters.key(runID: runID, toolCallID: waitID), ParkWakeEvent(reason: .signal, signal: signal))
        }
        return await awaitProgramWake(
            nested.map(\.nestedCallID), programCallID: programCallID, conversationID: conversationID, runID: runID
        )
    }

    private func awaitProgramWake(
        _ nestedCallIDs: [String], programCallID: String, conversationID: UUID, runID: UUID
    ) async -> ParkWaitOutcome {
        let waiters = parkWaiters
        let callIDs = Dictionary(uniqueKeysWithValues: nestedCallIDs.map { (ParkWaiters.key(runID: runID, toolCallID: $0), $0) })
        let keys = nestedCallIDs.map { ParkWaiters.key(runID: runID, toolCallID: $0) }
        let (key, event) = await withTaskCancellationHandler {
            await waiters.waitAny(keys)
        } onCancel: {
            Task { for key in keys { await waiters.fire(key, ParkWakeEvent(reason: .cancelled)) } }
        }
        guard let nestedCallID = callIDs[key] else {
            return await abandonProgram(
                programCallID, content: Self.cancelledToolResultText, metadata: .cancelled(reason: "run_cancelled"),
                conversationID: conversationID, runID: runID
            )
        }
        let park = await nestedParks(programCallID: programCallID, conversationID: conversationID, runID: runID)
            .first { $0.nestedCallID == nestedCallID }
        switch await wakeInProcessPark(conversationID: conversationID, runID: runID, toolCallID: nestedCallID, event: event) {
        case .abortedByShutdown:
            // Shutdown kept the parks for the next process; this result is never written.
            for (key, wait) in programApprovals where callIDs[key] != nil { wait.task?.cancel() }
            return .abandoned(
                AgentLoopToolDispatch.toolResultMessage(toolCallId: programCallID, content: Self.cancelledToolResultText),
                .cancelled(reason: "run_cancelled")
            )
        case .refused:
            if let park { await runParkCancelHook(park, reason: .cancelled) }
            return await abandonProgram(
                programCallID, content: Self.wakeRefusedToolResultText, metadata: .cancelled(reason: "wake_refused"),
                conversationID: conversationID, runID: runID
            )
        case .proceed:
            break
        }
        if event.reason == .cancelled {
            if let park { await runParkCancelHook(park, reason: .cancelled) }
            return await abandonProgram(
                programCallID, content: Self.cancelledToolResultText, metadata: .cancelled(reason: "run_cancelled"),
                conversationID: conversationID, runID: runID
            )
        }
        await waiters.close(key)
        return .rerun(CodeToolProvider.wake(
            nestedCallID, reason: event.reason,
            action: await programAction(for: event, park: park, conversationID: conversationID), outerCallID: programCallID
        ))
    }

    /// What a woken nested call gets when its program runs again. `park` is `nil` for an ask that wasn't stored yet.
    func programAction(for event: ParkWakeEvent, park: ParkRecord?, conversationID: UUID) async -> CodeModeResume.Action {
        guard let park, park.kind == .tool else { return .decided }
        switch event.reason {
        case .superseded, .cancelled:
            await runParkCancelHook(park, reason: event.reason)
            return .fail(event.reason == .superseded ? Self.toolSupersededResultText : Self.cancelledToolResultText)
        case .signal, .until, .children, .deadline:
            var signal = event.signal
            if event.reason == .signal, signal == nil {
                signal = await committedSignal(for: park, conversationID: conversationID)
            }
            await clearElicitation(park, reason: event.reason, signal: signal)
            return .wake(ToolParkWake(
                reason: event.reason, signal: signal, checkpoint: openedCheckpoint(of: park), toolCallID: park.nestedCallID
            ))
        }
    }

    /// Ends a program that won't run again: its other waits are given up, and its journal becomes its receipt.
    private func abandonProgram(
        _ programCallID: String, content: String, metadata: TranscriptEntryMetadata, conversationID: UUID, runID: UUID
    ) async -> ParkWaitOutcome {
        await closeProgramParks(programCallID: programCallID, conversationID: conversationID, runID: runID)
        var metadata = metadata
        metadata.details = await settledProgramDetails(
            programCallID: programCallID, conversationID: conversationID, outcome: metadata.outcome == .interrupted ? .interrupted : .cancelled
        )
        return .abandoned(AgentLoopToolDispatch.toolResultMessage(toolCallId: programCallID, content: content), metadata)
    }

    /// The receipt of a program that ended while it wasn't running. Drops its journal.
    func settledProgramDetails(programCallID: String, conversationID: UUID, outcome: CodeReceipt.Outcome) async -> ToolResultDetails? {
        let journals = deps.codeMode.journals
        guard let journal = await journals.journal(conversationID: conversationID, outerCallID: programCallID) else { return nil }
        await journals.remove(conversationID: conversationID, outerCallID: programCallID)
        return ToolResultDetails(codeReceipt: CodeReceipt(journal: journal, outcome: outcome))
    }

    /// The metadata of a result written for a call its process lost, with a receipt when the call was a program.
    func interruptedMetadata(for result: Message, conversationID: UUID) async -> TranscriptEntryMetadata {
        var metadata = TranscriptEntryMetadata.interrupted
        if let callID = result.toolCallId {
            metadata.details = await settledProgramDetails(programCallID: callID, conversationID: conversationID, outcome: .interrupted)
        }
        return metadata
    }

    /// Gives up every nested call a program still waits for. `false` when a shutdown keeps them for the next process.
    @discardableResult
    private func closeProgramParks(programCallID: String, conversationID: UUID, runID: UUID?) async -> Bool {
        guard let runID else { return true }
        if await isAbortedByShutdown(conversationID: conversationID, runID: runID) { return false }
        let stored = await nestedParks(programCallID: programCallID, conversationID: conversationID, runID: runID)
        let prefix = ParkWaiters.key(runID: runID, toolCallID: programCallID) + ".c"
        for key in pendingProgramWakes.keys where key.hasPrefix(prefix) { pendingProgramWakes[key] = nil }
        let asks = programApprovals.filter { $0.key.hasPrefix(prefix) }
        guard !stored.isEmpty || !asks.isEmpty else { return true }
        for key in asks.keys { programApprovals[key] = nil }
        await deps.inputAdmission.removeParks(conversationID: conversationID, runID: runID, toolCallIDs: stored.compactMap(\.nestedCallID))
        for park in stored {
            if let waitID = park.waitID { await parkWaiters.close(ParkWaiters.key(runID: runID, toolCallID: waitID)) }
            if park.kind == .tool {
                await runParkCancelHook(park, reason: .cancelled)
            } else {
                await resolveParkedApproval(park, status: .denied, source: ApprovalParkSource.cancelled, reason: "program_ended")
            }
        }
        for (key, ask) in asks {
            ask.task?.cancel()
            await ask.task?.value
            await parkWaiters.close(key)
        }
        // Nobody answered these, so the same call made later in the run is asked about again.
        for ask in asks.values {
            await toolApproval.forgetToolApprovalResolution(
                conversationID: await toolApproval.approvalConversationID(for: conversationID, toolName: ask.request.call.name),
                runID: runID, binding: ToolCallApprovalBinding.from(call: ask.request.call), route: ask.request.route
            )
        }
        for approval in stored.compactMap(\.approval) {
            await toolApproval.forgetToolApprovalResolution(
                conversationID: approval.approvalConversationId, runID: runID,
                binding: ToolCallApprovalBinding.from(toolName: approval.toolName, arguments: Self.decodedArguments(approval.argumentsJSON)),
                route: approval.route
            )
        }
        if await deps.inputAdmission.parks(conversationID: conversationID).allSatisfy({ $0.runId != runID }) {
            await setResourceRunStatus(.running, conversationID: conversationID)
        }
        return true
    }

    private func approvalParkRecord(
        _ approval: ApprovalWaitDetail, entry: NestedToolPark, programCallID: String, conversationID: UUID, runID: UUID
    ) async -> ParkRecord {
        let parkedAt = deps.restartRecovery.now
        let maxDuration = await parkPolicy(conversationID: conversationID).maxParkDuration
        return ParkRecord(
            runId: runID,
            toolCallIds: [programCallID],
            nestedCallID: entry.nestedCallID,
            kind: .approval,
            wake: ParkWakeSources(
                signals: [ParkRecord.approvalSignalKey(toolCallID: entry.nestedCallID, programCallID: programCallID)],
                until: approval.until
            ),
            deadline: approval.until ?? parkedAt.addingTimeInterval(maxDuration),
            deadlineIsCap: approval.until == nil,
            onInput: .supersede,
            parkedAt: parkedAt,
            approval: approval.detail,
            toolName: entry.toolName
        )
    }

    // MARK: - The executor at run start

    /// Checks that the executor starts before a run is offered `code`. A resumed run keeps the tools it started with.
    func prepareCodeMode(conversation: ModelConversation, runID: UUID?, isResuming: Bool) async -> CodeModeRunStart {
        guard !isResuming, await isCodeModeEnabled(for: conversation) else { return .ready }
        guard let failure = await CodeModeExecutorCheck.failure(deps.codeMode) else { return .ready }
        deps.logger?.error("[CodeMode] executor did not start conversationID=\(conversation.id.uuidString): \(failure)")
        guard deps.agentHarness.codeMode.onExecutorFailure == .direct, let runID else {
            return .failed(detail: CodeModeExecutorCheck.runFailureDetail)
        }
        await deps.inputAdmission.updateInFlight(conversationID: conversation.id, runID: runID) { $0.usesDirectCatalog = true }
        guard await deps.inputAdmission.inFlightRecord(conversationID: conversation.id)?.usesDirectCatalog == true else {
            return .failed(detail: CodeModeExecutorCheck.runFailureDetail)
        }
        await contextProjection.recordCacheBreakEvent(conversationID: conversation.id, reason: .codeModeFallback)
        return .direct(notice: CodeModeExecutorCheck.fallbackNotice)
    }

    private func isCodeModeEnabled(for conversation: ModelConversation) async -> Bool {
        CodeModeActivation.isActive(
            deps.agentHarness.codeMode,
            modelName: conversation.model.modelName,
            suitability: await deps.registryEntryProvider?(conversation.model.id)?.codeMode
        )
    }
}

/// How a run starts with respect to code mode.
enum CodeModeRunStart: Sendable, Equatable {
    /// Code mode is off for the model, or its executor works.
    case ready
    case failed(detail: String)
    /// The run uses the direct catalog, and the model is told `notice`.
    case direct(notice: String)
}
