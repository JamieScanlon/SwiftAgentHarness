import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Tool list pinned per series")
struct ToolSeriesPinningTests {
    private func batch(_ tools: [(name: String, description: String)], strict: Bool = false) -> ProviderToolSchemaBatchResult {
        let definitions = tools.map {
            ToolDefinition(
                name: $0.name, description: $0.description,
                parameters: [.init(name: "path", description: "Where", type: "string", required: true)], type: .function
            )
        }
        let schema: JSON = .object(["type": .string("object"), "properties": .object(["path": .object(["type": .string("string")])])])
        return ProviderToolSchemaBatchResult(
            tools: definitions,
            parameterSchemasByName: Dictionary(uniqueKeysWithValues: tools.map { ($0.name, schema) }),
            strictByName: strict ? Dictionary(uniqueKeysWithValues: tools.map { ($0.name, true) }) : [:],
            diagnostics: []
        )
    }

    @Test("A series keeps its pinned list: dropped tools stay listed, redefinitions keep the pinned text, new tools append")
    func pinAndGate() {
        let start = PinnedToolList(starting: batch([("read", ""), ("write", ""), ("grep", "v1")]))
        #expect(start.batch.tools.map(\.name) == ["read", "write", "grep"])

        let narrowed = PinnedToolList(continuing: start.pinned, current: batch([("read", ""), ("grep", "v2"), ("glob", "")]))
        #expect(narrowed.batch.tools.map(\.name) == ["read", "write", "grep", "glob"])
        #expect(narrowed.batch.tools.first { $0.name == "grep" }?.description == "v1")
        #expect(narrowed.added == ["glob"])
        #expect(narrowed.drifted == ["grep"])

        let again = PinnedToolList(continuing: narrowed.pinned, current: batch([("read", "")]))
        #expect(again.batch.tools.map(\.name) == ["read", "write", "grep", "glob"])
        #expect(again.added.isEmpty && again.drifted.isEmpty)
    }

    @Test("The list survives its trip through a stored pin: definitions, normalized schemas and strictness")
    func roundTrips() throws {
        let current = batch([("read", "Reads"), ("write", "Writes")], strict: true)
        let pin = PromptSeriesPin(
            text: "P", sections: ["a": "P"], order: ["a"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0,
            reason: .newConversation, tools: PinnedToolList(starting: current).pinned, effort: nil
        )
        let stored = try #require(PromptSeriesPinMessage.message(pin).flatMap(PromptSeriesPinMessage.parse)?.tools)
        let replayed = PinnedToolList(continuing: stored, current: batch([])).batch
        #expect(replayed.tools.map(PinnedToolList.fingerprint) == current.tools.map(PinnedToolList.fingerprint))
        #expect(replayed.strictByName == current.strictByName)
        for name in ["read", "write"] {
            #expect(PinnedToolList.canonicalJSON(replayed.parameterSchemasByName[name]) == PinnedToolList.canonicalJSON(current.parameterSchemasByName[name]))
        }
    }

    @Test("An amended pin keeps the pinned prompt and the updates so far, so nothing is announced twice")
    func amendedPinKeepsState() throws {
        let pin = PromptSeriesPin(
            text: "P", sections: ["a": "one"], order: ["a"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0,
            reason: .newConversation, tools: nil, effort: "low"
        )
        var update = ContextUpdate()
        update.sections = [("a", "two")]
        update.effort = "high"
        let history = [try #require(PromptSeriesPinMessage.message(pin)), ContextUpdateMessage.message(update)]
        let tools = PinnedToolList(starting: batch([("read", "")])).pinned
        let amended = try #require(PromptSeries.amendedPin(tools: tools, history: history))
        let parsed = try #require(PromptSeriesPinMessage.parse(amended))
        #expect(parsed.text == "P")
        #expect(parsed.reason == .toolSurfaceChange)
        #expect(parsed.tools == tools)
        #expect(parsed.effort == "high")
        let state = try #require(PromptSeries.currentState(history + [amended]))
        #expect(PromptSeries.diff(current: state, freshSections: ["a": "two"], freshOrder: ["a"]) == nil)
        #expect(PromptSeries.amendedPin(tools: tools, history: []) == nil)
    }

    @Test("A request advertises the list stored in the history, and a tool the pin lacks is appended and pinned")
    func advertisesStoredList() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let recorder = MessageRecordingLLM()
        let manager = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: recorder),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion, .tools], modelProtocol: .anthropic)
        try await manager.createConversation(with: model, userSystemPrompt: "tools", topic: nil, description: nil, metadata: nil, interactionMode: .chat)
        let id = try #require(await manager.currentConversationID)
        func send(_ text: String) async throws {
            let response = try await manager.sendMessageAndStreamResponse(text, images: [], conversationID: id)
            await awaitStreamingRunSettled(manager, response: response)
        }
        try await send("one")
        let conversation = try #require(await manager.testing_modelConversation(conversationID: id))
        var pin = try #require(conversation.messages.compactMap(PromptSeriesPinMessage.parse).first)
        let offered = try #require(recorder.configs.first).availableTools.map(\.name)
        try #require(offered.count > 1)
        #expect(pin.tools?.map(\.name) == offered)

