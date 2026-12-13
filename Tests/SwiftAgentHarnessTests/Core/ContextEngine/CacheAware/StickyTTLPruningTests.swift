import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("TTL pruning keeps its trims")
struct StickyTTLPruningTests {
    private let placeholder = ContextCompactionToolResultPruning.clearedToolResultContentPlaceholder
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let policy = ContextPruningPolicy(mode: .cacheTTL, ttlSeconds: 300, keepRecentToolResults: 1, targetTools: nil)

    private func history() -> [Message] {
        let old = now.addingTimeInterval(-3600)
        var messages: [Message] = [Message(id: UUID(), role: .user, content: "go", timestamp: old, toolCalls: [])]
        for index in 1...3 {
            messages.append(Message(id: UUID(), role: .assistant, content: "", timestamp: old, toolCalls: [ToolCall(name: "read_file", arguments: .object([:]), id: "tc-\(index)")]))
            messages.append(Message(id: UUID(), role: .tool, content: "payload \(index)", timestamp: old, toolCalls: [], toolCallId: "tc-\(index)"))
        }
        messages.append(Message(id: UUID(), role: .user, content: "back", timestamp: now, toolCalls: []))
        return messages
    }

    private func contents(_ messages: [Message]) -> [String] {
        messages.filter { $0.role == .tool }.map(\.content)
    }

    @Test("A pass past the TTL clears stale results and reports them; the next, warm pass replays them unchanged")
    func replayAfterWarm() throws {
        let messages = history()
        let first = ContextCacheTTLPruning.apply(
            messages: messages, policy: policy, lastLLMDate: now.addingTimeInterval(-1800), reportedTTLSeconds: nil,
            referenceInstant: now, toolCallResolutionContext: messages, persistedTrimmedToolCallIDs: []
        )
        #expect(first.transformationKind == .cacheEditing)
        #expect(contents(first.messages) == [placeholder, placeholder, "payload 3"])
        let trim = try #require(first.newTrim)
        #expect(Set(trim.trimmedToolCallIDs) == ["tc-1", "tc-2"])
        #expect(trim.coveredMessageIDs.count == 2)

        let warm = ContextCacheTTLPruning.apply(
            messages: messages, policy: policy, lastLLMDate: now.addingTimeInterval(-5), reportedTTLSeconds: nil,
            referenceInstant: now, toolCallResolutionContext: messages, persistedTrimmedToolCallIDs: Set(trim.trimmedToolCallIDs)
        )
        #expect(warm.transformationKind == .cacheNeutral)
        #expect(warm.newTrim == nil)
        #expect(contents(warm.messages) == contents(first.messages))
    }

    @Test("Without persisted trims the old behaviour flips back once the cache is warm, which is the rewrite this prevents")
    func flipFlopWithoutReplay() {
        let messages = history()
        let warm = ContextCacheTTLPruning.apply(
            messages: messages, policy: policy, lastLLMDate: now.addingTimeInterval(-5), reportedTTLSeconds: nil,
            referenceInstant: now, toolCallResolutionContext: messages, persistedTrimmedToolCallIDs: []
        )
        #expect(contents(warm.messages) == ["payload 1", "payload 2", "payload 3"])
    }

    @Test("The reported long-tier TTL overrides the configured one, so a live long entry isn't pruned")
    func reportedTTLWins() {
        let messages = history()
        let longTier = ContextCacheTTLPruning.apply(
            messages: messages, policy: policy, lastLLMDate: now.addingTimeInterval(-1800), reportedTTLSeconds: 3600,
            referenceInstant: now, toolCallResolutionContext: messages, persistedTrimmedToolCallIDs: []
        )
        #expect(longTier.newTrim == nil)
        #expect(contents(longTier.messages) == ["payload 1", "payload 2", "payload 3"])
    }

    @Test("Pruning off replays nothing")
    func off() {
        let messages = history()
        let off = ContextCacheTTLPruning.apply(
            messages: messages, policy: ContextPruningPolicy(mode: .off, ttlSeconds: nil, keepRecentToolResults: 0, targetTools: nil),
            lastLLMDate: nil, reportedTTLSeconds: nil, referenceInstant: now, toolCallResolutionContext: messages,
            persistedTrimmedToolCallIDs: ["tc-1"]
        )
        #expect(contents(off.messages) == ["payload 1", "payload 2", "payload 3"])
    }

    @Test("Only TTL pruning's own checkpoints at or below the frontier are replayed")
    func checkpointSelection() {
        let conversationID = UUID()
        func event(_ id: Int, fingerprint: String, calls: [String], basedOn: Int) -> CachedConversationEvent {
            let wire = ToolResultTrimCheckpointWire(
                schemaVersion: ToolResultTrimCheckpointWire.currentSchemaVersion,
                basedOnEventID: basedOn,
                coveredMessageIDs: [UUID()],
                trimmedToolCallIds: calls,
                configFingerprint: fingerprint,
                createdAt: now
            )
            return CachedConversationEvent(
                conversationID: conversationID,
                eventID: id,
                kind: ConversationEventKind.toolResultTrimCheckpoint.rawValue,
                payloadJSON: ConversationEventCodec.encode(wire),
                createdAt: now
            )
        }
        let events = [
            event(2, fingerprint: ContextCacheTTLPruning.checkpointConfigFingerprint, calls: ["tc-1"], basedOn: 1),
            event(4, fingerprint: ContextCacheTTLPruning.checkpointConfigFingerprint, calls: ["tc-2"], basedOn: 3),
            event(5, fingerprint: ToolResultTrimCheckpointPolicy.configFingerprint, calls: ["tc-3"], basedOn: 3),
            event(7, fingerprint: ContextCacheTTLPruning.checkpointConfigFingerprint, calls: ["tc-9"], basedOn: 6),
        ]
        #expect(ContextCacheTTLPruning.persistedTrimmedToolCallIDs(events: events, frontierEventID: 5) == ["tc-1", "tc-2"])
        #expect(ContextCacheTTLPruning.persistedTrimmedToolCallIDs(events: events, frontierEventID: nil) == ["tc-1", "tc-2", "tc-9"])
    }

    @Test("A trim persisted after assembly comes back from the journal for the next request")
    func persistedRoundTrip() throws {
        let fixture = try HarnessConversationTestFixtures.makeLocalPersistenceStack(label: "sticky-ttl")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = Model(protocol: .openAIAPI, modelName: "gpt-4o", serverURL: URL(string: "https://api.openai.com/v1")!, capabilities: [.completion], modelProtocol: .openAIAPI, maxContextLength: 8_192)
        let conversation = try fixture.stack.conversationManager.createConversation(with: model, userSystemPrompt: "sys")
        ContextCheckpointWriter.persistToolResultTrimCheckpointIfNeeded(
            conversationID: conversation.id,
            coveredMessageIDs: [UUID()],
            trimmedToolCallIDs: ["tc-1", "tc-2"],
            configFingerprint: ContextCacheTTLPruning.checkpointConfigFingerprint,
            persistence: fixture.stack,
            logger: nil
        )
        let (events, frontier) = fixture.stack.conversationManager.loadConversationEventsWithFrontier(conversationID: conversation.id)
        #expect(ContextCacheTTLPruning.persistedTrimmedToolCallIDs(events: events, frontierEventID: frontier) == ["tc-1", "tc-2"])
    }
}
