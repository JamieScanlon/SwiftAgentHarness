import EasyJSON
import Foundation

/// How input that arrives while a run is in flight is admitted.
public enum InputDelivery: String, Codable, Sendable, CaseIterable, Equatable {
    /// Deliver into the live run at its next steering boundary.
    case steer
    /// Queue; open a new run after the live one ends.
    case followup
    /// Refuse with `409 RunInProgress`; nothing is queued.
    case reject
}

/// What an `appendInput` request carries.
public enum InputKind: String, Codable, Sendable, Equatable {
    case message
    /// Content-less resume of the conversation's latest failed, cancelled, or bounded run.
    case `continue`
}

/// How a persisted `InputMessage` entered `rawEvents` (`metadata.admission`).
public enum InputAdmissionKind: String, Codable, Sendable, Equatable {
    /// Opened a run when it arrived.
    case start
    /// Delivered into a live run at a steering boundary.
    case steer
    /// Opened a run after waiting in the pending queue.
    case followup
}

/// The surface class an input came from. It decides the default delivery and whether the input may steer.
public enum InputOrigin: String, Codable, Sendable, Equatable {
    /// One person at a composer.
    case interactive
    /// A multi-party channel surface.
    case channel
    /// A cron fire, webhook, or other trigger. Never steers.
    case trigger
}

extension InputOrigin {
    /// Origin of a trigger-dispatched message: a channel arrival names its channel (or `channel`); every other
    /// trigger source (cron, webhook, file event, API) is trigger-class and never steers.
    public static func forTriggerDispatch(originSurface: String?) -> InputOrigin {
        guard let originSurface, let source = TriggerSource(rawValue: originSurface) else {
            return .channel
        }
        return source == .channel ? .channel : .trigger
    }
}

/// Steering trust order: `owner > user > channel-trusted > channel-untrusted`.
///
/// Trigger-class input has no rank because it never steers.
public enum InputTrustRank: Int, Codable, Sendable, Comparable, Equatable {
    case channelUntrusted = 0
    case channelTrusted = 1
    case user = 2
    case owner = 3

    public static func < (lhs: InputTrustRank, rhs: InputTrustRank) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Resolves the rank for an input, or `nil` for trigger-class input.
    ///
    /// An affirmative ownership verdict (`senderIsOwner == true`) ranks as `owner`. Otherwise the trust level decides:
    /// no level is a direct API caller (`user`), deferred input is trigger-class, and unrecognized values rank lowest.
    public static func resolve(inputTrustRaw: String?, senderIsOwner: Bool?, origin: InputOrigin) -> InputTrustRank? {
        let trust = TrustLevel.decoding(stored: inputTrustRaw)
        if origin == .trigger || trust == .userDeferred { return nil }
        if senderIsOwner == true { return .owner }
        return switch trust {
        case nil, .userDirect, .system: .user
        case .knownParty: .channelTrusted
        case .userDeferred, .unknownParty: .channelUntrusted
        }
    }
}

/// Per-conversation admission policy, read from conversation metadata key `inputQueuePolicy`.
public struct InputQueuePolicy: Codable, Sendable, Equatable {
    public enum SteerFallback: String, Codable, Sendable, Equatable {
        case followup
        case reject
    }

    public enum Drain: String, Codable, Sendable, Equatable {
        case all
        case oneAtATime = "one-at-a-time"
    }

    public static let metadataKey = "inputQueuePolicy"
    public static let defaultMaxPending = 20

    /// Mode used when a request names none. `nil` resolves by surface: `steer` interactive, `followup` channel.
    public var defaultDelivery: InputDelivery?
    public var steerFallback: SteerFallback
    public var collaborativeSteering: Bool
    public var maxPending: Int
    public var steerDrain: Drain
    public var followupDrain: Drain

    public init(
        defaultDelivery: InputDelivery? = nil,
        steerFallback: SteerFallback = .followup,
        collaborativeSteering: Bool = false,
        maxPending: Int = InputQueuePolicy.defaultMaxPending,
        steerDrain: Drain = .all,
        followupDrain: Drain = .oneAtATime
    ) {
        self.defaultDelivery = defaultDelivery
        self.steerFallback = steerFallback
        self.collaborativeSteering = collaborativeSteering
        self.maxPending = max(1, maxPending)
        self.steerDrain = steerDrain
        self.followupDrain = followupDrain
    }

    public func effectiveDefaultDelivery(isChannelConversation: Bool) -> InputDelivery {
        defaultDelivery ?? (isChannelConversation ? .followup : .steer)
    }

