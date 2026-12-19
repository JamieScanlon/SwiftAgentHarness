import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Server-side continuation")
struct ProviderContinuationTests {
    private let endpoint = URL(string: "https://api.example.com/v1")!

    private func message(_ role: MessageRole, _ text: String) -> Message { Message(id: UUID(), role: role, content: text, timestamp: Date(), toolCalls: []) }

    private func config(sessionID: UUID, maxTokens: Int = 1000) -> LLMRequestConfig {
        LLMRequestConfig(maxTokens: maxTokens, additionalParameters: .object([ProviderSessionAffinityWire.sessionIDKey: .string(sessionID.uuidString)]))
    }

    private func wrapper(_ adapter: FakeContinuationAdapter, store: ContinuationStateStore, monitor: CacheStabilityMonitor = CacheStabilityMonitor()) -> ContinuationEncodingLLM {
        ContinuationEncodingLLM(base: adapter, endpoint: endpoint, model: "m", credentialKey: "cred-a", store: store, monitor: monitor, logger: nil)
    }

    @Test("A request that extends the last one sends only the tail; anything else goes out in full")
    func continuesOnExtension() async throws {
        let adapter = FakeContinuationAdapter()
        let store = ContinuationStateStore()
        let llm = wrapper(adapter, store: store)
        let session = UUID()
        var history = [message(.system, "S"), message(.user, "one")]
        let first = try await llm.send(history, config: config(sessionID: session))
        #expect(adapter.calls == [.full(count: 2)])
        history.append(Message(id: UUID(), role: .assistant, content: first.content, timestamp: Date(), toolCalls: []))
        history.append(message(.user, "two"))
        _ = try await llm.send(history, config: config(sessionID: session))
        #expect(adapter.calls.last == .continuing(tail: 1, previous: "r1"))

        var edited = history
        edited[1] = message(.user, "edited")
        _ = try await llm.send(edited + [message(.user, "three")], config: config(sessionID: session))
        #expect(adapter.calls.last == .full(count: 5))

        _ = try await llm.send(history + [message(.assistant, "x"), message(.user, "y")], config: config(sessionID: session, maxTokens: 2000))
        #expect(adapter.calls.last == .full(count: 6))
    }

    @Test("Recorded state is consumed before sending, so it continues each reply at most once")
    func consumeOnce() async throws {
        let store = ContinuationStateStore()
        let key = ContinuationStateStore.key(sessionID: UUID(), credentialKey: "c")
        await store.record(ContinuationState(replyID: "r", messageCount: 2, prefixHash: "h"), for: key)
        #expect(await store.take(key) != nil)
        #expect(await store.take(key) == nil)
    }

    @Test("A thread error falls back once in full; an endpoint without threads turns continuation off for the session")
    func fallbacks() async throws {
        let monitor = CacheStabilityMonitor()
        let store = ContinuationStateStore()
        let adapter = FakeContinuationAdapter(failure: .threadUnavailable("expired"))
        let llm = wrapper(adapter, store: store, monitor: monitor)
        let session = UUID()
        let base = [message(.system, "S"), message(.user, "one")]
        let reply = try await llm.send(base, config: config(sessionID: session))
        let next = base + [Message(id: UUID(), role: .assistant, content: reply.content, timestamp: Date(), toolCalls: []), message(.user, "two")]
        _ = try await llm.send(next, config: config(sessionID: session))
        #expect(adapter.calls.suffix(2) == [.continuing(tail: 1, previous: "r1"), .full(count: 4)])
        #expect(await monitor.continuationFallbacks(sessionKey: session.uuidString).total == 1)

        let unsupported = FakeContinuationAdapter(failure: .unsupported("no threads"))
        let llm2 = wrapper(unsupported, store: store, monitor: monitor)
        let session2 = UUID()
        let r2 = try await llm2.send(base, config: config(sessionID: session2))
        let next2 = base + [Message(id: UUID(), role: .assistant, content: r2.content, timestamp: Date(), toolCalls: []), message(.user, "two")]
        _ = try await llm2.send(next2, config: config(sessionID: session2))
        _ = try await llm2.send(next2 + [message(.assistant, "a"), message(.user, "b")], config: config(sessionID: session2))
        #expect(unsupported.calls.filter { if case .continuing = $0 { return true } else { return false } }.count == 1)
        #expect(await store.isDisabled(ContinuationStateStore.key(sessionID: session2, credentialKey: "cred-a")))
    }

    private func drain(_ stream: AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error>) async throws -> (events: Int, reply: LLMResponse?) {
        var events = 0, reply: LLMResponse?
        for try await event in stream {
            events += 1
            if case .complete(let response) = event { reply = response }
        }
        return (events, reply)
    }

