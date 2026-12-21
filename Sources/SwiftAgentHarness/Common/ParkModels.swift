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

/// What a parked run waits on, as `run.parked` and the conversation's state show it. Times are Unix milliseconds on
/// the wire.
public struct ParkSummary: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable, CaseIterable {
        /// A tool waits on its own signals or a time.
        case tool
        /// The permission gate waits for a decision.
        case approval
        /// Someone paused the run.
        case pause
        /// A call waits for the child runs it started.
        case children
        /// A call waits for an enrolled device's answer.
        case device
    }

    public var kind: Kind
    /// The parked calls; empty for a pause, which parks no call.
    public var toolCallIds: [String]
    /// The signal keys that wake it.
    public var signals: [String]
    /// When a timer wakes it, if one does.
    public var until: Date?
    /// When the wait ends whatever happens.
    public var deadline: Date
    /// The call's nested calls that wait, one entry each. Whichever wakes first wakes a program.
    public var nested: [Nested]?

    /// One waiting call of a program, or of a tool that calls tools.
    public struct Nested: Codable, Sendable, Equatable {
        public var toolCallId: String
        public var tool: String
        public var kind: Kind
        public var signals: [String]
        public var until: Date?
        public var deadline: Date

        init?(_ park: ParkRecord) {
            guard let nestedCallID = park.nestedCallID else { return nil }
            let own = ParkSummary(park)
            toolCallId = nestedCallID
            tool = park.toolName ?? park.approval?.toolName ?? ""
            kind = own.kind
            signals = own.signals
            until = own.until
            deadline = own.deadline
        }

        private enum CodingKeys: String, CodingKey {
            case toolCallId, tool, kind, signals, until, deadline
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            toolCallId = try container.decode(String.self, forKey: .toolCallId)
            tool = try container.decode(String.self, forKey: .tool)
            kind = try container.decode(Kind.self, forKey: .kind)
            signals = try container.decode([String].self, forKey: .signals)
            until = try container.decodeIfPresent(Double.self, forKey: .until).map(Date.init(unixMilliseconds:))
            deadline = Date(unixMilliseconds: try container.decode(Double.self, forKey: .deadline))
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(toolCallId, forKey: .toolCallId)
            try container.encode(tool, forKey: .tool)
            try container.encode(kind, forKey: .kind)
            try container.encode(signals, forKey: .signals)
            try container.encodeIfPresent(until?.unixMilliseconds, forKey: .until)
            try container.encode(deadline.unixMilliseconds, forKey: .deadline)
        }
    }

    public init(
        kind: Kind, toolCallIds: [String], signals: [String], until: Date?, deadline: Date, nested: [Nested]? = nil
    ) {
        self.nested = nested
        self.kind = kind
        self.toolCallIds = toolCallIds
        self.signals = signals
        self.until = until
        self.deadline = deadline
    }

    init(_ park: ParkRecord) {
        let kind: Kind = switch park.kind {
        case .approval: .approval
        case .pause: .pause
        case .tool: park.wake.signals.contains { $0.hasPrefix(DeviceCalls.signalPrefix) } ? .device : .tool
        }
        self.init(kind: kind, toolCallIds: park.toolCallIds, signals: park.wake.signals, until: park.wake.until, deadline: park.deadline)
    }

    /// One summary per parked call: the waits nested in a call read as one park that ends at the earliest deadline.
    static func summaries(of parks: [ParkRecord]) -> [ParkSummary] {
        var summaries: [ParkSummary] = []
        var outerCalls: Set<[String]> = []
        for park in parks {
            guard park.nestedCallID != nil else {
                summaries.append(ParkSummary(park))
                continue
            }
            guard outerCalls.insert(park.toolCallIds).inserted else { continue }
            let nested = parks.filter { $0.nestedCallID != nil && $0.toolCallIds == park.toolCallIds }.compactMap(Nested.init)
            summaries.append(ParkSummary(
                kind: nested.contains { $0.kind == .approval } ? .approval : nested[0].kind,
                toolCallIds: park.toolCallIds,
                signals: nested.flatMap(\.signals),
                until: nested.compactMap(\.until).min(),
                deadline: nested.map(\.deadline).min() ?? park.deadline,
                nested: nested
            ))
        }
        return summaries
    }

    private enum CodingKeys: String, CodingKey {
        case kind, toolCallIds, signals, until, deadline, nested
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kind: try container.decode(Kind.self, forKey: .kind),
            toolCallIds: try container.decode([String].self, forKey: .toolCallIds),
            signals: try container.decode([String].self, forKey: .signals),
            until: try container.decodeIfPresent(Double.self, forKey: .until).map(Date.init(unixMilliseconds:)),
            deadline: Date(unixMilliseconds: try container.decode(Double.self, forKey: .deadline)),
            nested: try container.decodeIfPresent([Nested].self, forKey: .nested)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(nested, forKey: .nested)
        try container.encode(toolCallIds, forKey: .toolCallIds)
        try container.encode(signals, forKey: .signals)
        try container.encodeIfPresent(until?.unixMilliseconds, forKey: .until)
        try container.encode(deadline.unixMilliseconds, forKey: .deadline)
    }
}

