import EasyJSON
import Foundation
import SwiftAgentKit

/// What a parked call is waiting on. A park needs at least one wake source and always has a deadline.
public enum ParkKind: String, Codable, Sendable, Equatable {
    /// The permission gate parked the call on an approval decision.
    case approval
    /// A tool parked itself on signals, a time, or its children.
    case tool
    /// The run parked itself at a steering boundary because someone paused it.
    case pause
}

/// What an eligible steer does while a run is parked.
public enum ParkInputPolicy: String, Codable, Sendable, Equatable {
    /// The steer waits for the wake, as it would behind a running call.
    case wait
    /// A steer from someone with authority over the call abandons the wait and is delivered.
    case supersede
}

/// Why a parked call woke.
public enum ParkWakeReason: String, Codable, Sendable, Equatable {
    case signal
    case until
    case children
    case deadline
    case superseded
    case cancelled
}

public struct ParkWakeSources: Codable, Sendable, Equatable {
    public var signals: [String]
    public var until: Date?

    public init(signals: [String] = [], until: Date? = nil) {
        self.signals = signals
        self.until = until
    }
}

/// What a parked run waits on, as `run.parked` and the conversation's state show it.
public struct ParkSummary: Codable, Sendable, Equatable {
    public var kind: ParkKind
    /// The parked calls; empty for a pause, which parks no call.
    public var toolCallIds: [String]
    /// The signal keys that wake it.
    public var signals: [String]
    /// When a timer wakes it, if one does.
    public var until: Date?
    /// When the wait ends whatever happens.
    public var deadline: Date

    public init(kind: ParkKind, toolCallIds: [String], signals: [String], until: Date?, deadline: Date) {
        self.kind = kind
        self.toolCallIds = toolCallIds
        self.signals = signals
        self.until = until
        self.deadline = deadline
    }

    init(_ park: ParkRecord) {
        self.init(kind: park.kind, toolCallIds: park.toolCallIds, signals: park.wake.signals, until: park.wake.until, deadline: park.deadline)
    }
}

/// What an approval park needs to ask again after a restart and to recheck the decision against the same call.
struct ApprovalParkDetail: Codable, Sendable, Equatable {
    /// Where the prompt is shown: the conversation itself, or the root a sub-agent's approvals route to.
    var approvalConversationId: UUID
    var toolName: String
    /// The call's arguments, encoded; the decision is rechecked against them on wake.
    var argumentsJSON: String
    var route: ToolApprovalRoute
    var isElevated: Bool
    /// The tool carries the human-only tag, which the call alone doesn't show.
    var isHumanOnly: Bool?
    var placement: ToolCallPlacement?
}

/// A stored wait in the catalog. Written right after the `run_parked` entry; removed when the call wakes or the run
/// ends. Private to the harness and never part of the transcript.
struct ParkRecord: Codable, Sendable, Equatable {
    var runId: UUID
    var toolCallIds: [String]
    var kind: ParkKind
    var wake: ParkWakeSources
    var deadline: Date
    /// What the tool needs when it runs again, encoded. Small; a reference for anything large.
    var checkpointJSON: String?
    var onInput: ParkInputPolicy
    var parkedAt: Date
    var approval: ApprovalParkDetail?
    /// A tool park's call: the tool's name, for its cancel hook.
    var toolName: String?
    /// Who may signal each key, resolved when a signal arrives.
    var signalRules: [String: SignalAuthorizationRule]?
    /// `checkpointJSON`, `elicitationJSON` and the values signalled to the park's keys are encrypted.
    var sealed: Bool?
    /// The question a person answers to wake the call, encoded.
    var elicitationJSON: String?

    /// Whether this is the park stored at `date`. Dates read back from the catalog can differ in the last bits.
    func isParked(at date: Date) -> Bool {
        abs(parkedAt.timeIntervalSince(date)) < 0.001
    }

    /// The key a pause waits on.
    static let resumeSignalKey = "resume"
    /// Stands in for a tool call id in the waiter key of a pause, which parks no call.
    static let pauseWaitKey = "pause"

    static func approvalSignalKey(toolCallID: String) -> String {
        "approval:\(toolCallID)"
    }
}

/// What a pause does when it expires.
public enum PauseExpiryBehavior: String, Codable, Sendable, Equatable {
    case resume
    case cancel
}

/// Bounds on parked runs. Conversation metadata key `parkPolicy` overrides the host's defaults per conversation.
public struct ParkPolicy: Codable, Sendable, Equatable {
    public static let metadataKey = "parkPolicy"
    public static let defaultMaxParkDuration: TimeInterval = 24 * 60 * 60

    /// The deadline of a park that doesn't give its own.
    public var maxParkDuration: TimeInterval
    public var onPauseExpiry: PauseExpiryBehavior

    public init(
        maxParkDuration: TimeInterval = ParkPolicy.defaultMaxParkDuration,
        onPauseExpiry: PauseExpiryBehavior = .cancel
    ) {
        self.maxParkDuration = max(0, maxParkDuration)
        self.onPauseExpiry = onPauseExpiry
    }