    /// Reads the policy from conversation metadata. Missing or malformed fields keep their defaults.
    public static func resolve(metadata: JSON?) -> InputQueuePolicy {
        var policy = InputQueuePolicy()
        guard case .object(let root)? = metadata, case .object(let fields)? = root[metadataKey] else {
            return policy
        }
        if case .string(let raw)? = fields["defaultDelivery"], let delivery = InputDelivery(rawValue: raw) {
            policy.defaultDelivery = delivery
        }
        if case .string(let raw)? = fields["steerFallback"], let fallback = SteerFallback(rawValue: raw) {
            policy.steerFallback = fallback
        }
        if case .boolean(let value)? = fields["collaborativeSteering"] {
            policy.collaborativeSteering = value
        }
        switch fields["maxPending"] {
        case .integer(let value)?:
            policy.maxPending = max(1, value)
        case .double(let value)?:
            policy.maxPending = max(1, Int(value))
        default:
            break
        }
        if case .string(let raw)? = fields["steerDrain"], let drain = Drain(rawValue: raw) {
            policy.steerDrain = drain
        }
        if case .string(let raw)? = fields["followupDrain"], let drain = Drain(rawValue: raw) {
            policy.followupDrain = drain
        }
        return policy
    }
}

/// A blob-store reference for an attachment written at admission.
public struct PendingInputAttachment: Codable, Sendable, Equatable {
    public var blobId: String
    public var name: String
    public var mimeType: String?

    public init(blobId: String, name: String, mimeType: String? = nil) {
        self.blobId = blobId
        self.name = name
        self.mimeType = mimeType
    }
}

/// Input content as settled at admission.
public struct PendingInputContent: Codable, Sendable, Equatable {
    public var text: String
    public var attachments: [PendingInputAttachment]

    public init(text: String, attachments: [PendingInputAttachment] = []) {
        self.text = text
        self.attachments = attachments
    }
}

/// Per-run overrides a followup carries to its own run. A steer never carries any.
public struct PendingInputRunOptions: Codable, Sendable, Equatable {
    public var modelSlug: String?
    public var maxIterations: Int?
    public var toolWhitelist: [String]?

    public init(modelSlug: String? = nil, maxIterations: Int? = nil, toolWhitelist: [String]? = nil) {
        self.modelSlug = modelSlug
        self.maxIterations = maxIterations
        self.toolWhitelist = toolWhitelist
    }

    public var isEmpty: Bool {
        modelSlug == nil && maxIterations == nil && toolWhitelist == nil
    }

    /// A continued run's options: those of the run it resumes, with the caller's model and iteration cap where it sent
    /// them, and a whitelist that can only narrow the inherited one. `nil` when nothing is set.
    public init?(continuing inherited: PendingInputRunOptions?, override: PendingInputRunOptions?) {
        let toolWhitelist: [String]? = switch (inherited?.toolWhitelist, override?.toolWhitelist) {
        case let (inherited?, narrowing?): inherited.filter(Set(narrowing).contains)
        case let (inherited?, nil): inherited
        case let (nil, narrowing?): narrowing
        case (nil, nil): nil
        }
        let options = PendingInputRunOptions(
            modelSlug: override?.modelSlug ?? inherited?.modelSlug,
            maxIterations: override?.maxIterations ?? inherited?.maxIterations,
            toolWhitelist: toolWhitelist
        )
        guard !options.isEmpty else { return nil }
        self = options
    }
}

/// Who sent an input, as admission and tool policy see it.
public struct InputSubmitter: Codable, Sendable, Equatable {
    /// Submitter identity (channel sender id, authenticated account, or `local`).
    public var principal: String
    public var inputTrustRaw: String?
    /// Ownership verdict resolved server-side; `nil` when nothing was asserted.
    public var senderIsOwner: Bool?
    public var origin: InputOrigin
    /// The grant the input arrived under. `nil` for an in-process caller that named none (the embedded host).
    public var authSource: InputAuthSource?
    /// The automation the input was fired by. Only the harness's own trigger dispatch sets it; a request body can't.
    public var automation: AutomationReference?

    public init(
        principal: String,
        inputTrustRaw: String?,
        senderIsOwner: Bool?,
        origin: InputOrigin,
        authSource: InputAuthSource? = nil,
        automation: AutomationReference? = nil
    ) {
        self.principal = principal
        self.inputTrustRaw = inputTrustRaw
        self.senderIsOwner = senderIsOwner
        self.origin = origin
        self.authSource = authSource
        self.automation = automation
    }