extension Date {
    init(unixMilliseconds: Double) {
        self.init(timeIntervalSince1970: unixMilliseconds / 1000)
    }

    var unixMilliseconds: Int64 {
        Int64((timeIntervalSince1970 * 1000).rounded())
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
    /// For a wait inside a program or a tool that calls tools: the nested call that waits. `toolCallIds` is then the
    /// outer call, which is parked on every record that names it.
    var nestedCallID: String?
    /// Who made the nested call. `nil` means a program, which a wake resumes from its journal; a tool is called again
    /// from the start.
    var nestedCaller: NestedToolCallerKind?
    var kind: ParkKind
    var wake: ParkWakeSources
    var deadline: Date
    /// `deadline` is the longest park allowed rather than one the call gave. `nil` on a park stored before this was
    /// recorded.
    var deadlineIsCap: Bool?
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

    /// The call this record's wait belongs to, which is how its wakes name it.
    var waitID: String? { nestedCallID ?? toolCallIds.first }

    /// The waiting call of a program.
    var programCallID: String? { nestedCaller == .tool ? nil : nestedCallID }

    /// Whether `callID` is the waiting call, or the call it waits in.
    func covers(_ callID: String) -> Bool {
        nestedCallID == callID || toolCallIds.contains(callID)
    }

    /// When the wait ends under `policy`. A deadline that came from the longest park allowed follows the limit in
    /// force now; one the call gave is kept.
    func deadline(under policy: ParkPolicy) -> Date {
        let cap = parkedAt.addingTimeInterval(policy.maxParkDuration)
        switch deadlineIsCap {
        case true?: return cap
        case false?: return deadline
        case nil: return kind == .tool && wake.until != nil ? deadline : min(deadline, cap)
        }
    }

    /// Whether this is the park stored at `date`. Dates read back from the catalog can differ in the last bits.
    func isParked(at date: Date) -> Bool {
        abs(parkedAt.timeIntervalSince(date)) < 0.001
    }

    /// The key a pause waits on.
    static let resumeSignalKey = "resume"
    /// Stands in for a tool call id in the waiter key of a pause, which parks no call.
    static let pauseWaitKey = "pause"

    static let approvalSignalPrefix = "approval:"

    /// A nested call's id names its outer call too, so its key is `approval:<outer call>:<nested call>`.
    static func approvalSignalKey(toolCallID: String, outerCallID: String? = nil) -> String {
        guard let outerCallID, toolCallID.hasPrefix(outerCallID + ".") else { return approvalSignalPrefix + toolCallID }
        return approvalSignalPrefix + outerCallID + ":" + toolCallID.dropFirst(outerCallID.count + 1)
    }
}

/// What a pause that reaches its deadline does. A timed pause resumes at its `until` either way.
public enum PauseExpiryBehavior: String, Codable, Sendable, Equatable {
    case resume
    case cancel
}

/// Bounds on parked runs. Conversation metadata key `parkPolicy` overrides the host's defaults per conversation.
public struct ParkPolicy: Codable, Sendable, Equatable {
    public static let metadataKey = "parkPolicy"
    public static let defaultMaxParkDuration: TimeInterval = 24 * 60 * 60

