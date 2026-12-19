import Foundation

/// Wire status for a conversation streaming run (append + orchestration).
public enum ConversationRunWireStatus: String, Codable, Sendable, Equatable {
    case running
    case completed
    case cancelled
    case failed
}

/// Terminal reason taxonomy for run lifecycle closure.
public enum ConversationRunTerminalCategory: String, Codable, Sendable, Equatable {
    case externalCancellation
    case naturalStop
    case boundedStop
    case failure
}

/// Optional bounded-stop subreason for runtime guardrail exits.
public enum ConversationRunBoundedReason: String, Codable, Sendable, Equatable {
    case maxAgentIterations
    case userStopRequested
    case runawayEmptyAssistantStreak
    case repeatToolCallStreak
    case chattyAssistantLimit
    case maxContinuationRounds
}

/// Optional terminal reason attached to durable run projections.
public struct ConversationRunTerminalReason: Codable, Sendable, Equatable {
    public let category: ConversationRunTerminalCategory
    public let boundedReason: ConversationRunBoundedReason?
    public let detail: String?

    public init(
        category: ConversationRunTerminalCategory,
        boundedReason: ConversationRunBoundedReason? = nil,
        detail: String? = nil
    ) {
        self.category = category
        self.boundedReason = boundedReason
        self.detail = detail
    }
}

/// Optional transcript-derived rollups for a single run (no token/cost fields until an authoritative ledger exists).
public struct ConversationRunToolRollup: Codable, Sendable, Equatable {
    /// Lexicographically sorted distinct tool names seen on assistant rows in this run.
    public let distinctToolNames: [String]
    /// Total tool-name slots across assistant rows (one row may list multiple tools).
    public let totalToolCallSlots: Int

    public init(distinctToolNames: [String], totalToolCallSlots: Int) {
        self.distinctToolNames = distinctToolNames
        self.totalToolCallSlots = totalToolCallSlots
    }
}

/// Authoritative token usage totals for a run.
/// Values are summed from persisted completion-usage rows linked to this `runID`.
public struct ConversationRunTokenRollup: Codable, Sendable, Equatable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int

    public init(promptTokens: Int, completionTokens: Int, totalTokens: Int) {
        self.promptTokens = max(0, promptTokens)
        self.completionTokens = max(0, completionTokens)
        self.totalTokens = max(0, totalTokens)
    }
}

/// Authoritative cost totals for a run.
/// `usd` is summed from persisted completion-usage rows linked to this `runID`.
public struct ConversationRunCostRollup: Codable, Sendable, Equatable {
    public let usd: Double

    public init(usd: Double) {
        self.usd = max(0, usd)
    }
}

/// Transcript-derived detail slice; absent on list responses unless expanded in the future.
public struct ConversationRunProjectionDetail: Codable, Sendable, Equatable {
    public let assistantMessageCount: Int
    public let toolRollup: ConversationRunToolRollup?

    public init(assistantMessageCount: Int, toolRollup: ConversationRunToolRollup?) {
        self.assistantMessageCount = assistantMessageCount
        self.toolRollup = toolRollup
    }
}

/// Harness-shaped run summary for REST (`GET …/runs`, `GET …/runs/{runId}`).
public enum ConversationRunOutcome: String, Codable, Sendable, Equatable {
    case completed
    case cancelled
    case errored
    case bounded
    case open
}

public struct ConversationRunErrorDetails: Codable, Sendable, Equatable {
    public let `class`: String
    public let message: String

    public init(class: String, message: String) {
        self.class = `class`
        self.message = message
    }
}

/// How a run was opened: by an input message, or by a content-less `continue`.
public enum ConversationRunOpenedBy: String, Codable, Sendable, Equatable {
    case input
    case `continue`
}

