import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("A committed compaction stays in force")
struct CommittedCompactionReplayTests {
    private func message(_ role: MessageRole, _ text: String) -> Message { Message(id: UUID(), role: role, content: text, timestamp: Date(), toolCalls: []) }
    private func carrier(_ text: String) -> Message { TurnContextCarrier.message(notes: [text])! }

    @Test("Notes return to the messages they followed; a compacted turn's notes stay out")
    func restoresNotes() {
        let system = message(.system, "S"), q0 = message(.user, "q0"), a0 = message(.assistant, "a0")
        let q1 = message(.user, "q1"), a1 = message(.assistant, "a1"), q2 = message(.user, "q2")
        let n0 = carrier("n0"), n1 = carrier("n1"), n2 = carrier("n2")
        let history = [system, q0, n0, a0, q1, n1, a1, q2, n2]
        let summary = message(.assistant, "SUMMARY")

        let compacted = CommittedCompactionReplay.restoringNotes(from: history, in: [system, q0, summary, a1, q2])
        #expect(compacted.map(\.content) == ["S", "q0", "SUMMARY", "a1", "q2", n2.content])
        let untouched = CommittedCompactionReplay.restoringNotes(from: history, in: [system, q0, a0, q1, a1, q2])
        #expect(untouched.map(\.id) == history.map(\.id))
    }

    @Test("Every request after a compaction extends the one that committed it, and the series restarts there")
    func staysCompacted() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let recorder = MessageRecordingLLM()
        let defaults = ConversationTransformConfiguration.default
        var compaction = defaults.contextCompaction
        compaction.enabled = true
        let manager = HarnessRuntimeSession(
            container: try section6Container(),
            conversationTransformConfiguration: ConversationTransformConfiguration(
                chat: defaults.chat, plan: defaults.plan, agent: defaults.agent,
                transformTimeoutSeconds: defaults.transformTimeoutSeconds, contextCompaction: compaction
            ),
            conversationTransformer: ContextCompactionTransformer(config: compaction, logger: nil, summarizer: CountingSummarizer()),
            llmFactory: ScriptedLLMFactory(llm: recorder),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        var model = Model(protocol: .anthropic, modelName: "claude-sonnet-4-6", serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion], modelProtocol: .anthropic)
        model.maxContextLength = 40_000
        try await manager.createConversation(with: model, userSystemPrompt: "compacted", topic: nil, description: nil, metadata: nil, interactionMode: .agent)
        let id = try #require(await manager.currentConversationID)
        for turn in 0..<4 {
            let response = try await manager.sendMessageAndStreamResponse("q\(turn) " + String(repeating: "x", count: 60_000), images: [], conversationID: id)
            await awaitStreamingRunSettled(manager, response: response)
        }

        let requests = recorder.requests
        let committed = try #require(requests.firstIndex { $0.contains { $0.content.contains("AUX") } })
        #expect(requests.count > committed + 1)
        // Later calls in the same run extend the compacted request instead of going back to the whole history.
        let commit = requests[committed], next = requests[committed + 1]
        #expect(next.count > commit.count)
        #expect(Array(next.prefix(commit.count)).map(\.content) == commit.map(\.content))
        for request in requests[committed...] {
            #expect(request.first?.role == .system)
            #expect(request.first.map(HarnessInjectedMessageMetadata.isHarnessInjected) == false)
            #expect(!request.contains { $0.content.hasPrefix("q1 ") })
        }
        let stored = try #require(await manager.testing_modelConversation(conversationID: id))
        let reasons = stored.messages.compactMap(PromptSeriesPinMessage.parse).map(\.reason)
        #expect(reasons.first == .newConversation)
        #expect(reasons.dropFirst().allSatisfy { $0 == .compaction } && reasons.count > 1)
    }
}
