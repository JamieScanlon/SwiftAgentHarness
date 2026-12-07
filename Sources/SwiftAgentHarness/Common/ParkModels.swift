import EasyJSON
import Foundation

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

/// What an approval park needs to ask again after a restart and to recheck the decision against the same call.
struct ApprovalParkDetail: Codable, Sendable, Equatable {
    /// Where the prompt is shown: the conversation itself, or the root a sub-agent's approvals route to.
    var approvalConversationId: UUID
    var toolName: String
    /// The call's arguments, encoded; the decision is rechecked against them on wake.
    var argumentsJSON: String
    var route: ToolApprovalRoute
    var isElevated: Bool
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