public struct ConversationRunInfo: Codable, Sendable, Equatable {
    public let id: UUID
    public let conversationID: UUID
    public let startedAt: Date?
    public let endedAt: Date?
    public let outcome: ConversationRunOutcome
    public let iterationCount: Int
    public let toolCallCount: Int
    public let firstMessageId: String
    public let lastMessageId: String?
    public let cancellationReason: String?
    public let errorDetails: ConversationRunErrorDetails?
    /// Derived enrichment from the closing transcript boundary; never re-categorizes `outcome`.
    /// Absent while `open`, and may be absent for natural assistant completion until that mapping is specified.
    public let terminalReason: ConversationRunTerminalReason?
    /// Authoritative per-run token totals from persisted completion usage; `nil` when no authoritative usage exists for the run.
    public let tokenRollup: ConversationRunTokenRollup?
    /// Authoritative per-run USD totals from persisted completion usage; `nil` when no authoritative usage exists for the run.
    public let costRollup: ConversationRunCostRollup?
    /// Present when `GET …/runs/{runId}?detail=1` requests transcript-derived rollups.
    public let projectionDetail: ConversationRunProjectionDetail?
    public let openedBy: ConversationRunOpenedBy
    /// When `openedBy` is `continue`: the run it resumed.
    public let continuesRunId: UUID?
    /// Input messages delivered into this run as steers.
    public let steeredInputCount: Int
    /// Tool calls closed with a synthetic `skipped` result.
    public let skippedToolCallCount: Int
    /// When `openedBy` is `continue`: whether a caller (`request`) or restart recovery (`restart`) sent it.
    public var continueCause: RunContinueCause?
    /// Consecutive crash interruptions of this run's chain with no progress between them, ending at this run.
    public var crashRestarts: Int?
    /// What restart recovery did with this run, or that its recovery is deferred.
    public var recovery: ConversationRunRecovery?

    public init(
        id: UUID,
        conversationID: UUID,
        startedAt: Date?,
        endedAt: Date?,
        outcome: ConversationRunOutcome,
        iterationCount: Int,
        toolCallCount: Int,
        firstMessageId: String,
        lastMessageId: String? = nil,
        cancellationReason: String? = nil,
        errorDetails: ConversationRunErrorDetails? = nil,
        terminalReason: ConversationRunTerminalReason? = nil,
        tokenRollup: ConversationRunTokenRollup? = nil,
        costRollup: ConversationRunCostRollup? = nil,
        projectionDetail: ConversationRunProjectionDetail? = nil,
        openedBy: ConversationRunOpenedBy = .input,
        continuesRunId: UUID? = nil,
        steeredInputCount: Int = 0,
        skippedToolCallCount: Int = 0,
        continueCause: RunContinueCause? = nil,
        crashRestarts: Int? = nil,
        recovery: ConversationRunRecovery? = nil
    ) {
        self.continueCause = continueCause
        self.crashRestarts = crashRestarts
        self.recovery = recovery
        self.openedBy = openedBy
        self.continuesRunId = continuesRunId
        self.steeredInputCount = max(0, steeredInputCount)
        self.skippedToolCallCount = max(0, skippedToolCallCount)
        self.id = id
        self.conversationID = conversationID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.outcome = outcome
        self.iterationCount = max(0, iterationCount)
        self.toolCallCount = max(0, toolCallCount)
        self.firstMessageId = firstMessageId
        self.lastMessageId = lastMessageId
        self.cancellationReason = cancellationReason
        self.errorDetails = errorDetails
        self.terminalReason = terminalReason
        self.tokenRollup = tokenRollup
        self.costRollup = costRollup
        self.projectionDetail = projectionDetail
    }

