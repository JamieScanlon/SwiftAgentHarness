import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Cache stability monitor")
struct CacheStabilityMonitorTests {
    private let binding = ProviderBinding(
        providerId: "anthropic",
        modelProtocol: .anthropic,
        endpointModelId: "claude-sonnet-4-6",
        serverURL: URL(string: "https://api.anthropic.com")!
    )
    private let sessionID = UUID()

    private func messages(_ turns: [String], system: String = "sys") -> [Message] {
        [Message(id: UUID(), role: .system, content: system, timestamp: Date(), toolCalls: [])]
            + turns.map { Message(id: UUID(), role: .user, content: $0, timestamp: Date(), toolCalls: []) }
    }

    private func config(tools: [String] = [], temperature: Double? = nil, keyed: Bool = true) -> LLMRequestConfig {
        var parameters: [String: JSON] = [ProviderSessionAffinityWire.sessionIDKey: .string(sessionID.uuidString)]
        if keyed {
            parameters[ProviderSessionAffinityWire.parameterKey] = ProviderSessionAffinityWire(kind: .cacheKey, name: "prompt_cache_key", value: "k").json
        }
        return LLMRequestConfig(
            temperature: temperature,
            availableTools: tools.map { ToolDefinition(name: $0, description: $0, parameters: [], type: .function) },
            additionalParameters: .object(parameters)
        )
    }

    private func fingerprint(_ messages: [Message], _ config: LLMRequestConfig) -> CacheRequestFingerprint {
        CacheRequestFingerprint.make(messages: messages, config: config, binding: binding)
    }

    @Test("An appended message changes nothing; each pinned part and a rewritten turn are told apart")
    func components() {
        let base = fingerprint(messages(["a"]), config())
        #expect(fingerprint(messages(["a", "b"]), config()).changedComponents(since: base).isEmpty)
        #expect(fingerprint(messages(["a", "b"], system: "other"), config()).changedComponents(since: base) == [.systemPrompt])
        #expect(fingerprint(messages(["a"]), config(tools: ["x"])).changedComponents(since: base) == [.tools])
        #expect(fingerprint(messages(["a"]), config(temperature: 0.2)).changedComponents(since: base) == [.settings])
        #expect(fingerprint(messages(["changed", "b"]), config()).changedComponents(since: base) == [.historyRewrite])
    }

    @Test("A fingerprint records whether the key went out, its hash, and stable model and route hashes")
    func debugFacts() {
        let keyed = fingerprint(messages(["a"]), config())
        #expect(keyed.keySent)
        #expect(keyed.keyHash == CacheRequestFingerprint.hash("k"))
        #expect(!fingerprint(messages(["a"]), config(keyed: false)).keySent)
        #expect(keyed.modelHash == fingerprint(messages(["b"]), config()).modelHash)
        #expect(keyed.requestHeadHash != fingerprint(messages(["b"]), config()).requestHeadHash)
    }

    @Test("An unexpected write warns once per session and component, naming what changed")
    func warnOnce() async {
        let monitor = CacheStabilityMonitor()
        let key = sessionID.uuidString
        #expect(await monitor.record(sessionKey: key, fingerprint: fingerprint(messages(["a"]), config()), unexpectedWrite: false).isEmpty)
        let first = await monitor.record(sessionKey: key, fingerprint: fingerprint(messages(["a", "b"], system: "v2"), config()), unexpectedWrite: true)
        #expect(first.map(\.component) == [.systemPrompt])
        let again = await monitor.record(sessionKey: key, fingerprint: fingerprint(messages(["a", "b", "c"], system: "v3"), config()), unexpectedWrite: true)
        #expect(again.isEmpty)
        let unexplained = await monitor.record(sessionKey: key, fingerprint: fingerprint(messages(["a", "b", "c", "d"], system: "v3"), config()), unexpectedWrite: true)
        #expect(unexplained.map(\.component) == [.unattributed])
        #expect(await monitor.warnings(sessionKey: key).map(\.component) == [.systemPrompt, .unattributed])
        #expect(await monitor.warnings(sessionKey: UUID().uuidString).isEmpty)
    }

