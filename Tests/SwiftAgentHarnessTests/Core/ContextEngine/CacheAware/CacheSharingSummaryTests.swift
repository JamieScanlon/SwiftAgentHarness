import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Cache-sharing compaction summary")
struct CacheSharingSummaryTests {
    private func message(_ role: MessageRole, _ text: String) -> Message { Message(id: UUID(), role: role, content: text, timestamp: Date(), toolCalls: []) }

    private func model(contextLimit: Int? = 200_000) -> Model {
        var model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion], modelProtocol: .anthropic)
        model.maxContextLength = contextLimit
        return model
    }

    private struct Fixture {
        let book: CacheSharingRequestBook
        let llm: SharedRequestLLM
        let aux: CountingSummarizer
        let history: [Message]
        let conversationID: UUID
        let summarizer: CacheSharingCompactionSummarizer
    }

    private func fixture(reply: String = "THE SUMMARY", toolCall: Bool = false, touchAge: Double = 10, promptTokens: Int = 30_000, contextLimit: Int? = 200_000) async -> Fixture {
        let book = CacheSharingRequestBook()
        let llm = SharedRequestLLM(reply: reply, toolCall: toolCall)
        let history = [message(.system, "S"), message(.user, "first"), message(.assistant, "a1"), message(.user, "second"), message(.assistant, "a2"), message(.user, "third")]
        let id = UUID()
        let config = LLMRequestConfig(maxTokens: 4096, additionalParameters: .object(["k": .string("v")]))
        await book.record(
            conversationID: id,
            request: CacheWarmCapturedRequest(messages: history, config: config, llm: llm, model: model(contextLimit: contextLimit)),
            touch: CacheTouch(startedAt: Date().addingTimeInterval(-touchAge), ttlSeconds: 300, kind: .request),
            promptTokens: promptTokens
        )
        let aux = CountingSummarizer()
        return Fixture(book: book, llm: llm, aux: aux, history: history, conversationID: id, summarizer: CacheSharingCompactionSummarizer(fallback: aux, book: book, logger: nil))
    }

    private func summarize(_ f: Fixture, middle: [Message]) async throws -> [Message] {
        try await f.summarizer.summarizeMiddle(
            messages: middle, maxMessages: 1, debugOutputPath: nil, customInstructionsOverride: "Focus on tests.",
            identifierPreservationPolicy: nil, previousSummaryText: "EARLIER", providerPreCompressNotes: nil,
            summaryBudgetTokens: 2000, maxOutputTokens: 4000, ownerAccountID: nil, conversationID: f.conversationID
        )
    }

    @Test("While the cache is warm the summary goes as the conversation's own request plus one instruction")
    func sharesWarmPrefix() async throws {
        let f = await fixture()
        let result = try await summarize(f, middle: Array(f.history[1...3]))
        #expect(result.map(\.content) == ["THE SUMMARY"])
        #expect(f.aux.count == 0)
        let sent = try #require(f.llm.requests.first)
        #expect(Array(sent.messages.dropLast()).map(\.id) == f.history.map(\.id))
        let instruction = try #require(sent.messages.last)
        #expect(instruction.role == .user)
        #expect(instruction.content.contains("“first”") && instruction.content.contains("“second”"))
        #expect(instruction.content.contains("EARLIER") && instruction.content.contains("Focus on tests."))
        #expect(sent.config.maxTokens == 4096)
        guard case .object(let parameters)? = sent.config.additionalParameters, case .string(let value)? = parameters["k"] else {
            Issue.record("settings not carried over"); return
        }
        #expect(value == "v")
        #expect(sent.sideRequest)
    }

    @Test("A cold cache, an unknown slice, an overflowing prompt or an unusable reply falls back to the aux summarizer")
    func fallsBack() async throws {
        let cold = await fixture(touchAge: 400)
        _ = try await summarize(cold, middle: Array(cold.history[1...3]))
        #expect(cold.aux.count == 1 && cold.llm.requests.isEmpty)

        let foreign = await fixture()
        _ = try await summarize(foreign, middle: [message(.user, "not in the request")])
        #expect(foreign.aux.count == 1 && foreign.llm.requests.isEmpty)

        let overflow = await fixture(promptTokens: 198_000)
        _ = try await summarize(overflow, middle: Array(overflow.history[1...3]))
        #expect(overflow.aux.count == 1 && overflow.llm.requests.isEmpty)

        let tools = await fixture(toolCall: true)
        _ = try await summarize(tools, middle: Array(tools.history[1...3]))
        #expect(tools.aux.count == 1 && tools.llm.requests.count == 1)
    }

    @Test("The book bounds its entries and forgets on request")
    func book() async {
        let book = CacheSharingRequestBook(capacity: 1)
        let llm = SharedRequestLLM(reply: "", toolCall: false)
        let touch = CacheTouch(startedAt: Date(), ttlSeconds: 300, kind: .request)
        let a = UUID(), b = UUID()
        await book.record(conversationID: a, request: CacheWarmCapturedRequest(messages: [], config: LLMRequestConfig(), llm: llm, model: model()), touch: touch, promptTokens: 1)
        await book.record(conversationID: b, request: CacheWarmCapturedRequest(messages: [], config: LLMRequestConfig(), llm: llm, model: model()), touch: touch, promptTokens: 1)
        #expect(await book.warmRequest(conversationID: a) == nil)
        #expect(await book.warmRequest(conversationID: b) != nil)
        await book.forget(conversationID: b)
        #expect(await book.warmRequest(conversationID: b) == nil)
    }

    @Test("A cache-sharing call neither uses nor replaces continuation state")
    func continuationExcluded() async throws {
        let store = ContinuationStateStore()
        let adapter = FakeContinuationAdapter()
        let llm = ContinuationEncodingLLM(base: adapter, endpoint: URL(string: "https://api.example.com")!, model: "m", credentialKey: nil, store: store, monitor: CacheStabilityMonitor(), logger: nil)
        let config = LLMRequestConfig(additionalParameters: .object([ProviderSessionAffinityWire.sessionIDKey: .string(UUID().uuidString)]))
        _ = try await ModelInvocationTaskContext.$isCacheSharedSideRequest.withValue(true) {
            try await llm.send([message(.user, "x")], config: config)
        }
        #expect(await store.stateCount() == 0)
    }
}

