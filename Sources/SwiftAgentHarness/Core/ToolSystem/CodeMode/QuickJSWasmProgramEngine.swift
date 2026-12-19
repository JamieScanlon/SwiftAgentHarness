import CryptoKit
import Dispatch
import EasyJSON
import Foundation
import Synchronization
import WasmKit

/// QuickJS compiled to WebAssembly, run by WasmKit. The module's only imports are a deterministic WASI clock, a
/// discarding stdout, and the three `host` functions, so a program can reach nothing but the bridge.
final class QuickJSWasmProgramEngine: ProgramEngine {
    static let codeModeVersion = "1"

    let module: Module
    let fingerprint: String

    init(wasm: [UInt8]) throws {
        do {
            module = try parseWasm(bytes: wasm)
        } catch {
            throw ProgramEngineError.engine("The code-mode VM module is invalid: \(error)")
        }
        let digest = SHA256.hash(data: Data(wasm)).map { String(format: "%02x", $0) }.joined()
        fingerprint = "quickjs-wasm/\(digest.prefix(16))/v\(Self.codeModeVersion)"
    }

    /// The engine built from the module bundled with the harness.
    static func bundled() throws -> QuickJSWasmProgramEngine {
        guard let url = Bundle.module.url(forResource: "quickjs-codemode", withExtension: "wasm") else {
            throw ProgramEngineError.engine("The code-mode VM module is missing from the bundle.")
        }
        guard let data = try? Data(contentsOf: url) else {
            throw ProgramEngineError.engine("The code-mode VM module couldn't be read.")
        }
        return try QuickJSWasmProgramEngine(wasm: [UInt8](data))
    }

    func open(_ start: ProgramStart, services: any ProgramHostServices) async throws -> any ProgramSession {
        let session = QuickJSWasmProgramSession(module: module, start: start, services: services)
        try await session.initialize()
        return session
    }
}

/// One VM. Isolated to its own serial queue, so a program that computes holds that queue's thread, never a thread
/// of the cooperative pool.
actor QuickJSWasmProgramSession: ProgramSession {
    private let queue = DispatchSerialQueue(label: "SwiftAgentHarness.CodeMode.VM")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let module: Module
    private let start: ProgramStart
    private let host: QuickJSHostState
    private var vm: QuickJSVM?

    init(module: Module, start: ProgramStart, services: any ProgramHostServices) {
        self.module = module
        self.start = start
        self.host = QuickJSHostState(services: services, clock: start.startedAt)
    }

    nonisolated func abort() {
        host.aborted.store(true, ordering: .relaxed)
    }

    fileprivate func initialize() throws {
        vm = try QuickJSVM(module: module, start: start, host: host)
    }

    func run() throws -> ProgramStep {
        guard let vm else { throw ProgramEngineError.engine("The VM isn't initialized.") }
        host.startDeadline(after: .milliseconds(start.limits.timeoutMilliseconds))
        return try host.step(try vm.call("cm_run", input: Array(start.source.utf8)))
    }

    func deliver(_ delivery: ProgramDelivery) throws -> ProgramStep {
        guard let vm else { throw ProgramEngineError.engine("The VM isn't initialized.") }
        host.clock = max(host.clock, delivery.clock)
        var fields: [String: JSON] = ["id": .integer(delivery.callID)]
        switch delivery.outcome {
        case .value(let json):
            fields["ok"] = .boolean(true)
            fields["value"] = .string(json)
        case .error(let message):
            fields["ok"] = .boolean(false)
            fields["error"] = .string(message)
        }
        let encoded = (try? JSONEncoder().encode(JSON.object(fields))) ?? Data()
        return try host.step(try vm.call("cm_deliver", input: [UInt8](encoded)))
    }
}

/// The host side of the bridge. Owned by one session and only touched on its queue, except `aborted`.
private final class QuickJSHostState: Sendable {
    let services: any ProgramHostServices
    let aborted = Atomic<Bool>(false)
    private let state: Mutex<MutableState>

    private struct MutableState {
        var clock: Date
        /// Set when the program starts; starting the VM itself is bounded by the instruction budget.
        var deadline: ContinuousClock.Instant?
        var pendingReply: [UInt8] = []
        var interruptedBy: ProgramEngineError?
    }

    init(services: any ProgramHostServices, clock: Date) {
        self.services = services
        self.state = Mutex(MutableState(clock: clock))
    }

    var clock: Date {
        get { state.withLock { $0.clock } }
        set { state.withLock { $0.clock = newValue } }
    }

    func startDeadline(after duration: Duration) {
        state.withLock { $0.deadline = ContinuousClock.now.advanced(by: duration) }
    }

    var clockNanoseconds: UInt64 {
        UInt64(max(0, clock.timeIntervalSince1970 * 1_000_000_000))
    }

    /// Polled by the VM's interrupt handler; true stops the program.
    func shouldInterrupt() -> Bool {
        if aborted.load(ordering: .relaxed) {
            state.withLock { $0.interruptedBy = .aborted }
            return true
        }
        if let deadline = state.withLock({ $0.deadline }), ContinuousClock.now >= deadline {
            state.withLock { $0.interruptedBy = .limit(.deadline) }
            return true
        }
        return false
    }

