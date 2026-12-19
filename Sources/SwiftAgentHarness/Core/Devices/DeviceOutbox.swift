import Foundation
import Logging

/// A request for the Gateway's REST API, for whatever HTTP client the app uses. `path` starts with `/api`.
public struct DeviceRequest: Sendable, Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data
}

public struct DeviceResponse: Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// Something the person did on this device that the Gateway hasn't confirmed.
public struct DeviceOutboxItem: Codable, Sendable, Equatable, Identifiable {
    public struct Message: Codable, Sendable, Equatable {
        public var conversationId: UUID
        public var text: String
        public var imageNames: [String]
        /// What to do when a run is in flight; unset, the conversation decides.
        public var delivery: InputDelivery?

        public init(conversationId: UUID, text: String, imageNames: [String] = [], delivery: InputDelivery? = nil) {
            self.conversationId = conversationId
            self.text = text
            self.imageNames = imageNames
            self.delivery = delivery
        }
    }

    public struct Answer: Codable, Sendable, Equatable {
        public enum Decision: String, Codable, Sendable { case allowOnce, allowAlways, deny }

        public var approvalId: String
        public var decision: Decision
        /// For an approval whose card says ``DeviceApprovalCard/Authority/needsVerification``. It only holds for five
        /// minutes, so an answer that waited longer is rejected and the person has to verify again.
        public var verification: ApprovingDevice.Verification?

        public init(approvalId: String, decision: Decision, verification: ApprovingDevice.Verification? = nil) {
            self.approvalId = approvalId
            self.decision = decision
            self.verification = verification
        }
    }

    public enum Content: Codable, Sendable, Equatable {
        case message(Message)
        case answer(Answer)
    }

    /// What became of an answer. Only ``delivered`` means that this answer counted.
    public enum Outcome: Codable, Sendable, Equatable {
        case delivered(approved: Bool)
        /// Another answer came first, and this is what it said.
        case duplicate(approved: Bool)
        /// Nobody waits for an answer any more.
        case closed
    }

    public enum State: Codable, Sendable, Equatable {
        /// Show it as queued. An answer in this state has decided nothing yet.
        case queued
        /// The Gateway settled an answer. Show the outcome, then call ``DeviceOutbox/discard(_:)``.
        case settled(Outcome)
        /// The Gateway won't take it, however often it is sent.
        case rejected(code: String?, message: String)
    }

    /// Sent with a message as its request id, so however often it is sent it is posted once.
    public var id: String
    public var content: Content
    public var queuedAt: Date
    public var state: State
}

/// Where the outbox keeps its items. `save` must not return before they would survive a crash.
public protocol DeviceOutboxStoring: Sendable {
    func load() async throws -> [DeviceOutboxItem]
    func save(_ items: [DeviceOutboxItem]) async throws
}

/// Keeps the items in one file that only this app writes.
public struct DeviceOutboxFileStore: DeviceOutboxStoring {
    private let url: URL

    public init(url: URL) { self.url = url }

    public func load() throws -> [DeviceOutboxItem] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([DeviceOutboxItem].self, from: Data(contentsOf: url))
    }

    public func save(_ items: [DeviceOutboxItem]) throws {
        try DurableFile.write(JSONEncoder().encode(items), to: url)
    }
}

