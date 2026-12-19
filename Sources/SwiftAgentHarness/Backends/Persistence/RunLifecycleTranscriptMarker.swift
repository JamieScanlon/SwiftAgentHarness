//
//  Harness runs.md: terminal semantics on the append-only transcript (`custom` rows).
//

import Foundation

/// Wire string on JSONL lines with ``SessionTranscriptEntryType/custom`` (via ``SessionTranscriptEntry/harnessTypeRaw``).
enum RunLifecycleTranscriptMarkerKind: String, Codable, Sendable {
    case run_cancelled
    case run_orphaned
    case run_errored
    case run_bounded
    /// Opens a run for a `continue` input. The only marker that opens a run rather than closing one.
    case run_continued
    /// A call parked: the run waits without a runtime. Not a boundary.
    case run_parked
    /// A parked call woke and the run resumed. Not a boundary.
    case run_woken
}

/// JSON object stored in ``SessionTranscriptEntry/payloadJSON`` for run lifecycle markers.
struct RunLifecycleTranscriptMarkerPayload: Codable, Sendable, Equatable {
    /// Same as ``RunLifecycleTranscriptMarkerKind/rawValue``; duplicated as `customType` for runs.md alignment.
    var customType: String
    var runId: UUID
    var reason: String?
    var iteration: Int?
    var createdAt: Date
    /// Optional serialized ``ConversationRunTerminalReason`` fields for REST parity.
    var terminalReasonCategory: String?
    var terminalReasonBounded: String?
    var terminalReasonDetail: String?
    /// `run_continued`: the opening entry's id, returned to the caller as the run's `messageId`.
    var id: UUID?
    /// `run_continued`: the run being resumed.
    var continuesRunId: UUID?
    /// `run_continued`: the principal that sent the `continue`, or `harness` for a restart continuation.
    var requestedBy: String?
    /// `run_continued`: `request` or `restart`. `run_orphaned`: `crash` or `shutdown`.
    var cause: String?
    /// `run_continued`: the chain opener's principal, whom the continued run acts for. Authority over the run is tested
    /// against it, never against `requestedBy`.
    var actingAs: String?
    /// `run_orphaned`: when the interrupted run was last known to be alive.
    var lastSeenAt: Date?
    /// `run_orphaned`: when restart recovery handled it.
    var recoveredAt: Date?
    /// `run_orphaned`: what restart recovery did with it.
    var recovery: OrphanedRunRecovery?
    /// `run_parked` / `run_woken`: the calls that parked or woke.
    var toolCallIds: [String]?
    /// `run_parked`: what wakes the calls.
    var wake: ParkWakeSources?
    /// `run_parked`: when the run parked.
    var parkedAt: Date?

    struct OrphanedRunRecovery: Codable, Sendable, Equatable {
        var action: RunRecoveryAction
        var reason: String?
    }

    init(
        kind: RunLifecycleTranscriptMarkerKind,
        runId: UUID,
        reason: String? = nil,
        iteration: Int? = nil,
        createdAt: Date = Date(),
        terminalReason: ConversationRunTerminalReason? = nil
    ) {
        self.customType = kind.rawValue
        self.runId = runId
        self.reason = reason
        self.iteration = iteration
        self.createdAt = createdAt
        if let terminalReason {
            self.terminalReasonCategory = terminalReason.category.rawValue
            self.terminalReasonBounded = terminalReason.boundedReason?.rawValue
            self.terminalReasonDetail = terminalReason.detail
        } else {
            self.terminalReasonCategory = nil
            self.terminalReasonBounded = nil
            self.terminalReasonDetail = nil
        }
    }

    /// The opening entry of a run started by a `continue` input.
    static func continued(
        runId: UUID,
        continuesRunId: UUID,
        requestedBy: String,
        actingAs: String,
        cause: RunContinueCause = .request,
        id: UUID = UUID(),
        createdAt: Date = Date()
    ) -> RunLifecycleTranscriptMarkerPayload {
        var payload = RunLifecycleTranscriptMarkerPayload(kind: .run_continued, runId: runId, createdAt: createdAt)
        payload.cause = cause.rawValue
        payload.actingAs = actingAs
        payload.id = id
        payload.continuesRunId = continuesRunId
        payload.requestedBy = requestedBy
        return payload
    }

    /// The opening entry of a run restart recovery started to resume an interrupted one.
    static func restartContinued(
        runId: UUID,
        continuesRunId: UUID,
        actingAs: String,
        id: UUID = UUID(),
        createdAt: Date = Date()
    ) -> RunLifecycleTranscriptMarkerPayload {
        continued(
            runId: runId,
            continuesRunId: continuesRunId,
            requestedBy: harnessRequester,
            actingAs: actingAs,
            cause: .restart,
            id: id,
            createdAt: createdAt
        )
    }

    /// The `requestedBy` of a continuation the harness sent itself.
    static let harnessRequester = "harness"

    static func parked(runId: UUID, toolCallIds: [String], wake: ParkWakeSources, parkedAt: Date) -> RunLifecycleTranscriptMarkerPayload {
        var payload = RunLifecycleTranscriptMarkerPayload(kind: .run_parked, runId: runId, createdAt: parkedAt)
        payload.toolCallIds = toolCallIds
        payload.wake = wake
        payload.parkedAt = parkedAt
        return payload
    }

