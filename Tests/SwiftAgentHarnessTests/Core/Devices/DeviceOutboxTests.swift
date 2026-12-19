import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: the outbox on a device")
struct DeviceOutboxTests {
    /// A Gateway that answers from a script and remembers what it was asked.
    private final class Gateway: Sendable {
        private struct State {
            var requests: [DeviceRequest] = []
            var answer: @Sendable (DeviceRequest) throws -> (Int, String) = { _ in (201, #"{"disposition":"started"}"#) }
        }
        private let state = Mutex(State())
        var requests: [DeviceRequest] { state.withLock { $0.requests } }
        var bodies: [String] { requests.map { String(decoding: $0.body, as: UTF8.self) } }
        func answers(_ answer: @escaping @Sendable (DeviceRequest) throws -> (Int, String)) { state.withLock { $0.answer = answer } }

        @Sendable func send(_ request: DeviceRequest) async throws -> DeviceResponse {
            let answer = state.withLock { state in
                state.requests.append(request)
                return state.answer
            }
            let (status, body) = try answer(request)
            return DeviceResponse(status: status, body: Data(body.utf8))
        }
    }

    private struct Offline: Error {}

    private final class MemoryStore: DeviceOutboxStoring {
        struct Full: Error {}
        private let state = Mutex<(items: [DeviceOutboxItem], isFull: Bool)>(([], false))
        var items: [DeviceOutboxItem] { state.withLock { $0.items } }
        func fill() { state.withLock { $0.isFull = true } }
        func load() -> [DeviceOutboxItem] { items }
        func save(_ items: [DeviceOutboxItem]) throws {
            try state.withLock { state in
                if state.isFull { throw Full() }
                state.items = items
            }
        }
    }

    private let gateway = Gateway()
    private let store = MemoryStore()
    private let chat = UUID()
    private var outbox: DeviceOutbox { DeviceOutbox(store: store, send: gateway.send) }

    private func message(_ text: String, in conversation: UUID? = nil) -> DeviceOutboxItem.Content {
        .message(.init(conversationId: conversation ?? chat, text: text))
    }

    @Test("Messages written offline survive the app, and go out once each, in order, under the id they were queued with")
    func offlineMessages() async throws {
        gateway.answers { _ in throw Offline() }
        let first = outbox
        let ids = [try await first.add(message("one")).id, try await first.add(message("two")).id]
        try await first.flush()
        #expect(gateway.requests.count == 1, "with no connection there is no point in trying the rest")
        #expect(try await first.items().map(\.state) == [.queued, .queued])

        // The app starts again. The first answer gets lost, so the message is sent twice with the same id.
        let lost = Mutex(true)
        gateway.answers { _ in
            if lost.withLock({ defer { $0 = false }; return $0 }) { throw Offline() }
            return (202, #"{"disposition":"followup"}"#)
        }
        let second = outbox
        try await second.flush()
        try await second.flush()
        let sent = gateway.requests.dropFirst()
        #expect(sent.map { $0.headers["Idempotency-Key"] } == [ids[0], ids[0], ids[1]])
        #expect(sent.allSatisfy { $0.path == "/api/conversations/\(chat.uuidString)/messages" && $0.headers["If-Match"] == "*" })
        #expect(try await second.items().isEmpty && store.items.isEmpty)
    }

    @Test("A busy conversation holds back its own messages and nobody else's, least of all an answer it may be waiting for")
    func busy() async throws {
        let chat = chat
        gateway.answers { request in
            request.path.contains(chat.uuidString) ? (409, #"{"code":"RunInProgress","message":"busy"}"#) : (200, #"{"result":"delivered","status":"approved"}"#)
        }
        let outbox = outbox
        let other = UUID()
        try await outbox.add(message("one"))
        try await outbox.add(message("two"))
        try await outbox.add(message("elsewhere", in: other))
        let answer = try await outbox.add(.answer(.init(approvalId: "tool|a b|user", decision: .allowOnce)))
        try await outbox.flush()
        #expect(gateway.requests.map(\.path) == [
            "/api/approvals/tool%7Ca%20b%7Cuser", "/api/conversations/\(chat.uuidString)/messages", "/api/conversations/\(other.uuidString)/messages",
        ])
        let left = try await outbox.items()
        #expect(left.map(\.state) == [.queued, .queued, .settled(.delivered(approved: true))])
        try await outbox.discard(answer.id)
        #expect(try await outbox.items().count == 2)
    }