    func handleSync(_ request: [UInt8]) -> Int32 {
        let reply: String
        if let parsed = try? JSONDecoder().decode(JSON.self, from: Data(request)) {
            switch services.respond(to: parsed) {
            case .success(let value):
                reply = "{\"ok\":true,\"value\":\(value ?? "null")}"
            case .failure(let error):
                let message = (try? JSONEncoder().encode(JSON.string(error.message))).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
                reply = "{\"ok\":false,\"error\":\(message)}"
            }
        } else {
            reply = "{\"ok\":false,\"error\":\"malformed request\"}"
        }
        let bytes = Array(reply.utf8)
        state.withLock { $0.pendingReply = bytes }
        return Int32(bytes.count)
    }

    func takeReply() -> [UInt8] {
        state.withLock { state in
            defer { state.pendingReply = [] }
            return state.pendingReply
        }
    }

    /// Parses the VM's step report, turning interrupts and out-of-memory into typed errors.
    func step(_ bytes: [UInt8]) throws -> ProgramStep {
        guard let report = try? JSONDecoder().decode(JSON.self, from: Data(bytes)), case .object(let fields) = report else {
            throw ProgramEngineError.engine("The VM returned an unreadable step.")
        }
        let status = Self.string(fields["state"]) ?? ""
        let error = Self.string(fields["error"])
        if let interrupted = state.withLock({ $0.interruptedBy }) { throw interrupted }
        if let error, error.contains("out of memory") { throw ProgramEngineError.limit(.memory) }
        if status == "fatal" { throw ProgramEngineError.engine(error ?? "The VM failed.") }

        var step = ProgramStep()
        if case .array(let issued)? = fields["issued"] {
            for case .object(let call) in issued {
                guard case .integer(let id)? = call["id"], let tool = Self.string(call["tool"]) else { continue }
                step.issued.append(ProgramCall(id: id, tool: tool, argumentsJSON: Self.string(call["arguments"]) ?? "{}"))
            }
        }
        if case .array(let output)? = fields["output"] {
            for case .object(let item) in output {
                guard let value = Self.string(item["value"]) else { continue }
                step.output.append(Self.string(item["kind"]) == "image" ? .image(value) : .text(value))
            }
        }
        switch status {
        case "returned":
            step.settlement = .returned(valueJSON: Self.string(fields["value"]))
        case "threw":
            step.settlement = .threw(error: error ?? "Error", stack: Self.string(fields["stack"]))
        default:
            break
        }
        return step
    }

    private static func string(_ value: JSON?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }
}

/// A WasmKit instance of the code-mode module with its imports bound to one host state.
private struct QuickJSVM {
    let store: Store
    let instance: Instance
    let host: QuickJSHostState

    private static let errnoSuccess: UInt32 = 0
    private static let errnoBadFileDescriptor: UInt32 = 8
    private static let errnoInvalidSeek: UInt32 = 70

    init(module: Module, start: ProgramStart, host: QuickJSHostState) throws {
        self.host = host
        let engine = Engine(configuration: EngineConfiguration(fuelMetering: true))
        store = Store(engine: engine)
        store.fuel = Fuel(remaining: start.limits.instructionBudget)
        var imports = Imports()
        Self.defineHost(into: &imports, store: store, host: host)
        Self.defineWASI(into: &imports, store: store, host: host)
        do {
            instance = try module.instantiate(store: store, imports: imports)
            _ = try instance.exports[function: "_initialize"]?.invoke()
        } catch {
            throw ProgramEngineError.engine("The code-mode VM couldn't start: \(error)")
        }
        let status = try Self.translating {
            try instance.exports[function: "cm_init"]!.invoke([
                .i32(UInt32(clamping: start.limits.memoryBytes)),
                .i32(UInt32(clamping: start.limits.stackBytes)),
                .i32(UInt32(truncatingIfNeeded: start.seed >> 32)),
                .i32(UInt32(truncatingIfNeeded: start.seed)),
            ])
        }
        guard case .i32(let code)? = status.first, code == 0 else {
            throw ProgramEngineError.engine("The code-mode VM couldn't initialize (\(status)).")
        }
    }

