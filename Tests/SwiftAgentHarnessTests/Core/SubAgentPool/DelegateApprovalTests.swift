import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitA2A
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// A remote agent that counts the work it was sent.
private actor CountingA2AClient: A2AAgentStreamClient {
    let agentCard: AgentCard?
    private(set) var received: [String] = []

    init(name: String, url: String) {
        agentCard = AgentCard(
            name: name, description: "Researches things", url: url, version: "1.0.0",
            capabilities: AgentCard.AgentCapabilities(streaming: true),
            defaultInputModes: ["text/plain"], defaultOutputModes: ["text/plain"],
            skills: [AgentCard.AgentSkill(id: "s", name: "Research", description: "Research", tags: ["r"])]
        )
    }

    func streamMessage(params: MessageSendParams) async throws -> AsyncStream<SendStreamingMessageSuccessResponse<MessageResult>> {
        received.append(params.message.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined())
        return AsyncStream { $0.finish() }
    }
}

/// Every turn hands a brief to the agent, then answers.
private final class DelegatingLLM: LLMProtocol {
    let agent: String
    private let turns = Mutex(0)

    init(agent: String) { self.agent = agent }

    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "delegating" }
    func getCapabilities() -> [LLMCapability] { [.completion, .tools] }

    private func next(_ messages: [Message]) -> LLMResponse {
        if let last = messages.last, last.role == .tool {
            guard last.toolCallId?.hasPrefix("call_agent_") == true else { return LLMResponse(content: "done") }
            return MessageOutputTestSupport.messageToolLLMResponse(text: "done", toolCallID: "call_message_\(UUID().uuidString)")
        }
        let turn = turns.withLock { $0 += 1; return $0 }
        return LLMResponse(content: "", toolCalls: [
            ToolCall(name: agent, arguments: .object(["instructions": .string("Brief \(turn)")]), id: "call_agent_\(turn)"),
        ])
    }

    func send(_ messages: [Message], config _: LLMRequestConfig) async throws -> LLMResponse { next(messages) }

    func stream(_ messages: [Message], config _: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        scriptedCompleteStream { self.next(messages) }
    }
}

@Suite("Delegating is a gated call")
struct DelegateApprovalTests {
    private static let agent = "Researcher"

    private struct Rig {
        let session: HarnessRuntimeSession
        let client = CountingA2AClient(name: agent, url: "https://key:secret@agents.example.com/research?token=abc")
        let events = Section6ConversationEventCapture()
        let conversation: UUID

        init() async throws {
            session = HarnessRuntimeSession(
                container: try section6Container(),
                toolPolicy: ToolPolicyConfiguration(approvalTimeoutMilliseconds: 60_000),
                llmFactory: ScriptedLLMFactory(llm: DelegatingLLM(agent: agent)),
                harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
            )
            let manager = A2AManager()
            try await manager.initialize(clients: [client])
            await session.setA2AManager(manager)
            await session.setConversationTopicPublisher(events)
            try await session.createConversation(with: section6Model(), userSystemPrompt: "parent")
            conversation = try #require(await session.currentConversationID)
        }

        func asks() async -> [RuntimeLifecycleEventPayload] {
            await events.runtimeLifecycleEvents(for: conversation).filter { $0.name == .toolApprovalRequired }
        }

        func result(_ callID: String) async throws -> Message {
            try #require(try await session.listMessages(conversationID: conversation).first { $0.role == .tool && $0.toolCallId == callID })
        }

        func answer(_ ask: RuntimeLifecycleEventPayload, _ status: ToolApprovalResolutionStatus, durable: Bool = false) async throws {
            try await session.toolApprovalRuntimeService.resolveToolApprovalForAPI(
                conversationID: conversation, runID: ask.runID, toolName: agent, route: .user, status: status,
                source: "test", reason: nil, durable: durable, approvalID: ask.approvalID
            )
        }
    }

    @Test("A remote agent gets nothing until the person allows it, and the card says who, where and what")
    func asked() async throws {
        let rig = try await Rig()
        let response = try await rig.session.sendMessageAndStreamResponse("go", images: [], conversationID: rig.conversation)
        await waitUntil(timeoutMS: 10_000) { await !rig.asks().isEmpty }
        let ask = try #require(await rig.asks().first)
        #expect(await rig.client.received.isEmpty)
        #expect(ask.approvalRoute == .user)
        let placement = try #require(ask.approvalPlacement)
        #expect(placement.risk == .execute)
        #expect(placement.agent?.name == Self.agent && placement.agent?.transport == "a2a")
        #expect(placement.agent?.endpoint == "https://agents.example.com/research")
        let card = try #require(ask.approvalPresentation).textFallback(approvalID: "a")
        #expect(card.contains("Sends work to: the agent \"Researcher\" at https://agents.example.com/research"))
        #expect(card.contains("What is sent: Brief 1"))
        #expect(!card.contains("secret") && !card.contains("token=abc"))

        try await rig.answer(ask, .approved)
        await awaitStreamingRunSettled(rig.session, response: response, timeoutMS: 15_000)
        #expect(await rig.client.received == ["Brief 1"])
    }