    @Test("An answer is nothing but queued until the Gateway says what became of it", arguments: [
        (200, #"{"result":"delivered","status":"denied"}"#, DeviceOutboxItem.State.settled(.delivered(approved: false))),
        (200, #"{"result":"duplicate","status":"approved"}"#, .settled(.duplicate(approved: true))),
        (200, "", .settled(.delivered(approved: false))),
        (409, #"{"code":"ApprovalClosed","message":"late"}"#, .settled(.closed)),
        (404, #"{"message":"Approval not found"}"#, .settled(.closed)),
        (401, #"{"code":"DeviceProofRejected","message":"verify again"}"#, .rejected(code: "DeviceProofRejected", message: "verify again")),
        (403, #"{"code":"DeviceNotPermitted","message":"no"}"#, .rejected(code: "DeviceNotPermitted", message: "no")),
        (401, #"{"code":"DeviceTokenExpired","message":"sign in"}"#, .queued),
        (503, "", .queued),
    ])
    func answers(status: Int, body: String, expected: DeviceOutboxItem.State) async throws {
        gateway.answers { _ in throw Offline() }
        let outbox = outbox
        try await outbox.add(.answer(.init(approvalId: "x", decision: .deny)))
        try await outbox.flush()
        #expect(try await outbox.items().map(\.state) == [.queued])
        gateway.answers { _ in (status, body) }
        try await outbox.flush()
        #expect(try await outbox.items().map(\.state) == [expected])
        #expect(store.items.map(\.state) == [expected])
    }

    @Test("A refused message stays visible, lets the next one through, and can be sent again")
    func rejected() async throws {
        gateway.answers { String(decoding: $0.body, as: UTF8.self).contains("bad") ? (422, #"{"code":"InputBlocked","message":"blocked"}"#) : (201, "{}") }
        let outbox = outbox
        let bad = try await outbox.add(message("bad"))
        try await outbox.add(message("good"))
        try await outbox.flush()
        #expect(try await outbox.items().map(\.state) == [.rejected(code: "InputBlocked", message: "blocked")])
        gateway.answers { _ in (201, "{}") }
        try await outbox.flush()
        #expect(gateway.requests.count == 2, "nothing refused is sent again unasked")
        try await outbox.retry(bad.id)
        try await outbox.flush()
        #expect(try await outbox.items().isEmpty)
    }

    @Test("Something that can't be stored isn't queued")
    func storeFails() async throws {
        let outbox = outbox
        store.fill()
        await #expect(throws: MemoryStore.Full.self) { try await outbox.add(message("one")) }
        #expect(try await outbox.items().isEmpty)
    }

    @Test("Watching the list shows each change")
    func changes() async throws {
        let outbox = outbox
        var changes = try await outbox.changes().makeAsyncIterator()
        #expect(await changes.next()?.isEmpty == true)
        try await outbox.add(message("one"))
        #expect(await changes.next()?.map(\.state) == [.queued])
        try await outbox.flush()
        #expect(await changes.next()?.isEmpty == true)
    }

    @Test("The file store keeps every kind of item")
    func fileStore() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "outbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DeviceOutboxFileStore(url: folder.appending(path: "outbox.json"))
        #expect(try store.load().isEmpty)
        let items = [
            DeviceOutboxItem(id: "1", content: message("hi"), queuedAt: Date(timeIntervalSince1970: 1), state: .queued),
            DeviceOutboxItem(
                id: "2", content: .answer(.init(approvalId: "a", decision: .allowAlways, verification: .init(signature: "s", nonce: "n", signedAt: 4))),
                queuedAt: Date(timeIntervalSince1970: 2), state: .settled(.duplicate(approved: false))
            ),
        ]
        try store.save(items)
        #expect(try DeviceOutboxFileStore(url: folder.appending(path: "outbox.json")).load() == items)
    }
}

@Suite("Devices: conversations kept on a device")
struct DeviceConversationCacheTests {
    private actor Store: DeviceConversationStoring {
        private var entries: [String: DeviceCachedTopic] = [:]
        func load(_ topic: String) -> DeviceCachedTopic? { entries[topic] }
        func save(_ entry: DeviceCachedTopic) { entries[entry.topic] = entry }
        func remove(_ topic: String) { entries[topic] = nil }
    }

    private let store = Store()
    private let conversation = UUID()
    private var topic: String { ConversationTopicFormat.topic(conversationID: conversation) }

    private static func refresh(_ text: String, _ sequence: Int) -> ConversationTopicEventPayload {
        .messagesRefreshJSONUTF8(ConversationTopicWireEncoding.messagesRefreshJSONUTF8(
            from: [Message(id: UUID(), role: .assistant, content: text)], latestTranscriptSequence: sequence
        ))
    }

    private func text(_ entry: DeviceCachedTopic?) -> String? {
        guard case .object(let fields)? = entry?.value, case .string(let text)? = fields["jsonUTF8"] else { return nil }
        return text.components(separatedBy: "\"").first { $0.hasPrefix("says") }
    }

    private func since(_ cache: DeviceConversationCache, _ topic: String) async throws -> Int? {
        let frame = try JSONDecoder().decode(CommClientControlMessage.self, from: Data(await cache.subscription(to: topic).utf8))
        #expect(frame.kind == .subscribe && frame.topic == topic)
        return frame.since
    }

    @Test("What a hub sends is readable offline and after a restart, and the next subscribe resumes from there")
    func throughAHub() async throws {
        let hub = ConversationEventsTopicHub()
        let cache = DeviceConversationCache(store: store)
        #expect(try await since(cache, topic) == nil)
        let token = await hub.registerConnection { await cache.receive($0.json) }
        try await hub.subscribe(
            token: token, conversationID: conversation, since: nil, transcriptReplay: .empty,
            snapshotMessagesJSONUTF8: { _ in Self.refresh("says one", 3).jsonUTF8! }, snapshotTranscriptSequence: 3
        )
        #expect(text(await cache.entry(for: topic)) == "says one")
        #expect(await cache.isCurrent(topic))
        await hub.broadcastTransient(conversationID: conversation, payload: .contentDeltaJSONUTF8("{}"), runID: UUID(), modelCallId: nil)
        #expect(text(await cache.entry(for: topic)) == "says one")
        await hub.broadcastPersisted(conversationID: conversation, payload: Self.refresh("says two", 5), transcriptSequence: 5)
        #expect(text(await cache.entry(for: topic)) == "says two")
        #expect(try await since(cache, topic) == 5)

        await cache.connectionLost()
        #expect(await !cache.isCurrent(topic))
        let restarted = DeviceConversationCache(store: store)
        #expect(text(await restarted.entry(for: topic)) == "says two")
        #expect(try await since(restarted, topic) == 5)
        try await restarted.forget(topic)
        #expect(await DeviceConversationCache(store: store).entry(for: topic) == nil)
    }

    @Test("When too much was missed the old state stays readable, marked as old, until the new one arrives")
    func lagging() async throws {
        let cache = DeviceConversationCache(store: store)
        func take(_ message: CommResourceTopicMessage<ConversationTopicEventPayload>) async -> DeviceCachedTopic? {
            await cache.receive(DeviceFrameCoding.text(message))
        }
        #expect(await take(.init(snapshot: topic, seq: 9, value: Self.refresh("says old", 9))) != nil)
        // A replayed message from before what is held already changes nothing.
        #expect(await take(.init(event: topic, seq: 4, value: Self.refresh("says older", 4), messageSeq: 4)) == nil)
        #expect(await take(.init(lagging: topic, seq: 50, hint: HarnessWireHints.flowPressure)) == nil)
        #expect(await cache.isCurrent(topic))
        #expect(await take(.init(lagging: topic, seq: 50, hint: HarnessWireHints.resync)) == nil)
        #expect(await !cache.isCurrent(topic))
        #expect(text(await cache.entry(for: topic)) == "says old")
        #expect(await take(.init(snapshot: topic, seq: 50, value: Self.refresh("says new", 2))) != nil, "a snapshot always wins")
        #expect(text(await cache.entry(for: topic)) == "says new")
        #expect(await cache.isCurrent(topic))
    }

    @Test("A conversation's state topic is kept, and topics that aren't a conversation's are left alone")
    func otherTopics() async throws {
        let cache = DeviceConversationCache(store: store)
        let state = "conversation/\(conversation.uuidString)/state"
        let message = CommResourceTopicMessage(event: state, seq: 7, value: ["phase": "idle"])
        #expect(await cache.receive(DeviceFrameCoding.text(message)) != nil)
        #expect(try await since(cache, state) == 7)
        #expect(await cache.receive(DeviceFrameCoding.text(CommResourceTopicMessage(event: "attention", seq: 7, value: ["a": "b"]))) == nil)
        #expect(await cache.receive(#"{"kind":"approvals","approvals":[]}"#) == nil)
    }

    @Test("The file store keeps topics apart")
    func fileStore() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DeviceConversationFileStore(directory: folder)
        #expect(try store.load("a/b") == nil)
        for (topic, since) in [("a/b", 1), ("a_b", 2)] {
            try store.save(.init(topic: topic, value: .string(topic), since: since, receivedAt: Date()))
        }
        #expect(try store.load("a/b")?.since == 1 && store.load("a_b")?.since == 2)
        try store.remove("a/b")
        try store.remove("a/b")
        #expect(try store.load("a/b") == nil)
    }
}
