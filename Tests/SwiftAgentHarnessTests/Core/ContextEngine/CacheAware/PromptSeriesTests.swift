import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Pinned prompt series and in-history updates")
struct PromptSeriesTests {
    private func pin(sections: [String: String], order: [String], text: String = "P", model: String = "m", surface: String = "direct", refresh: Int = 0) -> PromptSeriesPin {
        PromptSeriesPin(text: text, sections: sections, order: order, modelKey: model, toolSurface: surface, refreshGeneration: refresh, reason: .newConversation, tools: nil, effort: nil)
    }

    private func user(_ text: String) -> Message { Message(id: UUID(), role: .user, content: text, timestamp: Date(), toolCalls: []) }
    private func assistant(_ text: String) -> Message { Message(id: UUID(), role: .assistant, content: text, timestamp: Date(), toolCalls: []) }

    @Test("An update round-trips through its rendered form, removals and tools included")
    func updateCodec() throws {
        var update = ContextUpdate()
        update.sections = [("modeDirective", "Plan first.\nThen act."), ("attachments", nil)]
        update.toolsAdded = [PinnedToolDefinition(name: "grep", description: "Search", parametersJSON: #"{"type":"object"}"#)]
        update.toolsRemoved = ["write", "edit"]
        update.effort = "high"
        let message = ContextUpdateMessage.message(update)
        #expect(ContextUpdateMessage.isUpdate(message))
        #expect(HarnessInjectedMessageMetadata.isHarnessInjected(message))
        #expect(message.content.contains("<section name=\"modeDirective\">\nPlan first.\nThen act.\n</section>"))
        #expect(ContextUpdateMessage.parse(message.content) == update)
        #expect(ContextUpdateMessage.render(update) == message.content)
    }

    @Test("A pin is stored as a harness note and read back")
    func pinCodec() throws {
        let original = pin(sections: ["identity": "I"], order: ["identity"], text: "full")
        let message = try #require(PromptSeriesPinMessage.message(original))
        #expect(HarnessInjectedMessageMetadata.isHarnessInjected(message))
        #expect(PromptSeriesPinMessage.parse(message) == original)
        #expect(SystemPromptDispatchCodec.canonicalSystemMessageIndex(in: [message]) == nil)
    }

    @Test("Replaying the updates after the latest pin yields the current prompt and tools")
    func currentState() throws {
        var first = ContextUpdate()
        first.sections = [("modeDirective", "B"), ("memory", nil)]
        first.toolsAdded = [PinnedToolDefinition(name: "a", description: "1", parametersJSON: "{}")]
        var second = ContextUpdate()
        second.sections = [("skills", "S")]
        second.toolsAdded = [PinnedToolDefinition(name: "a", description: "2", parametersJSON: "{}")]
        second.effort = "low"
        let history = [
            try #require(PromptSeriesPinMessage.message(pin(sections: ["old": "x"], order: ["old"]))),
            try #require(PromptSeriesPinMessage.message(pin(sections: ["identity": "I", "modeDirective": "A", "memory": "M"], order: ["identity", "modeDirective", "memory"]))),
            ContextUpdateMessage.message(first),
            user("hi"),
            ContextUpdateMessage.message(second),
        ]
        let state = try #require(PromptSeries.currentState(history))
        #expect(state.sections == ["identity": "I", "modeDirective": "B", "skills": "S"])
        #expect(state.order == ["identity", "modeDirective", "skills"])
        #expect(state.tools.map(\.description) == ["2"])
        #expect(state.effort == "low")
        #expect(PromptSeries.currentState([user("x")]) == nil)
    }

    @Test("Only changed sections go out; a reordering sends the whole prompt")
    func diff() throws {
        let current = PromptSeriesState(sections: ["identity": "I", "modeDirective": "A", "memory": "M"], order: ["identity", "modeDirective", "memory"], tools: [], effort: nil)
        #expect(PromptSeries.diff(current: current, freshSections: current.sections, freshOrder: current.order) == nil)
        let changed = try #require(PromptSeries.diff(current: current, freshSections: ["identity": "I", "modeDirective": "B", "memory": "M"], freshOrder: current.order))
        #expect(changed.sections.map(\.name) == ["modeDirective"])
        #expect(changed.sections.map(\.text) == ["B"])
        let removedAndAdded = try #require(PromptSeries.diff(current: current, freshSections: ["identity": "I", "modeDirective": "A", "skills": "S"], freshOrder: ["identity", "modeDirective", "skills"]))
        #expect(removedAndAdded.sections.map(\.name) == ["skills", "memory"])
        #expect(removedAndAdded.sections.map(\.text) == ["S", nil])
        let reordered = try #require(PromptSeries.diff(current: current, freshSections: current.sections, freshOrder: ["memory", "identity", "modeDirective"]))
        #expect(reordered.sections.map(\.name) == ["memory", "identity", "modeDirective"])
    }

    @Test("The ledger names each rebuild point and nothing else")
    func ledger() throws {
        let p = pin(sections: [:], order: [])
        #expect(PromptSeries.rebuildPoint(pin: nil, history: [user("a")], modelKey: "m", toolSurface: "direct", refreshGeneration: 0) == .newConversation)
        #expect(PromptSeries.rebuildPoint(pin: nil, history: [user("a"), assistant("b")], modelKey: "m", toolSurface: "direct", refreshGeneration: 0) == .migration)
        #expect(PromptSeries.rebuildPoint(pin: nil, history: [user("a"), assistant("b")], compacted: true, modelKey: "m", toolSurface: "direct", refreshGeneration: 0) == .compaction)
        #expect(PromptSeries.rebuildPoint(pin: p, history: [], modelKey: "other", toolSurface: "direct", refreshGeneration: 0) == .modelChange)
        #expect(PromptSeries.rebuildPoint(pin: p, history: [], modelKey: "m", toolSurface: "code-mode", refreshGeneration: 0) == .toolSurfaceChange)
        #expect(PromptSeries.rebuildPoint(pin: p, history: [], modelKey: "m", toolSurface: "direct", refreshGeneration: 1) == .operatorRefresh)
        #expect(PromptSeries.rebuildPoint(pin: p, history: [], modelKey: "m", toolSurface: "direct", refreshGeneration: 0) == nil)
    }

    @Test("The planner pins at a rebuild point, keeps the pinned prompt after, and batches changes on collapsed bindings")
    func planner() throws {
        let start = PromptSeriesPlanner.plan(history: [user("hi")], freshText: "P1", freshSections: ["identity": "I"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .note)
        #expect(start.promptText == "P1")
        #expect(start.rebuild == .newConversation)
        let pinMessage = try #require(start.newPin)
        #expect(start.update == nil)

        let history = [user("hi"), pinMessage, assistant("ok"), user("again")]
        let changed = PromptSeriesPlanner.plan(history: history, freshText: "P2", freshSections: ["identity": "I2"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .note)
        #expect(changed.promptText == "P1")
        #expect(changed.newPin == nil && changed.rebuild == nil)
        let update = try #require(changed.update)
        #expect(ContextUpdateMessage.parse(update.content)?.sections.map(\.text) == ["I2"])

        let caughtUp = PromptSeriesPlanner.plan(history: history + [update], freshText: "P2", freshSections: ["identity": "I2"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .note)
        #expect(caughtUp.update == nil && caughtUp.promptText == "P1")

        let collapsed = PromptSeriesPlanner.plan(history: history, freshText: "P2", freshSections: ["identity": "I2"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 0, encoding: .collapse)
        #expect(collapsed.update == nil && collapsed.promptText == "P1")

        let refreshed = PromptSeriesPlanner.plan(history: history, freshText: "P2", freshSections: ["identity": "I2"], freshOrder: ["identity"], modelKey: "m", toolSurface: "direct", refreshGeneration: 1, encoding: .collapse)
        #expect(refreshed.rebuild == .operatorRefresh && refreshed.promptText == "P2" && refreshed.newPin != nil)
    }

    @Test("Only caching bindings pin; the policy names the encoding, tool surface and refresh generation")
    func policy() throws {
        ProviderTestManifestSupport.prepareRegistry()
        let anthropic = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion], modelProtocol: .anthropic)
        var conversation = ModelConversation(id: UUID(), model: anthropic, messages: [], systemPrompt: "s")
        let binding = OrchestratorRuntimeService.cacheBinding(for: anthropic)
        let policy = try #require(ContextEngineProjectionPolicyBuilder.promptSeriesPolicy(conversation: conversation, binding: binding, codeModeActive: false, configuration: .default))
        #expect(policy.encoding == .note)
        #expect(policy.toolSurface == "direct")
        #expect(policy.refreshGeneration == 0)
        #expect(ContextEngineProjectionPolicyBuilder.promptSeriesPolicy(conversation: conversation, binding: binding, codeModeActive: true, configuration: .default)?.toolSurface == "code-mode")
        var off = PromptAssemblyConfiguration.default
        off.pinnedPromptSeries = false
        #expect(ContextEngineProjectionPolicyBuilder.promptSeriesPolicy(conversation: conversation, binding: binding, codeModeActive: false, configuration: off) == nil)
        let local = Model(protocol: .lmStudio, modelName: "local", serverURL: URL(string: "http://localhost:1234")!, capabilities: [.completion], modelProtocol: .lmStudio)
        #expect(ContextEngineProjectionPolicyBuilder.promptSeriesPolicy(conversation: conversation, binding: OrchestratorRuntimeService.cacheBinding(for: local), codeModeActive: false, configuration: .default) == nil)

        conversation.metadata = PromptSeriesPolicy.bumpingRefreshGeneration(in: .object(["k": .string("v")]))
        #expect(PromptSeriesPolicy.refreshGeneration(from: conversation.metadata) == 1)
        #expect(PromptSeriesPolicy.refreshGeneration(from: PromptSeriesPolicy.bumpingRefreshGeneration(in: conversation.metadata)) == 2)
        let openAI = Model(protocol: .openAIAPI, modelName: "gpt-4o", serverURL: URL(string: "https://api.openai.com/v1")!, capabilities: [.completion], modelProtocol: .openAIAPI)
        #expect(ProviderRuntimeHooks.cacheCapabilities(binding: OrchestratorRuntimeService.cacheBinding(for: openAI)).inHistoryUpdates.prompt == .native)
    }

    @Test("Across runs the system prompt stays pinned and a changed instruction arrives as an update after the run's carrier")
    func pinnedAcrossRuns() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let recorder = MessageRecordingLLM()
        let manager = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: recorder),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion, .tools], modelProtocol: .anthropic)
        try await manager.createConversation(with: model, userSystemPrompt: "series", topic: nil, description: nil, metadata: nil, interactionMode: .chat)
        let id = try #require(await manager.currentConversationID)

        let first = try await manager.sendMessageAndStreamResponse("first", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: first)
        var conversation = try #require(await manager.testing_modelConversation(conversationID: id))
        conversation.extraInstructions = "Answer in French."
        await manager.testing_replaceConversation(conversation)
        let second = try await manager.sendMessageAndStreamResponse("second", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: second)
        let third = try await manager.sendMessageAndStreamResponse("third", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: third)

        let requests = recorder.requests
        try #require(requests.count == 3)
        let systems = requests.map { $0.first { $0.role == .system && !HarnessInjectedMessageMetadata.isHarnessInjected($0) }?.content }
        #expect(systems[0] != nil)
        #expect(Set(systems).count == 1)
        #expect(!(systems[0] ?? "").contains("Answer in French."))
        #expect(requests.allSatisfy { !$0.contains(where: PromptSeriesPinMessage.isPin) })
        #expect(requests[0].filter(ContextUpdateMessage.isUpdate).isEmpty)
        let updates = requests[1].filter(ContextUpdateMessage.isUpdate)
        #expect(updates.count == 1)
        #expect(updates.first?.content.contains("Answer in French.") == true)
        let lastUser = try #require(requests[1].lastIndex { $0.role == .user })
        #expect(TurnContextCarrier.isCarrier(requests[1][lastUser + 1]))
        #expect(ContextUpdateMessage.isUpdate(requests[1][lastUser + 2]))
        let thirdUpdates = requests[2].filter(ContextUpdateMessage.isUpdate)
        #expect(thirdUpdates.map(\.id) == updates.map(\.id))
        #expect(thirdUpdates.map(\.content) == updates.map(\.content))

        try await manager.requestPromptRefresh(conversationID: id)
        let fourth = try await manager.sendMessageAndStreamResponse("fourth", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: fourth)
        let refreshedSystem = recorder.requests.last?.first { $0.role == .system && !HarnessInjectedMessageMetadata.isHarnessInjected($0) }?.content
        #expect(refreshedSystem?.contains("Answer in French.") == true)
    }

