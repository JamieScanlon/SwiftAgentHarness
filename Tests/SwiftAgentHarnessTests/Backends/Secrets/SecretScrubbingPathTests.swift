import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitOrchestrator
import Testing
@testable import SwiftAgentHarness

/// Each place a secret could leave a conversation by, other than its tool results.
@Suite("Secrets are scrubbed on every path", .timeLimit(.minutes(1)))
struct SecretScrubbingPathTests {
    /// No pattern knows its shape: only the registry can find it.
    static let resolved = "correct-horse-battery-staple"
    /// Nothing registered it: only its shape gives it away.
    static let unresolved = "ghp_" + String(repeating: "a1B2", count: 9)

    private func registry(owner: UUID?) -> SecretRedactionRegistry {
        let registry = SecretRedactionRegistry()
        registry.register(SecretBytes(Self.resolved), name: "DEPLOY_KEY", owner: SecretOwnerScope(accountID: owner))
        return registry
    }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("scrub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("memory"), withIntermediateDirectories: true)
        return folder
    }

    private func message(_ role: MessageRole, _ content: String) -> Message {
        Message(id: UUID(), role: role, content: content, timestamp: Date(), toolCalls: [])
    }

    private func expectClean(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!text.contains(Self.resolved), sourceLocation: sourceLocation)
        #expect(!text.contains(Self.unresolved), sourceLocation: sourceLocation)
    }

    // MARK: Memory

    @Test("The file tools keep credentials out of memory, say so, and leave other files alone")
    func fileTools() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let memory = root.appendingPathComponent("memory")
        let owner = UUID()
        let provider = WorkspaceFilesystemToolProvider(
            workspaceRoot: root.path,
            execRuntime: ExecRuntimeService(workspaceRoot: root.path),
            runtimeContext: ExecRuntimeContext(sessionKey: "s", agentID: "a", isMainSession: false, memoryDirectory: memory.path),
            memoryScrubber: SecretScrubber(registry: registry(owner: owner), ownerAccountID: owner),
            escapePath: nil
        )
        func run(_ name: String, _ arguments: [String: JSON]) async throws -> ToolResult {
            try await provider.executeTool(ToolCall(name: name, arguments: .object(arguments), id: UUID().uuidString))
        }
        let note = memory.appendingPathComponent("deploy.md")
        let secret = "Deploy with \(Self.resolved) and \(Self.unresolved)."
        let written = try await run(
            WorkspaceFilesystemToolProvider.writeFileToolName, ["file_path": .string(note.path), "content": .string(secret)]
        )
        #expect(written.success)
        #expect(written.content.contains("masked"))
        let kept = try String(contentsOf: note, encoding: .utf8)
        expectClean(kept)
        #expect(kept.hasPrefix("Deploy with "))

        let edited = try await run(WorkspaceFilesystemToolProvider.editFileToolName, [
            "file_path": .string(note.path), "old_string": .string("Deploy with"), "new_string": .string("Use \(Self.resolved) to deploy with"),
        ])
        #expect(edited.success)
        #expect(edited.content.contains("masked"))
        expectClean(try String(contentsOf: note, encoding: .utf8))

        let config = root.appendingPathComponent("config.env")
        let plain = try await run(
            WorkspaceFilesystemToolProvider.writeFileToolName, ["file_path": .string(config.path), "content": .string(secret)]
        )
        #expect(!plain.content.contains("masked"))
        #expect(try String(contentsOf: config, encoding: .utf8) == secret)
    }

    @Test("The memory store masks credentials whoever writes to it")
    func memoryStore() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let memory = root.appendingPathComponent("memory")
        let recalls = DreamRecallStore(memoryDirectory: memory)
        try recalls.recordGet(filename: "deploy.md", snippet: "token \(Self.unresolved)")
        expectClean(try String(contentsOf: recalls.recallsURL, encoding: .utf8))
    }

    private struct EchoingProvider: MemoryProviding {
        func initialize(sessionID _: UUID, context _: MemorySessionContext) async throws {}
        func systemPromptBlock() async -> String { "" }
        func prefetch(query _: String) async -> String? { nil }
        func queuePrefetch(query _: String) async {}
        func syncTurn(userContent _: String, assistantContent _: String) async {}
        func onPreCompress(messages: [String]) async -> String { messages.joined(separator: "\n") }
        func onSessionEnd(messages _: [String]) async {}
        func shutdown() async {}
    }

    @Test("Memory providers are handed a scrubbed transcript, by owner")
    func memoryProviders() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = UUID()
        let service = DefaultMemoryService(userConfigDir: root.appendingPathComponent("user"))
        service.redactor.install(registry(owner: owner))
        try await service.registerExternalMemoryProvider(id: "echo", provider: EchoingProvider())
        let transcript = ["key \(Self.resolved)", "token \(Self.unresolved)"]
        expectClean(await service.collectProviderPreCompressNotes(messages: transcript, ownerAccountID: owner))
        let other = await service.collectProviderPreCompressNotes(messages: transcript, ownerAccountID: UUID())
        #expect(other.contains(Self.resolved), "One owner's output is never scrubbed against another's secrets")
        #expect(!other.contains(Self.unresolved))
    }

    // MARK: Compaction

    private actor RecordingSummarizer: ContextCompactionSummarizing, TurnSummarizing {
        private(set) var seen = ""
        let summary: String
        init(summary: String) { self.summary = summary }

        func summarizeMiddle(messages: [Message], maxMessages _: Int, debugOutputPath _: String?) async throws -> [Message] {
            seen += messages.map(\.content).joined(separator: "\n")
            return [Message(id: UUID(), role: .assistant, content: summary, timestamp: Date(), toolCalls: [])]
        }

        func summarizeTurn(turnMessages: [Message], conversation _: ConversationTransformMetadata) async throws -> TurnSummaryDecision {
            seen += turnMessages.map(\.content).joined(separator: "\n")
            return TurnSummaryDecision(succeeded: true, summary: summary)
        }
    }

    private func metadata(owner: UUID) -> ConversationTransformMetadata {
        ConversationTransformMetadata(
            conversationID: UUID(), ownerAccountID: owner, modelID: "m", modelName: "m", interactionMode: .agent, routingPolicyTools: [],
            routingPolicySkills: [], thinkingEnabled: false, reasoningEffort: nil, metadata: nil
        )
    }

    @Test("A turn's summarizer sees no credentials, and its summary keeps none")
    func turnSummary() async throws {
        let owner = UUID()
        let summarizer = RecordingSummarizer(summary: "Deployed with \(Self.resolved) and \(Self.unresolved).")
        let transformer = SecretScrubbingTransformer(
            base: ContextCompactionTransformer(config: .default, turnSummarizer: summarizer), redactor: registry(owner: owner)
        )
        let output = try await transformer.transformTurnSummary(TurnSummaryTransformInput(
            conversation: metadata(owner: owner),
            turnMessageRangeStartIndex: 0,
            turnMessages: [message(.user, "Deploy it"), message(.assistant, "Using \(Self.resolved), \(Self.unresolved)")]
        ))
        let seen = await summarizer.seen
        #expect(seen.contains("Using "))
        expectClean(seen)
        let summary = try #require(output.replacementTurnMessages.last?.content)
        #expect(summary.hasPrefix("Deployed with "))
        expectClean(summary)
    }

    // MARK: Events

    private actor CapturingPublisher: ConversationTopicPublishing, TraceTopicPublishing {
        private(set) var published: [String] = []
        func publishPersistedConversationEvent(conversationID _: UUID, payload: ConversationTopicEventPayload, transcriptSequence _: Int) async {
            published.append(payload.jsonUTF8 ?? "")
        }
        func publishTransientConversationEvent(conversationID _: UUID, payload: ConversationTopicEventPayload, runID _: UUID, modelCallId _: UUID?) async {
            published.append(payload.jsonUTF8 ?? "")
        }
        func publishConversationEvent(conversationID _: UUID, payload: ConversationTopicEventPayload) async {
            published.append(payload.jsonUTF8 ?? "")
        }
        func publishConversationTrace(conversationID _: UUID, payload: TraceTopicPayload) async {
            published.append((try? JSONEncoder().encode(payload)).map { String(decoding: $0, as: UTF8.self) } ?? "")
        }
        func publishServerTrace(payload _: TraceTopicPayload) async {}
    }

    @Test("Conversation events, traces and the stored audit record carry no credentials")
    func events() async throws {
        let (deps, container) = try ReplayProjectionTestSupport.makeReplayProjectionDependencies()
        defer { withExtendedLifetime(container) {} }
        let services = ReplayProjectionTestSupport.makeReplayProjectionServices(deps: deps)
        let owner = UUID()
        let conversation = try await deps.persistenceDomain.createConversation(
            with: ReplayProjectionTestSupport.makeTestModel(), userSystemPrompt: "", topic: nil, description: nil,
            metadata: nil, interactionMode: .chat, ownerAccountID: owner
        )
        deps.secrets.redactor.register(SecretBytes(Self.resolved), name: "DEPLOY_KEY", owner: SecretOwnerScope(accountID: owner))
        let publisher = CapturingPublisher()
        await services.conversationStartupService.setConversationTopicPublisher(publisher)
        await services.conversationStartupService.setTraceTopicPublisher(publisher)

        let secret = "used \(Self.resolved) and \(Self.unresolved)"
        await services.conversationTopicPublicationRuntimeService.publishConversationTopicEventIfConfigured(
            conversationID: conversation.id,
            payload: .contentDeltaJSONUTF8(#"{"text":"\#(secret)"}"#)
        )
        await services.runtimeLifecyclePublicationService.publishRuntimeLifecycleEvent(RuntimeLifecycleEventPayload(
            name: .toolCallFailed, conversationID: conversation.id, runID: UUID(), toolName: "bash", policyReason: secret,
            toolCallID: "call-1", source: secret
        ))

        let published = await publisher.published
        #expect(published.count == 3, "The delta, the lifecycle event and its trace span")
        for json in published {
            #expect(json.contains("used "))
            expectClean(json)
        }
        let audits = await deps.persistenceDomain.loadConversationEventsWithFrontier(conversationID: conversation.id).0
            .filter { $0.kind == ConversationEventKind.toolAuditLifecycleEvent.rawValue }
            .map { String(describing: ConversationEventCodec.decode(ToolAuditLifecycleEventPayload.self, from: $0.payloadJSON)) }
        #expect(audits.count == 1)
        for audit in audits {
            #expect(audit.contains("used "))
            expectClean(audit)
        }
        let traces = await services.runtimeLifecyclePublicationService.listConversationTraces(conversationID: conversation.id, limit: nil)
        #expect(traces.spans.count == 1)
        expectClean(String(decoding: try JSONEncoder().encode(traces), as: UTF8.self))
    }

    @Test("A conversation's state snapshot masks a credential in its title")
    func stateSnapshot() async {
        var conversation = ModelConversation(model: ReplayProjectionTestSupport.makeTestModel())
        conversation.topic = "Rotate \(Self.unresolved)"
        let payload = await ConversationStateSnapshotBuilder.build(
            conversationID: conversation.id, conversation: SnapshotConversationStub(conversation: conversation), runtime: nil
        )
        #expect(payload.exists)
        #expect(payload.topic?.hasPrefix("Rotate ") == true)
        expectClean(payload.topic ?? "")
    }

    @Test("A credential split over a reply's pieces is never streamed, and the saved reply keeps its text")
    func streamedReply() async throws {
        let owner = UUID()
        let registry = registry(owner: owner)
        let user = message(.user, "go")
        var conversation = ModelConversation(
            id: UUID(), model: ReplayProjectionTestSupport.makeTestModel(), messages: [user], turns: [], interactionMode: .chat
        )
        conversation.ownerAccountID = owner
        let state = TurnLoopConversationState(conversation: conversation)
        let reply = "The key is \(Self.resolved), the token \(Self.unresolved). Done."
        let pieces = stride(from: 0, to: reply.count, by: 5).map { String(reply.dropFirst($0).prefix(5)) }
        let deltas = TurnLoopDeltaRecorder()
        let ports = TurnLoopTestPorts.make(
            state: state,
            streamFactory: {
                AsyncThrowingStream { continuation in
                    for piece in pieces { continuation.yield(.stream(LLMResponse(content: piece, toolCalls: []))) }
                    continuation.yield(.complete(LLMResponse(content: reply, toolCalls: [])))
                    continuation.finish()
                }
            },
            secretScrubber: { SecretScrubber(registry: registry, ownerAccountID: $0.ownerAccountID) }
        )
        let loop = TurnLoop(ports: ports) { partial, _, _ in await deltas.record(partial) }
        _ = try await loop.run(
            conversationID: conversation.id,
            runID: UUID(),
            anchorUserMessageID: user.id,
            configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.tui),
            orchestrator: SwiftAgentKitOrchestrator(
                llm: StubTurnLoopLLM(),
                config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false)
            ),
            lifecycleEmitter: AgentRuntimeLifecycleEmitter { _, _ in }
        )
        let texts = await deltas.snapshot().compactMap { if case .text(let text) = $0 { text } else { nil } }
        #expect(texts.count > 2, "Ordinary text still streams in pieces")
        expectClean(texts.joined())
        #expect(texts.joined().hasPrefix("The key is "))
        #expect(texts.joined().hasSuffix(". Done."))
        #expect(await state.snapshot().messages.last?.content == reply)
    }
}
