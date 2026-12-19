import EasyJSON
import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// An engine whose "program" is a Swift function of the results delivered so far. It returns only what is new in
/// each step.
struct ScriptedProgramEngine: ProgramEngine {
    let fingerprint: String
    let script: @Sendable ([ProgramDelivery]) -> ProgramStep

    init(fingerprint: String = "scripted/1", script: @escaping @Sendable ([ProgramDelivery]) -> ProgramStep) {
        self.fingerprint = fingerprint
        self.script = script
    }

    func open(_ start: ProgramStart, services: any ProgramHostServices) async throws -> any ProgramSession {
        ScriptedProgramSession(script: script)
    }
}

final class ScriptedProgramSession: ProgramSession {
    let script: @Sendable ([ProgramDelivery]) -> ProgramStep
    let delivered = Mutex<[ProgramDelivery]>([])

    init(script: @escaping @Sendable ([ProgramDelivery]) -> ProgramStep) {
        self.script = script
    }

    func run() async throws -> ProgramStep {
        script([])
    }

    func deliver(_ delivery: ProgramDelivery) async throws -> ProgramStep {
        let all = delivered.withLock { $0.append(delivery); return $0 }
        return script(all)
    }

    func abort() {}
}

/// Records when each nested call starts and ends; per-tool behavior comes from `behavior`.
final class RecordingNestedCalls: CodeModeNestedCalling {
    struct Log {
        var events: [String] = []
        var performed: [String: Int] = [:]
        var running = 0
        var maxRunning = 0
        var wakes: [String] = []
    }

    let log = Mutex(Log())
    let unsafeTools: Set<String>
    let behavior: @Sendable (ProgramCall) async -> CodeModeNestedCallResult

    init(
        unsafeTools: Set<String> = [],
        behavior: @escaping @Sendable (ProgramCall) async -> CodeModeNestedCallResult = { call in
            try? await Task.sleep(for: .milliseconds(20))
            return .settled(.value(json: "\"\(call.tool)\""), untrusted: false)
        }
    ) {
        self.unsafeTools = unsafeTools
        self.behavior = behavior
    }

    func isConcurrencySafe(_ call: ProgramCall) async -> Bool {
        !unsafeTools.contains(call.tool)
    }

    func perform(_ call: ProgramCall, nestedCallID: String) async -> CodeModeNestedCallResult {
        log.withLock { log in
            log.events.append("start \(call.tool)")
            log.performed[call.tool, default: 0] += 1
            log.running += 1
            log.maxRunning = max(log.maxRunning, log.running)
            if let wake = ToolParkWake.current { log.wakes.append("\(nestedCallID):\(wake.signal?.key ?? "-")") }
        }
        let result = await behavior(call)
        log.withLock { log in
            log.events.append("end \(call.tool)")
            log.running -= 1
        }
        return result
    }
}

@Suite("Code mode — executor: ordering, caps, journal and replay")
struct CodeModeExecutorTests {
    private func start(_ source: String = "program", outerCallID: String = "call_1", limits: ProgramLimits = ProgramLimits()) -> CodeModeJournal.Start {
        CodeModeJournal.Start(
            outerCallID: outerCallID,
            start: ProgramStart(source: source, seed: 1, startedAt: Date(timeIntervalSince1970: 1_800_000_000), limits: limits),
            engineFingerprint: "scripted/1",
            declarationsHash: "d"
        )
    }

    private static func calls(_ tools: [String], from first: Int = 1) -> [ProgramCall] {
        tools.enumerated().map { ProgramCall(id: first + $0.offset, tool: $0.element, argumentsJSON: "{}") }
    }

    /// Issues `tools` at once, returns how many results arrived once all have.
    private func fanOut(_ tools: [String]) -> ScriptedProgramEngine {
        ScriptedProgramEngine { delivered in
            if delivered.isEmpty { return ProgramStep(issued: Self.calls(tools)) }
            if delivered.count == tools.count { return ProgramStep(settlement: .returned(valueJSON: "\(delivered.count)")) }
            return ProgramStep()
        }
    }