    @Test("A refusal sends nothing")
    func refused() async throws {
        let rig = try await Rig()
        let response = try await rig.session.sendMessageAndStreamResponse("go", images: [], conversationID: rig.conversation)
        await waitUntil(timeoutMS: 10_000) { await !rig.asks().isEmpty }
        try await rig.answer(try #require(await rig.asks().first), .denied)
        await awaitStreamingRunSettled(rig.session, response: response, timeoutMS: 15_000)
        #expect(await rig.client.received.isEmpty)
        #expect(try await rig.result("call_agent_1").content.contains("denied"))
    }

    @Test("Allow always covers that agent whatever the next brief says, and no other, and its results say so")
    func allowAlways() async throws {
        let rig = try await Rig()
        let first = try await rig.session.sendMessageAndStreamResponse("go", images: [], conversationID: rig.conversation)
        await waitUntil(timeoutMS: 10_000) { await !rig.asks().isEmpty }
        try await rig.answer(try #require(await rig.asks().first), .approved, durable: true)
        await awaitStreamingRunSettled(rig.session, response: first, timeoutMS: 15_000)

        let second = try await rig.session.sendMessageAndStreamResponse("again", images: [], conversationID: rig.conversation)
        await awaitStreamingRunSettled(rig.session, response: second, timeoutMS: 15_000)
        #expect(await rig.client.received == ["Brief 1", "Brief 2"])
        #expect(await rig.asks().count == 1)
        #expect(try await rig.result("call_agent_2").content.contains("Ran without asking: rule"))
        #expect(await rig.session.toolApprovalRuntimeService.listDurableToolGrants(ownerAccountID: nil)
            == [ToolNamePolicyNormalization.canonical(Self.agent)])
    }

    private static func entry(_ name: String, type: ToolDefinition.ToolType, source: ToolRegistrationSource, tags: [ToolPolicyTag] = []) -> ToolRegistryEntry {
        let definition = ToolDefinition(name: name, description: "", parameters: [], type: type)
        return ToolRegistryEntry(descriptor: RegisteredToolDescriptor(
            definition: definition, source: source, effectClass: .mutating, parallelHint: .parallelizable, policyTags: tags,
            normalizedSchema: ToolSchemaNormalizer().normalize(rawSchema: definition.inferredSchemaJSON, source: source)
        ))
    }

    private static func local(reading: Bool) -> ToolRegistryEntry {
        let definition = LocalAgentConfiguration.builtInDefaults.definitions[0]
        return entry(
            definition.toolName, type: .function, source: .local,
            tags: InProcessLocalAgentToolProvider.policyTags(for: definition) + (reading ? [RiskClass.read.policyTag] : [])
        )
    }

    @Test("An agent in this process is asked about only when its parent's policy asks for what it can do")
    func inProcessFollowsParent() {
        let conversation = ModelConversation(id: UUID(), model: section6Model(), systemPrompt: "", interactionMode: .agent)
        let gateway = DefaultToolSystemGateway(visibilityGrants: ToolVisibilityGrantStore())
        func asks(_ entry: ToolRegistryEntry, _ policy: ModeProfileToolApprovalPolicy?) -> Bool {
            var context = ModePolicyContext(conversation: conversation, resolvedProfile: .builtIn(for: .agent))
            context.resolvedProfile.tools.approvalPolicy = policy
            return gateway.evaluateAvailability(
                entry: entry, conversation: conversation, modePolicyContext: context,
                configuration: .init(enableTools: true, enableAgents: true), toolPolicy: .unrestricted, trustPolicy: .disabled,
                subAgentToolClassifier: DefaultSubAgentPool(hostingPolicyConfiguration: .empty), groupIndex: .empty
            ).blockReason == .approvalRequired
        }
        let reading = Self.local(reading: true), working = Self.local(reading: false)
        let remote = Self.entry("Researcher", type: .a2aAgent, source: .a2a)
        #expect(!asks(reading, nil) && !asks(working, nil) && asks(remote, nil))
        #expect(!asks(reading, .sideEffects) && asks(working, .sideEffects) && asks(remote, .sideEffects))
        #expect(asks(reading, .all) && asks(working, .all))
        #expect(asks(remote, .never), "a mode can't hand work off the harness without asking")
    }

    @Test("An agent counts as reading only when every tool it runs with is known to")
    func readingTier() async throws {
        let registry = ModeRegistryService(modeProfileConfiguration: .empty)
        for definition in LocalAgentConfiguration.builtInDefaults.definitions {
            let tools = try await registry.resolve(modeId: definition.modeProfileID).tools
            #expect(InProcessLocalAgentToolProvider.hasOnlyReadingTools(definition, profile: tools)
                == (definition.toolName != "delegate_general_purpose"), "\(definition.toolName)")
        }
        var definition = LocalAgentConfiguration.builtInDefaults.definitions[0]
        let reading = ModeProfileToolsSlice(allow: ["read_file"], deny: [])
        for (allowed, expected) in [(["grep"], true), (["grep", "bash"], false), (["*"], false), (["mcp_lookup"], false), ([], false)] {
            definition.toolsAllow = allowed
            #expect(InProcessLocalAgentToolProvider.hasOnlyReadingTools(definition, profile: reading) == expected, "\(allowed)")
        }
        let provider = InProcessLocalAgentToolProvider(
            definitions: LocalAgentConfiguration.builtInDefaults.definitions, readOnlyAgents: ["delegate_explore"]
        )
        let tools = await ToolManager(providers: [provider], descriptorValidationMode: .warning).allRegisteredToolsAsync()
        let risks = Dictionary(uniqueKeysWithValues: tools.map { ($0.definition.name, ToolRegistryEntry(descriptor: $0).riskClass(for: .object([:]))) })
        #expect(risks == ["delegate_explore": .read, "delegate_plan": .execute, "delegate_general_purpose": .execute])
    }

