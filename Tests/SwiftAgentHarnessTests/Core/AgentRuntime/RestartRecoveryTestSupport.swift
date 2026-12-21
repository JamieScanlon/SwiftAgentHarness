import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftData
import Testing
@testable import SwiftAgentHarness

/// Answers each user turn through the message tool. While `crashing`, a turn whose text contains `work` never
/// returns, standing in for a process that dies mid-run; a turn containing `hold` waits for `release()`.
actor RestartScriptedLLM: LLMProtocol {
    private let crashing: Bool
    private var released = false
    private(set) var isInModelCall = false
    private(set) var answeredUserTexts: [String] = []
    private(set) var requestCount = 0
    private(set) var requests: [[Message]] = []

    init(crashing: Bool = false) {
        self.crashing = crashing
    }

    nonisolated var currentState: LLMRuntimeState { .idle(.ready) }
    nonisolated var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    nonisolated func getModelName() -> String { "restart-model" }
    nonisolated func getCapabilities() -> [LLMCapability] { [.completion, .tools] }

    func release() { released = true }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        _ = config
        requestCount += 1
        requests.append(messages)
        guard let last = messages.last(where: { $0.role != .system }), last.role == .user else {
            return MessageOutputTestSupport.emptyTurnStopLLMResponse()
        }
        if crashing, last.content.contains("work") {
            isInModelCall = true
            try await Task.sleep(for: .seconds(3600))
        }
        if last.content.contains("hold") {
            isInModelCall = true
            defer { isInModelCall = false }
            while !released {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        answeredUserTexts.append(last.content)
        return MessageOutputTestSupport.messageToolLLMResponse(text: "answer: \(last.content)")
    }

    nonisolated func stream(
        _ messages: [Message],
        config: LLMRequestConfig
    ) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        scriptedCompleteStream { try await self.send(messages, config: config) }
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        _ = config
        throw LLMError.unsupportedCapability(.imageGeneration)
    }
}

/// A durable store shared by successive "processes": each `boot` is a new harness host over the same catalog and
/// transcripts, as after a restart. A previous host that is never shut down stands in for a crashed process.
final class RestartRecoveryStore: Sendable {
    let persistence = InMemoryHarnessSessionPersistence()
    let container: ModelContainerBox

    init() throws {
        container = ModelContainerBox(try section6Container())
    }

    func boot(
        llm: RestartScriptedLLM = RestartScriptedLLM(),
        policy: RestartRecoveryPolicy? = nil,
        authority: (any RequesterAuthorityChecking)? = nil,
        metadata: JSON? = nil,
        createConversation: Bool = false,
        toolPolicy: ToolPolicyConfiguration = .unrestricted,
        model: (any LLMProtocol)? = nil,
        parkPolicy: ParkPolicy? = nil,
        tools: [any ToolProvider] = [],
        automations: (any AutomationDefinitionLookup)? = nil,
        parkKeyProvider: (any SecretStoreKeyProviding)? = nil,
        agentHarness: AgentHarnessConfiguration = .default
    ) async throws -> RestartHost {
        let host = HarnessRuntimeSession(
            container: container.container,
            toolPolicy: toolPolicy,
            agentHarness: agentHarness,
            llmFactory: ScriptedLLMFactory(llm: model ?? llm),
            harnessSessionPersistenceOverride: persistence
        )
        let publisher = Section6ConversationEventCapture()
        await host.setConversationTopicPublisher(publisher)
        if let policy {
            await host.setRestartRecoveryPolicy(policy)
        }
        if let authority {
            await host.setRequesterAuthorityChecker(authority)
        }
        if let parkPolicy {
            await host.setParkPolicy(parkPolicy)
        }
        if let parkKeyProvider {
            await host.setParkKeyProvider(parkKeyProvider)
        }
        if let automations {
            await host.installAutomationDefinitionLookup(automations)
        }
        if !tools.isEmpty {
            await host.services.orchestratorRuntimeService.installAdditionalToolProviders { _ in tools }
        }
        try await host.resetConversationsFromCatalog(availableModels: [section6Model()])
        if createConversation {
            _ = try await host.createConversation(
                with: section6Model(),
                userSystemPrompt: "restart-recovery",
                topic: nil,
                description: nil,
                metadata: metadata,
                interactionMode: .chat
            )
        }
        return RestartHost(
            host: host,
            runtime: await host.services.agentRuntimeSessionService,
            llm: llm,
            publisher: publisher
        )
    }
}