    public static let localPrincipal = "local"

    /// The owner of a conversation, by its account, or the local user where there are no accounts.
    static func ownerPrincipal(accountID: UUID?) -> String {
        accountID.map { "account:\($0.uuidString.lowercased())" } ?? localPrincipal
    }

    public var trustRank: InputTrustRank? {
        InputTrustRank.resolve(inputTrustRaw: inputTrustRaw, senderIsOwner: senderIsOwner, origin: origin)
    }

    public var isOwner: Bool { senderIsOwner == true }
}

/// Turn provenance a queued input needs to open its own run later.
public struct PendingInputTurnProvenance: Codable, Sendable, Equatable {
    public var originSurface: String?
    public var originSenderID: String?
    public var enableTools: Bool
    public var enableAgents: Bool

    public init(originSurface: String? = nil, originSenderID: String? = nil, enableTools: Bool = true, enableAgents: Bool = true) {
        self.originSurface = originSurface
        self.originSenderID = originSenderID
        self.enableTools = enableTools
        self.enableAgents = enableAgents
    }
}

public enum PendingInputState: String, Codable, Sendable, Equatable {
    case queued
    /// A steer that already caused tool calls to be skipped. It can't be withdrawn.
    case pinned
    /// Waiting after a failed run, a restart, or a refusing gate. Released by `continue` or new input.
    case held
}

/// One accepted input waiting in the conversation's pending queue.
public struct PendingInput: Codable, Sendable, Equatable, Identifiable {
    public var inputId: UUID
    public var conversationId: UUID
    /// `steer` or `followup`; never `reject`.
    public var delivery: InputDelivery
    public var targetRunId: UUID?
    public var content: PendingInputContent
    public var submitter: InputSubmitter
    public var runOptions: PendingInputRunOptions?
    public var turnProvenance: PendingInputTurnProvenance
    public var idempotencyKey: String?
    public var acceptedAt: Date
    public var state: PendingInputState
    public var heldReason: String?
    /// The restart resume scope in force when the input was accepted.
    public var resumeScope: String?
    /// Set while the entry is being delivered into a run (opening a followup, or a steer at a boundary). The entry
    /// stays in the catalog until its `InputMessage` is in `rawEvents`, so a crash leaves it queued or delivered,
    /// never lost and never both.
    public var deliveringToRunId: UUID?

    public var id: UUID { inputId }

    /// The submitter's authority as captured at admission.
    public var requester: RequesterCapture {
        RequesterCapture(submitter: submitter, originSurface: turnProvenance.originSurface)
    }

    public init(
        inputId: UUID = UUID(),
        conversationId: UUID,
        delivery: InputDelivery,
        targetRunId: UUID? = nil,
        content: PendingInputContent,
        submitter: InputSubmitter,
        runOptions: PendingInputRunOptions? = nil,
        turnProvenance: PendingInputTurnProvenance = PendingInputTurnProvenance(),
        idempotencyKey: String? = nil,
        acceptedAt: Date = Date(),
        state: PendingInputState = .queued,
        heldReason: String? = nil,
        resumeScope: String? = nil
    ) {
        self.inputId = inputId
        self.conversationId = conversationId
        self.delivery = delivery
        self.targetRunId = targetRunId
        self.content = content
        self.submitter = submitter
        self.runOptions = runOptions
        self.turnProvenance = turnProvenance
        self.idempotencyKey = idempotencyKey
        self.acceptedAt = acceptedAt
        self.state = state
        self.heldReason = heldReason
        self.resumeScope = resumeScope
    }
}

/// Queue sizes carried on `conversation/{id}/state` as `pendingInputs`.
public struct PendingInputCounts: Codable, Sendable, Equatable {
    public var steer: Int
    public var followup: Int
    public var held: Int

    public init(steer: Int = 0, followup: Int = 0, held: Int = 0) {
        self.steer = steer
        self.followup = followup
        self.held = held
    }

    public static let zero = PendingInputCounts()

    /// Counts a queue: held entries count as held whatever their delivery.
    public init(queue: [PendingInput]) {
        self.init()
        for input in queue where input.deliveringToRunId == nil {
            if input.state == .held {
                held += 1
            } else if input.delivery == .steer {
                steer += 1
            } else {
                followup += 1
            }
        }
    }
}