final class SharedRequestLLM: LLMProtocol, Sendable {
    struct Request: Sendable { let messages: [Message]; let config: LLMRequestConfig; let sideRequest: Bool }
    private let log = Mutex<[Request]>([])
    let reply: String
    let toolCall: Bool
    init(reply: String, toolCall: Bool) { self.reply = reply; self.toolCall = toolCall }
    var requests: [Request] { log.withLock { $0 } }
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "shared" }
    func getCapabilities() -> [LLMCapability] { [.completion] }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        let side = ModelInvocationTaskContext.isCacheSharedSideRequest
        log.withLock { $0.append(Request(messages: messages, config: config, sideRequest: side)) }
        return LLMResponse(content: reply, toolCalls: toolCall ? [ToolCall(name: "read", arguments: .object([:]), id: "t")] : [])
    }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

final class CountingSummarizer: ContextCompactionSummarizing, Sendable {
    private let calls = Mutex(0)
    var count: Int { calls.withLock { $0 } }
    func summarizeMiddle(messages: [Message], maxMessages: Int, debugOutputPath: String?) async throws -> [Message] {
        calls.withLock { $0 += 1 }
        return [Message(id: UUID(), role: .assistant, content: "AUX", timestamp: Date(), toolCalls: [])]
    }
}

@Suite("Precompute the compaction summary while warm")
struct PrecomputeWhileWarmTests {
    private func message(_ role: MessageRole, _ text: String) -> Message { Message(id: UUID(), role: role, content: text, timestamp: Date(), toolCalls: []) }

