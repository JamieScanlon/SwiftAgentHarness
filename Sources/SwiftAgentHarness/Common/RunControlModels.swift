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
}

public struct RunControlConflictBody: Codable, Sendable, Equatable {
    public let code: RunControlConflictCode
    public let runId: UUID

    public init(code: RunControlConflictCode, runId: UUID) {
        self.code = code
        self.runId = runId
    }
}