    @Test("Key-sent status, continuation fallback counts, and a bounded session table")
    func status() async {
        let monitor = CacheStabilityMonitor(maxSessions: 2)
        #expect(await monitor.keySent(sessionKey: "s1") == nil)
        await monitor.record(sessionKey: "s1", fingerprint: fingerprint(messages(["a"]), config(keyed: false)), unexpectedWrite: false)
        #expect(await monitor.keySent(sessionKey: "s1") == false)
        await monitor.recordContinuationFallback(sessionKey: "s1", reason: "expired")
        await monitor.recordContinuationFallback(sessionKey: "s1", reason: "expired")
        await monitor.recordContinuationFallback(sessionKey: "s1", reason: "mismatch")
        let counts = await monitor.continuationFallbacks(sessionKey: "s1")
        #expect(counts.total == 3)
        #expect(counts.byReason == ["expired": 2, "mismatch": 1])
        await monitor.record(sessionKey: "s2", fingerprint: fingerprint(messages(["a"]), config()), unexpectedWrite: false)
        await monitor.record(sessionKey: "s3", fingerprint: fingerprint(messages(["a"]), config()), unexpectedWrite: false)
        #expect(await monitor.keySent(sessionKey: "s1") == nil)
        #expect(await monitor.keySent(sessionKey: "s3") == true)
    }

    @Test("The planning wrapper feeds the monitor and reports the write tier and key status per call")
    func planningWrapper() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let monitor = CacheStabilityMonitor()
        let collector = StabilityAttemptCollector()
        let metadata = LLMTokenMetadataBuilder.build(
            inputTokens: 1200, outputTokens: 80, remainingContextTokens: nil, totalTokens: 1280,
            cacheReadTokens: 0, cacheWriteTokens: 300, usageIsProviderReported: true, cacheWriteTier: .long
        )
        let wrapper = PromptCachePlanningLLM(
            base: FixedResponseLLM(metadata: metadata),
            modelID: UUID(),
            binding: binding,
            modelCapabilities: [.completion, .promptCacheEphemeral],
            modelCost: nil,
            policy: .enabled(strategy: .automatic),
            planner: CapabilityDrivenPromptCachePlanner(),
            attemptObserver: { await collector.record($0) },
            stabilityMonitor: monitor
        )
        var parameters: [String: JSON] = [
            ProviderSessionAffinityWire.sessionIDKey: .string(sessionID.uuidString),
            PromptCacheDispatchMetadataKeys.lastLLMDateISO: .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-30))),
        ]
        parameters[ProviderSessionAffinityWire.parameterKey] = ProviderSessionAffinityWire(kind: .header, name: "x-affinity", value: "k").json
        let sent = [
            Message(id: UUID(), role: .system, content: String(repeating: "a", count: 5000), timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: "user request", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .assistant, content: "earlier reply", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: "next", timestamp: Date(), toolCalls: []),
        ]
        _ = try await wrapper.send(sent, config: LLMRequestConfig(additionalParameters: .object(parameters)))
        let row = try #require(await collector.rows.first { $0.kind == .promptCache })
        #expect(row.promptCacheWriteTier == "long")
        #expect(row.promptCacheKeySent == true)
        #expect(await monitor.keySent(sessionKey: sessionID.uuidString) == true)
        #expect(row.promptCacheUnexpectedCacheWrite == true)
        #expect(await monitor.warnings(sessionKey: sessionID.uuidString).map(\.component) == [.unattributed])
    }
}

private actor StabilityAttemptCollector {
    private(set) var rows: [ModelCallAttemptObservation] = []
    func record(_ row: ModelCallAttemptObservation) { rows.append(row) }
}

private struct FixedResponseLLM: LLMProtocol {
    let metadata: LLMMetadata
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "fixed" }
    func getCapabilities() -> [LLMCapability] { [.completion] }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        LLMResponse(content: "ok", toolCalls: [], metadata: metadata)
    }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