    @Test("Safe calls overlap; an unsafe call waits for every earlier call and holds every later one")
    func issueOrderPartition() async {
        let nested = RecordingNestedCalls(unsafeTools: ["write"])
        let executor = CodeModeExecutor(engine: fanOut(["read_a", "read_b", "write", "read_c"]), journals: InMemoryCodeModeJournalStore())
        let run = await executor.execute(conversationID: UUID(), start: start(), services: RecordingProgramServices(), calls: nested)
        guard case .returned("4") = run.ending else {
            Issue.record("expected the program to return, got \(run.ending)")
            return
        }
        let events = nested.log.withLock { $0.events }
        let writeStart = events.firstIndex(of: "start write")!
        #expect(events.firstIndex(of: "end read_a")! < writeStart)
        #expect(events.firstIndex(of: "end read_b")! < writeStart)
        #expect(events.firstIndex(of: "start read_c")! > events.firstIndex(of: "end write")!)
        #expect(Array(events.prefix(2)).sorted() == ["start read_a", "start read_b"])
        #expect(run.nestedCalls.map(\.nestedCallID).sorted() == ["call_1.c1", "call_1.c2", "call_1.c3", "call_1.c4"])
    }

    @Test("At most the in-flight cap of calls run at once")
    func inFlightCap() async {
        var limits = ProgramLimits()
        limits.maxInFlightCalls = 4
        let nested = RecordingNestedCalls()
        let executor = CodeModeExecutor(engine: fanOut((1...10).map { "read_\($0)" }), journals: InMemoryCodeModeJournalStore())
        let run = await executor.execute(conversationID: UUID(), start: start(limits: limits), services: RecordingProgramServices(), calls: nested)
        guard case .returned = run.ending else {
            Issue.record("expected return, got \(run.ending)")
            return
        }
        #expect(nested.log.withLock { $0.maxRunning } == 4)
    }