/// Holds what the person sends from a device until the Gateway has it, for apps that run on the owner's devices.
///
/// Messages leave in the order they were written. Answers to approvals don't wait behind messages, because a message may
/// be waiting for the very run that an answer unblocks.
public actor DeviceOutbox {
    /// Sends one request and returns whatever the Gateway answered. Throws only when no answer came.
    public typealias Send = @Sendable (DeviceRequest) async throws -> DeviceResponse

    private enum Verdict {
        case accepted
        case settled(DeviceOutboxItem.Outcome)
        case rejected(code: String?, message: String)
        /// Not now: this conversation is busy.
        case busy
        /// Nothing gets through now.
        case unreachable
    }

    private let store: any DeviceOutboxStoring
    private let logger: Logger?
    private let send: Send
    private var loaded: [DeviceOutboxItem]?
    private var isFlushing = false
    private var flushAgain = false
    private var observers: [UUID: AsyncStream<[DeviceOutboxItem]>.Continuation] = [:]

    public init(store: any DeviceOutboxStoring, logger: Logger? = nil, send: @escaping Send) {
        self.store = store
        self.logger = logger
        self.send = send
    }

    /// Everything that isn't done, oldest first. A message leaves the list once the Gateway has it, because it then shows
    /// in the conversation.
    public func items() async throws -> [DeviceOutboxItem] { try await load() }

    /// The list now and after every change.
    public func changes() async throws -> AsyncStream<[DeviceOutboxItem]> {
        let items = try await load()
        let (stream, continuation) = AsyncStream.makeStream(of: [DeviceOutboxItem].self)
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        continuation.yield(loaded ?? items)
        return stream
    }

    /// Queues a message or an answer. Once this returns it is stored; call ``flush()`` to send it.
    @discardableResult
    public func add(_ content: DeviceOutboxItem.Content) async throws -> DeviceOutboxItem {
        _ = try await load()
        let item = DeviceOutboxItem(id: UUID().uuidString.lowercased(), content: content, queuedAt: Date(), state: .queued)
        loaded?.append(item)
        do {
            try await save()
        } catch {
            loaded?.removeAll { $0.id == item.id }
            throw error
        }
        return item
    }

    /// Forgets an item. One that is still queued may have reached the Gateway already, if its answer got lost.
    public func discard(_ id: String) async throws {
        _ = try await load()
        loaded?.removeAll { $0.id == id }
        try await save()
    }

    /// Queues a rejected item again, under the same id and in its old place.
    public func retry(_ id: String) async throws {
        guard let index = try await load().firstIndex(where: { $0.id == id }), case .rejected? = loaded?[index].state else { return }
        loaded?[index].state = .queued
        try await save()
    }

    /// Sends what is queued. Call it after adding something, after reconnecting, and when a run has ended. Returns when
    /// everything has gone out or the rest has to wait.
    public func flush() async throws {
        guard !isFlushing else {
            flushAgain = true
            return
        }
        isFlushing = true
        defer { isFlushing = false }
        repeat {
            flushAgain = false
            var busy: Set<UUID> = []
            while let item = Self.next(in: try await load(), skipping: busy) {
                switch await submit(item) {
                case .accepted: loaded?.removeAll { $0.id == item.id }
                case .settled(let outcome): update(item.id, .settled(outcome))
                case .rejected(let code, let message): update(item.id, .rejected(code: code, message: message))
                case .busy:
                    if case .message(let message) = item.content { busy.insert(message.conversationId) }
                    continue
                case .unreachable: return
                }
                try await save()
            }
        } while flushAgain
    }

    // MARK: - Private

    private static func next(in items: [DeviceOutboxItem], skipping busy: Set<UUID>) -> DeviceOutboxItem? {
        let queued = items.filter { $0.state == .queued }
        let answer = queued.first { if case .answer = $0.content { true } else { false } }
        return answer ?? queued.first {
            if case .message(let message) = $0.content { !busy.contains(message.conversationId) } else { false }
        }
    }

    private func submit(_ item: DeviceOutboxItem) async -> Verdict {
        let response: DeviceResponse
        do {
            response = try await send(Self.request(for: item))
        } catch {
            logger?.debug("[DeviceOutbox] the Gateway didn't answer: \(error)")
            return .unreachable
        }
        return Self.verdict(on: item, response)
    }

    static func request(for item: DeviceOutboxItem) throws -> DeviceRequest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var headers = ["Content-Type": "application/json"]
        switch item.content {
        case .message(let message):
            headers["Idempotency-Key"] = item.id
            // What was written offline goes after whatever has been said since.
            headers["If-Match"] = "*"
            let body = MessageBody(message: message.text, imageNames: message.imageNames, delivery: message.delivery)
            return DeviceRequest(
                method: "POST", path: "/api/conversations/\(message.conversationId.uuidString)/messages",
                headers: headers, body: try encoder.encode(body)
            )
        case .answer(let answer):
            let id = answer.approvalId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            let body = AnswerBody(decision: answer.decision, verification: answer.verification)
            return DeviceRequest(method: "POST", path: "/api/approvals/\(id)", headers: headers, body: try encoder.encode(body))
        }
    }

    private struct MessageBody: Encodable {
        var message: String
        var imageNames: [String]
        var delivery: InputDelivery?
    }

    private struct AnswerBody: Encodable {
        var decision: DeviceOutboxItem.Answer.Decision
        var verification: ApprovingDevice.Verification?
    }

    private struct Reply: Decodable {
        var code: String?
        var message: String?
        var result: String?
        var status: String?
    }

    private static func verdict(on item: DeviceOutboxItem, _ response: DeviceResponse) -> Verdict {
        let reply = try? JSONDecoder().decode(Reply.self, from: response.body)
        switch (response.status, reply?.code) {
        case (200..<300, _):
            guard case .answer(let answer) = item.content else { return .accepted }
            let approved = reply?.status.map { $0 == "approved" } ?? (answer.decision != .deny)
            return .settled(reply?.result == "duplicate" ? .duplicate(approved: approved) : .delivered(approved: approved))
        // Signing in again, or waiting, can help. The item itself is fine.
        case (401, "DeviceTokenExpired"), (401, "DeviceRevoked"), (401, "CredentialRequired"), (408, _), (429, _), (500..., _):
            return .unreachable
        default: break
        }
        switch (item.content, response.status, reply?.code) {
        case (.message, 409, "RunInProgress"), (.message, 409, "InputQueueFull"): return .busy
        case (.answer, 404, _), (.answer, _, "ApprovalClosed"): return .settled(.closed)
        default: break
        }
        return .rejected(code: reply?.code, message: reply?.message ?? "The Gateway refused this (\(response.status)).")
    }

    private func update(_ id: String, _ state: DeviceOutboxItem.State) {
        guard let index = loaded?.firstIndex(where: { $0.id == id }) else { return }
        loaded?[index].state = state
    }

    @discardableResult
    private func load() async throws -> [DeviceOutboxItem] {
        if let loaded { return loaded }
        let stored = try await store.load()
        // Another call may have loaded and changed them meanwhile.
        let items = loaded ?? stored
        loaded = items
        return items
    }

    private func save() async throws {
        let items = loaded ?? []
        for observer in observers.values { observer.yield(items) }
        try await store.save(items)
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
}
