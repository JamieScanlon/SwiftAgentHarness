import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentHarnessProviders
import Testing
@testable import SwiftAgentHarness

@Suite("Cache touches and expiry inference")
struct CacheTouchExpiryTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func model() -> Model {
        Model(
            protocol: .openAIAPI,
            modelName: "gpt-4o",
            serverURL: URL(string: "https://api.openai.com/v1")!,
            capabilities: [.completion, .tools],
            modelProtocol: .openAIAPI,
            maxContextLength: 8_192
        )
    }

    @Test("A touch takes its TTL from the reported write tier, and none when the binding doesn't cache")
    func touchFromTier() {
        let caps = ProviderCacheCapabilities.resolve(eligibility: .long, compat: nil)
        #expect(CacheTouch.forRequest(startedAt: t0, capabilities: caps, reportedWriteTier: .long)?.ttlSeconds == 3600)
        #expect(CacheTouch.forRequest(startedAt: t0, capabilities: caps, reportedWriteTier: .short)?.ttlSeconds == 300)
        #expect(CacheTouch.forRequest(startedAt: t0, capabilities: caps, reportedWriteTier: nil)?.ttlSeconds == 300)
        #expect(CacheTouch.forRequest(startedAt: t0, capabilities: .none, reportedWriteTier: .long) == nil)
        let warm = CacheTouch.forRequest(startedAt: t0, capabilities: caps, reportedWriteTier: nil, kind: .warm)
        #expect(warm?.kind == .warm)
        #expect(warm?.expiresAt == t0.addingTimeInterval(300))
    }

    @Test("The later touch wins, by request start, whatever order they arrive in")
    func latest() {
        let early = CacheTouch(startedAt: t0, ttlSeconds: 300)
        let late = CacheTouch(startedAt: t0.addingTimeInterval(10), ttlSeconds: 300, kind: .warm)
        #expect(CacheTouch.latest(early, late) == late)
        #expect(CacheTouch.latest(late, early) == late)
        #expect(CacheTouch.latest(nil, early) == early)
        #expect(CacheTouch.latest(nil, nil) == nil)
    }

    @Test("Anthropic's cache_creation breakdown gives the write tier, carried through response metadata")
    func anthropicTier() {
        #expect(CanonicalUsageExtraction.anthropicCacheWriteTier(from: ["cache_creation": ["ephemeral_1h_input_tokens": 10, "ephemeral_5m_input_tokens": 5]]) == .long)
        #expect(CanonicalUsageExtraction.anthropicCacheWriteTier(from: ["cache_creation": ["ephemeral_1h_input_tokens": 0, "ephemeral_5m_input_tokens": 5]]) == .short)
        #expect(CanonicalUsageExtraction.anthropicCacheWriteTier(from: ["cache_creation_input_tokens": 5]) == nil)
        #expect(AnthropicUsage(usageJSON: ["cache_creation": ["ephemeral_1h_input_tokens": 3]]).cacheWriteTier == .long)
        let metadata = LLMTokenMetadataBuilder.build(inputTokens: 1, outputTokens: 1, remainingContextTokens: nil, totalTokens: nil, cacheWriteTier: .long)
        #expect(CanonicalUsageExtraction.cacheWriteTier(from: metadata) == .long)
        #expect(CanonicalUsageExtraction.cacheWriteTier(from: LLMTokenMetadataBuilder.build(inputTokens: 1, outputTokens: 1, remainingContextTokens: nil, totalTokens: nil)) == nil)
    }

    @Test("A reported lifetime longer than the threshold raises it; a short one leaves it")
    func threshold() {
        #expect(CacheExpiryInference.effectiveThresholdSeconds(9000, reportedTTLSeconds: 300) == 9000)
        #expect(CacheExpiryInference.effectiveThresholdSeconds(9000, reportedTTLSeconds: nil) == 9000)
        #expect(CacheExpiryInference.effectiveThresholdSeconds(600, reportedTTLSeconds: 3600) == 3900)
    }

    @Test("The tracking wrapper reports when the request started, before the provider answered")
    func requestStartAnchor() async throws {
        let recorder = StartRecorder()
        let base = DelayedLLM()
        let tracked = ContextTrackingLLM(baseLLM: base) { _, _, startedAt in await recorder.set(startedAt) }
        let before = Date()
        _ = try await tracked.send([Message(id: UUID(), role: .user, content: "hi", timestamp: Date(), toolCalls: [])], config: LLMRequestConfig())
        let startedAt = try #require(await recorder.value)
        let answeredAt = try #require(await base.answeredAt.value)
        #expect(startedAt >= before)
        #expect(startedAt < answeredAt)

        let streamRecorder = StartRecorder()
        let streamed = ContextTrackingLLM(baseLLM: base) { _, _, startedAt in await streamRecorder.set(startedAt) }
        let streamBefore = Date()
        for try await _ in streamed.stream([], config: LLMRequestConfig()) {}
        let streamStart = try #require(await streamRecorder.value)
        #expect(streamStart >= streamBefore)
        #expect(streamStart < (await base.answeredAt.value ?? .distantPast))
    }

    @Test("A conversation's touch round-trips through its encoding and the catalog payload; legacy rows have none")
    func persistence() throws {
        var conversation = ModelConversation(model: model())
        #expect(conversation.lastCacheTouch == nil)
        conversation.lastCacheTouch = CacheTouch(startedAt: t0, ttlSeconds: 3600, kind: .warm)
        let decoded = try JSONDecoder().decode(ModelConversation.self, from: JSONEncoder().encode(conversation))
        #expect(decoded.lastCacheTouch == conversation.lastCacheTouch)
        let json = try #require(SessionCatalogResourceCodec.encode(conversation))
        var record = SessionCatalogRecord(modelConversation: conversation)
        record.resourceJSON = json
        var hydrated = ModelConversation(model: model())
        SessionCatalogResourceCodec.hydrateResourceFields(from: record, into: &hydrated)
        #expect(hydrated.lastCacheTouch == conversation.lastCacheTouch)
        record.resourceJSON = nil
        SessionCatalogResourceCodec.hydrateResourceFields(from: record, into: &hydrated)
        #expect(hydrated.lastCacheTouch == nil)
    }

    @Test("A completed request records a touch at its start with the reported tier's TTL, persisted; a branch starts without one")
    func recordedBySession() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let fixture = try HarnessConversationTestFixtures.makeLocalPersistenceStack(label: "cache-touch")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = HarnessRuntimeSession(container: fixture.stack.modelContainer, harnessSessionPersistenceOverride: fixture.local)
        try await session.createConversation(with: model(), userSystemPrompt: "sys")
        let id = try #require(await session.currentConversationID)

        let longTier = LLMResponse(content: "ok", toolCalls: [], metadata: LLMTokenMetadataBuilder.build(inputTokens: 1, outputTokens: 1, remainingContextTokens: nil, totalTokens: nil, cacheWriteTier: .long))
        await session.orchestratorRuntimeService.recordCacheTouch(conversationID: id, model: model(), response: longTier, startedAt: t0)
        await session.orchestratorRuntimeService.recordCacheTouch(conversationID: id, model: model(), response: LLMResponse(content: "late", toolCalls: []), startedAt: t0.addingTimeInterval(-60))
        let touch = try #require(await session.testing_modelConversation(conversationID: id)?.lastCacheTouch)
        #expect(touch == CacheTouch(startedAt: t0, ttlSeconds: 3600, kind: .request))
        let record = try fixture.local.catalogConversation(id: id)
        #expect(SessionCatalogResourceCodec.decode(record?.resourceJSON)?.lastCacheTouch == touch)
        #expect(await session.contextProjectionService.lastLLMDate(for: id) == t0)

        let userMessage = Message(id: UUID(), role: .user, content: "branch", timestamp: Date(), toolCalls: [])
        await session.testing_applyOrchestratorMessages([userMessage])
        let childID = try await session.conversationDomainServices.lifecycle.branchConversation(conversationID: id, userMessageID: userMessage.id, selectionBehavior: .adoptChild)
        #expect(await session.testing_modelConversation(conversationID: childID)?.lastCacheTouch == nil)
    }
}

private actor StartRecorder {
    var value: Date?
    func set(_ date: Date) { value = date }
}

private actor DateBox {
    var value: Date?
    func set(_ date: Date) { value = date }
}

private struct DelayedLLM: LLMProtocol {
    let answeredAt = DateBox()
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "delayed" }
    func getCapabilities() -> [LLMCapability] { [.completion] }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        try await Task.sleep(for: .milliseconds(20))
        await answeredAt.set(Date())
        return LLMResponse(content: "ok", toolCalls: [])
    }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(20))
                await answeredAt.set(Date())
                continuation.yield(.complete(LLMResponse(content: "ok", toolCalls: [])))
                continuation.finish()
            }
        }
    }
}