/// Why a pending input left the queue without being delivered.
public enum PendingInputWithdrawReason: String, Codable, Sendable, Equatable {
    case client
    case runCancelled = "run_cancelled"
    case conversationClosed = "conversation_closed"
    /// The submitter's authority was revoked while the input waited.
    case authorityRevoked = "authority_revoked"
    /// The submitter's authority could not be checked within the retry window.
    case authorityUnavailable = "authority_unavailable"
    /// Restart recovery refused the continuation of the submitter's run.
    case requesterRefused = "requester_refused"
    /// The restart resume scope changed: the operator stopped this work on purpose.
    case restartScopeChanged = "restart_scope_changed"
}

/// Why the pending queue was held.
public enum PendingInputHeldReason {
    public static let runErrored = "run_errored"
    public static let restart = "restart"
    public static let conversationSuspended = "conversation_suspended"
    public static let restartLimit = "restart_limit"
    public static let restartManual = "restart_manual"
    public static let authorityUnavailable = "authority_unavailable"
}

/// What a `cancelRun` does with the canceller's own queued inputs.
public enum CancelPendingInputs: String, Codable, Sendable, Equatable {
    /// Withdraw them and return their content (default).
    case `return`
    /// Convert them to followups.
    case keep
}

/// How a run ended, for the end-of-run queue disposition.
public enum RunEndDisposition: Sendable, Equatable {
    case completed
    case bounded
    case cancelled(canceller: String?, pending: CancelPendingInputs)
    case errored

    init(terminalCategory: ConversationRunTerminalCategory?, canceller: String?, pending: CancelPendingInputs) {
        switch terminalCategory {
        case .naturalStop?:
            self = .completed
        case .boundedStop?:
            self = .bounded
        case .externalCancellation?:
            self = .cancelled(canceller: canceller, pending: pending)
        case .failure?, nil:
            self = .errored
        }
    }
}

/// Rejection reasons at admission, mapped to HTTP by the API layer.
public enum InputAdmissionError: Error, Sendable, Equatable {
    /// `409 RunInProgress`: a run is in flight and the applied mode is `reject`, or a `continue` came mid-run.
    case runInProgress(activeRunID: UUID)
    /// `409 RunNotInFlight`: `delivery: "steer"` with `steerFallback: "reject"` and no live run.
    case runNotInFlight
    /// `409 InputQueueFull`: the pending queue is at `maxPending`.
    case inputQueueFull(maxPending: Int)
    /// `409 NothingToContinue`.
    case nothingToContinue
    /// `403`: the principal may not resume this run chain.
    case continueForbidden
    /// `422 IdempotencyKeyReused`.
    case idempotencyKeyReused
    /// `409 InputPinned`.
    case inputPinned(inputID: UUID)
    /// `404`: no pending input with that id.
    case inputNotFound(inputID: UUID)
    /// `403`: neither the submitter nor an owner.
    case withdrawForbidden(inputID: UUID)
    /// `400`: a `message` without content, or a `continue` with content.
    case invalidRequest(reason: String)
    /// `409`: the conversation is archived, suspended, or deleted.
    case conversationNotActive(lifecycle: ConversationLifecycleState)
    /// `412`: `If-Match: "run-<runId>"` named a run that is not the one in flight.
    case runPreconditionFailed(currentRunID: UUID?)
    /// `422 InputBlocked`: an inbound guardrail refused the input. Nothing was queued or appended.
    case inputBlocked(guardrailIDs: [String])
    /// `503 ShuttingDown`: the process is draining for a restart. Retry with the same request id.
    case shuttingDown(retryAfterSeconds: Int)
    /// `403 RequesterNotAuthorized`: the run chain opener's captured authority no longer holds, or
    /// (``noRequesterCapture``) no opener is on record.
    case requesterNotAuthorized(reason: String)
    /// `503 AuthorityUnavailable`: the opener's authority could not be checked just now. Not a refusal; retry.
    case authorityUnavailable(retryAfterSeconds: Int)
    /// `400 RequestIdMismatch`: the `Idempotency-Key` header and the `requestId` field disagree.
    case requestIdMismatch

    /// The `requesterNotAuthorized` reason for a run with no recorded opener.
    public static let noRequesterCapture = "no_requester_capture"

    public var code: String {
        switch self {
        case .authorityUnavailable: "AuthorityUnavailable"
        case .runInProgress: "RunInProgress"
        case .runNotInFlight: "RunNotInFlight"
        case .inputQueueFull: "InputQueueFull"
        case .nothingToContinue: "NothingToContinue"
        case .continueForbidden: "ContinueForbidden"
        case .idempotencyKeyReused: "IdempotencyKeyReused"
        case .inputPinned: "InputPinned"
        case .inputNotFound: "InputNotFound"
        case .withdrawForbidden: "WithdrawForbidden"
        case .invalidRequest: "InvalidRequest"
        case .conversationNotActive: "ConversationNotActive"
        case .runPreconditionFailed: "PreconditionFailed"
        case .inputBlocked: "InputBlocked"
        case .shuttingDown: "ShuttingDown"
        case .requesterNotAuthorized: "RequesterNotAuthorized"
        case .requestIdMismatch: "RequestIdMismatch"
        }
    }
}

