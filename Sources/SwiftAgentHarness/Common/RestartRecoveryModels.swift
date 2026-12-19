import EasyJSON
import Foundation

/// The grant a request arrived under. A handle, never a secret.
public struct InputAuthSource: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, Equatable, Hashable {
        case session
        case apiKey = "api-key"
        case channelBinding = "channel-binding"
        case trigger
        case delegation
        case embedded
    }

    public var kind: Kind
    /// API key id, account id, channel binding id, trigger id; for a delegation, the parent conversation id.
    public var ref: String

    public init(kind: Kind, ref: String) {
        self.kind = kind
        self.ref = ref
    }

    public static let embeddedHost = InputAuthSource(kind: .embedded, ref: "host")
}

/// Whose authority an input carries, captured when it is admitted and checked again before the harness acts on it
/// with nobody present (a restart continuation, a delayed followup, a wake).
public struct RequesterCapture: Codable, Sendable, Equatable {
    public var principal: String
    /// The trust level the input carried, as the persisted raw trust string. Rank is derived from it plus the verdict.
    public var trustLevel: String?
    /// `interactive`, `channel:<kind>`, `trigger:<source>`, `delegate`, or `embedded`.
    public var originSurface: String
    public var authSource: InputAuthSource
    /// The tool-policy sender verdict at admission. Never copied forward: it is resolved again at resume.
    public var ownerVerdict: Bool?
    /// The admission origin class, kept so a re-checked capture keeps its steering and listing class.
    public var origin: InputOrigin
    /// The automation whose run this is: set for the run its trigger opened and for the sub-agent runs it spawns.
    /// Standing grants key on it, so only the harness writes it.
    public var automation: AutomationReference?

    public init(
        principal: String,
        trustLevel: String?,
        originSurface: String,
        authSource: InputAuthSource,
        ownerVerdict: Bool?,
        origin: InputOrigin,
        automation: AutomationReference? = nil
    ) {
        self.principal = principal
        self.trustLevel = trustLevel
        self.originSurface = originSurface
        self.authSource = authSource
        self.ownerVerdict = ownerVerdict
        self.origin = origin
        self.automation = automation
    }

    /// Captures a submitter. A submitter that names no grant is the embedded host's own caller.
    public init(submitter: InputSubmitter, originSurface: String? = nil) {
        self.init(
            principal: submitter.principal,
            trustLevel: submitter.inputTrustRaw,
            originSurface: Self.originSurface(origin: submitter.origin, surface: originSurface, authSource: submitter.authSource),
            authSource: submitter.authSource ?? .embeddedHost,
            ownerVerdict: submitter.senderIsOwner,
            origin: submitter.origin,
            automation: submitter.automation
        )
    }

    /// The capture as a submitter, with `ownerVerdict` replaced by a re-resolved one when given.
    public func submitter(ownerVerdict resolved: Bool?? = .none) -> InputSubmitter {
        let verdict: Bool? = switch resolved {
        case .none: ownerVerdict
        case .some(let value): value
        }
        return InputSubmitter(
            principal: principal,
            inputTrustRaw: trustLevel,
            senderIsOwner: verdict,
            origin: origin,
            authSource: authSource,
            automation: automation
        )
    }

    /// Whether this chain belongs to a trigger: its fire is retried by the trigger, never continued as a resume.
    public var isTriggerChain: Bool {
        origin == .trigger || authSource.kind == .trigger
    }

    public var isDelegation: Bool {
        authSource.kind == .delegation
    }

