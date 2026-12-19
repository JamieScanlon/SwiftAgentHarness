import EasyJSON
import Foundation
import Logging

/// What a device last knew about a conversation, from one of its topics.
public struct DeviceCachedTopic: Codable, Sendable {
    /// `conversation/{id}/events` or `conversation/{id}/state`.
    public var topic: String
    /// The payload of the latest message that carried the whole state: for `…/events` a `messagesRefresh`.
    public var value: JSON
    /// Where to resume from.
    public var since: Int?
    public var receivedAt: Date
}

/// Where the cache keeps what it knows. Losing it costs nothing but the offline view.
public protocol DeviceConversationStoring: Sendable {
    func load(_ topic: String) async throws -> DeviceCachedTopic?
    func save(_ entry: DeviceCachedTopic) async throws
    func remove(_ topic: String) async throws
}

/// Keeps one file per topic, in a folder only this app writes.
public struct DeviceConversationFileStore: DeviceConversationStoring {
    private let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func load(_ topic: String) throws -> DeviceCachedTopic? {
        let url = url(for: topic)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(DeviceCachedTopic.self, from: Data(contentsOf: url))
    }

    public func save(_ entry: DeviceCachedTopic) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: url(for: entry.topic), options: .atomic)
    }

    public func remove(_ topic: String) throws {
        let url = url(for: topic)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private func url(for topic: String) -> URL {
        directory.appendingPathComponent(Data(topic.utf8).base64URLEncodedString() + ".json")
    }
}

/// Keeps the conversations a device shows readable while it is offline, and resumes each from where it was.
///
/// Feed it every text frame from the Gateway. It is only ever a cache: what the Gateway sends replaces what it holds, and
/// nothing goes back.
public actor DeviceConversationCache {
    private let store: any DeviceConversationStoring
    private let logger: Logger?
    private var entries: [String: DeviceCachedTopic] = [:]
    /// Topics for which the Gateway has sent the state on this connection.
    private var current: Set<String> = []

    public init(store: any DeviceConversationStoring, logger: Logger? = nil) {
        self.store = store
        self.logger = logger
    }

    /// The last known state, also offline.
    public func entry(for topic: String) async -> DeviceCachedTopic? {
        if let entry = entries[topic] { return entry }
        do {
            let stored = try await store.load(topic)
            if entries[topic] == nil { entries[topic] = stored }
        } catch {
            logger?.warning("[DeviceConversationCache] a cached conversation can't be read: \(error)")
        }
        return entries[topic]
    }

    /// Whether the state is what the Gateway has now, rather than what it had when the device was last connected.
    public func isCurrent(_ topic: String) -> Bool { current.contains(topic) }

    /// Say so when the connection ends. Everything held is then from before.
    public func connectionLost() { current = [] }

    /// The frame that subscribes to a topic, resuming from what is held. The Gateway sends what was missed or, when that
    /// is too long ago, says so and starts over. Either way the whole state follows.
    public func subscription(to topic: String) async -> String {
        DeviceFrameCoding.text(CommClientControlMessage(kind: .subscribe, topic: topic, since: await entry(for: topic)?.since))
    }

    /// Takes a frame from the Gateway.
    /// - Returns: The new state when the frame changed it; `nil` for progress of a running turn and everything else that
    ///   isn't worth keeping.
    @discardableResult
    public func receive(_ text: String) async -> DeviceCachedTopic? {
        guard let message = try? JSONDecoder().decode(CommResourceTopicMessage<JSON>.self, from: Data(text.utf8)),
              let isEvents = Self.isEvents(message.topic) else { return nil }
        guard message.kind != .lagging, let value = message.value else {
            if message.hint == HarnessWireHints.resync { current.remove(message.topic) }
            return nil
        }
        let known = await entry(for: message.topic)
        if isEvents {
            let persisted = [message.messageSeq, message.checkpointSeq].compactMap(\.self).max()
            guard let refresh = Self.refresh(in: value) else {
                // The transcript moved on, and the state with it in it comes in a message of its own.
                if let persisted, var known {
                    known.since = max(persisted, known.since ?? 0)
                    entries[message.topic] = known
                }
                return nil
            }
            // Replayed messages come before newer state that may be held already.
            if message.kind == .event, let persisted, let since = known?.since, persisted < since { return nil }
            return await keep(message, value, since: [refresh.latestTranscriptSequence, persisted].compactMap(\.self).max())
        }
        return await keep(message, value, since: message.seq)
    }

    /// Drops a conversation the device no longer shows.
    public func forget(_ topic: String) async throws {
        entries[topic] = nil
        current.remove(topic)
        try await store.remove(topic)
    }

    private func keep(_ message: CommResourceTopicMessage<JSON>, _ value: JSON, since: Int?) async -> DeviceCachedTopic {
        let entry = DeviceCachedTopic(topic: message.topic, value: value, since: since, receivedAt: Date())
        entries[message.topic] = entry
        current.insert(message.topic)
        do {
            try await store.save(entry)
        } catch {
            logger?.warning("[DeviceConversationCache] a conversation can't be cached: \(error)")
        }
        return entry
    }

    /// `nil` for a topic that isn't a conversation's.
    private static func isEvents(_ topic: String) -> Bool? {
        if ConversationTopicFormat.parseConversationEventsTopic(topic) != nil { return true }
        return ConversationTopicFormat.parseConversationStateTopic(topic) == nil ? nil : false
    }

    private struct Refresh: Decodable { var latestTranscriptSequence: Int? }

    /// `nil` when the payload isn't the whole transcript.
    private static func refresh(in value: JSON) -> Refresh? {
        guard case .object(let fields) = value,
              case .string(ConversationTopicEventPayload.SemanticKind.messagesRefresh.rawValue)? = fields["semanticKind"] else { return nil }
        guard case .string(let text)? = fields["jsonUTF8"] else { return Refresh() }
        return (try? JSONDecoder().decode(Refresh.self, from: Data(text.utf8))) ?? Refresh()
    }
}
