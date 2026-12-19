import Foundation

/// What a settled `code` call did, stored with its result. It never reaches a model or a program. Arguments stay out:
/// they can be large or sensitive, so each line carries only their digest.
public struct CodeReceipt: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable {
        case completed
        case failed
        case timedOut = "timed_out"
        case cancelled
        case interrupted
        /// The program no longer matched its journal, so it wasn't replayed.
        case divergent
    }

    public struct NestedCall: Codable, Sendable, Equatable {
        public enum Outcome: String, Codable, Sendable {
            case ok
            case error
            case denied
            case cancelled
            case interrupted
        }

        public var vmCallId: Int
        public var tool: String
        public var outcome: Outcome
        public var durationMs: Int
        public var argsDigest: String
        /// Set when a person was asked about the call.
        public var approvalId: String?
        /// `true` when its result carried untrusted content.
        public var untrusted: Bool?
    }

    static let maxNestedCalls = 200

    public var outcome: Outcome
    /// Time counted against the program's deadline; parked time is left out.
    public var activeMs: Int
    /// One, plus a replay for every wake and restart.
    public var attempts: Int
    public var engine: String
    /// In issue order, at most 200.
    public var nestedCalls: [NestedCall]
    public var omittedNestedCalls: Int?
    /// Keys committed to the key-value store.
    public var storeWrites: [String]?
    /// Where the output went when it was too long to keep inline.
    public var spilledTo: String?

    init(
        outcome: Outcome,
        activeMs: Int,
        attempts: Int,
        engine: String,
        nestedCalls: [NestedCall],
        storeWrites: [String] = [],
        spilledTo: String? = nil
    ) {
        let ordered = nestedCalls.sorted { $0.vmCallId < $1.vmCallId }
        self.outcome = outcome
        self.activeMs = activeMs
        self.attempts = attempts
        self.engine = engine
        self.nestedCalls = Array(ordered.prefix(Self.maxNestedCalls))
        omittedNestedCalls = ordered.count > Self.maxNestedCalls ? ordered.count - Self.maxNestedCalls : nil
        self.storeWrites = storeWrites.isEmpty ? nil : storeWrites.sorted()
        self.spilledTo = spilledTo
    }

    init(run: CodeModeRun, engine: String, storeWrites: [String] = [], storeFailed: Bool = false) {
        let outcome: Outcome = switch run.ending {
        case .returned: storeFailed ? .failed : .completed
        case .threw: .failed
        case .failed(.limit(.deadline)): .timedOut
        case .failed(.aborted): .cancelled
        case .failed(.divergence): .divergent
        case .failed: .failed
        case .suspended: .interrupted
        }
        self.init(
            outcome: outcome,
            activeMs: run.activeMilliseconds,
            attempts: run.attempts,
            engine: engine,
            nestedCalls: run.nestedCalls.map(NestedCall.init),
            storeWrites: storeWrites
        )
    }

    /// The receipt of a program that ended while it wasn't running, from what its journal kept.
    init(journal: CodeModeJournal, outcome: Outcome) {
        let settled = journal.deliveries.map { delivery in
            NestedCall(
                vmCallId: delivery.callID, tool: delivery.tool, outcome: .init(delivery.status),
                durationMs: delivery.durationMilliseconds, argsDigest: delivery.argumentsHash,
                approvalId: journal.approvalIDs[delivery.callID], untrusted: delivery.untrusted ? true : nil
            )
        }
        let unsettled = journal.unsettled.values.map { call in
            NestedCall(
                vmCallId: call.callID, tool: call.tool, outcome: call.state == .running ? .interrupted : .cancelled,
                durationMs: 0, argsDigest: call.argumentsHash, approvalId: journal.approvalIDs[call.callID]
            )
        }
        self.init(
            outcome: outcome, activeMs: journal.activeMilliseconds, attempts: journal.attempts,
            engine: journal.start.engineFingerprint, nestedCalls: settled + unsettled
        )
    }
}

extension CodeReceipt.NestedCall {
    init(_ record: CodeModeNestedCallRecord) {
        self.init(
            vmCallId: record.callID, tool: record.tool, outcome: Outcome(record.status),
            durationMs: record.durationMilliseconds, argsDigest: CodeModeJournal.hash(record.argumentsJSON),
            approvalId: record.approvalID, untrusted: record.untrusted ? true : nil
        )
    }
}

extension CodeReceipt.NestedCall.Outcome {
    init(_ status: CodeModeNestedCallRecord.Status) {
        self = switch status {
        case .succeeded: .ok
        case .failed: .error
        case .denied: .denied
        case .interrupted: .interrupted
        case .suspended, .cancelled: .cancelled
        }
    }
}
