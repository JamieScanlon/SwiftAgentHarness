import Foundation
import Logging
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Turn-scoped carrier")
struct TurnContextCarrierTests {
    private let date = Date(timeIntervalSince1970: 1_765_584_000)

    @Test("The carrier holds today's date in a tagged block and is a harness note")
    func render() throws {
        let message = try #require(TurnContextCarrier.message(at: date, configuration: .default))
        #expect(message.role == .system)
        #expect(message.content == "<turn-context>\nToday is \(SystemPrompt.dateString(from: date)).\n</turn-context>")
        #expect(message.timestamp == date)
        #expect(TurnContextCarrier.isCarrier(message))
        #expect(HarnessInjectedMessageMetadata.isHarnessInjected(message))
        #expect(SystemPromptDispatchCodec.canonicalSystemMessageIndex(in: [message]) == nil)

        var noDate = PromptAssemblyConfiguration.default
        noDate.includeCurrentDateTime = false
        #expect(TurnContextCarrier.render(at: date, configuration: noDate) == nil)
        var off = PromptAssemblyConfiguration.default
        off.turnContextCarrier = false
        #expect(TurnContextCarrier.render(at: date, configuration: off) == nil)
    }

    @Test("With the carrier on, the system prompt no longer renders the date")
    func systemPromptDate() {
        var config = PromptAssemblyConfiguration.default
        #expect(!config.systemPromptIncludesDate)
        config.turnContextCarrier = false
        #expect(config.systemPromptIncludesDate)
        let legacySnapshot = try? JSONDecoder().decode(
            PromptAssemblyConfigSnapshot.self,
            from: Data(#"{"includeCurrentDateTime":true,"includeAgentSkills":true,"strictAgentHarnessPrompts":false,"subAgentContextTemplate":"t","assemblyCheckpointMode":"digestOnly","assemblyCheckpointMaxFullTextBytes":2048}"#.utf8)
        )
        #expect(legacySnapshot?.asPromptAssemblyConfiguration.systemPromptIncludesDate == true)
    }

    @Test("Native bindings keep notes as system messages; otherwise carriers become user notes and collapsed updates stay out")
    func encoding() throws {
        let user = Message(id: UUID(), role: .user, content: "hi", timestamp: date, toolCalls: [])
        let carrier = try #require(TurnContextCarrier.message(at: date, configuration: .default))
        let update = HarnessInjectedMessageMetadata.systemMessage(id: UUID(), content: "<context-update>\nx\n</context-update>")
        let history = [user, carrier, update]

        #expect(InHistoryNoteEncoding.encode(history, prompt: .native).map(\.role) == [.user, .system, .system])
        let noted = InHistoryNoteEncoding.encode(history, prompt: .note)
        #expect(noted.map(\.role) == [.user, .user, .user])
        #expect(noted[1].id == carrier.id && noted[1].content == carrier.content)
        let collapsed = InHistoryNoteEncoding.encode(history, prompt: .collapse)
        #expect(collapsed.map(\.id) == [user.id, carrier.id])
        #expect(collapsed[1].role == .user)
    }

    @Test("The encoder sits above the binding's adapter")
    func encoderLLM() async throws {
        let recorder = MessageRecordingLLM()
        let llm = InHistoryNoteEncodingLLM(base: recorder, encoding: .note)
        let carrier = try #require(TurnContextCarrier.message(at: date, configuration: .default))
        _ = try await llm.send([carrier], config: LLMRequestConfig())
        #expect(recorder.requests.first?.map(\.role) == [.user])
    }

    @Test("A run stores its carrier after its opening message, and the next run replays it unchanged")
    func persistedAndReplayed() async throws {
        let recorder = MessageRecordingLLM()
        let manager = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: recorder),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        try await manager.createConversation(with: section6Model(), userSystemPrompt: "carrier", topic: nil, description: nil, metadata: nil, interactionMode: .chat)
        let id = try #require(await manager.currentConversationID)

        let first = try await manager.sendMessageAndStreamResponse("first", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: first)
        let second = try await manager.sendMessageAndStreamResponse("second", images: [], conversationID: id)
        await awaitStreamingRunSettled(manager, response: second)

        let requests = recorder.requests
        try #require(requests.count == 2)
        let firstCarriers = requests[0].filter(TurnContextCarrier.isCarrier)
        let secondCarriers = requests[1].filter(TurnContextCarrier.isCarrier)
        #expect(!firstCarriers.isEmpty)
        #expect(secondCarriers.count == firstCarriers.count * 2)
        #expect(Array(secondCarriers.prefix(firstCarriers.count)).map(\.content) == firstCarriers.map(\.content))
        #expect(Array(secondCarriers.prefix(firstCarriers.count)).map(\.id) == firstCarriers.map(\.id))
        #expect(firstCarriers.first?.content.contains("Today is ") == true)
        for request in requests {
            let userIndex = try #require(request.lastIndex { $0.role == .user })
            #expect(request.indices.contains(userIndex + 1) && TurnContextCarrier.isCarrier(request[userIndex + 1]))
            let system = try #require(request.first { $0.role == .system && !HarnessInjectedMessageMetadata.isHarnessInjected($0) })
            #expect(!system.content.contains("Today is "))
        }
    }
}

final class MessageRecordingLLM: LLMProtocol, Sendable {
    private let recorded = Mutex<[[Message]]>([])
    private let recordedConfigs = Mutex<[LLMRequestConfig]>([])
    var requests: [[Message]] { recorded.withLock { $0 } }
    var configs: [LLMRequestConfig] { recordedConfigs.withLock { $0 } }
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "recorder" }
    func getCapabilities() -> [LLMCapability] { [.completion, .tools] }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        recorded.withLock { $0.append(messages) }
        recordedConfigs.withLock { $0.append(config) }
        return LLMResponse(content: "ok", toolCalls: [])
    }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        recorded.withLock { $0.append(messages) }
        recordedConfigs.withLock { $0.append(config) }
        return scriptedCompleteStream { LLMResponse(content: "ok", toolCalls: []) }
    }
}
