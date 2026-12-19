import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Rolling and previous conversation breakpoints")
struct PreviousConversationBreakpointTests {
    private let binding = ProviderBinding(
        providerId: "anthropic",
        modelProtocol: .anthropic,
        endpointModelId: "claude-sonnet-4-6",
        serverURL: URL(string: "https://api.anthropic.com")!
    )
    private let big = String(repeating: "b", count: 9000)

    /// A turn whose reply fanned out into many parallel tool results.
    private func burst(results: Int) -> [Message] {
        var messages = [
            Message(id: UUID(), role: .system, content: String(repeating: "a", count: 12_000), timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: big, timestamp: Date(), toolCalls: []),
        ]
        let calls = (0..<results).map { ToolCall(name: "read_file", arguments: .object([:]), id: "tc-\($0)") }
        messages.append(Message(id: UUID(), role: .assistant, content: "", timestamp: Date(), toolCalls: calls))
        for call in calls {
            messages.append(Message(id: UUID(), role: .tool, content: "result", timestamp: Date(), toolCalls: [], toolCallId: call.id))
        }
        return messages
    }

    private func candidates(_ messages: [Message], tools: [ToolDefinition] = []) -> [PromptCacheBreakpointCandidate] {
        PromptCacheBreakpointCandidates.build(input: PromptCachePlanningInput(
            modelID: UUID(),
            binding: binding,
            modelCapabilities: [.completion, .promptCacheEphemeral],
            messages: messages,
            config: LLMRequestConfig(availableTools: tools),
            policy: .enabled(strategy: .automatic)
        ))
    }

    private func plan(_ messages: [Message], tools: [ToolDefinition] = []) -> ProviderPromptCacheBreakpointPlan {
        PromptCacheBreakpointSelectionPolicy.anthropic(
            candidates: candidates(messages, tools: tools),
            context: ProviderPromptCacheBreakpointContext(
                binding: binding, capabilities: [.completion, .promptCacheEphemeral],
                cacheTtlEligibility: .long, strategy: .automatic, messages: messages
            )
        )
    }

    @Test("The rolling breakpoint closes the tail; the previous one closes the last message before the latest reply")
    func candidatePlacement() throws {
        let messages = burst(results: 25)
        let found = candidates(messages)
        let rolling = try #require(found.first { $0.kind == .rollingConversation })
        #expect(rolling.messageID == messages.last?.id)
        #expect(rolling.inclusiveMessageIndex == messages.count - 1)
        let previous = try #require(found.first { $0.kind == .previousConversation })
        #expect(previous.messageID == messages[1].id)
        #expect(previous.estimatedPrefixTokens < rolling.estimatedPrefixTokens)
    }

    @Test("No previous breakpoint before the first reply, or when its prefix is too small to cache")
    func previousAbsent() {
        let first = [
            Message(id: UUID(), role: .system, content: "sys", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: big, timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: "more", timestamp: Date(), toolCalls: []),
        ]
        #expect(!candidates(first).contains { $0.kind == .previousConversation })
        let small = [
            Message(id: UUID(), role: .system, content: "sys", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: "hi", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .assistant, content: "hello", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: big, timestamp: Date(), toolCalls: []),
        ]
        #expect(candidates(small).contains { $0.kind == .rollingConversation })
        #expect(!candidates(small).contains { $0.kind == .previousConversation })
    }

    @Test("The Anthropic policy keeps both, within the four-marker limit")
    func selection() {
        let tool = ToolDefinition(name: "search", description: String(repeating: "x", count: 6000), parameters: [], type: .function)
        let selected = plan(burst(results: 25), tools: [tool]).breakpoints.map(\.kind)
        #expect(selected == [.stableSystemPrefixEnd, .toolSchemasEnd, .rollingConversation, .previousConversation])
    }

    @Test("The request Anthropic receives marks the tool list, the tail and the previous tail")
    func wire() async throws {
        let messages = burst(results: 25)
        let tool = ToolDefinition(name: "search", description: String(repeating: "x", count: 6000), parameters: [], type: .function)
        let selected = plan(messages, tools: [tool])
        let breakpoints: [JSON] = selected.breakpoints.map { candidate in
            var entry: [String: JSON] = ["kind": .string(candidate.kind.rawValue), "estimatedPrefixTokens": .integer(candidate.estimatedPrefixTokens)]
            if let id = candidate.messageID { entry["messageID"] = .string(id.uuidString) }
            return .object(entry)
        }
        let config = LLMRequestConfig(
            availableTools: [tool],
            additionalParameters: .object([
                PromptCacheKnobKey.mode: .string("ephemeral"),
                PromptCacheKnobKey.breakpoints: .array(breakpoints),
            ])
        )
        let source = CapturingStreamSource()
        let prompt = try await SystemPrompt(includeCurrentDateTime: false, includeAgentSkills: false, skillLoader: nil, skipConfigLoad: true)
        let llm = AnthropicLLM(
            apiURL: URL(string: "https://api.anthropic.com")!,
            apiKey: "dummy",
            model: "claude-test",
            capabilities: [.completion, .tools],
            systemPrompt: prompt,
            streamSource: source
        )
        for try await _ in llm.stream(messages, config: config) {}
        let body = try #require(source.body)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let tools = try #require(object["tools"] as? [[String: Any]])
        #expect(tools.last?["cache_control"] != nil)
        let wireMessages = try #require(object["messages"] as? [[String: Any]])
        let marked = wireMessages.indices.filter { index in
            guard let blocks = wireMessages[index]["content"] as? [[String: Any]] else { return false }
            return blocks.last?["cache_control"] != nil
        }
        #expect(marked == [0, wireMessages.count - 1])
        let firstBlocks = try #require(wireMessages[0]["content"] as? [[String: Any]])
        #expect(firstBlocks.last?["text"] as? String == big)
    }

    @Test("Without a cache mode nothing is marked")
    func noMode() {
        let message: [String: Any] = ["role": "user", "content": "hi"]
        let marked = AnthropicPromptCacheWire.markingLastBlock(of: message, additionalParameters: .object([:]))
        #expect(marked["content"] as? String == "hi")
        #expect(AnthropicPromptCacheWire.conversationBreakpointMessageIDs(from: .object([
            PromptCacheKnobKey.breakpoints: .array([.object(["kind": .string("rollingConversation"), "messageID": .string(UUID().uuidString)])]),
        ])).isEmpty)
    }
}

private final class CapturingStreamSource: AnthropicStreamSourcing {
    private let captured = Mutex<Data?>(nil)
    var body: Data? { captured.withLock { $0 } }

    func messageStream(apiURL: URL, apiKey: String, requestBody: Data, logger: Logger?) -> AsyncThrowingStream<AnthropicStreamEvent, Error> {
        captured.withLock { $0 = requestBody }
        return AsyncThrowingStream { continuation in
            continuation.yield(.contentDelta("ok"))
            continuation.yield(.messageDelta(usage: nil, stopReason: "end_turn"))
            continuation.yield(.messageStop)
            continuation.finish()
        }
    }
}
