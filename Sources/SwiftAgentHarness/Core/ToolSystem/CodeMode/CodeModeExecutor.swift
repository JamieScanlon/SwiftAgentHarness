import EasyJSON
import Foundation

/// How a nested call ended, for the executor.
enum CodeModeNestedCallResult: Sendable {
    /// Resolve or reject the program's promise. `untrusted` marks network or third-party content.
    case settled(ProgramCallOutcome, untrusted: Bool)
    /// The call was refused before it ran; the program's promise rejects with the reason.
    case denied(String)
    /// The call is waiting on something outside the program, which parks once nothing else in it can run.
    case suspended(ToolPark)
}

/// The Tool System side of nested calls: every call goes through the same resolution, validation, gate and hooks
/// as a model call, with the outer call as its parent.
protocol CodeModeNestedCalling: Sendable {
    func isConcurrencySafe(_ call: ProgramCall) async -> Bool
    func perform(_ call: ProgramCall, nestedCallID: String) async -> CodeModeNestedCallResult
}

/// One nested call, as surfaces and audit see it under the outer call. Never a transcript tool pair.
struct CodeModeNestedCallRecord: Sendable, Equatable, Codable {
    enum Status: String, Sendable, Codable {
        case succeeded
        case failed
        /// Refused by policy or by a person; it never ran.
        case denied
        case suspended
        case cancelled
        /// It was running when an earlier attempt stopped, so its effects are unknown.
        case interrupted
    }

    var parentCallID: String
    var callID: Int
    var nestedCallID: String
    var tool: String
    var argumentsJSON: String
    var status: Status
    var error: String?
    var durationMilliseconds: Int
    /// The result came from the journal, not a new dispatch.
    var replayed: Bool
    var untrusted = false
    /// The approval a person was asked for, if any.
    var approvalID: String?
}

enum CodeModeFailure: Error, Sendable, Equatable {
    case limit(ProgramLimit)
    case aborted
    case engine(String)
    /// The VM didn't start, so the program never ran.
    case executorUnavailable(String)
    /// The program or the engine no longer matches its journal, so it can't be replayed safely.
    case divergence(String)
    case journal(String)
}

/// The result of one attempt at running a program.
struct CodeModeRun: Sendable {
    enum Ending: Sendable {
        case returned(valueJSON: String?)
        case threw(error: String, stack: String?)
        case failed(CodeModeFailure)
        /// Nothing in the program can run until one of these calls wakes; the outer call parks on all of them.
        case suspended([NestedToolPark])
    }

    var ending: Ending
    var output: [ProgramOutputItem]
    var nestedCalls: [CodeModeNestedCallRecord]
    /// Some nested result was untrusted content, so the program's result is too.
    var untrusted: Bool
    /// Time spent live across every attempt.
    var activeMilliseconds = 0
    var attempts = 1
}

/// The nested call that woke its program, and what it gets when the program runs again.
struct CodeModeResume: Sendable {
    enum Action: Sendable {
        /// Its tool runs again with this wake.
        case wake(ToolParkWake)
        /// Its approval ended, so the call goes through the gate again and finds the decision.
        case decided
        /// Its wait was given up; the program gets this error.
        case fail(String)
    }

    var nestedCallID: String
    var action: Action
}

/// Runs a program against the Tool System: issues nested calls in issue order under the parallelism rule, journals
/// each result before the VM sees it, and replays a journal so finished calls never run twice.
struct CodeModeExecutor: Sendable {
    let engine: any ProgramEngine
    let journals: any CodeModeJournalStoring
    var now: @Sendable () -> Date = { Date() }

