import EasyJSON
import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// Answers `load` from a fixed map and records every request.
final class RecordingProgramServices: ProgramHostServices {
    let requests = Mutex<[String]>([])
    let values: [String: String]

    init(values: [String: String] = [:]) {
        self.values = values
    }

    func respond(to request: JSON) -> Result<String?, ProgramServiceError> {
        guard case .object(let fields) = request, case .string(let op)? = fields["op"] else {
            return .failure(ProgramServiceError(message: "bad request"))
        }
        requests.withLock { $0.append(op) }
        switch op {
        case "load":
            guard case .string(let key)? = fields["key"] else { return .success(nil) }
            return .success(values[key].map { "\"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" })
        case "listTools":
            return .success("[\"tools.read_file(args: { path: string }): Promise<string>\"]")
        case "store":
            return .success(nil)
        default:
            return .failure(ProgramServiceError(message: "\(op) is not available"))
        }
    }
}

@Suite("Code mode — the QuickJS WebAssembly VM")
struct QuickJSWasmProgramEngineTests {
    static let engine: QuickJSWasmProgramEngine? = try? QuickJSWasmProgramEngine.bundled()

    private func start(_ source: String, seed: UInt64 = 7, limits: ProgramLimits = ProgramLimits()) -> ProgramStart {
        ProgramStart(source: source, seed: seed, startedAt: Date(timeIntervalSince1970: 1_800_000_000), limits: limits)
    }

    private func open(_ source: String, seed: UInt64 = 7, limits: ProgramLimits = ProgramLimits(), services: RecordingProgramServices = RecordingProgramServices()) async throws -> any ProgramSession {
        let engine = try #require(Self.engine)
        return try await engine.open(start(source, seed: seed, limits: limits), services: services)
    }

    @Test("A program returns a JSON value and prints text in order")
    func returnsAndPrints() async throws {
        let session = try await open("""
        text("one");
        console.log("two", { n: 2 });
        console.error("three");
        return { sum: [1, 2, 3].reduce((a, b) => a + b, 0) };
        """)
        let step = try await session.run()
        #expect(step.output == [.text("one"), .text("two {\n  \"n\": 2\n}"), .text("[error] three")])
        #expect(step.settlement == .returned(valueJSON: "{\"sum\":6}"))
    }