    @Test("Issuing more nested calls than the cap fails the execution with a typed error")
    func nestedCallCap() async {
        var limits = ProgramLimits()
        limits.maxNestedCalls = 3
        let executor = CodeModeExecutor(engine: fanOut(["a", "b", "c", "d"]), journals: InMemoryCodeModeJournalStore())
        let run = await executor.execute(conversationID: UUID(), start: start(limits: limits), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        guard case .failed(.limit(.nestedCalls)) = run.ending else {
            Issue.record("expected the nested-call limit, got \(run.ending)")
            return
        }
    }

    @Test("Output past the hard cap fails the execution")
    func outputCap() async {
        var limits = ProgramLimits()
        limits.maxOutputCharacters = 10
        let engine = ScriptedProgramEngine { _ in
            ProgramStep(output: [.text(String(repeating: "x", count: 11))], settlement: .returned(valueJSON: nil))
        }
        let run = await CodeModeExecutor(engine: engine, journals: InMemoryCodeModeJournalStore())
            .execute(conversationID: UUID(), start: start(limits: limits), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        guard case .failed(.limit(.output)) = run.ending else {
            Issue.record("expected the output limit, got \(run.ending)")
            return
        }
    }

    @Test("A nested call that outlives the deadline fails the execution and is reported cancelled")
    func deadline() async {
        var limits = ProgramLimits()
        limits.timeoutMilliseconds = 150
        let nested = RecordingNestedCalls { _ in
            try? await Task.sleep(for: .seconds(30))
            return .settled(.value(json: "1"), untrusted: false)
        }
        let run = await CodeModeExecutor(engine: fanOut(["slow"]), journals: InMemoryCodeModeJournalStore())
            .execute(conversationID: UUID(), start: start(limits: limits), services: RecordingProgramServices(), calls: nested)
        guard case .failed(.limit(.deadline)) = run.ending else {
            Issue.record("expected the deadline, got \(run.ending)")
            return
        }
        #expect(run.nestedCalls.map(\.status) == [.cancelled])
    }

    @Test("Untrusted nested results make the program's result untrusted")
    func provenance() async {
        let nested = RecordingNestedCalls { call in
            .settled(.value(json: "\"page\""), untrusted: call.tool == "web_fetch")
        }
        let run = await CodeModeExecutor(engine: fanOut(["read_file", "web_fetch"]), journals: InMemoryCodeModeJournalStore())
            .execute(conversationID: UUID(), start: start(), services: RecordingProgramServices(), calls: nested)
        #expect(run.untrusted)
        let trusted = await CodeModeExecutor(engine: fanOut(["read_file"]), journals: InMemoryCodeModeJournalStore())
            .execute(conversationID: UUID(), start: start(), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        #expect(!trusted.untrusted)
    }

    @Test("A program waiting on nothing ends with an error instead of hanging")
    func waitingOnNothing() async {
        let engine = ScriptedProgramEngine { _ in ProgramStep() }
        let run = await CodeModeExecutor(engine: engine, journals: InMemoryCodeModeJournalStore())
            .execute(conversationID: UUID(), start: start(), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        guard case .threw(let error, _) = run.ending else {
            Issue.record("expected a thrown error, got \(run.ending)")
            return
        }
        #expect(error.contains("never settles"))
    }

    @Test("A parked nested call parks the program; the next attempt replays finished calls and wakes the parked one")
    func parkAndReplay() async throws {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        let engine = ScriptedProgramEngine { delivered in
            switch delivered.count {
            case 0: return ProgramStep(issued: [ProgramCall(id: 1, tool: "fetch", argumentsJSON: "{\"n\":1}")])
            case 1: return ProgramStep(issued: [ProgramCall(id: 2, tool: "approve_payment", argumentsJSON: "{}")])
            default: return ProgramStep(settlement: .returned(valueJSON: delivered.map(\.callID).description))
            }
        }
        let parked = Mutex(true)
        let nested = RecordingNestedCalls(unsafeTools: ["approve_payment"]) { call in
            if call.tool == "approve_payment", parked.withLock({ $0 }) {
                return .suspended(ToolPark(signals: ["paid"]))
            }
            return .settled(.value(json: "\"ok\""), untrusted: false)
        }
        let executor = CodeModeExecutor(engine: engine, journals: journals)
        let first = await executor.execute(conversationID: conversationID, start: start(), services: RecordingProgramServices(), calls: nested)
        guard case .suspended(let parks) = first.ending, let parkedCall = parks.first else {
            Issue.record("expected suspension, got \(first.ending)")
            return
        }
        #expect(parks.map(\.nestedCallID) == ["call_1.c2"])
        #expect(parkedCall.toolName == "approve_payment")
        #expect(parkedCall.park?.signals == ["paid"])
        let journal = try #require(await journals.journal(conversationID: conversationID, outerCallID: "call_1"))
        #expect(journal.deliveries.map(\.callID) == [1])

        parked.withLock { $0 = false }
        let wake = ToolParkWake(reason: .signal, signal: ToolParkSignal(key: "paid", value: .boolean(true)), checkpoint: nil)
        let second = await executor.execute(
            conversationID: conversationID,
            start: start(),
            services: RecordingProgramServices(),
            calls: nested,
            resume: CodeModeResume(nestedCallID: "call_1.c2", action: .wake(wake))
        )
        guard case .returned("[1, 2]") = second.ending else {
            Issue.record("expected return, got \(second.ending)")
            return
        }
        #expect(nested.log.withLock { $0.performed } == ["fetch": 1, "approve_payment": 2])
        #expect(nested.log.withLock { $0.wakes } == ["call_1.c2:paid"])
        #expect(second.nestedCalls.first?.replayed == true)
        #expect(second.attempts == 2)
        #expect(await journals.journal(conversationID: conversationID, outerCallID: "call_1") == nil, "a settled call drops its journal")
    }

    @Test("Calls that wait at once park together; the one that wakes first goes on and the other isn't dispatched again")
    func parksTogether() async throws {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        let nested = RecordingNestedCalls { call in
            guard let signal = ToolParkWake.current?.signal else { return .suspended(ToolPark(signals: [call.tool])) }
            return .settled(.value(json: "\"\(signal.key)\""), untrusted: false)
        }
        let executor = CodeModeExecutor(engine: fanOut(["a", "b"]), journals: journals)
        func attempt(_ resume: CodeModeResume?, stillWaiting: Set<String>) async -> CodeModeRun {
            await executor.execute(
                conversationID: conversationID, start: start(), services: RecordingProgramServices(), calls: nested,
                resume: resume, stillWaiting: stillWaiting
            )
        }
        func wake(_ key: String) -> CodeModeResume.Action {
            .wake(ToolParkWake(reason: .signal, signal: ToolParkSignal(key: key, value: .boolean(true)), checkpoint: nil))
        }
        guard case .suspended(let parks) = await attempt(nil, stillWaiting: []).ending else {
            Issue.record("expected the program to park")
            return
        }
        #expect(parks.map(\.nestedCallID) == ["call_1.c1", "call_1.c2"])

        let second = await attempt(CodeModeResume(nestedCallID: "call_1.c2", action: wake("b")), stillWaiting: ["call_1.c1"])
        guard case .suspended(let remaining) = second.ending else {
            Issue.record("expected the program to park again, got \(second.ending)")
            return
        }
        #expect(remaining.map(\.nestedCallID) == ["call_1.c1"])
        #expect(remaining.first?.park == nil, "its wait is stored already")

        let third = await attempt(CodeModeResume(nestedCallID: "call_1.c1", action: wake("a")), stillWaiting: [])
        guard case .returned("2") = third.ending else {
            Issue.record("expected a return, got \(third.ending)")
            return
        }
        #expect(nested.log.withLock { $0.performed } == ["a": 2, "b": 2])
        #expect(third.attempts == 3)
    }

    @Test("A call found running on a replay isn't dispatched again; the program is told it may have taken effect")
    func interruptedOnReplay() async {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        var journal = CodeModeJournal(start: start())
        journal.attempts = 1
        journal.unsettled[1] = CodeModeJournal.Unsettled(callID: 1, tool: "write", argumentsHash: CodeModeJournal.hash("{}"), state: .running)
        await journals.save(journal, conversationID: conversationID)
        let nested = RecordingNestedCalls()
        let run = await CodeModeExecutor(engine: fanOut(["write"]), journals: journals)
            .execute(conversationID: conversationID, start: start(), services: RecordingProgramServices(), calls: nested)
        #expect(nested.log.withLock { $0.performed }.isEmpty)
        #expect(run.nestedCalls.map(\.status) == [.interrupted])
        #expect(run.nestedCalls.first?.error?.contains("may or may not have taken effect") == true)
    }

    @Test("A running call is journaled before it is dispatched")
    func journalsBeforeDispatch() async {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        let seen = Mutex<CodeModeJournal.Unsettled.State?>(nil)
        let nested = RecordingNestedCalls { _ in
            let state = await journals.journal(conversationID: conversationID, outerCallID: "call_1")?.unsettled[1]?.state
            seen.withLock { $0 = state }
            return .settled(.value(json: "1"), untrusted: false)
        }
        _ = await CodeModeExecutor(engine: fanOut(["write"]), journals: journals)
            .execute(conversationID: conversationID, start: start(), services: RecordingProgramServices(), calls: nested)
        #expect(seen.withLock { $0 } == .running)
    }

    @Test("Time spent parked doesn't count against the deadline; time spent running adds up across attempts")
    func activeTime() async throws {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        let nested = RecordingNestedCalls { call in
            ToolParkWake.current == nil ? .suspended(ToolPark(signals: ["go"])) : .settled(.value(json: "1"), untrusted: false)
        }
        var limits = ProgramLimits()
        limits.timeoutMilliseconds = 120_000
        let executor = CodeModeExecutor(engine: fanOut(["wait"]), journals: journals)
        _ = await executor.execute(
            conversationID: conversationID, start: start(limits: limits), services: RecordingProgramServices(), calls: nested
        )
        var journal = try #require(await journals.journal(conversationID: conversationID, outerCallID: "call_1"))
        let resume = CodeModeResume(nestedCallID: "call_1.c1", action: .wake(ToolParkWake(reason: .until, signal: nil, checkpoint: nil)))

        journal.activeMilliseconds = 120_000
        await journals.save(journal, conversationID: conversationID)
        let spent = await executor.execute(
            conversationID: conversationID, start: start(limits: limits), services: RecordingProgramServices(), calls: nested, resume: resume
        )
        guard case .failed(.limit(.deadline)) = spent.ending else {
            Issue.record("expected the deadline, got \(spent.ending)")
            return
        }

        journal.activeMilliseconds = 100
        journal.start.start.startedAt = Date(timeIntervalSinceNow: -86_400)
        await journals.save(journal, conversationID: conversationID)
        let resumed = await executor.execute(
            conversationID: conversationID, start: start(limits: limits), services: RecordingProgramServices(), calls: nested, resume: resume
        )
        guard case .returned = resumed.ending else {
            Issue.record("expected a return after a day parked, got \(resumed.ending)")
            return
        }
        #expect(resumed.activeMilliseconds >= 100)
    }

    @Test("Replay refuses a changed engine, program or tool set")
    func replayRefusal() async {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        await journals.save(CodeModeJournal(start: start("old")), conversationID: conversationID)
        let run = await CodeModeExecutor(engine: fanOut(["a"]), journals: journals)
            .execute(conversationID: conversationID, start: start("new"), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        guard case .failed(.divergence) = run.ending else {
            Issue.record("expected divergence, got \(run.ending)")
            return
        }
        await journals.save(CodeModeJournal(start: start()), conversationID: conversationID)
        let changedEngine = await CodeModeExecutor(engine: ScriptedProgramEngine(fingerprint: "scripted/2") { _ in ProgramStep() }, journals: journals)
            .execute(conversationID: conversationID, start: start(), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        guard case .failed(.divergence(let message)) = changedEngine.ending else {
            Issue.record("expected divergence, got \(changedEngine.ending)")
            return
        }
        #expect(message.contains("engine changed"))
    }

    @Test("Replay refuses a program that makes a different call than the journal records")
    func replayDivergentCall() async {
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        var journal = CodeModeJournal(start: start())
        journal.deliveries = [CodeModeJournal.Delivery(
            sequence: 1, callID: 1, tool: "other", argumentsHash: CodeModeJournal.hash("{}"), clock: Date(),
            issuedCount: 1, outcome: .value(json: "1"), untrusted: false, durationMilliseconds: 1, status: .succeeded
        )]
        await journals.save(journal, conversationID: conversationID)
        let run = await CodeModeExecutor(engine: fanOut(["a"]), journals: journals)
            .execute(conversationID: conversationID, start: start(), services: RecordingProgramServices(), calls: RecordingNestedCalls())
        guard case .failed(.divergence(let message)) = run.ending else {
            Issue.record("expected divergence, got \(run.ending)")
            return
        }
        #expect(message.contains("journal recorded other"))
    }

    @Test("A real program replays to the same values after a park")
    func realProgramReplay() async throws {
        let engine = try #require(QuickJSWasmProgramEngineTests.engine)
        let journals = InMemoryCodeModeJournalStore()
        let conversationID = UUID()
        let source = """
        const r = Math.random();
        const first = await tools.fetch({ r });
        const t = Date.now();
        const second = await tools.confirm({ first });
        return { r, first, t, second };
        """
        var programStart = start(source)
        programStart.engineFingerprint = engine.fingerprint
        let parked = Mutex(true)
        let nested = RecordingNestedCalls(unsafeTools: ["confirm"]) { call in
            if call.tool == "confirm", parked.withLock({ $0 }) { return .suspended(ToolPark(signals: ["go"])) }
            return .settled(.value(json: "\"\(call.tool)-done\""), untrusted: false)
        }
        let executor = CodeModeExecutor(engine: engine, journals: journals, now: { Date(timeIntervalSince1970: 1_800_000_005) })
        let first = await executor.execute(conversationID: conversationID, start: programStart, services: RecordingProgramServices(), calls: nested)
        guard case .suspended = first.ending else {
            Issue.record("expected suspension, got \(first.ending)")
            return
        }
        parked.withLock { $0 = false }
        let laterExecutor = CodeModeExecutor(engine: engine, journals: journals, now: { Date(timeIntervalSince1970: 1_900_000_000) })
        let second = await laterExecutor.execute(
            conversationID: conversationID, start: programStart, services: RecordingProgramServices(), calls: nested,
            resume: CodeModeResume(nestedCallID: "call_1.c2", action: .wake(ToolParkWake(reason: .signal, signal: nil, checkpoint: nil)))
        )
        guard case .returned(let json?) = second.ending else {
            Issue.record("expected return, got \(second.ending)")
            return
        }
        #expect(json.contains("\"first\":\"fetch-done\""))
        #expect(json.contains("\"t\":1800000005000"), "the replayed clock is the journaled one, not the new attempt's")
        #expect(nested.log.withLock { $0.performed["fetch"] } == 1)
    }
}