    public static func resolve(metadata: JSON?, base: ParkPolicy = ParkPolicy()) -> ParkPolicy {
        var policy = base
        guard case .object(let root)? = metadata, case .object(let fields)? = root[metadataKey] else {
            return policy
        }
        switch fields["maxParkDurationSeconds"] {
        case .integer(let value)?: policy.maxParkDuration = TimeInterval(max(0, value))
        case .double(let value)?: policy.maxParkDuration = max(0, value)
        default: break
        }
        if case .string(let raw)? = fields["onPauseExpiry"], let behavior = PauseExpiryBehavior(rawValue: raw) {
            policy.onPauseExpiry = behavior
        }
        return policy
    }
}

// MARK: - Tool parks

/// Who may signal a key. A rule, not a list: it is evaluated against current state when the signal arrives.
public enum SignalAuthorizationRule: Codable, Sendable, Equatable {
    /// The person the run acts for, or the conversation's owner.
    case approvalAuthority
    /// Whoever may cancel the run: the run chain's opener, or the conversation's owner.
    case cancelAuthority
    /// These principals, each checked again when it signals.
    case principals([String])
    /// A webhook route, authenticated by that route's own verification when the signal arrives.
    case webhookRoute(String)
    /// The harness itself, with what this enrolled device answered over its own connection.
    case device(String)
}

/// Who is delivering a signal.
public enum SignalSender: Sendable, Equatable {
    case submitter(InputSubmitter)
    case webhook(route: String)
    /// The harness, for an enrolled device that answered a call.
    case device(String)
}

/// What a tool returns instead of a result to wait without holding anything. Return it with
/// ``toolResult(toolCallId:)``; the harness parks the call and runs the tool again when it wakes, with the wake in
/// ``ToolParkWake/current``.
public struct ToolPark: Codable, Sendable {
    static let resultMetadataKey = "harness.park"

    /// Keys whose signal wakes the call. Each key wakes one wait; wait again on a new key.
    public var signals: [String]
    /// Wake at this time: a sleep, or the deadline for the signals.
    public var until: Date?
    /// What the tool needs when it runs again. Small; a reference for anything large.
    public var checkpoint: JSON?
    public var onInput: ParkInputPolicy
    /// Who may signal each key. A key with no rule may be signalled by whoever may cancel the run.
    public var signalRules: [String: SignalAuthorizationRule]
    /// Encrypts the checkpoint, the elicitation and the signal's value at rest.
    public var sealed: Bool
    /// The question a person answers to wake the call. The harness shows it where the run's approvals are asked and
    /// clears it when the wait ends. When nobody can be asked the call runs again at once, with
    /// ``ToolParkWake/nobodyToAsk`` set.
    public var elicitation: ElicitationCard?

    public init(
        signals: [String] = [],
        until: Date? = nil,
        checkpoint: JSON? = nil,
        onInput: ParkInputPolicy = .wait,
        signalRules: [String: SignalAuthorizationRule] = [:],
        sealed: Bool = false,
        elicitation: ElicitationCard? = nil
    ) {
        self.sealed = sealed
        self.elicitation = elicitation
        self.signals = signals
        self.until = until
        self.checkpoint = checkpoint
        self.onInput = onInput
        self.signalRules = signalRules
    }

    /// The tool result that carries this park back to the harness.
    public func toolResult(toolCallId: String?) -> ToolResult {
        let encoded = (try? JSONEncoder().encode(self)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
        return ToolResult(
            success: true,
            content: "Parked.",
            metadata: .object([Self.resultMetadataKey: encoded ?? .object([:])]),
            toolCallId: toolCallId
        )
    }

    /// The park a tool result carries, if any.
    public init?(result: ToolResult) {
        guard case .object(let fields) = result.metadata, let value = fields[Self.resultMetadataKey],
              let data = try? JSONEncoder().encode(value),
              let park = try? JSONDecoder().decode(ToolPark.self, from: data)
        else { return nil }
        self = park
    }

    /// A park with nothing that could wake it except its deadline.
    var hasWakeSource: Bool { !signals.isEmpty || until != nil }
}

/// A signal value delivered to a parked call.
public struct ToolParkSignal: Sendable {
    public var key: String
    public var value: JSON
}

/// Why a parked call is running again, and what it left itself. Set while the harness runs the tool again.
public struct ToolParkWake: Sendable {
    public var reason: ParkWakeReason
    public var signal: ToolParkSignal?
    public var checkpoint: JSON?
    /// The park asked a person a question, and this run has nobody who can be asked.
    public var nobodyToAsk = false
    /// The call this wakes. It passed the permission gate before it ran and parked, so it isn't asked about again.
    var toolCallID: String?

    @TaskLocal public static var current: ToolParkWake?
}

/// Runs when a parked call is cancelled, superseded, or its pause expires, so the tool can stop its external work.
/// It may run more than once and must not start new work.
public typealias ToolParkCancelHook = @Sendable (_ toolCallID: String, _ checkpoint: JSON?, _ reason: ParkWakeReason) async -> Void

/// The outcome of delivering a signal.
public enum SignalDeliveryResult: String, Codable, Sendable, Equatable {
    case delivered
    /// The key already holds a value. Final.
    case duplicate
    /// The call ended, was cancelled, or passed its deadline. Final.
    case closed
    case notFound = "not_found"
    case forbidden
}

/// A signal value committed for a run, or a key closed to further signals.
struct StoredSignal: Codable, Sendable, Equatable {
    var runId: UUID
    var key: String
    /// The delivered value, encoded; `nil` for a key that closed before any value arrived.
    var valueJSON: String?
    var at: Date
    /// The request id the value was delivered under, so a retry of that request gets its original answer.
    var requestId: String?
}