/// `ModelContainer` is not `Sendable`; the store only hands it to hosts it builds.
final class ModelContainerBox: @unchecked Sendable {
    // Immutable after init and only passed by reference to the hosts the store boots, one at a time per test.
    let container: ModelContainer
    init(_ container: ModelContainer) { self.container = container }
}

struct RestartHost {
    let host: HarnessRuntimeSession
    let runtime: AgentRuntimeSessionService
    let llm: RestartScriptedLLM
    let publisher: Section6ConversationEventCapture

    func conversationID() async throws -> UUID {
        if let current = await host.currentConversationID { return current }
        let infos = await host.services.agentRuntimeSessionService.deps.persistenceDomain.listConversationInfo()
        return try #require(infos.first?.id)
    }

    @discardableResult
    func append(
        _ text: String,
        conversationID: UUID,
        from submitter: InputSubmitter = InputAdmissionHost.submitter("account-alice"),
        idempotencyKey: String? = nil,
        originSurface: String = InteractiveSurfaceID.rest
    ) async throws -> AppendInputOutcome {
        let outcome = try await runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: text,
                submitter: submitter,
                idempotencyKey: idempotencyKey,
                bodyDigest: text,
                configuration: AgentRuntimeTurnConfiguration(originSurface: originSurface)
            )
        )
        if let stream = outcome.stream {
            Task { for await _ in stream.partialContent {} }
        }
        return outcome
    }

    func admissionRecord(_ conversationID: UUID) async -> PendingInputQueueRecord? {
        let store = await runtime.deps.persistenceDomain.pendingInputQueueStore()
        return try? store.load(conversationID: conversationID)
    }

    func runs(_ conversationID: UUID) async -> [ConversationRunInfo] {
        await runtime.listRunsForAPI(conversationID: conversationID, filter: ConversationRunListFilter(limit: 20)).runs
    }

    func transcriptMarkers(_ conversationID: UUID) async -> [RunLifecycleTranscriptMarkerPayload] {
        let entries = (try? await runtime.deps.persistenceDomain.readTranscriptEntries(conversationID: conversationID, request: .full)) ?? []
        return entries.sorted { $0.sequence < $1.sequence }.compactMap { entry in
            guard entry.type == .custom else { return nil }
            return try? RunLifecycleTranscriptMarkerPayload.decode(from: entry.payloadJSON)
        }
    }

    /// What the harness recorded on the result it wrote for `callID`; `nil` for a result of the tool's own.
    func resultMetadata(_ conversationID: UUID, callID: String) async -> TranscriptEntryMetadata? {
        let entries = (try? await runtime.deps.persistenceDomain.readTranscriptEntries(conversationID: conversationID, request: .full)) ?? []
        return entries.compactMap { try? MessageTranscriptPayloadCodec.decode($0.payloadJSON) }
            .last { $0.role == "tool" && $0.toolCallId == callID }?.metadata
    }

    func awaitModelCall(timeoutMS: Int = 10_000) async {
        await waitUntil(timeoutMS: timeoutMS) { await llm.isInModelCall }
    }

    func awaitIdle(_ conversationID: UUID, timeoutMS: Int = 10_000) async {
        await waitUntil(timeoutMS: timeoutMS) {
            await runtime.inFlightRunID(conversationID: conversationID) == nil
        }
    }

    func lifecycleEvents(_ conversationID: UUID, _ name: RuntimeLifecycleEventName) async -> [RuntimeLifecycleEventPayload] {
        await publisher.runtimeLifecycleEvents(for: conversationID).filter { $0.name == name }
    }
}

