import EasyJSON
import Foundation

/// Body of `POST /conversations/{id}/runs/{runId}/signals/{key}`.
public struct SignalRunRequest: Codable, Sendable {
    public var value: JSON
    public var requestId: String?

    public init(value: JSON, requestId: String? = nil) {
        self.value = value
        self.requestId = requestId
    }
}

/// `200` body of a signal delivery: `delivered`, or `duplicate` when the key already holds a value (final).
public struct SignalRunResponse: Codable, Sendable, Equatable {
    public var result: SignalDeliveryResult

    public init(result: SignalDeliveryResult) {
        self.result = result
    }
}

/// `409` codes of the run-control endpoints (signal, pause, resume).
public enum RunControlConflictCode: String, Codable, Sendable, Equatable {
    case runNotInFlight = "run_not_in_flight"
    case signalClosed = "signal_closed"
    case runParked = "run_parked"
    case runNotPaused = "run_not_paused"
    case idempotencyKeyReused = "idempotency_key_reused"
}

public struct RunControlConflictBody: Codable, Sendable, Equatable {
    public let code: RunControlConflictCode
    public let runId: UUID

    public init(code: RunControlConflictCode, runId: UUID) {
        self.code = code
        self.runId = runId
    }
}

/// Body of `POST /conversations/{id}/pause`. `until` is a Unix time in milliseconds.
public struct PauseRunRequest: Codable, Sendable {
    public var runId: UUID
    public var until: Date?
    public var requestId: String?

    public init(runId: UUID, until: Date? = nil, requestId: String? = nil) {
        self.runId = runId
        self.until = until
        self.requestId = requestId
    }

    private enum CodingKeys: String, CodingKey {
        case runId, until, requestId
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runId = try container.decode(UUID.self, forKey: .runId)
        until = try container.decodeIfPresent(Double.self, forKey: .until).map(Date.init(unixMilliseconds:))
        requestId = try container.decodeIfPresent(String.self, forKey: .requestId)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(runId, forKey: .runId)
        try container.encodeIfPresent(until?.unixMilliseconds, forKey: .until)
        try container.encodeIfPresent(requestId, forKey: .requestId)
    }
}

/// Body of `POST /conversations/{id}/resume`.
public struct ResumeRunRequest: Codable, Sendable {
    public var runId: UUID
    public var requestId: String?

    public init(runId: UUID, requestId: String? = nil) {
        self.runId = runId
        self.requestId = requestId
    }
}

/// Where a pause or resume left the run.
public enum RunControlState: String, Codable, Sendable, Equatable {
    case pauseRequested = "pause-requested"
    case running
}

/// `202` body of a pause, `200` body of a resume.
public struct RunControlResponse: Codable, Sendable, Equatable {
    public var runId: UUID
    public var state: RunControlState
    /// When the pause in force resumes by itself, if it is timed. Unix milliseconds on the wire.
    public var until: Date?

    public init(runId: UUID, state: RunControlState, until: Date? = nil) {
        self.runId = runId
        self.state = state
        self.until = until
    }

    private enum CodingKeys: String, CodingKey {
        case runId, state, until
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runId = try container.decode(UUID.self, forKey: .runId)
        state = try container.decode(RunControlState.self, forKey: .state)
        until = try container.decodeIfPresent(Double.self, forKey: .until).map(Date.init(unixMilliseconds:))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(runId, forKey: .runId)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(until?.unixMilliseconds, forKey: .until)
    }
}

/// Why a pause or resume was refused.
public enum RunControlError: Error, Sendable, Equatable {
    /// No run with that id is in flight.
    case runNotInFlight
    /// Pause of a run that is already parked on something else.
    case runParked
    /// Resume of a run that is neither paused nor pause-requested.
    case runNotPaused
    /// The caller may not cancel this run, and so may not pause or resume it.
    case forbidden
    case shuttingDown(retryAfterSeconds: Int)
    /// The process is starting, or its store is failing, and this conversation's records can't be read yet.
    case recordsUnavailable(retryAfterSeconds: Int)
    /// A pause `until` that is not in the future, or is further ahead than the longest park allowed.
    case invalidUntil
    /// The request id was already used for the other of pause and resume.
    case requestIdReused
}