    @Test("Streams continue the thread, and a thread error before the first event resends in full once")
    func streaming() async throws {
        let adapter = FakeContinuationAdapter()
        let llm = wrapper(adapter, store: ContinuationStateStore())
        let session = UUID()
        let base = [message(.system, "S"), message(.user, "one")]
        let reply = try #require(try await drain(llm.stream(base, config: config(sessionID: session))).reply)
        let next = base + [message(.assistant, reply.content), message(.user, "two")]
        let second = try #require(try await drain(llm.stream(next, config: config(sessionID: session))).reply)
        _ = try await drain(llm.stream(next + [message(.assistant, second.content), message(.user, "three")], config: config(sessionID: session)))
        #expect(adapter.calls == [.full(count: 2), .continuing(tail: 1, previous: "r1"), .continuing(tail: 1, previous: "r2")])

        let monitor = CacheStabilityMonitor()
        let store = ContinuationStateStore()
        let failing = FakeContinuationAdapter(failure: .unsupported("no threads"))
        let llm2 = wrapper(failing, store: store, monitor: monitor)
        let first = try #require(try await drain(llm2.stream(base, config: config(sessionID: session))).reply)
        let resent = try await drain(llm2.stream(base + [message(.assistant, first.content), message(.user, "two")], config: config(sessionID: session)))
        #expect(resent.events == 2)
        #expect(failing.calls == [.full(count: 2), .continuing(tail: 1, previous: "r1"), .full(count: 4)])
        #expect(await store.isDisabled(ContinuationStateStore.key(sessionID: session, credentialKey: "cred-a")))
        #expect(await monitor.continuationFallbacks(sessionKey: session.uuidString).total == 1)
    }

    @Test("A stream that has started is never resent, whatever the error")
    func startedStreamIsNotResent() async throws {
        let adapter = FakeContinuationAdapter(failure: .threadUnavailable("expired"), failsAfterFirstEvent: true)
        let llm = wrapper(adapter, store: ContinuationStateStore())
        let session = UUID()
        let base = [message(.user, "one")]
        let reply = try #require(try await drain(llm.stream(base, config: config(sessionID: session))).reply)
        let next = base + [message(.assistant, reply.content), message(.user, "two")]
        await #expect(throws: ContinuationFailure.self) { try await drain(llm.stream(next, config: config(sessionID: session))) }
        #expect(adapter.calls == [.full(count: 1), .continuing(tail: 1, previous: "r1")])
    }

    @Test("Other errors pass through unchanged")
    func otherErrors() async throws {
        let adapter = FakeContinuationAdapter(failsFull: true)
        let llm = wrapper(adapter, store: ContinuationStateStore())
        await #expect(throws: LLMError.self) { try await llm.send([message(.user, "x")], config: config(sessionID: UUID())) }
        #expect(adapter.calls.count == 1)
    }

    @Test("Warms neither use nor replace the state, and a reply the server didn't store isn't continued")
    func exclusions() async throws {
        let store = ContinuationStateStore()
        let adapter = FakeContinuationAdapter()
        let llm = wrapper(adapter, store: store)
        _ = try await ModelInvocationTaskContext.$isCacheWarm.withValue(true) {
            try await llm.send([message(.user, "x")], config: config(sessionID: UUID()))
        }
        #expect(await store.stateCount() == 0)
        let unstored = FakeContinuationAdapter(storesReplies: false)
        _ = try await wrapper(unstored, store: store).send([message(.user, "x")], config: config(sessionID: UUID()))
        #expect(await store.stateCount() == 0)
    }

    @Test("State is scoped by credential and released with the session")
    func scopeAndRelease() async throws {
        let store = ContinuationStateStore()
        let session = UUID()
        await store.record(ContinuationState(replyID: "a", messageCount: 1, prefixHash: "h"), for: ContinuationStateStore.key(sessionID: session, credentialKey: "a"))
        await store.record(ContinuationState(replyID: "b", messageCount: 1, prefixHash: "h"), for: ContinuationStateStore.key(sessionID: session, credentialKey: "b"))
        #expect(await store.take(ContinuationStateStore.key(sessionID: session, credentialKey: "c")) == nil)
        await store.release(sessionID: session)
        #expect(await store.stateCount() == 0)

        let bounded = ContinuationStateStore(capacity: 2)
        for i in 0..<3 { await bounded.record(ContinuationState(replyID: "\(i)", messageCount: 1, prefixHash: "h"), for: "k\(i)") }
        #expect(await bounded.stateCount() == 2)
    }

    @Test("Continuation is on only where the catalog declares it and the request goes to the provider's own endpoint")
    func ownEndpointOnly() {
        ProviderTestManifestSupport.prepareRegistry()
        let own = ProviderBinding(providerId: "openAIAPI", modelProtocol: .openAIAPI, endpointModelId: "gpt-4o", serverURL: URL(string: "https://api.openai.com/v1")!)
        let gateway = ProviderBinding(providerId: "openAIAPI", modelProtocol: .openAIAPI, endpointModelId: "gpt-4o", serverURL: URL(string: "https://gateway.example.com/v1")!)
        let declares = ProviderCacheCapabilities(ttlEligibility: .short, continuation: .responseChain)
        #expect(ContinuationPolicy.isEnabled(binding: own, capabilities: declares))
        #expect(!ContinuationPolicy.isEnabled(binding: gateway, capabilities: declares))
        #expect(!ContinuationPolicy.isEnabled(binding: own, capabilities: ProviderCacheCapabilities(ttlEligibility: .short)))
    }