/// Calls one approval-gated tool for each user turn, then answers with the tool's result once it arrives. It reads the
/// transcript rather than counting calls, so a host booted after a restart picks up where the last one stopped.
actor ApprovalScriptedLLM: LLMProtocol {
    static let toolName = ConversationsToolProvider.listConversationsToolName
    /// A call that needs no approval, made in the same batch as the parked one.
    static let freeToolName = ConversationsToolProvider.getConversationToolName
    let toolCallID: String
    /// The tool the parked call names.
    let callToolName: String
    let callArguments: JSON
    /// Made after the parked call in its batch.
    let followerCallID: String?
    /// Made before the parked call in its batch.
    let leaderCallID: String?
    /// The parked call made twice in its batch.
    let twinCallID: String?
    /// The parked call made again, under a new id, once a later user message arrives.
    let reissueCallID: String?
    private(set) var toolResults: [String] = []
    private(set) var followerResults: [String] = []
    private(set) var reissueResults: [String] = []
    private var systemTexts: [String] = []
    private var texts: [String] = []
    private(set) var requestCount = 0
    /// The tool names each request offered.
    private(set) var offeredTools: [[String]] = []

    func sawText(_ text: String) -> Bool { texts.contains { $0.contains(text) } }

    func sawSystemText(_ text: String) -> Bool { systemTexts.contains { $0.contains(text) } }

    init(
        toolCallID: String = "call_parked_\(UUID().uuidString.prefix(8))",
        callToolName: String = ApprovalScriptedLLM.toolName,
        callArguments: JSON = .object([:]),
        followerCallID: String? = nil,
        leaderCallID: String? = nil,
        twinCallID: String? = nil,
        reissueCallID: String? = nil
    ) {
        self.toolCallID = toolCallID
        self.callToolName = callToolName
        self.callArguments = callArguments
        self.followerCallID = followerCallID
        self.leaderCallID = leaderCallID
        self.twinCallID = twinCallID
        self.reissueCallID = reissueCallID
    }

    nonisolated var currentState: LLMRuntimeState { .idle(.ready) }
    nonisolated var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    nonisolated func getModelName() -> String { "approval-model" }
    nonisolated func getCapabilities() -> [LLMCapability] { [.completion, .tools] }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        requestCount += 1
        offeredTools.append(config.availableTools.map(\.name))
        texts += messages.map(\.content)
        systemTexts = messages.filter { $0.role == .system }.map(\.content)
        guard let last = messages.last(where: { $0.role != .system }) else {
            return MessageOutputTestSupport.emptyTurnStopLLMResponse()
        }
        let made = { (id: String) in messages.contains { $0.role == .assistant && $0.toolCalls.contains { $0.id == id } } }
        if last.role == .user, made(toolCallID) {
            if let reissueCallID, !made(reissueCallID) {
                return LLMResponse(
                    content: "",
                    toolCalls: [ToolCall(name: callToolName, arguments: .object([:]), id: reissueCallID)]
                )
            }
            return MessageOutputTestSupport.messageToolLLMResponse(text: "understood")
        }
        if last.role == .user {
            var calls: [ToolCall] = []
            if let leaderCallID {
                calls.append(ToolCall(name: Self.freeToolName, arguments: .object([:]), id: leaderCallID))
            }
            calls.append(ToolCall(name: callToolName, arguments: callArguments, id: toolCallID))
            if let twinCallID {
                calls.append(ToolCall(name: callToolName, arguments: callArguments, id: twinCallID))
            }
            if let followerCallID {
                calls.append(ToolCall(name: Self.freeToolName, arguments: .object([:]), id: followerCallID))
            }
            return LLMResponse(content: "", toolCalls: calls)
        }
        if last.role == .tool, let reissueCallID, last.toolCallId == reissueCallID {
            reissueResults.append(last.content)
            return MessageOutputTestSupport.messageToolLLMResponse(text: "finished again")
        }
        if last.role == .tool, last.toolCallId == (followerCallID ?? twinCallID ?? toolCallID) {
            if let result = messages.last(where: { $0.role == .tool && $0.toolCallId == toolCallID }) {
                toolResults.append(result.content)
            }
            if followerCallID != nil {
                followerResults.append(last.content)
            }
            return MessageOutputTestSupport.messageToolLLMResponse(text: "finished")
        }
        return MessageOutputTestSupport.emptyTurnStopLLMResponse()
    }

    nonisolated func stream(
        _ messages: [Message],
        config: LLMRequestConfig
    ) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        scriptedCompleteStream { try await self.send(messages, config: config) }
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        _ = config
        throw LLMError.unsupportedCapability(.imageGeneration)
    }
}

/// Holds each call of the gated tool until `release()`, so a test can act while the run is mid-batch.
actor PauseGate {
    private(set) var entered = 0
    private var isOpen = false

    func enter() async throws {
        entered += 1
        while !isOpen {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func release() {
        isOpen = true
    }
}