    /// The deadline of a park that doesn't give its own, and the furthest ahead a pause may be timed.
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
public enum SignalSender: Codable, Sendable, Equatable {
    case submitter(InputSubmitter)
    case webhook(route: String)
    /// The harness, for an enrolled device that answered a call.
    case device(String)
}

extension SignalSender {
    /// The same sender, however its grant or verdict has changed since.
    func isSame(as other: SignalSender) -> Bool {
        if case .submitter(let own) = self, case .submitter(let others) = other { return own.principal == others.principal }
        return self == other
    }

    /// The person behind it; `nil` for a webhook or a device.
    var person: ParkWaker? {
        if case .submitter(let submitter) = self { ParkWaker(submitter) } else { nil }
    }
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
    /// Set when the wait is for someone's decision about a program's nested call, not a tool's own.
    var approval: ApprovalWaitDetail?
    /// The wait is for another card to be answered first, so there is nothing to store yet.
    var isQueued: Bool?
    /// A program's park: the nested calls it waits for.
    var nested: [NestedToolPark]?

    init(nested: [NestedToolPark]) {
        self.init()
        self.nested = nested
    }

    init(approval: ApprovalWaitDetail) {
        self.init(until: approval.until)
        self.approval = approval
    }

    static var queued: ToolPark {
        var park = ToolPark()
        park.isQueued = true
        return park
    }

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

/// An approval wait of a program's nested call, to be stored once the program can't go on without it.
struct ApprovalWaitDetail: Codable, Sendable {
    var detail: ApprovalParkDetail
    var until: Date?
    var timeoutBehavior: ToolPolicyConfiguration.ApprovalTimeoutBehavior
    var approvalID: String?
}

/// A nested call its program waits for.
struct NestedToolPark: Codable, Sendable {
    var nestedCallID: String
    var toolName: String
    /// `nil` when the wait is stored already.
    var park: ToolPark?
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
    /// The person who sent it; `nil` for a webhook or a device.
    var sentBy: ParkWaker?
    /// Set while no call has waited on the key yet: who sent the value, to be checked against the key's rule once a
    /// call declares one. Several senders can have a value waiting, since nobody knows yet whose counts.
    var earlySender: SignalSender?

    /// Whether this settles the key: a value a wait may use, or the key's closing.
    var isSettled: Bool { earlySender == nil }
}

/// The person whose answer, signal or message ended a wait.
struct ParkWaker: Codable, Sendable, Equatable {
    var principal: String
    /// Whether they own the conversation; `nil` when the host couldn't tell.
    var ownsConversation: Bool?

    init(_ submitter: InputSubmitter) {
        principal = submitter.principal
        ownsConversation = submitter.senderIsOwner
    }

    init(_ decider: ApprovalDeciderIdentity) {
        principal = decider.principal.inputPrincipal
    }

    /// Whether this is the person a conversation's news goes to. Where nobody is known to own it, that is the person at
    /// the host and whoever opened the run.
    func isOwner(accountID: UUID?, opener: RequesterCapture?) -> Bool {
        if principal == InputSubmitter.ownerPrincipal(accountID: accountID) { return true }
        if let ownsConversation { return ownsConversation }
        if principal == InputSubmitter.localPrincipal { return true }
        guard accountID == nil, let opener, !opener.isDelegation, opener.ownerVerdict == nil else { return false }
        return principal == opener.principal
    }
}