    private enum CodingKeys: String, CodingKey {
        case id, conversationID, startedAt, endedAt, outcome, iterationCount, toolCallCount, firstMessageId, lastMessageId
        case cancellationReason, errorDetails, terminalReason, tokenRollup, costRollup, projectionDetail
        case openedBy, continuesRunId, steeredInputCount, skippedToolCallCount
        case continueCause, crashRestarts, recovery
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            conversationID: try c.decode(UUID.self, forKey: .conversationID),
            startedAt: try c.decodeIfPresent(Date.self, forKey: .startedAt),
            endedAt: try c.decodeIfPresent(Date.self, forKey: .endedAt),
            outcome: try c.decode(ConversationRunOutcome.self, forKey: .outcome),
            iterationCount: try c.decode(Int.self, forKey: .iterationCount),
            toolCallCount: try c.decode(Int.self, forKey: .toolCallCount),
            firstMessageId: try c.decode(String.self, forKey: .firstMessageId),
            lastMessageId: try c.decodeIfPresent(String.self, forKey: .lastMessageId),
            cancellationReason: try c.decodeIfPresent(String.self, forKey: .cancellationReason),
            errorDetails: try c.decodeIfPresent(ConversationRunErrorDetails.self, forKey: .errorDetails),
            terminalReason: try c.decodeIfPresent(ConversationRunTerminalReason.self, forKey: .terminalReason),
            tokenRollup: try c.decodeIfPresent(ConversationRunTokenRollup.self, forKey: .tokenRollup),
            costRollup: try c.decodeIfPresent(ConversationRunCostRollup.self, forKey: .costRollup),
            projectionDetail: try c.decodeIfPresent(ConversationRunProjectionDetail.self, forKey: .projectionDetail),
            openedBy: try c.decodeIfPresent(ConversationRunOpenedBy.self, forKey: .openedBy) ?? .input,
            continuesRunId: try c.decodeIfPresent(UUID.self, forKey: .continuesRunId),
            steeredInputCount: try c.decodeIfPresent(Int.self, forKey: .steeredInputCount) ?? 0,
            skippedToolCallCount: try c.decodeIfPresent(Int.self, forKey: .skippedToolCallCount) ?? 0,
            continueCause: try c.decodeIfPresent(RunContinueCause.self, forKey: .continueCause),
            crashRestarts: try c.decodeIfPresent(Int.self, forKey: .crashRestarts),
            recovery: try c.decodeIfPresent(ConversationRunRecovery.self, forKey: .recovery)
        )
    }
}

/// Canonical run kind from opening input trust class.
public enum ConversationRunKind: String, Codable, Sendable, Equatable {
    case live
    case trigger
    case channel
    case delegate
}

/// Optional list-runs filter bundle (`GET /conversations/{id}/runs`).
public struct ConversationRunListFilter: Codable, Sendable, Equatable {
    public let kinds: [ConversationRunKind]?
    public let outcomes: [ConversationRunOutcome]?
    public let since: Date?
    public let limit: Int
    public let cursor: String?

    public init(
        kinds: [ConversationRunKind]? = nil,
        outcomes: [ConversationRunOutcome]? = nil,
        since: Date? = nil,
        limit: Int = 50,
        cursor: String? = nil
    ) {
        self.kinds = kinds?.isEmpty == true ? nil : kinds
        self.outcomes = outcomes?.isEmpty == true ? nil : outcomes
        self.since = since
        self.limit = min(max(limit, 1), 200)
        self.cursor = cursor?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true ? nil : cursor
    }
}

/// Response for `GET /conversations/{id}/runs`.
public struct ConversationRunListResponse: Codable, Sendable, Equatable {
    public let runs: [ConversationRunInfo]
    public let cursor: String?
    public let total: Int?

    public init(runs: [ConversationRunInfo], cursor: String? = nil, total: Int? = nil) {
        self.runs = runs
        self.cursor = cursor
        self.total = total
    }
}

/// Request body for canonical `POST /conversations/{id}/cancel`.
public struct CancelConversationRunRequest: Codable, Sendable, Equatable {
    public let runId: UUID
    /// The caller's own queued inputs: `return` them (default) or `keep` them as followups.
    public let pending: CancelPendingInputs?

    public init(runId: UUID, pending: CancelPendingInputs? = nil) {
        self.runId = runId
        self.pending = pending
    }
}

/// Success body for canonical `POST /conversations/{id}/cancel`.
public struct CancelConversationRunResponse: Codable, Sendable, Equatable {
    public let runId: UUID
    public let outcome: ConversationRunOutcome
    /// The caller's queued inputs this cancel withdrew. Their content arrives on `input.withdrawn` events.
    public let returnedInputIds: [UUID]

    public init(runId: UUID, outcome: ConversationRunOutcome = .cancelled, returnedInputIds: [UUID] = []) {
        self.runId = runId
        self.outcome = outcome
        self.returnedInputIds = returnedInputIds
    }

    private enum CodingKeys: String, CodingKey {
        case runId, outcome, returnedInputIds
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runId = try container.decode(UUID.self, forKey: .runId)
        outcome = try container.decode(ConversationRunOutcome.self, forKey: .outcome)
        returnedInputIds = try container.decodeIfPresent([UUID].self, forKey: .returnedInputIds) ?? []
    }
}

