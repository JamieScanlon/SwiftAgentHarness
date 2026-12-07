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

/// One conversation's durable admission state: the pending queue plus retained idempotency keys.
struct PendingInputQueueRecord: Codable, Sendable, Equatable {
    var conversationId: UUID
    var inputs: [PendingInput]
    var idempotency: [PendingInputIdempotencyRecord]

    init(conversationId: UUID, inputs: [PendingInput] = [], idempotency: [PendingInputIdempotencyRecord] = []) {
        self.conversationId = conversationId
        self.inputs = inputs
        self.idempotency = idempotency
    }

    var isEmpty: Bool { inputs.isEmpty && idempotency.isEmpty }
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
