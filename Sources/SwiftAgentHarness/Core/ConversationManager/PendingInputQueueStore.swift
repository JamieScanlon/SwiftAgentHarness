import Foundation
import Synchronization

/// A remembered `Idempotency-Key` response, scoped to the submitting principal.
struct PendingInputIdempotencyRecord: Codable, Sendable, Equatable {
    var key: String
    var principal: String
    var bodyDigest: String
    var response: AppendInputResponseBody
    var expiresAt: Date
}

/// What outlives the conversation's latest run once it ends: whose authority it ran under, which a later `continue` of
/// it needs, and the options it opened with, which that `continue` inherits. Private, like the in-flight record.
struct LastRunRecord: Codable, Sendable, Equatable {
    var runId: UUID
    /// The run chain's opener: a continued run's in-flight record carries the opener's capture, never the sender's.
    var requester: RequesterCapture
    var runOptions: PendingInputRunOptions?
}

/// One conversation's durable admission state: the pending queue, retained idempotency keys, the run in flight with
/// its waits, and the requester of the run that ended last.
struct PendingInputQueueRecord: Codable, Sendable, Equatable {
    var conversationId: UUID
    var inputs: [PendingInput]
    var idempotency: [PendingInputIdempotencyRecord]
    /// The open run's private recovery record. Kept in the same catalog value as the queue and the request ids,
    /// so a followup start (queue entry, in-flight record, request id) commits in one write.
    var inFlight: InFlightRunRecord?
    /// Kept until a later run ends. Readers match it by run id, so a run that ended without a capture has none.
    var lastRun: LastRunRecord?
    /// The open run's stored waits. A park outlives the process that wrote it; only a wake reruns its call.
    var parks: [ParkRecord]
    /// Signal values committed for the open run, and its keys that closed.
    var signals: [StoredSignal]

    init(
        conversationId: UUID,
        inputs: [PendingInput] = [],
        idempotency: [PendingInputIdempotencyRecord] = [],
        inFlight: InFlightRunRecord? = nil,
        lastRun: LastRunRecord? = nil,
        parks: [ParkRecord] = [],
        signals: [StoredSignal] = []
    ) {
        self.conversationId = conversationId
        self.inputs = inputs
        self.idempotency = idempotency
        self.inFlight = inFlight
        self.lastRun = lastRun
        self.parks = parks
        self.signals = signals
    }

    private enum CodingKeys: String, CodingKey {
        case conversationId, inputs, idempotency, inFlight, lastRun, parks, signals
    }

    /// What stores written before ``LastRunRecord`` kept instead: the openers of recent runs, newest last.
    private enum LegacyCodingKeys: String, CodingKey {
        case runChains
    }

    private struct LegacyRunChain: Decodable {
        var runId: UUID
        var chainOpener: InputSubmitter
        var runOptions: PendingInputRunOptions?
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decode(UUID.self, forKey: .conversationId)
        inputs = try c.decodeIfPresent([PendingInput].self, forKey: .inputs) ?? []
        idempotency = try c.decodeIfPresent([PendingInputIdempotencyRecord].self, forKey: .idempotency) ?? []
        inFlight = try c.decodeIfPresent(InFlightRunRecord.self, forKey: .inFlight)
        lastRun = try c.decodeIfPresent(LastRunRecord.self, forKey: .lastRun)
        parks = try c.decodeIfPresent([ParkRecord].self, forKey: .parks) ?? []
        signals = try c.decodeIfPresent([StoredSignal].self, forKey: .signals) ?? []
        if lastRun == nil,
           let chain = try decoder.container(keyedBy: LegacyCodingKeys.self).decodeIfPresent([LegacyRunChain].self, forKey: .runChains)?.last {
            lastRun = LastRunRecord(runId: chain.runId, requester: RequesterCapture(submitter: chain.chainOpener), runOptions: chain.runOptions)
        }
    }

    var isEmpty: Bool {
        inputs.isEmpty && idempotency.isEmpty && inFlight == nil && lastRun == nil && parks.isEmpty && signals.isEmpty
    }

    /// Clears the in-flight record of a run that reached its terminal entry, keeping its requester as ``lastRun``.
    mutating func retireInFlight(runID: UUID) {
        guard let ended = inFlight, ended.runId == runID else { return }
        lastRun = ended.requester.map { LastRunRecord(runId: runID, requester: $0, runOptions: ended.runOptions) }
        inFlight = nil
    }
}

/// Durable home of the pending-input queue. Queued input lives in the catalog, never in `rawEvents`, until delivery.
protocol PendingInputQueueStoring: Sendable {
    func load(conversationID: UUID) throws -> PendingInputQueueRecord?
    func save(_ record: PendingInputQueueRecord) throws
}

/// Stores each conversation's queue as one JSON value in the catalog's `state_meta` table.
struct CatalogPendingInputQueueStore: PendingInputQueueStoring {
    let read: @Sendable (String) throws -> String?
    let write: @Sendable (String, String) throws -> Void

    init(
        read: @escaping @Sendable (String) throws -> String?,
        write: @escaping @Sendable (String, String) throws -> Void
    ) {
        self.read = read
        self.write = write
    }

    init(persistence: any HarnessSessionPersistence) {
        self.init(
            read: { try persistence.getStateMetaValue(key: $0) },
            write: { try persistence.setStateMetaValue(key: $0, value: $1) }
        )
    }

    static func key(for conversationID: UUID) -> String {
        "pending_inputs.\(conversationID.uuidString.lowercased())"
    }

    func load(conversationID: UUID) throws -> PendingInputQueueRecord? {
        guard let raw = try read(Self.key(for: conversationID)), let data = raw.data(using: .utf8) else {
            return nil
        }
        return try Self.decoder.decode(PendingInputQueueRecord.self, from: data)
    }

    func save(_ record: PendingInputQueueRecord) throws {
        let data = try Self.encoder.encode(record)
        try write(Self.key(for: record.conversationId), String(decoding: data, as: UTF8.self))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

/// Process-local queue store for tests and hosts without a catalog.
final class InMemoryPendingInputQueueStore: PendingInputQueueStoring {
    private let records = Mutex<[UUID: PendingInputQueueRecord]>([:])

    init() {}

    func load(conversationID: UUID) throws -> PendingInputQueueRecord? {
        records.withLock { $0[conversationID] }
    }

    func save(_ record: PendingInputQueueRecord) throws {
        records.withLock { $0[record.conversationId] = record }
    }
}
