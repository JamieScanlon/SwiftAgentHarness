import EasyJSON
import Foundation

/// Limits on one code-mode execution. Every limit is enforced by the host; hitting one fails the execution with a
/// ``ProgramEngineError/limit(_:)``, never a hang.
struct ProgramLimits: Sendable, Equatable, Codable {
    /// Wall-clock deadline for the whole execution, nested calls included.
    var timeoutMilliseconds: Int = 60_000
    /// JavaScript heap cap inside the VM.
    var memoryBytes: Int = 64 << 20
    var stackBytes: Int = 1 << 20
    /// WebAssembly instructions the VM may execute. Unlike the deadline it is deterministic, so a program that
    /// ran out live runs out at the same point on replay.
    var instructionBudget: UInt64 = 20_000_000_000
    /// Hard cap on `text()` / `console.*` output; past it the execution fails.
    var maxOutputCharacters: Int = 1_000_000
    var maxOutputItems: Int = 1_000
    /// Soft budget for the result the model sees; past it the result spills to a file with a preview.
    var maxOutputTokens: Int = 10_000
    var maxInFlightCalls: Int = 16
    var maxQueuedCalls: Int = 64
    var maxNestedCalls: Int = 50

    static let optionsPrefix = "// @options:"

    /// The limits after the program's first-line options comment, which may tighten the deadline and the output
    /// budget but never loosen them.
    func tightened(bySource source: String) -> ProgramLimits {
        guard let firstLine = source.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first,
              firstLine.trimmingCharacters(in: .whitespaces).hasPrefix(Self.optionsPrefix)
        else { return self }
        let raw = firstLine.trimmingCharacters(in: .whitespaces).dropFirst(Self.optionsPrefix.count)
        guard let options = try? JSONDecoder().decode(JSON.self, from: Data(raw.utf8)), case .object(let fields) = options else {
            return self
        }
        var limits = self
        if let timeout = Self.positiveInteger(fields["timeout_ms"]) {
            limits.timeoutMilliseconds = min(limits.timeoutMilliseconds, timeout)
        }
        if let tokens = Self.positiveInteger(fields["max_output_tokens"]) {
            limits.maxOutputTokens = min(limits.maxOutputTokens, tokens)
        }
        return limits
    }

    private static func positiveInteger(_ value: JSON?) -> Int? {
        switch value {
        case .integer(let number)? where number > 0: return number
        case .double(let number)? where number >= 1 && number < Double(Int.max): return Int(number)
        default: return nil
        }
    }
}

/// What a fresh VM starts from. With the same start, tools and results delivered in the same order, a program makes
/// the same calls and produces the same output.
struct ProgramStart: Sendable, Equatable, Codable {
    var source: String
    var seed: UInt64
    var startedAt: Date
    var limits: ProgramLimits
}

/// A `tools.<name>(args)` call the program issued. `id` counts up from 1 in issue order.
struct ProgramCall: Sendable, Equatable {
    let id: Int
    let tool: String
    /// The arguments exactly as the VM serialized them.
    let argumentsJSON: String

    var arguments: JSON {
        (try? JSONDecoder().decode(JSON.self, from: Data(argumentsJSON.utf8))) ?? .object([:])
    }
}

enum ProgramOutputItem: Sendable, Equatable, Codable {
    case text(String)
    /// A base64 `data:image/...` URL.
    case image(String)
}

enum ProgramSettlement: Sendable, Equatable {
    /// The program returned; `valueJSON` is nil for `undefined`.
    case returned(valueJSON: String?)
    /// An uncaught error, with the VM's stack when it has one.
    case threw(error: String, stack: String?)
}

/// What the VM did since the host last ran it: calls issued, output produced, and whether the program settled.
struct ProgramStep: Sendable, Equatable {
    var issued: [ProgramCall] = []
    var output: [ProgramOutputItem] = []
    var settlement: ProgramSettlement?
}

/// How a nested call ended, as the program sees it.
enum ProgramCallOutcome: Sendable, Equatable, Codable {
    /// The promise resolves with this JSON value.
    case value(json: String)
    /// The promise rejects with an `Error` carrying this message.
    case error(String)
}

struct ProgramDelivery: Sendable, Equatable {
    let callID: Int
    /// The virtual clock `Date.now()` reads from this delivery on.
    let clock: Date
    let outcome: ProgramCallOutcome
}

enum ProgramLimit: String, Sendable, Equatable, Codable {
    case deadline
    case instructions
    case memory
    case output
    case queuedCalls = "queued_calls"
    case nestedCalls = "nested_calls"
}

enum ProgramEngineError: Error, Sendable, Equatable {
    case limit(ProgramLimit)
    case aborted
    /// The VM couldn't start or broke; not the program's fault.
    case engine(String)
}

/// Answers a program's synchronous requests: `listTools`, `searchTools`, `describeTool`, `store` and `load`.
protocol ProgramHostServices: Sendable {
    /// The JSON text of the value to resolve with (nil for `null`), or a message to reject with.
    func respond(to request: JSON) -> Result<String?, ProgramServiceError>
}

struct ProgramServiceError: Error, Sendable, Equatable {
    let message: String
}

/// A JavaScript engine that runs one program per session in a capability-only VM.
protocol ProgramEngine: Sendable {
    /// Identifies the engine build and program API. Replay refuses a journal written under a different one.
    var fingerprint: String { get }
    func open(_ start: ProgramStart, services: any ProgramHostServices) async throws -> any ProgramSession
}

/// One program in one fresh VM. Run it once, then deliver results one at a time.
protocol ProgramSession: Sendable {
    func run() async throws -> ProgramStep
    func deliver(_ delivery: ProgramDelivery) async throws -> ProgramStep
    /// Stops the VM at its next interrupt poll. Safe from any thread.
    func abort()
}
