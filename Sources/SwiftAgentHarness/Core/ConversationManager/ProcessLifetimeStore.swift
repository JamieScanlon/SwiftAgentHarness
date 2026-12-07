import Foundation
import Synchronization

/// One process start, as restart recovery reads it.
struct ProcessLifetimeRecord: Codable, Sendable, Equatable {
    var epoch: String
    var startedAt: Date
    var version: String?
    /// Set by a clean shutdown. A predecessor left open ended unexpectedly: a crash.
    var closedAt: Date?
}

/// The process lifetimes the catalog remembers. A single-process host: any lifetime other than the current one has
/// ended, and whether it closed tells a graceful restart from a crash.
protocol ProcessLifetimeStoring: Sendable {
    func load() throws -> [ProcessLifetimeRecord]
    func save(_ records: [ProcessLifetimeRecord]) throws
}

struct CatalogProcessLifetimeStore: ProcessLifetimeStoring {
    static let key = "process_lifetimes"
    let read: @Sendable (String) throws -> String?
    let write: @Sendable (String, String) throws -> Void

    init(persistence: any HarnessSessionPersistence) {
        read = { try persistence.getStateMetaValue(key: $0) }
        write = { try persistence.setStateMetaValue(key: $0, value: $1) }
    }

    func load() throws -> [ProcessLifetimeRecord] {
        guard let raw = try read(Self.key), let data = raw.data(using: .utf8) else { return [] }
        return try JSONDecoder().decode([ProcessLifetimeRecord].self, from: data)
    }

    func save(_ records: [ProcessLifetimeRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try write(Self.key, String(decoding: try encoder.encode(records), as: UTF8.self))
    }
}

final class InMemoryProcessLifetimeStore: ProcessLifetimeStoring {
    private let records = Mutex<[ProcessLifetimeRecord]>([])

    func load() throws -> [ProcessLifetimeRecord] { records.withLock { $0 } }
    func save(_ records: [ProcessLifetimeRecord]) throws { self.records.withLock { $0 = records } }
}

/// How a run's recorded process lifetime ended.
enum ProcessLifetimeEnding: Sendable, Equatable {
    /// The lifetime is this process's own: the run is not an orphan.
    case current
    /// Closed by a clean shutdown.
    case graceful
    /// Never closed: the process died.
    case crash
}

/// This process's lifetime and the record of its predecessors.
actor ProcessLifetimeRegistry {
    static let retained = 64

    nonisolated let epoch: String
    private let version: String?
    private var store: any ProcessLifetimeStoring
    private var records: [ProcessLifetimeRecord] = []
    private var opened = false
    private let now: @Sendable () -> Date

    init(
        epoch: String = UUID().uuidString.lowercased(),
        version: String? = nil,
        store: any ProcessLifetimeStoring = InMemoryProcessLifetimeStore(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.epoch = epoch
        self.version = version
        self.store = store
        self.now = now
    }

    /// Switches to the catalog and writes this process's lifetime row, keeping the predecessors it found.
    func open(store: any ProcessLifetimeStoring) {
        self.store = store
        var loaded = (try? store.load()) ?? []
        loaded.removeAll { $0.epoch == epoch }
        loaded.append(ProcessLifetimeRecord(epoch: epoch, startedAt: now(), version: version))
        if loaded.count > Self.retained {
            loaded.removeFirst(loaded.count - Self.retained)
        }
        records = loaded
        opened = true
        try? store.save(records)
    }

    /// Closes this process's lifetime on a clean shutdown.
    func close() {
        if !opened {
            records = (try? store.load()) ?? []
            if !records.contains(where: { $0.epoch == epoch }) {
                records.append(ProcessLifetimeRecord(epoch: epoch, startedAt: now(), version: version))
            }
        }
        for index in records.indices where records[index].epoch == epoch {
            records[index].closedAt = now()
        }
        try? store.save(records)
    }

    /// How the lifetime `epoch` ended. An epoch the catalog no longer remembers counts as a crash: nothing says it
    /// closed cleanly.
    func ending(of epoch: String) -> ProcessLifetimeEnding {
        if epoch == self.epoch { return .current }
        guard let record = records.first(where: { $0.epoch == epoch }) else { return .crash }
        return record.closedAt == nil ? .crash : .graceful
    }
}