    /// `reason` is a ``ParkWakeReason``.
    static func woken(runId: UUID, toolCallIds: [String], reason: ParkWakeReason, id: UUID = UUID(), createdAt: Date = Date()) -> RunLifecycleTranscriptMarkerPayload {
        var payload = RunLifecycleTranscriptMarkerPayload(kind: .run_woken, runId: runId, reason: reason.rawValue, createdAt: createdAt)
        payload.id = id
        payload.toolCallIds = toolCallIds
        return payload
    }

    var isRestartContinuation: Bool {
        customType == RunLifecycleTranscriptMarkerKind.run_continued.rawValue && cause == RunContinueCause.restart.rawValue
    }

    /// Closes a run its process lifetime ended under, recording what restart recovery did with it.
    static func orphaned(
        runId: UUID,
        cause: RunInterruptionCause,
        lastSeenAt: Date,
        recoveredAt: Date,
        action: RunRecoveryAction,
        reason: String?,
        detail: String? = nil
    ) -> RunLifecycleTranscriptMarkerPayload {
        let detail = detail ?? (cause == .crash ? "process_crash" : "process_shutdown")
        var payload = RunLifecycleTranscriptMarkerPayload(
            kind: .run_orphaned,
            runId: runId,
            reason: detail,
            createdAt: recoveredAt,
            terminalReason: ConversationRunTerminalReason(category: .failure, detail: detail)
        )
        payload.cause = cause.rawValue
        payload.lastSeenAt = lastSeenAt
        payload.recoveredAt = recoveredAt
        payload.recovery = OrphanedRunRecovery(action: action, reason: reason)
        return payload
    }

    /// Cancellation reasons a `run_cancelled` marker records when the run's terminal detail names one.
    static let cancellationReasons: Set<String> = ["user-cancel", "parent-cancel", "deadline", "budget", "idle-timeout"]

    /// A `run_cancelled` marker whose `reason` is the terminal detail when that names a cancellation reason,
    /// otherwise `fallbackReason`.
    static func cancelled(
        runId: UUID,
        fallbackReason: String,
        terminalReason: ConversationRunTerminalReason?
    ) -> RunLifecycleTranscriptMarkerPayload {
        let named = terminalReason?.detail.flatMap { cancellationReasons.contains($0) ? $0 : nil }
        return RunLifecycleTranscriptMarkerPayload(
            kind: .run_cancelled,
            runId: runId,
            reason: named ?? fallbackReason,
            terminalReason: terminalReason
        )
    }

    func encodedJSONString() throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = try enc.encode(self)
        guard let string = String(data: data, encoding: .utf8) else {
            throw SessionPersistenceError.transcriptPayloadInvalid(reason: "run lifecycle marker utf-8 encode failed")
        }
        return string
    }

    static func decode(from payloadJSON: String) throws -> RunLifecycleTranscriptMarkerPayload {
        guard let data = payloadJSON.data(using: .utf8) else {
            throw SessionPersistenceError.transcriptPayloadInvalid(reason: "run lifecycle marker not utf-8")
        }
        return try JSONDecoder().decode(RunLifecycleTranscriptMarkerPayload.self, from: data)
    }

    func resolvedTerminalReason() -> ConversationRunTerminalReason? {
        guard let terminalReasonCategory,
              let category = ConversationRunTerminalCategory(rawValue: terminalReasonCategory)
        else {
            return nil
        }
        let bounded = terminalReasonBounded.flatMap { ConversationRunBoundedReason(rawValue: $0) }
        return ConversationRunTerminalReason(
            category: category,
            boundedReason: bounded,
            detail: terminalReasonDetail
        )
    }

    /// Boundary-authoritative terminal reason for derived run projections; `nil` for the run-opening `run_continued`.
    /// Category always comes from ``kind``; structured fields enrich only and never re-categorize.
    func projectedTerminalReason(for kind: RunLifecycleTranscriptMarkerKind) -> ConversationRunTerminalReason? {
        let structuredDetail = terminalReasonDetail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detailOrNil: String? = {
            guard let structuredDetail, !structuredDetail.isEmpty else { return nil }
            return structuredDetail
        }()
        let reasonDetail = reason?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reasonOrNil: String? = {
            guard let reasonDetail, !reasonDetail.isEmpty else { return nil }
            return reasonDetail
        }()

        switch kind {
        case .run_cancelled:
            return ConversationRunTerminalReason(
                category: .externalCancellation,
                detail: detailOrNil ?? reasonOrNil
            )
        case .run_bounded:
            let structuredBounded = terminalReasonBounded.flatMap { ConversationRunBoundedReason(rawValue: $0) }
            if let structuredBounded {
                return ConversationRunTerminalReason(
                    category: .boundedStop,
                    boundedReason: structuredBounded,
                    detail: detailOrNil
                )
            }
            if let reasonOrNil, let bounded = ConversationRunBoundedReason(rawValue: reasonOrNil) {
                return ConversationRunTerminalReason(
                    category: .boundedStop,
                    boundedReason: bounded,
                    detail: detailOrNil
                )
            }
            return ConversationRunTerminalReason(
                category: .boundedStop,
                detail: detailOrNil ?? reasonOrNil
            )
        case .run_errored, .run_orphaned:
            return ConversationRunTerminalReason(
                category: .failure,
                detail: detailOrNil ?? reasonOrNil ?? kind.rawValue
            )
        case .run_continued, .run_parked, .run_woken:
            return nil
        }
    }
}