    @Test("Within a run with a tool call, every request carries the same pinned prompt and the pin is stored once")
    func pinnedWithinRun() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let recorder = ToolThenAnswerRecordingLLM(toolName: ConversationsToolProvider.listConversationsToolName)
        let manager = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: recorder),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion, .tools], modelProtocol: .anthropic)
        try await manager.createConversation(with: model, userSystemPrompt: "series-run", topic: nil, description: nil, metadata: nil, interactionMode: .chat)
        let id = try #require(await manager.currentConversationID)
        let response = try await manager.sendMessageAndStreamResponse("use a tool", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: response)

        let requests = recorder.requests
        try #require(requests.count >= 2)
        let systems = Set(requests.map { $0.first { $0.role == .system && !HarnessInjectedMessageMetadata.isHarnessInjected($0) }?.content })
        #expect(systems.count == 1)
        #expect(requests[1].count > requests[0].count)
        #expect(Array(requests[1].prefix(requests[0].count)).map(\.id) == requests[0].map(\.id), "\(requests[0].map { "\($0.role):\($0.content.prefix(60))" })")
        let stored = try #require(await manager.testing_modelConversation(conversationID: id))
        #expect(stored.messages.filter(PromptSeriesPinMessage.isPin).count == 1)
        #expect(stored.messages.filter(ContextUpdateMessage.isUpdate).isEmpty)
    }
}

final class ToolThenAnswerRecordingLLM: LLMProtocol, Sendable {
    private let recorded = Mutex<[[Message]]>([])
    let toolName: String
    init(toolName: String) { self.toolName = toolName }
    var requests: [[Message]] { recorded.withLock { $0 } }
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "tool-recorder" }
    func getCapabilities() -> [LLMCapability] { [.completion, .tools] }
    private func next(_ messages: [Message]) -> LLMResponse {
        let index = recorded.withLock { state -> Int in state.append(messages); return state.count - 1 }
        if index == 0 { return LLMResponse(content: "", toolCalls: [ToolCall(name: toolName, arguments: .object([:]), id: "call_series_1")]) }
        return LLMResponse(content: "done", toolCalls: [])
    }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse { next(messages) }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        let response = next(messages)
        return scriptedCompleteStream { response }
    }
}