/// The admission result returned to `POST /messages`.
public enum AppendInputDisposition: Sendable, Equatable {
    /// `201`: the input started a run now.
    case started(inputID: UUID, runID: UUID, messageID: UUID)
    /// `202`: the input was queued as a steer or followup.
    case queued(delivery: InputDelivery, inputID: UUID, targetRunID: UUID?, position: Int)
}

/// Wire body for a `201`/`202` `appendInput` response.
public struct AppendInputResponseBody: Codable, Sendable, Equatable {
    public var disposition: String
    public var inputId: UUID
    public var runId: UUID?
    public var messageId: UUID?
    public var targetRunId: UUID?
    public var position: Int?

    public init(_ disposition: AppendInputDisposition) {
        switch disposition {
        case let .started(inputID, runID, messageID):
            self.disposition = "started"
            self.inputId = inputID
            self.runId = runID
            self.messageId = messageID
            self.targetRunId = nil
            self.position = nil
        case let .queued(delivery, inputID, targetRunID, position):
            self.disposition = delivery.rawValue
            self.inputId = inputID
            self.runId = nil
            self.messageId = nil
            self.targetRunId = targetRunID
            self.position = position
        }
    }

    public var appendInputDisposition: AppendInputDisposition? {
        if disposition == "started", let runId, let messageId {
            return .started(inputID: inputId, runID: runId, messageID: messageId)
        }
        guard let delivery = InputDelivery(rawValue: disposition), delivery != .reject, let position else { return nil }
        return .queued(delivery: delivery, inputID: inputId, targetRunID: targetRunId, position: position)
    }
}

/// Transcript metadata on an input message (how it entered its run) or on a tool result the harness wrote in place
/// of running the call.
public struct TranscriptEntryMetadata: Codable, Sendable, Equatable {
    /// On an input message: `start`, `steer`, or `followup`.
    public var admission: InputAdmissionKind?
    /// The pending input this entry delivered, or the steer that caused a skipped call.
    public var inputId: UUID?
    /// On a synthetic tool result: ``TranscriptToolResultOutcome``.
    public var outcome: TranscriptToolResultOutcome?
    /// On a synthetic tool result: what made the harness write it, such as `steer`, `wake_refused` or `run_cancelled`.
    public var reason: String?
    /// On a tool result: what it did, for people and audit. Never sent to a model or a program.
    public var details: ToolResultDetails?

    public init(
        admission: InputAdmissionKind? = nil,
        inputId: UUID? = nil,
        outcome: TranscriptToolResultOutcome? = nil,
        reason: String? = nil,
        details: ToolResultDetails? = nil
    ) {
        self.details = details
        self.admission = admission
        self.inputId = inputId
        self.outcome = outcome
        self.reason = reason
    }

    public static func input(_ admission: InputAdmissionKind, inputId: UUID?) -> TranscriptEntryMetadata {
        TranscriptEntryMetadata(admission: admission, inputId: inputId)
    }

    public static func skippedForSteer(inputId: UUID?) -> TranscriptEntryMetadata {
        TranscriptEntryMetadata(inputId: inputId, outcome: .skipped, reason: "steer")
    }

    public static let interrupted = TranscriptEntryMetadata(outcome: .interrupted)

    public static let supersededBySteer = TranscriptEntryMetadata(outcome: .superseded, reason: "steer")

    public static func cancelled(reason: String) -> TranscriptEntryMetadata {
        TranscriptEntryMetadata(outcome: .cancelled, reason: reason)
    }
}

/// Why a tool result was written by the harness instead of the tool. Chosen by what is known about the call's effects,
/// not by what wrote the result.
public enum TranscriptToolResultOutcome: String, Codable, Sendable, Equatable {
    /// Never run: a steer arrived and the rest of the batch was skipped.
    case skipped
    /// Its wait was abandoned for a newer message. On an approval this is also a denial.
    case superseded
    /// Never started, or was parked and told to stop: its run was cancelled, or a wake was refused.
    case cancelled
    /// It had started when its run stopped; its effects are unknown.
    case interrupted
}