    private static func originSurface(origin: InputOrigin, surface: String?, authSource: InputAuthSource?) -> String {
        if authSource?.kind == .delegation { return "delegate" }
        switch origin {
        case .trigger:
            return "trigger:\(surface?.nilIfBlank ?? "unknown")"
        case .channel:
            return "channel:\(surface?.nilIfBlank ?? "unknown")"
        case .interactive:
            return authSource?.kind == .embedded || authSource == nil ? "embedded" : "interactive"
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// How a run was opened.
public enum InFlightRunOpening: String, Codable, Sendable, Equatable {
    case input
    case `continue`
}

/// Why a `continue` opened a run.
public enum RunContinueCause: String, Codable, Sendable, Equatable {
    /// A caller sent it.
    case request
    /// Restart recovery sent it.
    case restart
}

/// The open run's private recovery state on the conversation's catalog record. Never in `rawEvents`.
public struct InFlightRunRecord: Codable, Sendable, Equatable {
    public struct Shutdown: Codable, Sendable, Equatable {
        public var at: Date
        public init(at: Date) { self.at = at }
    }

    /// A cancel that was accepted but had not yet closed the run. Startup finishes it rather than resuming the work.
    public struct Cancelling: Codable, Sendable, Equatable {
        public var at: Date
        public var by: String?
        public init(at: Date, by: String?) {
            self.at = at
            self.by = by
        }
    }

    public var runId: UUID
    /// The queue entry (or direct-start input) that opened it. Recovery checks it against `rawEvents`.
    public var inputId: UUID?
    /// The process lifetime that opened, last resumed, or last woke the run.
    public var processEpoch: String
    /// `nil` for a run opened by a path that recorded no capture; restart recovery refuses those.
    public var requester: RequesterCapture?
    public var openedBy: InFlightRunOpening
    public var continueCause: RunContinueCause?
    public var continuesRunId: UUID?
    /// The operator token in force when the run opened.
    public var resumeScope: String?
    /// Set by a graceful shutdown; informational. Whether the lifetime closed decides crash vs graceful.
    public var shutdown: Shutdown?
    public var openedAt: Date
    /// While restart recovery is deferred because the requester's authority could not be checked.
    public var deferral: RecoveryDeferral?
    /// Run options the run opened with, which a restart continuation inherits.
    public var runOptions: PendingInputRunOptions?
    /// Provenance a restart continuation runs under.
    public var turnProvenance: PendingInputTurnProvenance?
    public var cancelling: Cancelling?
    /// A pause accepted for the run; it parks at its next steering boundary.
    public var pauseRequested: PauseRequest?
    /// Pauses and resumes accepted under a request id, kept while the run is in flight so a retry gets the same answer.
    public var controlRequests: [RunControlRequestRecord]?
    /// The code-mode executor didn't start when the run did, so the run uses the direct tool catalog to its end.
    public var usesDirectCatalog: Bool?

    public init(
        runId: UUID,
        inputId: UUID? = nil,
        processEpoch: String,
        requester: RequesterCapture?,
        openedBy: InFlightRunOpening,
        continueCause: RunContinueCause? = nil,
        continuesRunId: UUID? = nil,
        resumeScope: String? = nil,
        shutdown: Shutdown? = nil,
        openedAt: Date = Date(),
        deferral: RecoveryDeferral? = nil,
        runOptions: PendingInputRunOptions? = nil,
        turnProvenance: PendingInputTurnProvenance? = nil,
        cancelling: Cancelling? = nil,
        pauseRequested: PauseRequest? = nil,
        controlRequests: [RunControlRequestRecord]? = nil
    ) {
        self.runId = runId
        self.inputId = inputId
        self.processEpoch = processEpoch
        self.requester = requester
        self.openedBy = openedBy
        self.continueCause = continueCause
        self.continuesRunId = continuesRunId
        self.resumeScope = resumeScope
        self.shutdown = shutdown
        self.openedAt = openedAt
        self.deferral = deferral
        self.runOptions = runOptions
        self.turnProvenance = turnProvenance
        self.cancelling = cancelling
        self.pauseRequested = pauseRequested
        self.controlRequests = controlRequests
    }

    /// The pause or resume `principal` sent under `requestId`, if any.
    func controlRequest(_ requestId: String, principal: String?) -> RunControlRequestRecord? {
        controlRequests?.first { $0.requestId == requestId && $0.principal == principal }
    }
}

/// A pause or resume accepted under a request id.
public struct RunControlRequestRecord: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, Equatable {
        case pause
        case resume
    }

    public var action: Action
    public var requestId: String
    /// The principal that sent it; request ids are scoped to their sender.
    public var principal: String?

    public init(action: Action, requestId: String, principal: String?) {
        self.action = action
        self.requestId = requestId
        self.principal = principal
    }
}

/// `pauseRun` accepted: the run parks at its next steering boundary, until a resume or `until`.
public struct PauseRequest: Codable, Sendable, Equatable {
    public var at: Date
    public var until: Date?
    /// The principal that asked.
    public var by: String?

    public init(at: Date, until: Date? = nil, by: String? = nil) {
        self.at = at
        self.until = until
        self.by = by
    }
}

/// A restart recovery waiting for the requester's authority service to answer.
public struct RecoveryDeferral: Codable, Sendable, Equatable {
    public var reason: String
    public var since: Date
    public var nextAttemptAt: Date
    public var attempts: Int

    public init(reason: String, since: Date, nextAttemptAt: Date, attempts: Int) {
        self.reason = reason
        self.since = since
        self.nextAttemptAt = nextAttemptAt
        self.attempts = attempts
    }
}

/// Restart recovery of the conversation's in-flight run while it waits, as the conversation's state shows it.
public struct ConversationRecoveryState: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        /// The requester's authority couldn't be checked yet; recovery tries again at `nextAttemptAt`.
        case deferred
    }

    public var status: Status
    public var reason: String
    public var nextAttemptAt: Date

    public init(status: Status, reason: String, nextAttemptAt: Date) {
        self.status = status
        self.reason = reason
        self.nextAttemptAt = nextAttemptAt
    }