    @Test("The prefix hash ignores moving cache markers but covers settings and messages")
    func prefixHash() {
        let messages = [message(.user, "a")]
        let plain = LLMRequestConfig(maxTokens: 10, additionalParameters: .object(["thinkingConfig": .string("high")]))
        let marked = LLMRequestConfig(maxTokens: 10, additionalParameters: .object(["thinkingConfig": .string("high"), "promptCacheBreakpoints": .array([.string("x")])]))
        let other = LLMRequestConfig(maxTokens: 10, additionalParameters: .object(["thinkingConfig": .string("low")]))
        let h = { (c: LLMRequestConfig) in ContinuationPlanner.prefixHash(endpoint: endpoint, model: "m", config: c, messages: messages[...]) }
        #expect(h(plain) == h(marked))
        #expect(h(plain) != h(other))
        #expect(ContinuationPlanner.prefixHash(endpoint: endpoint, model: "m2", config: plain, messages: messages[...]) != h(plain))
    }

    @Test("Deleting a conversation releases its session's continuation state")
    func releaseOnDelete() async throws {
        let store = ContinuationStateStore()
        let session = UUID()
        await store.record(ContinuationState(replyID: "r", messageCount: 1, prefixHash: "h"), for: ContinuationStateStore.key(sessionID: session, credentialKey: nil))
        var conversation = ModelConversation(id: UUID(), model: Model(protocol: .openAIAPI, modelName: "gpt-4o", serverURL: URL(string: "https://api.openai.com/v1")!, capabilities: [.completion], modelProtocol: .openAIAPI), messages: [], systemPrompt: "s")
        conversation.providerSessionID = session
        await ProviderSessionRelease.release(conversation, store: store)
        #expect(await store.stateCount() == 0)
    }
}

final class FakeContinuationAdapter: ContinuationEncodingAdapter, Sendable {
    enum Call: Equatable { case full(count: Int); case continuing(tail: Int, previous: String) }
    private let state = Mutex<(calls: [Call], replies: Int, failedOnce: Bool)>(([], 0, false))
    let failure: ContinuationFailure?
    let failsFull: Bool
    let storesReplies: Bool
    let failsAfterFirstEvent: Bool
    init(failure: ContinuationFailure? = nil, failsFull: Bool = false, storesReplies: Bool = true, failsAfterFirstEvent: Bool = false) {
        self.failsAfterFirstEvent = failsAfterFirstEvent
        self.failure = failure; self.failsFull = failsFull; self.storesReplies = storesReplies
    }
    var calls: [Call] { state.withLock { $0.calls } }
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "fake" }
    func getCapabilities() -> [LLMCapability] { [.completion] }
    private func reply() -> LLMResponse {
        let n = state.withLock { s -> Int in s.replies += 1; return s.replies }
        return LLMResponse(content: "reply \(n)", toolCalls: [], metadata: LLMMetadata(modelMetadata: .object(["replyID": .string("r\(n)")])))
    }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        state.withLock { $0.calls.append(.full(count: messages.count)) }
        if failsFull { throw LLMError.networkError(URLError(.badServerResponse)) }
        return reply()
    }
    func sendContinuing(_ tail: [Message], previousReplyID: String, config: LLMRequestConfig) async throws -> LLMResponse {
        let shouldFail = state.withLock { s -> Bool in
            s.calls.append(.continuing(tail: tail.count, previous: previousReplyID))
            defer { s.failedOnce = true }
            return failure != nil && !s.failedOnce
        }
        if shouldFail, let failure { throw failure }
        return reply()
    }
    func continuationReplyID(of response: LLMResponse) -> String? {
        guard storesReplies, case .object(let root)? = response.metadata?.modelMetadata, case .string(let id)? = root["replyID"] else { return nil }
        return id
    }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        streaming { try await self.send(messages, config: config) }
    }
    func streamContinuing(_ tail: [Message], previousReplyID: String, config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        streaming { try await self.sendContinuing(tail, previousReplyID: previousReplyID, config: config) }
    }
    private func streaming(_ reply: @escaping @Sendable () async throws -> LLMResponse) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        let early = failsAfterFirstEvent
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    if early { continuation.yield(.stream(LLMResponse(content: "re", toolCalls: []))) }
                    let response = try await reply()
                    if !early { continuation.yield(.stream(response)) }
                    continuation.yield(.complete(response))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}