public enum CancelConversationRunConflictCode: String, Codable, Sendable, Equatable {
    case runNotInFlight = "run_not_in_flight"
    case runAlreadyEnded = "run_already_ended"
}

/// Conflict body for canonical `POST /conversations/{id}/cancel` failures.
public struct CancelConversationRunConflictBody: Codable, Sendable, Equatable {
    public let code: CancelConversationRunConflictCode
    public let runId: UUID
    public let outcome: ConversationRunOutcome?

    public init(code: CancelConversationRunConflictCode, runId: UUID, outcome: ConversationRunOutcome? = nil) {
        self.code = code
        self.runId = runId
        self.outcome = outcome
    }
}

/// JSON body for `409` when a second append targets a conversation that already has an active run.
public struct ConversationRunConflictBody: Codable, Sendable, Equatable {
    public static let errorCode = "run_in_progress"
    public static let workspaceChangeRunInProgressCode = "workspace_change_run_in_progress"
    public static let modeChangeRunInProgressCode = "mode_change_run_in_progress"
    public static let modelOrPromptChangeRunInProgressCode = "model_or_prompt_change_run_in_progress"

    public let code: String
    public let conversationID: UUID
    public let activeRunID: UUID

    public init(conversationID: UUID, activeRunID: UUID) {
        self.code = Self.errorCode
        self.conversationID = conversationID
        self.activeRunID = activeRunID
    }

    /// `409` when a patch moves the conversation to another workspace while a run is active.
    public init(workspaceChangeBlocked conversationID: UUID, activeRunID: UUID) {
        self.code = Self.workspaceChangeRunInProgressCode
        self.conversationID = conversationID
        self.activeRunID = activeRunID
    }

    /// `409` when a mode / phase patch arrives while a streaming run is active for the conversation.
    public init(modeChangeBlocked conversationID: UUID, activeRunID: UUID) {
        self.code = Self.modeChangeRunInProgressCode
        self.conversationID = conversationID
        self.activeRunID = activeRunID
    }

    /// `409` when a model or user prompt patch arrives while a streaming run is active for the conversation.
    public init(modelOrPromptChangeBlocked conversationID: UUID, activeRunID: UUID) {
        self.code = Self.modelOrPromptChangeRunInProgressCode
        self.conversationID = conversationID
        self.activeRunID = activeRunID
    }
}

/// JSON body for `409` when ``expectedPreviousTailHarnessMessageID`` does not match the active transcript tail.
public struct TranscriptTailConflictBody: Codable, Sendable, Equatable {
    public static let errorCode = "transcript_tail_mismatch"

    public let code: String
    public let conversationID: UUID
    public let expectedTailMessageID: UUID
    public let actualTailMessageID: UUID?

    public init(conversationID: UUID, expectedTailMessageID: UUID, actualTailMessageID: UUID?) {
        self.code = Self.errorCode
        self.conversationID = conversationID
        self.expectedTailMessageID = expectedTailMessageID
        self.actualTailMessageID = actualTailMessageID
    }
}

/// JSON body for `409` when ``ConversationPatch/expectedRevision`` does not match ``ModelConversation/controlPlaneRevision``.
public struct ConversationRevisionConflictBody: Codable, Sendable, Equatable {
    public static let errorCode = "revision_mismatch"

    public let code: String
    public let conversationID: UUID
    public let expectedRevision: UInt64
    public let currentRevision: UInt64

    public init(conversationID: UUID, expectedRevision: UInt64, currentRevision: UInt64) {
        self.code = Self.errorCode
        self.conversationID = conversationID
        self.expectedRevision = expectedRevision
        self.currentRevision = currentRevision
    }
}

/// JSON body for `409`/`422` when side-effecting paths require a recorded workspace.
public struct HarnessWorkspaceNotRecordedConflictBody: Codable, Sendable, Equatable {
    public static let errorCode = "harness_workspace_not_recorded"

    public let code: String
    public let conversationID: UUID

    public init(conversationID: UUID) {
        self.code = Self.errorCode
        self.conversationID = conversationID
    }
}