    /// Calls `cm_run` or `cm_deliver` with `input` and returns the step report it left.
    func call(_ export: String, input: [UInt8]) throws -> [UInt8] {
        guard let function = instance.exports[function: export],
              let alloc = instance.exports[function: "cm_alloc"],
              let free = instance.exports[function: "cm_free"],
              let take = instance.exports[function: "cm_take"],
              let memory = instance.exports[memory: "memory"]
        else { throw ProgramEngineError.engine("The code-mode VM is missing an export.") }
        return try Self.translating {
            let inputPointer = try Self.pointer(alloc.invoke([.i32(UInt32(max(1, input.count)))]))
            try memory.withUnsafeMutableBufferPointer(offset: UInt(inputPointer), count: input.count) { buffer in
                buffer.copyBytes(from: input)
            }
            let result = try function.invoke([.i32(inputPointer), .i32(UInt32(input.count))])
            _ = try free.invoke([.i32(inputPointer)])
            guard case .i32(let rawLength)? = result.first, Int32(bitPattern: rawLength) >= 0 else {
                throw ProgramEngineError.engine("The VM couldn't report its state.")
            }
            let length = Int(rawLength)
            let outputPointer = try Self.pointer(alloc.invoke([.i32(UInt32(max(1, length)))]))
            _ = try take.invoke([.i32(outputPointer)])
            let bytes = try memory.withUnsafeBufferPointer(offset: UInt(outputPointer), count: length) { Array($0) }
            _ = try free.invoke([.i32(outputPointer)])
            return bytes
        }
    }

    private static func pointer(_ values: [Value]) throws -> UInt32 {
        guard case .i32(let pointer)? = values.first, pointer != 0 else { throw ProgramEngineError.limit(.memory) }
        return pointer
    }

    /// Maps WasmKit traps to typed errors: fuel is the instruction budget; anything else is an engine failure.
    private static func translating<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as ProgramEngineError {
            throw error
        } catch {
            let description = String(describing: error)
            if description.contains("fuel") { throw ProgramEngineError.limit(.instructions) }
            if description.contains("call stack exhausted") { throw ProgramEngineError.limit(.memory) }
            throw ProgramEngineError.engine("The code-mode VM trapped: \(description)")
        }
    }

    private static func defineHost(into imports: inout Imports, store: Store, host: QuickJSHostState) {
        imports.define(module: "host", name: "interrupt", Function(store: store, parameters: [], results: [.i32]) { _, _ in
            [.i32(host.shouldInterrupt() ? 1 : 0)]
        })
        imports.define(module: "host", name: "sync", Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, arguments in
            guard case .i32(let pointer) = arguments[0], case .i32(let length) = arguments[1],
                  let memory = caller.instance?.exports[memory: "memory"]
            else { return [.i32(UInt32(bitPattern: -1))] }
            let request = try memory.withUnsafeBufferPointer(offset: UInt(pointer), count: Int(length)) { Array($0) }
            return [.i32(UInt32(bitPattern: host.handleSync(request)))]
        })
        imports.define(module: "host", name: "read", Function(store: store, parameters: [.i32], results: []) { caller, arguments in
            guard case .i32(let pointer) = arguments[0], let memory = caller.instance?.exports[memory: "memory"] else { return [] }
            let reply = host.takeReply()
            try memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: reply.count) { $0.copyBytes(from: reply) }
            return []
        })
    }

    /// The WASI surface QuickJS links against. The clock is virtual; every file descriptor is closed, and writes are
    /// counted and dropped.
    private static func defineWASI(into imports: inout Imports, store: Store, host: QuickJSHostState) {
        let wasi = "wasi_snapshot_preview1"
        imports.define(module: wasi, name: "clock_time_get", Function(store: store, parameters: [.i32, .i64, .i32], results: [.i32]) { caller, arguments in
            guard case .i32(let pointer) = arguments[2], let memory = caller.instance?.exports[memory: "memory"] else {
                return [.i32(errnoBadFileDescriptor)]
            }
            let nanoseconds = host.clockNanoseconds
            try memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 8) { buffer in
                buffer.storeBytes(of: nanoseconds.littleEndian, as: UInt64.self)
            }
            return [.i32(errnoSuccess)]
        })
        imports.define(module: wasi, name: "fd_write", Function(store: store, parameters: [.i32, .i32, .i32, .i32], results: [.i32]) { caller, arguments in
            guard case .i32(let vectors) = arguments[1], case .i32(let count) = arguments[2], case .i32(let written) = arguments[3],
                  let memory = caller.instance?.exports[memory: "memory"]
            else { return [.i32(errnoBadFileDescriptor)] }
            var total: UInt32 = 0
            for index in 0..<count {
                let length = try memory.withUnsafeBufferPointer(offset: UInt(vectors) + UInt(index) * 8 + 4, count: 4) {
                    UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
                }
                total &+= length
            }
            try memory.withUnsafeMutableBufferPointer(offset: UInt(written), count: 4) { $0.storeBytes(of: total.littleEndian, as: UInt32.self) }
            return [.i32(errnoSuccess)]
        })
        imports.define(module: wasi, name: "fd_seek", Function(store: store, parameters: [.i32, .i64, .i32, .i32], results: [.i32]) { _, _ in
            [.i32(errnoInvalidSeek)]
        })
        imports.define(module: wasi, name: "fd_close", Function(store: store, parameters: [.i32], results: [.i32]) { _, _ in
            [.i32(errnoSuccess)]
        })
        imports.define(module: wasi, name: "fd_fdstat_get", Function(store: store, parameters: [.i32, .i32], results: [.i32]) { _, _ in
            [.i32(errnoBadFileDescriptor)]
        })
    }
}
