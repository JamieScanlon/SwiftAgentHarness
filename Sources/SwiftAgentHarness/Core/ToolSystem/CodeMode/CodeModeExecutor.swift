import EasyJSON
import Foundation

/// How a nested call ended, for the executor.
enum CodeModeNestedCallResult: Sendable {
    /// Resolve or reject the program's promise. `untrusted` marks network or third-party content.
    case settled(ProgramCallOutcome, untrusted: Bool)
    /// The call is waiting on something outside the program; the outer call parks until it wakes.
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
        case suspended
        case cancelled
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
}

enum CodeModeFailure: Error, Sendable, Equatable {
    case limit(ProgramLimit)
    case aborted
    case engine(String)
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
        /// A nested call parked; the outer call parks with `park` and runs again when it wakes.
        case suspended(nestedCallID: String, park: ToolPark)
    }

    var ending: Ending
    var output: [ProgramOutputItem]
    var nestedCalls: [CodeModeNestedCallRecord]
    /// Some nested result was untrusted content, so the program's result is too.
    var untrusted: Bool
}

/// Wakes a parked nested call when its outer call runs again.
struct CodeModeResume: Sendable {
    var nestedCallID: String
    var wake: ToolParkWake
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
        } else if resume != nil {
            // Starting over would repeat the nested calls already made, side effects and all.
            return CodeModeRun(
                ending: .failed(.journal("the parked program's journal is gone, so it can't resume")),
                output: [],
                nestedCalls: [],
                untrusted: false
            )
        } else {
            journal = CodeModeJournal(start: fresh)
            do {
                try await journals.save(journal, conversationID: conversationID)
            } catch {
                return CodeModeRun(ending: .failed(.journal("\(error)")), output: [], nestedCalls: [], untrusted: false)
            }
        }
        let remaining = journal.start.start.limits.timeoutMilliseconds - journal.activeMilliseconds
        guard remaining > 0 else {
            await journals.remove(conversationID: conversationID, outerCallID: fresh.outerCallID)
            return CodeModeRun(ending: .failed(.limit(.deadline)), output: [], nestedCalls: [], untrusted: false)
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
                    let record = state.settleReplayed(entry)
                    if entry.untrusted { provenance.markUntrusted() }
                    await onRecord(record)
                    do {
                        step = try await session.deliver(ProgramDelivery(callID: entry.callID, clock: entry.clock, outcome: entry.outcome))
                    } catch {
                        return .failed(Self.failure(error))
                    }
                    continue
                }
                for call in state.startable() {
                    let nestedCallID = state.nestedCallID(call.id)
                    let wake = resume?.nestedCallID == nestedCallID ? resume?.wake : nil
                    group.addTask {
                        let began = ContinuousClock.now
                        let result: CodeModeNestedCallResult
                        if let wake {
                            result = await ToolParkWake.$current.withValue(wake) {
                                await calls.perform(call, nestedCallID: nestedCallID)
                            }
                        } else {
                            result = await calls.perform(call, nestedCallID: nestedCallID)
                        }
                        return .settled(call.id, result, Self.milliseconds(since: began))
                    }
                }
                if state.runningCount == 0 {
                    if let (nestedCallID, park) = state.firstSuspended {
                        return .suspended(nestedCallID: nestedCallID, park: park)
                    }
                    return .threw(error: "The program is waiting on a promise that never settles.", stack: nil)
                }
                guard let event = await group.next() else { return .failed(.aborted) }
                switch event {
                case .deadline:
                    session.abort()
                    return .failed(.limit(.deadline))
                case .settled(let id, .suspended(let park), let duration):
                    await onRecord(state.suspend(id, park: park, duration: duration))
                case .settled(let id, .settled(let outcome, let untrusted), let duration):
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
                        durationMilliseconds: duration
                    )
                    journal.deliveries.append(entry)
                    do {
                        try await journals.save(journal, conversationID: conversationID)
                    } catch {
                        session.abort()
                        return .failed(.journal("\(error)"))
                    }
                    if untrusted { provenance.markUntrusted() }
                    await onRecord(state.settle(entry))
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
        if case .suspended = ending {
            journal.activeMilliseconds += Self.milliseconds(since: attemptStarted)
            try? await journals.save(journal, conversationID: conversationID)
        } else {
            await journals.remove(conversationID: conversationID, outerCallID: fresh.outerCallID)
        }
        return CodeModeRun(
            ending: ending,
            output: state.output,
            nestedCalls: state.records,
            untrusted: state.untrusted || provenance.isUntrusted
        )
    }

    private enum Event: Sendable {
        case settled(Int, CodeModeNestedCallResult, Int)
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
        case suspended(ToolPark)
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

    var firstSuspended: (String, ToolPark)? {
        for call in issued {
            if case .suspended(let park)? = status[call.id] { return (nestedCallID(call.id), park) }
        }
        return nil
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

    mutating func settleReplayed(_ entry: CodeModeJournal.Delivery) -> CodeModeNestedCallRecord {
        replayIndex += 1
        clock = max(clock, entry.clock)
        var record = settle(entry)
        record.replayed = true
        records[records.count - 1] = record
        return record
    }

    mutating func settle(_ entry: CodeModeJournal.Delivery) -> CodeModeNestedCallRecord {
        status[entry.callID] = .settled
        untrusted = untrusted || entry.untrusted
        let call = issued[entry.callID - 1]
        var record = CodeModeNestedCallRecord(
            parentCallID: outerCallID,
            callID: call.id,
            nestedCallID: nestedCallID(call.id),
            tool: call.tool,
            argumentsJSON: call.argumentsJSON,
            status: .succeeded,
            durationMilliseconds: entry.durationMilliseconds,
            replayed: false
        )
        if case .error(let message) = entry.outcome {
            record.status = .failed
            record.error = message
        }
        records.append(record)
        return record
    }

    mutating func suspend(_ id: Int, park: ToolPark, duration: Int) -> CodeModeNestedCallRecord {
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
            replayed: false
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