    @Test("Tool calls are issued in order and resolve with delivered results")
    func toolCalls() async throws {
        let session = try await open("""
        const [a, b] = await Promise.all([tools.read_file({ path: "a" }), tools.read_file({ path: "b" })]);
        const c = await tools.summarize({ text: a + b });
        return c.length;
        """)
        let first = try await session.run()
        #expect(first.issued == [
            ProgramCall(id: 1, tool: "read_file", argumentsJSON: "{\"path\":\"a\"}"),
            ProgramCall(id: 2, tool: "read_file", argumentsJSON: "{\"path\":\"b\"}"),
        ])
        #expect(first.settlement == nil)
        let clock = Date(timeIntervalSince1970: 1_800_000_001)
        let second = try await session.deliver(ProgramDelivery(callID: 2, clock: clock, outcome: .value(json: "\"BB\"")))
        #expect(second.issued.isEmpty && second.settlement == nil)
        let third = try await session.deliver(ProgramDelivery(callID: 1, clock: clock, outcome: .value(json: "\"A\"")))
        #expect(third.issued == [ProgramCall(id: 3, tool: "summarize", argumentsJSON: "{\"text\":\"ABB\"}")])
        let done = try await session.deliver(ProgramDelivery(callID: 3, clock: clock, outcome: .value(json: "\"xyz\"")))
        #expect(done.settlement == .returned(valueJSON: "3"))
    }

    @Test("A failed call rejects in the program and can be caught")
    func rejection() async throws {
        let session = try await open("""
        try { await tools.fail({}); } catch (error) { return "caught: " + error.message; }
        """)
        _ = try await session.run()
        let done = try await session.deliver(ProgramDelivery(callID: 1, clock: Date(), outcome: .error("denied")))
        #expect(done.settlement == .returned(valueJSON: "\"caught: denied\""))
    }

    @Test("An uncaught error reports the program's own line number")
    func uncaughtError() async throws {
        let session = try await open("const x = 1;\nnull.boom;\n")
        let step = try await session.run()
        guard case .threw(let error, let stack)? = step.settlement else {
            Issue.record("expected a throw, got \(String(describing: step.settlement))")
            return
        }
        #expect(error.hasPrefix("TypeError"))
        #expect(stack?.contains("program.js:2") == true)
    }

    @Test("A syntax error fails the program instead of the engine")
    func syntaxError() async throws {
        let session = try await open("return (;")
        guard case .threw(let error, _)? = try await session.run().settlement else {
            Issue.record("expected a syntax error")
            return
        }
        #expect(error.contains("SyntaxError"))
    }

    @Test("Date.now reads the virtual clock and Math.random follows the seed")
    func determinism() async throws {
        let source = "return [Date.now(), Math.random(), Math.random(), new Date().toISOString(), typeof WeakRef, typeof setTimeout, typeof require];"
        let first = try await open(source, seed: 42).run()
        let again = try await open(source, seed: 42).run()
        let other = try await open(source, seed: 43).run()
        #expect(first == again)
        #expect(first != other)
        guard case .returned(let json?)? = first.settlement,
              case .array(let values) = try JSONDecoder().decode(JSON.self, from: Data(json.utf8))
        else {
            Issue.record("expected an array")
            return
        }
        guard case .integer(let now) = values[0], case .string(let iso) = values[3] else {
            Issue.record("unexpected values \(values)")
            return
        }
        #expect(now == 1_800_000_000_000)
        #expect(iso == "2027-01-15T08:00:00.000Z")
        #expect(values[4...].map { value -> String in if case .string(let s) = value { return s } else { return "" } } == ["undefined", "undefined", "undefined"])
    }

    @Test("The clock only moves forward with each delivery")
    func clockAdvances() async throws {
        let session = try await open("const before = Date.now(); await tools.wait({}); return Date.now() - before;")
        _ = try await session.run()
        let done = try await session.deliver(ProgramDelivery(callID: 1, clock: Date(timeIntervalSince1970: 1_800_000_002.5), outcome: .value(json: "1")))
        #expect(done.settlement == .returned(valueJSON: "2500"))
    }

    @Test("Discovery, store and load reach the host services")
    func services() async throws {
        let services = RecordingProgramServices(values: ["k": "{\"a\":1}"])
        let session = try await open("""
        const listed = await listTools();
        await store("x", { b: 2 });
        const loaded = await load("k");
        const missing = await load("nope");
        let refused;
        try { await describeTool("x"); } catch (error) { refused = error.message; }
        return { listed: listed.length, a: loaded.a, missing: missing === undefined, refused };
        """, services: services)
        let step = try await session.run()
        #expect(step.settlement == .returned(valueJSON: "{\"listed\":1,\"a\":1,\"missing\":true,\"refused\":\"describeTool is not available\"}"))
        #expect(services.requests.withLock { $0 } == ["listTools", "store", "load", "load", "describeTool"])
    }

    @Test("image() takes only data URLs")
    func images() async throws {
        let session = try await open("""
        image("data:image/png;base64,AAAA");
        try { image("https://example.com/x.png"); } catch (error) { return error.message; }
        """)
        let step = try await session.run()
        #expect(step.output == [.image("data:image/png;base64,AAAA")])
        guard case .returned(let message?)? = step.settlement else {
            Issue.record("expected a message")
            return
        }
        #expect(message.contains("data URL"))
    }

    @Test("An infinite loop stops at the deadline")
    func deadline() async throws {
        var limits = ProgramLimits()
        limits.timeoutMilliseconds = 200
        let session = try await open("while (true) {}", limits: limits)
        await #expect(throws: ProgramEngineError.limit(.deadline)) { try await session.run() }
    }

    @Test("An infinite loop stops when the instruction budget runs out")
    func instructionBudget() async throws {
        var limits = ProgramLimits()
        limits.instructionBudget = 50_000_000
        let session = try await open("while (true) {}", limits: limits)
        await #expect(throws: ProgramEngineError.limit(.instructions)) { try await session.run() }
    }

    @Test("Allocating past the memory cap fails with a memory limit")
    func memoryCap() async throws {
        var limits = ProgramLimits()
        limits.memoryBytes = 2 << 20
        let session = try await open("const chunks = []; while (true) chunks.push('x'.repeat(1 << 18) + chunks.length);", limits: limits)
        await #expect(throws: ProgramEngineError.limit(.memory)) { try await session.run() }
    }

    @Test("Abort stops a running program")
    func abort() async throws {
        let session = try await open("while (true) {}")
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            session.abort()
        }
        await #expect(throws: ProgramEngineError.aborted) { try await session.run() }
    }

    @Test("The options comment only tightens limits")
    func options() {
        let limits = ProgramLimits()
        let tighter = limits.tightened(bySource: "// @options: {\"timeout_ms\": 5000, \"max_output_tokens\": 100}\nreturn 1;")
        #expect(tighter.timeoutMilliseconds == 5000)
        #expect(tighter.maxOutputCharacters == 400)
        let looser = limits.tightened(bySource: "// @options: {\"timeout_ms\": 999999999}\nreturn 1;")
        #expect(looser == limits)
        #expect(limits.tightened(bySource: "return 1;") == limits)
    }
}
