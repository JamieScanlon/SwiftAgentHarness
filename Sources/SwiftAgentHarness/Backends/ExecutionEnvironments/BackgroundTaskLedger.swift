import Foundation
import Logging

/// How a background command ended.
enum BackgroundTaskOutcome: Codable, Sendable, Equatable {
    case exited(Int32)
    /// Stopped before it finished, such as at its time limit.
    case stopped
    /// The harness process that supervised it ended first.
    case lost
}

/// A background command the model holds an id for, kept until it knows how the command ended.
struct BackgroundTaskRecord: Codable, Sendable, Equatable {
    var taskID: String
    var conversationID: UUID
    var runID: UUID?
    var command: String
    var startedAt: Date
    /// The harness process that supervises it.
    var processEpoch: String
    var processGroup: LeftoverProcessGroup?
    /// Set once it ended and the conversation hasn't been told yet.
    var outcome: BackgroundTaskOutcome?
}

protocol BackgroundTaskStoring: Sendable {
    func load() throws -> [BackgroundTaskRecord]
    func save(_ records: [BackgroundTaskRecord]) throws
}

struct CatalogBackgroundTaskStore: BackgroundTaskStoring {
    static let key = "background_tasks"
    let persistence: any HarnessSessionPersistence

    func load() throws -> [BackgroundTaskRecord] {
        guard let raw = try persistence.getStateMetaValue(key: Self.key) else { return [] }
        return try JSONDecoder().decode([BackgroundTaskRecord].self, from: Data(raw.utf8))
    }

