import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Tool list pinned per series")
struct ToolSeriesPinningTests {
    private func entry(_ name: String, description: String = "") -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: ToolDefinition(name: name, description: description, parameters: [], type: .function),
            source: .local,
            effectClass: .readOnly,
            parallelHint: .parallelizable
        )
    }

    @Test("A series keeps its pinned list: dropped tools stay listed, redefinitions keep the pinned text, new tools append")
    func pinAndGate() async {
        let store = ToolSeriesPinStore()
        let id = UUID()
        let first = await store.advertise(current: [entry("read"), entry("write"), entry("grep", description: "v1")], conversationID: id, seriesKey: "s1", logger: nil)
        #expect(first.map(\.definition.name) == ["read", "write", "grep"])

        let narrowed = await store.advertise(current: [entry("read"), entry("grep", description: "v2"), entry("glob")], conversationID: id, seriesKey: "s1", logger: nil)
        #expect(narrowed.map(\.definition.name) == ["read", "write", "grep", "glob"])
        #expect(narrowed.first { $0.definition.name == "grep" }?.definition.description == "v1")

        let again = await store.advertise(current: [entry("read")], conversationID: id, seriesKey: "s1", logger: nil)
        #expect(again.map(\.definition.name) == ["read", "write", "grep", "glob"])

        let rebuilt = await store.advertise(current: [entry("read"), entry("grep", description: "v2")], conversationID: id, seriesKey: "s2", logger: nil)
        #expect(rebuilt.map(\.definition.name) == ["read", "grep"])
        #expect(rebuilt.last?.definition.description == "v2")
    }

    @Test("Conversations pin independently and the store stays bounded")
    func bounded() async {
        let store = ToolSeriesPinStore(capacity: 2)
        let a = UUID(), b = UUID(), c = UUID()
        _ = await store.advertise(current: [entry("a")], conversationID: a, seriesKey: "k", logger: nil)
        _ = await store.advertise(current: [entry("b")], conversationID: b, seriesKey: "k", logger: nil)
        #expect(await store.pinnedNames(conversationID: a) == ["a"])
        _ = await store.advertise(current: [entry("c")], conversationID: c, seriesKey: "k", logger: nil)
        let remaining = [await store.pinnedNames(conversationID: a), await store.pinnedNames(conversationID: b)].filter { !$0.isEmpty }
        #expect(remaining.count == 1)
        #expect(await store.pinnedNames(conversationID: c) == ["c"])
    }

    @Test("The series key follows the pinned prompt and the model")
    func seriesKey() {
        let model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion], modelProtocol: .anthropic)
        let other = Model(protocol: .anthropic, modelName: "claude-haiku-4-5", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion], modelProtocol: .anthropic)
        #expect(ToolSeriesPinStore.seriesKey(systemPrompt: "P", model: model) == ToolSeriesPinStore.seriesKey(systemPrompt: "P", model: model))
        #expect(ToolSeriesPinStore.seriesKey(systemPrompt: "P", model: model) != ToolSeriesPinStore.seriesKey(systemPrompt: "Q", model: model))
        #expect(ToolSeriesPinStore.seriesKey(systemPrompt: "P", model: model) != ToolSeriesPinStore.seriesKey(systemPrompt: "P", model: other))
        #expect(ProviderRuntimeHooks.cacheCapabilities(binding: OrchestratorRuntimeService.cacheBinding(for: model)).inHistoryUpdates.tools == .pin)
    }
}
