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

/// The original opener of the run chain a run belongs to, which `continue` authority keys on.
struct PendingInputRunChain: Codable, Sendable, Equatable {
    var runId: UUID
    var chainOpener: InputSubmitter
    /// The run options the run opened with, which a `continue` of it inherits.
    var runOptions: PendingInputRunOptions?
}

/// One conversation's durable admission state: the pending queue, retained idempotency keys, and the chain openers
/// of its most recent runs.
struct PendingInputQueueRecord: Codable, Sendable, Equatable {
    static let retainedRunChains = 16

    var conversationId: UUID
    var inputs: [PendingInput]
    var idempotency: [PendingInputIdempotencyRecord]
    var runChains: [PendingInputRunChain]
    /// The open run's private recovery record. Kept in the same catalog value as the queue and the request ids,
    /// so a followup start (queue entry, in-flight record, request id) commits in one write.
    var inFlight: InFlightRunRecord?
    /// The open run's stored waits. A park outlives the process that wrote it; only a wake reruns its call.
    var parks: [ParkRecord]
    /// Signal values committed for the open run, and its keys that closed.
    var signals: [StoredSignal]

    init(
        conversationId: UUID,
        inputs: [PendingInput] = [],
        idempotency: [PendingInputIdempotencyRecord] = [],
        runChains: [PendingInputRunChain] = [],
        inFlight: InFlightRunRecord? = nil,
        parks: [ParkRecord] = [],
        signals: [StoredSignal] = []
    ) {
        self.conversationId = conversationId
        self.inputs = inputs
        self.idempotency = idempotency
        self.runChains = runChains
        self.inFlight = inFlight
        self.parks = parks
        self.signals = signals
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decode(UUID.self, forKey: .conversationId)
        inputs = try c.decodeIfPresent([PendingInput].self, forKey: .inputs) ?? []
        idempotency = try c.decodeIfPresent([PendingInputIdempotencyRecord].self, forKey: .idempotency) ?? []
        runChains = try c.decodeIfPresent([PendingInputRunChain].self, forKey: .runChains) ?? []
        inFlight = try c.decodeIfPresent(InFlightRunRecord.self, forKey: .inFlight)
        parks = try c.decodeIfPresent([ParkRecord].self, forKey: .parks) ?? []
        signals = try c.decodeIfPresent([StoredSignal].self, forKey: .signals) ?? []
    }

    var isEmpty: Bool { inputs.isEmpty && idempotency.isEmpty && runChains.isEmpty && inFlight == nil && parks.isEmpty && signals.isEmpty }

    mutating func rememberRunChain(_ chain: PendingInputRunChain) {
        runChains.removeAll { $0.runId == chain.runId }
        runChains.append(chain)
        if runChains.count > Self.retainedRunChains {
            runChains.removeFirst(runChains.count - Self.retainedRunChains)
        }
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