    init(_ deferral: RecoveryDeferral) {
        self.init(status: .deferred, reason: deferral.reason, nextAttemptAt: deferral.nextAttemptAt)
    }
}

/// The in-flight run's durable waits: a recovery that is waiting, and the parks it holds.
public struct RunControlSnapshot: Sendable, Equatable {
    public var recovery: ConversationRecoveryState?
    public var parks: [ParkSummary]
    /// The run the durable record names as in flight, which startup may not have re-armed yet.
    public var runID: UUID?

    public init(recovery: ConversationRecoveryState? = nil, parks: [ParkSummary] = [], runID: UUID? = nil) {
        self.runID = runID
        self.recovery = recovery
        self.parks = parks
    }

    public static let empty = RunControlSnapshot()
}

/// What restart recovery did with an interrupted run.
public enum RunRecoveryAction: String, Codable, Sendable, Equatable, CaseIterable {
    case continued
    case refused
    case manual
    case triggerPolicy = "trigger-policy"
    case scopeChanged = "scope-changed"
    case restartLimit = "restart-limit"
}

/// Why a process lifetime ended while a run was in flight.
public enum RunInterruptionCause: String, Codable, Sendable, Equatable {
    case crash
    case shutdown
}

/// `Run.recovery`: what restart recovery did, or that it is deferred.
public struct ConversationRunRecovery: Codable, Sendable, Equatable {
    public var action: RunRecoveryAction?
    /// `deferred` while the requester's authority could not be checked yet; absent once decided.
    public var status: String?
    public var reason: String?
    public var continuedRunId: UUID?
    public var nextAttemptAt: Date?

    public init(
        action: RunRecoveryAction? = nil,
        status: String? = nil,
        reason: String? = nil,
        continuedRunId: UUID? = nil,
        nextAttemptAt: Date? = nil
    ) {
        self.action = action
        self.status = status
        self.reason = reason
        self.continuedRunId = continuedRunId
        self.nextAttemptAt = nextAttemptAt
    }

    public static func deferred(_ deferral: RecoveryDeferral) -> ConversationRunRecovery {
        ConversationRunRecovery(status: "deferred", reason: deferral.reason, nextAttemptAt: deferral.nextAttemptAt)
    }
}

/// Per-conversation restart recovery policy, read from conversation metadata key `restartRecovery` over the host's
/// defaults.
public struct RestartRecoveryPolicy: Codable, Sendable, Equatable {
    public static let metadataKey = "restartRecovery"
    public static let defaultRestartLimit = 5
    public static let defaultAuthorityRetryWindow: TimeInterval = 10 * 60

    public var autoContinue: Bool
    public var restartLimit: Int
    public var authorityRetryWindow: TimeInterval
    /// The operator token in force. A run or queue entry stored under a different token is not resumed.
    public var resumeScope: String?

    public init(
        autoContinue: Bool = true,
        restartLimit: Int = RestartRecoveryPolicy.defaultRestartLimit,
        authorityRetryWindow: TimeInterval = RestartRecoveryPolicy.defaultAuthorityRetryWindow,
        resumeScope: String? = nil
    ) {
        self.autoContinue = autoContinue
        self.restartLimit = max(1, restartLimit)
        self.authorityRetryWindow = max(0, authorityRetryWindow)
        self.resumeScope = resumeScope
    }

    /// Conversation metadata overrides `base` field by field. The resume scope is the host's alone.
    public static func resolve(metadata: JSON?, base: RestartRecoveryPolicy = RestartRecoveryPolicy()) -> RestartRecoveryPolicy {
        var policy = base
        guard case .object(let root)? = metadata, case .object(let fields)? = root[metadataKey] else {
            return policy
        }
        if case .boolean(let value)? = fields["autoContinue"] {
            policy.autoContinue = value
        }
        switch fields["restartLimit"] {
        case .integer(let value)?: policy.restartLimit = max(1, value)
        case .double(let value)?: policy.restartLimit = max(1, Int(value))
        default: break
        }
        switch fields["authorityRetryWindowSeconds"] {
        case .integer(let value)?: policy.authorityRetryWindow = TimeInterval(max(0, value))
        case .double(let value)?: policy.authorityRetryWindow = max(0, value)
        default: break
        }
        return policy
    }
}

/// The answer to "does this captured authority still hold?".
public enum RequesterAuthorityVerdict: Sendable, Equatable {
    /// Continue, acting under `ownerVerdict` as resolved now (`nil` is a definite "no owner claim").
    case holds(ownerVerdict: Bool?)
    /// A definite no.
    case revoked(reason: String)
    /// The identity service or directory did not answer. Defer, and refuse only when the window runs out.
    case unavailable(reason: String)
}