    func execute(
        conversationID: UUID,
        start fresh: CodeModeJournal.Start,
        services: any ProgramHostServices,
        calls: any CodeModeNestedCalling,
        resume: CodeModeResume? = nil,
        stillWaiting: Set<String> = [],
        provenance: CodeModeProvenance = CodeModeProvenance(),
        onRecord: @escaping @Sendable (CodeModeNestedCallRecord) async -> Void = { _ in }
    ) async -> CodeModeRun {
        let attemptStarted = ContinuousClock.now
        var journal: CodeModeJournal
        let prior = await journals.journal(conversationID: conversationID, outerCallID: fresh.outerCallID)
        if let prior {
            if let problem = Self.replayRefusal(prior: prior, fresh: fresh, engine: engine) {
                await journals.remove(conversationID: conversationID, outerCallID: fresh.outerCallID)
                return CodeModeRun(ending: .failed(.divergence(problem)), output: [], nestedCalls: [], untrusted: false)
            }
            journal = prior
        } else if resume != nil || !stillWaiting.isEmpty {
            // Starting over would repeat the nested calls already made, side effects and all.
            return CodeModeRun(
                ending: .failed(.journal("the parked program's journal is gone, so it can't resume")),
                output: [],
                nestedCalls: [],
                untrusted: false
            )
        } else {
            journal = CodeModeJournal(start: fresh)
        }
        journal.attempts += 1
        let remaining = journal.start.start.limits.timeoutMilliseconds - journal.activeMilliseconds
        guard remaining > 0 else {
            await journals.remove(conversationID: conversationID, outerCallID: fresh.outerCallID)
            return CodeModeRun(
                ending: .failed(.limit(.deadline)), output: [], nestedCalls: [], untrusted: false,
                activeMilliseconds: journal.activeMilliseconds, attempts: journal.attempts
            )
        }
        do {
            try await journals.save(journal, conversationID: conversationID)
        } catch {
            return CodeModeRun(ending: .failed(.journal("\(error)")), output: [], nestedCalls: [], untrusted: false)
        }
        var vmStart = journal.start.start
        vmStart.limits.timeoutMilliseconds = remaining

        var state = ExecutionState(
            outerCallID: fresh.outerCallID,
            limits: vmStart.limits,
            replay: journal.deliveries,
            clock: journal.deliveries.last?.clock ?? vmStart.startedAt
        )
        let ending = await withTaskGroup(of: Event.self) { group -> CodeModeRun.Ending in
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(remaining))
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return .deadline
            }
            defer { group.cancelAll() }
            let session: any ProgramSession
            // Each step the VM reports is absorbed exactly once.
            var step: ProgramStep?
            do {
                session = try await engine.open(vmStart, services: services)
            } catch {
                return .failed(Self.startFailure(error))
            }
            do {
                step = try await session.run()
            } catch {
                return .failed(Self.failure(error))
            }
            while true {
                if Task.isCancelled {
                    session.abort()
                    return .failed(.aborted)
                }
                if let fresh = step {
                    step = nil
                    if let failure = await state.absorb(fresh, calls: calls) {
                        return .failed(failure)
                    }
                    switch fresh.settlement {
                    case .returned(let value)?: return .returned(valueJSON: value)
                    case .threw(let error, let stack)?: return .threw(error: error, stack: stack)
                    case nil: break
                    }
                }
                if let entry = state.nextReplay() {
                    if let problem = state.replayMismatch(entry) {
                        return .failed(.divergence(problem))
                    }
                    let record = state.settleReplayed(entry, approvalID: journal.approvalIDs[entry.callID])
                    if entry.untrusted { provenance.markUntrusted() }
                    await onRecord(record)
                    do {
                        step = try await session.deliver(ProgramDelivery(callID: entry.callID, clock: entry.clock, outcome: entry.outcome))
                    } catch {
                        return .failed(Self.failure(error))
                    }
                    continue
                }
                let starting = state.startable()
                var answered: [Int: (status: CodeModeNestedCallRecord.Status, error: String)] = [:]
                var waiting: Set<Int> = []
                for call in starting {
                    let nestedCallID = state.nestedCallID(call.id)
                    let earlier = journal.unsettled[call.id]?.state
                    if stillWaiting.contains(nestedCallID) {
                        waiting.insert(call.id)
                        continue
                    }
                    let resumed = resume?.nestedCallID == nestedCallID ? resume?.action : nil
                    if case .fail(let text)? = resumed {
                        answered[call.id] = (.cancelled, text)
                    } else if earlier == .running || (earlier == .parked && resumed == nil) {
                        answered[call.id] = (.interrupted, Self.interruptedText)
                    } else {
                        journal.unsettled[call.id] = CodeModeJournal.Unsettled(
                            callID: call.id, tool: call.tool, argumentsHash: CodeModeJournal.hash(call.argumentsJSON), state: .running
                        )
                    }
                }
                if starting.count > answered.count + waiting.count {
                    // Before any of them runs, so a replay knows which calls may already have taken effect.
                    do {
                        try await journals.save(journal, conversationID: conversationID)
                    } catch {
                        session.abort()
                        return .failed(.journal("\(error)"))
                    }
                }
                for call in starting {
                    let nestedCallID = state.nestedCallID(call.id)
                    if waiting.contains(call.id) {
                        await onRecord(state.suspend(call.id, park: nil, duration: 0))
                        continue
                    }
                    if let answer = answered[call.id] {
                        group.addTask { .answered(call.id, answer.status, answer.error) }
                        continue
                    }
                    var wake: ToolParkWake?
                    if resume?.nestedCallID == nestedCallID, case .wake(let value)? = resume?.action { wake = value }
                    group.addTask { [wake] in
                        let began = ContinuousClock.now
                        // Always bound, so a call that didn't wake never sees the outer call's wake.
                        let result = await ToolParkWake.$current.withValue(wake) {
                            await calls.perform(call, nestedCallID: nestedCallID)
                        }
                        return .settled(call.id, result, Self.milliseconds(since: began))
                    }
                }
                if state.runningCount == 0 {
                    let parks = state.suspended
                    if !parks.isEmpty { return .suspended(parks) }
                    return .threw(error: "The program is waiting on a promise that never settles.", stack: nil)
                }
                guard let event = await group.next() else { return .failed(.aborted) }
                let id: Int
                let outcome: ProgramCallOutcome
                let untrusted: Bool
                let status: CodeModeNestedCallRecord.Status
                let duration: Int
                switch event {
                case .deadline:
                    session.abort()
                    return .failed(.limit(.deadline))
                case .settled(let parkedID, .suspended(let park), let parkedFor):
                    journal.unsettled[parkedID]?.state = park.approval == nil && park.isQueued != true ? .parked : .awaitingApproval
                    if let approvalID = park.approval?.approvalID { journal.approvalIDs[parkedID] = approvalID }
                    await onRecord(state.suspend(parkedID, park: park, duration: parkedFor, approvalID: journal.approvalIDs[parkedID]))
                    continue
                case .answered(let answeredID, let given, let message):
                    (id, outcome, untrusted, status, duration) = (answeredID, .error(message), false, given, 0)
                case .settled(let settledID, .denied(let reason), let took):
                    (id, outcome, untrusted, status, duration) = (settledID, .error(reason), false, .denied, took)
                case .settled(let settledID, .settled(let result, let isUntrusted), let took):
                    (id, outcome, untrusted, duration) = (settledID, result, isUntrusted, took)
                    if case .error = result { status = .failed } else { status = .succeeded }
                }
                do {
                    let call = state.issued[id - 1]
                    state.clock = max(state.clock, now())
                    let entry = CodeModeJournal.Delivery(
                        sequence: journal.deliveries.count + 1,
                        callID: id,
                        tool: call.tool,
                        argumentsHash: CodeModeJournal.hash(call.argumentsJSON),
                        clock: state.clock,
                        issuedCount: state.issued.count,
                        outcome: outcome,
                        untrusted: untrusted,
                        durationMilliseconds: duration,
                        status: status
                    )
                    journal.deliveries.append(entry)
                    journal.unsettled[id] = nil
                    do {
                        try await journals.save(journal, conversationID: conversationID)
                    } catch {
                        session.abort()
                        return .failed(.journal("\(error)"))
                    }
                    if untrusted { provenance.markUntrusted() }
                    await onRecord(state.settle(entry, approvalID: journal.approvalIDs[id]))
                    do {
                        step = try await session.deliver(ProgramDelivery(callID: id, clock: state.clock, outcome: outcome))
                    } catch {
                        return .failed(Self.failure(error))
                    }
                }
            }
        }

        for record in state.cancelRunning() {
            await onRecord(record)
        }
        journal.activeMilliseconds += Self.milliseconds(since: attemptStarted)
        switch ending {
        case .suspended, .failed(.aborted):
            // Whoever aborted the run decides whether the program is over or goes on in another process.
            try? await journals.save(journal, conversationID: conversationID)
        default:
            await journals.remove(conversationID: conversationID, outerCallID: fresh.outerCallID)
        }
        return CodeModeRun(
            ending: ending,
            output: state.output,
            nestedCalls: state.records,
            untrusted: state.untrusted || provenance.isUntrusted,
            activeMilliseconds: journal.activeMilliseconds,
            attempts: journal.attempts
        )
    }

    private enum Event: Sendable {
        case settled(Int, CodeModeNestedCallResult, Int)
        /// A call the executor answers itself instead of dispatching it.
        case answered(Int, CodeModeNestedCallRecord.Status, String)
        case deadline
    }

    private static func replayRefusal(prior: CodeModeJournal, fresh: CodeModeJournal.Start, engine: any ProgramEngine) -> String? {
        if prior.start.engineFingerprint != engine.fingerprint {
            return "The code-mode engine changed since this program started (\(prior.start.engineFingerprint) → \(engine.fingerprint))."
        }
        if prior.start.start.source != fresh.start.source {
            return "The journal belongs to a different program."
        }
        if prior.start.declarationsHash != fresh.declarationsHash {
            return "The tools available to the program changed since it started."
        }
        return nil
    }

    static let interruptedText = "Interrupted: the program stopped while this call was running, so it may or may not have "
        + "taken effect. Check the current state before making it again."

    private static func startFailure(_ error: Error) -> CodeModeFailure {
        if case .engine(let message) = failure(error) { return .executorUnavailable(message) }
        return failure(error)
    }

    private static func failure(_ error: Error) -> CodeModeFailure {
        switch error as? ProgramEngineError {
        case .limit(let limit)?: return .limit(limit)
        case .aborted?: return .aborted
        case .engine(let message)?: return .engine(message)
        case nil: return .engine("\(error)")
        }
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

/// The executor's bookkeeping for one attempt.
private struct ExecutionState {
    enum CallStatus {
        case queued
        case running
        /// `nil` when the wait was already stored before this attempt.
        case suspended(ToolPark?)
        case settled
    }

    let outerCallID: String
    let limits: ProgramLimits
    var replay: [CodeModeJournal.Delivery]
    var replayIndex = 0
    var clock: Date
    var issued: [ProgramCall] = []
    var safety: [Int: Bool] = [:]
    var status: [Int: CallStatus] = [:]
    var output: [ProgramOutputItem] = []
    var outputCharacters = 0
    var records: [CodeModeNestedCallRecord] = []
    var untrusted = false

    init(outerCallID: String, limits: ProgramLimits, replay: [CodeModeJournal.Delivery], clock: Date) {
        self.outerCallID = outerCallID
        self.limits = limits
        self.replay = replay
        self.clock = clock
    }

    func nestedCallID(_ id: Int) -> String {
        "\(outerCallID).c\(id)"
    }

    var runningCount: Int {
        status.values.filter { if case .running = $0 { return true } else { return false } }.count
    }

    var suspended: [NestedToolPark] {
        issued.compactMap { call in
            guard case .suspended(let park)? = status[call.id] else { return nil }
            return NestedToolPark(nestedCallID: nestedCallID(call.id), toolName: call.tool, park: park)
        }
    }

    /// Takes in a step's calls and output, enforcing the call and output caps.
    mutating func absorb(_ step: ProgramStep, calls: any CodeModeNestedCalling) async -> CodeModeFailure? {
        for item in step.output {
            switch item {
            case .text(let text): outputCharacters += text.count
            case .image(let url): outputCharacters += url.count
            }
            output.append(item)
        }
        if output.count > limits.maxOutputItems || outputCharacters > limits.maxOutputCharacters {
            return .limit(.output)
        }
        for call in step.issued {
            issued.append(call)
            status[call.id] = .queued
            safety[call.id] = await calls.isConcurrencySafe(call)
        }
        if issued.count > limits.maxNestedCalls { return .limit(.nestedCalls) }
        let queued = status.values.filter { if case .queued = $0 { return true } else { return false } }.count
        if queued > limits.maxQueuedCalls { return .limit(.queuedCalls) }
        return nil
    }

    func nextReplay() -> CodeModeJournal.Delivery? {
        replayIndex < replay.count ? replay[replayIndex] : nil
    }

    func replayMismatch(_ entry: CodeModeJournal.Delivery) -> String? {
        guard issued.count == entry.issuedCount else {
            return "The program had issued \(issued.count) calls before result \(entry.sequence); the journal recorded \(entry.issuedCount)."
        }
        guard entry.callID >= 1, entry.callID <= issued.count else {
            return "Result \(entry.sequence) is for call \(entry.callID), which the program never made."
        }
        let call = issued[entry.callID - 1]
        guard call.tool == entry.tool, CodeModeJournal.hash(call.argumentsJSON) == entry.argumentsHash else {
            return "Call \(entry.callID) is now \(call.tool) with different arguments; the journal recorded \(entry.tool)."
        }
        return nil
    }

    mutating func settleReplayed(_ entry: CodeModeJournal.Delivery, approvalID: String?) -> CodeModeNestedCallRecord {
        replayIndex += 1
        clock = max(clock, entry.clock)
        var record = settle(entry, approvalID: approvalID)
        record.replayed = true
        records[records.count - 1] = record
        return record
    }

    mutating func settle(_ entry: CodeModeJournal.Delivery, approvalID: String?) -> CodeModeNestedCallRecord {
        status[entry.callID] = .settled
        untrusted = untrusted || entry.untrusted
        let call = issued[entry.callID - 1]
        var record = CodeModeNestedCallRecord(
            parentCallID: outerCallID,
            callID: call.id,
            nestedCallID: nestedCallID(call.id),
            tool: call.tool,
            argumentsJSON: call.argumentsJSON,
            status: entry.status,
            durationMilliseconds: entry.durationMilliseconds,
            replayed: false,
            untrusted: entry.untrusted,
            approvalID: approvalID
        )
        if case .error(let message) = entry.outcome { record.error = message }
        records.append(record)
        return record
    }

    mutating func suspend(_ id: Int, park: ToolPark?, duration: Int, approvalID: String? = nil) -> CodeModeNestedCallRecord {
        status[id] = .suspended(park)
        let call = issued[id - 1]
        let record = CodeModeNestedCallRecord(
            parentCallID: outerCallID,
            callID: id,
            nestedCallID: nestedCallID(id),
            tool: call.tool,
            argumentsJSON: call.argumentsJSON,
            status: .suspended,
            durationMilliseconds: duration,
            replayed: false,
            approvalID: approvalID
        )
        records.append(record)
        return record
    }

    /// Calls that may start now, in issue order: a call that isn't concurrency-safe waits for every earlier call to
    /// settle and holds every later one; safe calls between them overlap up to the in-flight cap.
    mutating func startable() -> [ProgramCall] {
        var starting: [ProgramCall] = []
        var running = runningCount
        var earlierUnsettled = false
        for call in issued {
            let safe = safety[call.id] ?? false
            switch status[call.id] ?? .queued {
            case .settled:
                continue
            case .running, .suspended:
                if !safe { return starting }
                earlierUnsettled = true
            case .queued:
                guard running < limits.maxInFlightCalls else { return starting }
                if safe {
                    status[call.id] = .running
                    starting.append(call)
                    running += 1
                    earlierUnsettled = true
                } else {
                    if !earlierUnsettled {
                        status[call.id] = .running
                        starting.append(call)
                    }
                    return starting
                }
            }
        }
        return starting
    }

    /// Records calls still running when the program ended; they're cancelled, and completed effects stand.
    mutating func cancelRunning() -> [CodeModeNestedCallRecord] {
        var cancelled: [CodeModeNestedCallRecord] = []
        for call in issued {
            guard case .running? = status[call.id] else { continue }
            status[call.id] = .settled
            let record = CodeModeNestedCallRecord(
                parentCallID: outerCallID,
                callID: call.id,
                nestedCallID: nestedCallID(call.id),
                tool: call.tool,
                argumentsJSON: call.argumentsJSON,
                status: .cancelled,
                durationMilliseconds: 0,
                replayed: false
            )
            records.append(record)
            cancelled.append(record)
        }
        return cancelled
    }
}