    private func model() -> Model {
        var model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion], modelProtocol: .anthropic)
        model.maxContextLength = 200_000
        return model
    }

    private func history(turns: Int) -> [Message] {
        var messages = [message(.system, "S")]
        for i in 0..<turns {
            messages.append(message(.user, "question \(i) " + String(repeating: "x", count: 6000)))
            messages.append(message(.assistant, "answer \(i) " + String(repeating: "y", count: 6000)))
        }
        return messages
    }

    private func compaction() -> ContextCompactionConfiguration {
        ContextCompactionConfiguration(
            enabled: true,
            ollamaServerURL: URL(string: "http://localhost:11434")!,
            model: "m",
            fallbackContextLimitTokens: 131_072,
            charactersPerToken: 4,
            maxCompactedMiddleMessages: 15
        )
    }

    private func candidate(_ id: UUID, llm: SharedRequestLLM, messages: [Message], promptTokens: Int = 50_000, interactive: Bool = true) -> CompactionPrecomputer.Candidate {
        CompactionPrecomputer.Candidate(
            conversationID: id,
            entry: CacheSharingRequestBook.Entry(
                request: CacheWarmCapturedRequest(messages: messages, config: LLMRequestConfig(maxTokens: 4096), llm: llm, model: model()),
                touch: CacheTouch(startedAt: Date(), ttlSeconds: 300, kind: .request),
                promptTokens: promptTokens
            ),
            compaction: compaction(),
            interactive: interactive
        )
    }

    private func precomputer(store: PrecomputedSummaryStore, gate: SleepGate) -> CompactionPrecomputer {
        CompactionPrecomputer(
            summarizer: CacheSharingCompactionSummarizer(fallback: CountingSummarizer(), book: CacheSharingRequestBook(), logger: nil),
            store: store,
            sleep: { _ in try await gate.wait() }
        )
    }

    @Test("An idle, large, interactive conversation gets its summary computed on the warm prefix and held")
    func holdsSummary() async throws {
        let store = PrecomputedSummaryStore()
        let gate = SleepGate()
        let pre = precomputer(store: store, gate: gate)
        await pre.configure(enabled: true)
        let llm = SharedRequestLLM(reply: "HELD SUMMARY", toolCall: false)
        let id = UUID()
        let messages = history(turns: 40)
        await pre.noteIdleStarted(candidate(id, llm: llm, messages: messages))
        #expect(await pre.isScheduled(conversationID: id))
        await gate.release()
        try await waitUntil { await store.hasHeld(conversationID: id) }
        let sent = try #require(llm.requests.first)
        #expect(Array(sent.messages.dropLast()).map(\.id) == messages.map(\.id))
        #expect(sent.messages.last?.content.hasPrefix("<compaction-request>") == true)
        #expect(sent.sideRequest)
    }

    @Test("A real request before the send time cancels it; small, non-interactive or disabled conversations aren't scheduled")
    func cancelsAndGates() async throws {
        let store = PrecomputedSummaryStore()
        let gate = SleepGate()
        let pre = precomputer(store: store, gate: gate)
        let llm = SharedRequestLLM(reply: "S", toolCall: false)
        let id = UUID()
        await pre.noteIdleStarted(candidate(id, llm: llm, messages: history(turns: 40)))
        #expect(!(await pre.isScheduled(conversationID: id)))
        await pre.configure(enabled: true)
        await pre.noteIdleStarted(candidate(id, llm: llm, messages: history(turns: 40), promptTokens: 1000))
        #expect(!(await pre.isScheduled(conversationID: id)))
        await pre.noteIdleStarted(candidate(id, llm: llm, messages: history(turns: 40), interactive: false))
        #expect(!(await pre.isScheduled(conversationID: id)))
        await pre.noteIdleStarted(candidate(id, llm: llm, messages: history(turns: 40)))
        await pre.noteRealRequestStarted(conversationID: id)
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!(await store.hasHeld(conversationID: id)))
        #expect(llm.requests.isEmpty)
    }

    @Test("A held summary is committed only for exactly the slice it covers")
    func commitsMatchingSlice() async throws {
        let store = PrecomputedSummaryStore()
        let aux = CountingSummarizer()
        let summarizer = CacheSharingCompactionSummarizer(fallback: aux, book: CacheSharingRequestBook(), precomputed: store, logger: nil)
        let middle = [message(.user, "a"), message(.assistant, "b")]
        let id = UUID()
        await store.hold(conversationID: id, middleIDs: middle.map(\.id), summary: [message(.assistant, "HELD")])
        let result = try await summarizer.summarizeMiddle(messages: middle, maxMessages: 1, debugOutputPath: nil, customInstructionsOverride: nil, identifierPreservationPolicy: nil, previousSummaryText: nil, providerPreCompressNotes: nil, summaryBudgetTokens: 100, maxOutputTokens: 100, ownerAccountID: nil, conversationID: id)
        #expect(result.map(\.content) == ["HELD"])
        #expect(aux.count == 0)

        await store.hold(conversationID: id, middleIDs: middle.map(\.id), summary: [message(.assistant, "HELD")])
        let other = try await summarizer.summarizeMiddle(messages: [middle[0]], maxMessages: 1, debugOutputPath: nil, customInstructionsOverride: nil, identifierPreservationPolicy: nil, previousSummaryText: nil, providerPreCompressNotes: nil, summaryBudgetTokens: 100, maxOutputTokens: 100, ownerAccountID: nil, conversationID: id)
        #expect(other.map(\.content) == ["AUX"])
        #expect(!(await store.hasHeld(conversationID: id)))
    }

    @Test("On the next request an expired cache forces the compaction; a warm cache discards the held summary")
    func nextRequestDecision() async throws {
        let store = PrecomputedSummaryStore()
        var conversation = ModelConversation(id: UUID(), model: model(), messages: [], systemPrompt: "s")
        conversation.lastCacheTouch = CacheTouch(startedAt: Date().addingTimeInterval(-600), ttlSeconds: 300, kind: .warm)
        #expect(await DefaultContextEngine.precomputedSummaryGating(base: .production, conversation: conversation, store: store) == .production)

        await store.hold(conversationID: conversation.id, middleIDs: [], summary: [])
        #expect(await DefaultContextEngine.precomputedSummaryGating(base: .production, conversation: conversation, store: store) == .forcedReactiveRetry)
        #expect(await store.hasHeld(conversationID: conversation.id))

        conversation.lastCacheTouch = CacheTouch(startedAt: Date(), ttlSeconds: 300, kind: .warm)
        #expect(await DefaultContextEngine.precomputedSummaryGating(base: .production, conversation: conversation, store: store) == .production)
        #expect(!(await store.hasHeld(conversationID: conversation.id)))
    }

    private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("condition never held")
    }
}

actor SleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var open = false
    func wait() async throws {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