        // As if an earlier process had pinned another description, and one tool had not existed yet.
        let late = try #require(pin.tools?.removeLast().name)
        pin.tools?[0].definitionJSON = PinnedToolList.canonicalJSON(
            ToolDefinition(name: offered[0], description: "as pinned", parameters: [], type: .function)
        )
        let earlier = try #require(PromptSeriesPinMessage.message(pin))
        await manager.persistenceDomain.storeSeriesMessages([earlier], conversationID: id, runID: nil, logger: nil)
        try await send("two")
        try await send("three")

        for config in recorder.configs.dropFirst() {
            #expect(config.availableTools.map(\.name) == offered)
            #expect(config.availableTools.first?.description == "as pinned")
        }
        let stored = try #require(await manager.testing_modelConversation(conversationID: id))
        let pins = stored.messages.compactMap(PromptSeriesPinMessage.parse)
        #expect(pins.count == 3)
        #expect(pins.last?.reason == .toolSurfaceChange)
        #expect(pins.last?.tools?.last?.name == late)
        #expect(recorder.requests.allSatisfy { !$0.contains(where: PromptSeriesPinMessage.isPin) })
    }

    @Test("An assembled request that is never sent leaves no pin or update behind")
    func unsentStoresNothing() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let manager = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: MessageRecordingLLM()),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion, .tools], modelProtocol: .anthropic)
        try await manager.createConversation(with: model, userSystemPrompt: "unsent", topic: nil, description: nil, metadata: nil, interactionMode: .chat)
        let id = try #require(await manager.currentConversationID)
        await manager.testing_applyOrchestratorMessages([Message(id: UUID(), role: .user, content: "hi", timestamp: Date(), toolCalls: [])])
        func pins() async throws -> [PromptSeriesPin] {
            try #require(await manager.testing_modelConversation(conversationID: id)).messages.compactMap(PromptSeriesPinMessage.parse)
        }
        for _ in 0..<2 {
            let conversation = try #require(await manager.testing_modelConversation(conversationID: id))
            _ = await manager.contextProjectionService.transformedContextMessages(from: conversation.messages, conversation: conversation, phase: .initial)
        }
        #expect(try await pins().isEmpty)

        let tools = batch([("read", "")])
        let sent = await manager.contextProjectionService.commitSeries(conversationID: id, runID: nil, tools: tools, pinsTools: true)
        #expect(sent.tools.map(\.name) == ["read"])
        #expect(try await pins().map { $0.tools?.map(\.name) } == [["read"]])
        // The next call of the run has nothing left to store.
        _ = await manager.contextProjectionService.commitSeries(conversationID: id, runID: nil, tools: tools, pinsTools: true)
        #expect(try await pins().count == 1)
    }
}