    func save(_ records: [BackgroundTaskRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try persistence.setStateMetaValue(key: Self.key, value: String(decoding: try encoder.encode(records), as: UTF8.self))
    }
}

/// When a conversation may be told about a background command.
enum BackgroundTaskAnnouncementMoment: Sendable, Equatable {
    /// Right now, if no run is in flight.
    case whenIdle
    /// The run is between two model calls.
    case betweenCalls(of: UUID)
    /// Startup: no run has begun yet, and every call an earlier process left open is answered.
    case beforeRunsStart
}

/// Makes what the process registry promised durable. The registry lives in memory, but the model holds task ids and
/// expects to hear of the exit, so each background command has a row until its conversation has been told, once, how
/// it ended. A row an earlier process left behind is reported as ``BackgroundTaskOutcome/lost``.
actor BackgroundTaskLedger {
    /// Tells the conversation. `false` means not now.
    typealias Announce = @Sendable (BackgroundTaskRecord, BackgroundTaskOutcome, BackgroundTaskAnnouncementMoment) async -> Bool

    nonisolated let announcer = LateBound<Announce>()

    private struct Entry {
        var record: BackgroundTaskRecord
        var isAnnouncing = false
        var tryAgain = false
    }

    private static let maxCommandLength = 200

    private let epoch: String
    private let registry: BashProcessRegistry
    private let currentRunID: @Sendable (UUID) async -> UUID?
    private let makeStore: @Sendable () async -> any BackgroundTaskStoring
    private let logger: Logger?
    private var entries: [String: Entry] = [:]
    private var isLoaded = false

    init(
        epoch: String,
        registry: BashProcessRegistry = .shared,
        logger: Logger? = nil,
        currentRunID: @escaping @Sendable (_ conversationID: UUID) async -> UUID? = { _ in nil },
        store: @escaping @Sendable () async -> any BackgroundTaskStoring
    ) {
        self.epoch = epoch
        self.registry = registry
        self.logger = logger
        self.currentRunID = currentRunID
        self.makeStore = store
    }

    /// Remembers a command that was handed to the background, and follows it to its end.
    func started(taskID: String, sessionKey: String, command: String) async {
        guard let conversationID = UUID(uuidString: sessionKey) else { return }
        let runID = await currentRunID(conversationID)
        let group = await registry.processID(id: taskID).flatMap(LeftoverProcessGroup.init(leader:))
        entries[taskID] = Entry(record: BackgroundTaskRecord(
            taskID: taskID,
            conversationID: conversationID,
            runID: runID,
            command: command.count > Self.maxCommandLength ? command.prefix(Self.maxCommandLength) + "…" : command,
            startedAt: Date(),
            processEpoch: epoch,
            processGroup: group
        ))
        await save()
        Task { [registry, weak self] in
            let result = await registry.waitForCompletion(id: taskID, sessionSlug: sessionKey, timeoutSeconds: nil)
            await self?.ended(taskID, result.map { .exited($0.exitCode) } ?? .stopped)
        }
    }

    /// The model already knows how the command ended: it read the exit or stopped the command itself.
    func settled(taskID: String, sessionKey: String) async {
        guard entries[taskID]?.record.conversationID == UUID(uuidString: sessionKey) else { return }
        await drop(taskID)
    }

    /// Takes over what earlier processes left behind: stops what still runs and marks it lost.
    /// - Returns: The conversations that have something to hear.
    func takeOverLeftovers() async -> Set<UUID> {
        await load()
        for (id, entry) in entries where entry.record.processEpoch != epoch && entry.record.outcome == nil {
            entry.record.processGroup?.kill()
            entries[id]?.record.outcome = .lost
        }
        await save()
        return Set(entries.values.filter { $0.record.outcome != nil }.map(\.record.conversationID))
    }

    /// Tells a conversation about the commands that ended and that it hasn't heard of.
    func announce(conversationID: UUID, _ moment: BackgroundTaskAnnouncementMoment) async {
        let ended = entries.values.map(\.record)
            .filter { $0.conversationID == conversationID && $0.outcome != nil }
            .sorted { $0.startedAt < $1.startedAt }
        for record in ended { await announce(record.taskID, moment) }
    }

    private func ended(_ taskID: String, _ outcome: BackgroundTaskOutcome) async {
        guard entries[taskID] != nil else { return }
        entries[taskID]?.record.outcome = outcome
        await save()
        await announce(taskID, .whenIdle)
    }

    private func announce(_ taskID: String, _ moment: BackgroundTaskAnnouncementMoment) async {
        guard entries[taskID]?.isAnnouncing == false else {
            entries[taskID]?.tryAgain = true
            return
        }
        guard let record = entries[taskID]?.record, let outcome = record.outcome, let tell = announcer.value else { return }
        entries[taskID]?.isAnnouncing = true
        var isTold = false
        repeat {
            entries[taskID]?.tryAgain = false
            isTold = await tell(record, outcome, moment)
        } while !isTold && entries[taskID]?.tryAgain == true
        entries[taskID]?.isAnnouncing = false
        if isTold { await drop(taskID) }
    }

    private func drop(_ taskID: String) async {
        guard entries.removeValue(forKey: taskID) != nil else { return }
        await save()
    }

    private func load() async {
        guard !isLoaded else { return }
        let store = await makeStore()
        guard !isLoaded else { return }
        do {
            for record in try store.load() where entries[record.taskID] == nil { entries[record.taskID] = Entry(record: record) }
            isLoaded = true
        } catch {
            logger?.warning("[Exec] background commands from earlier could not be read: \(error)")
        }
    }

    /// Nothing is written until the earlier rows have been read, so they can't be lost to a failed read.
    private func save() async {
        await load()
        let store = await makeStore()
        guard isLoaded else { return }
        do { try store.save(entries.values.map(\.record).sorted { $0.startedAt < $1.startedAt }) } catch {
            logger?.warning("[Exec] background commands could not be saved: \(error)")
        }
    }
}

/// What a conversation is told about a background command that ended.
enum BackgroundTaskNotice {
    static func text(_ outcome: BackgroundTaskOutcome, for record: BackgroundTaskRecord) -> String {
        let task = "background task \(record.taskID) (`\(record.command)`)"
        let body = switch outcome {
        case .exited(let code):
            "The \(task) finished with exit code \(code). Read its output with the process tool."
        case .stopped:
            "The \(task) was stopped before it finished. Its output is gone."
        case .lost:
            "The \(task) was lost when the harness restarted. How far it got is unknown and its output is gone, so don't poll it. "
                + "Check what it changed before you start it again."
        }
        return "\(HarnessInjectedMessagePrefixes.harnessNotice) \(body)"
    }

    /// The same for every notice about one task, so it is written once however often it is tried.
    static func messageID(taskID: String) -> UUID {
        UUID(digesting: "background-task:\(taskID)")
    }
}