    @Test("Handing work off the harness is never less than execute, whatever the agent's entry says")
    func delegateRisk() {
        let tags = [RiskClass.read.policyTag]
        #expect(Self.entry("R", type: .a2aAgent, source: .a2a, tags: tags).riskClass(for: .object([:])) == .execute)
        #expect(Self.entry("R", type: .acpAgent, source: .local, tags: tags).riskClass(for: .object([:])) == .execute)
        #expect(Self.local(reading: true).riskClass(for: .object([:])) == .read)
    }

    @Test("The card says where an agent works, and never shows more of a long brief than it can")
    func cardText() {
        func line(_ transport: SubAgentTransportKind, _ url: String? = nil, device: String? = nil) -> String {
            ToolCallPlacement(
                risk: .execute, deviceId: device, deviceName: device,
                agent: ToolCallAgent(name: "Coder", transport: transport, endpoint: url.flatMap { URL(string: $0) })
            ).cardLine
        }
        #expect(line(.acpStdio) == "Runs on: the Gateway, by the agent \"Coder\"")
        #expect(line(.device, device: "Mac") == "Runs on: Mac, by the agent \"Coder\"")
        #expect(line(.customEndpoint, "https://a.example/x") == "Sends work to: the agent \"Coder\" at https://a.example/x")
        #expect(line(.a2a) == "Sends work to: the agent \"Coder\" at an address it didn't give")
        let long = String(repeating: "x", count: PlacedToolCall.maxBriefCharacters + 5)
        let brief = PlacedToolCall.brief(ToolCallRequest(id: "c", name: "Coder", arguments: .object(["instructions": .string(long)])))
        #expect(brief.hasSuffix("… (5 more characters)"))
    }

    @Test("An approval for an agent doesn't carry over to one at another address")
    func movedAgent() async {
        let store = ToolApprovalStateStore()
        let conversation = UUID(), run = UUID()
        let binding = ToolCallApprovalBinding.from(toolName: "Coder", arguments: .object([:]))
        func place(_ url: String) async {
            _ = await store.place(
                ToolCallPlacement(risk: .execute, agent: ToolCallAgent(name: "Coder", transport: .a2a, endpoint: URL(string: url))),
                callIn: conversation, conversationID: conversation, runID: run, binding: binding, route: .user
            )
        }
        await place("https://a.example")
        await store.setResolution(
            conversationID: conversation, runID: run, binding: binding, route: .user, status: .approved, source: "test",
            reason: nil, kind: .manual, decision: .allowOnce, decidedBy: nil
        )
        await place("https://a.example")
        #expect(await store.resolution(conversationID: conversation, runID: run, binding: binding, route: .user)?.status == .approved)
        await place("https://b.example")
        #expect(await store.resolution(conversationID: conversation, runID: run, binding: binding, route: .user)?.status != .approved)
    }
}
