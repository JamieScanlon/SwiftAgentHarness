import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentHarnessProviders
import Testing
@testable import SwiftAgentHarness

@Suite("Provider session identity")
struct ProviderSessionIdentityTests {
    private func model() -> Model {
        Model(
            protocol: .openAIAPI,
            modelName: "gpt-4o",
            serverURL: URL(string: "https://api.openai.com/v1")!,
            capabilities: [.completion, .tools],
            modelProtocol: .openAIAPI,
            maxContextLength: 8_192
        )
    }

    @Test("Minted identities are UUIDv7, time-ordered and distinct")
    func mint() {
        let earlier = ProviderSessionIdentity.mint(now: Date(timeIntervalSince1970: 1_700_000_000))
        let later = ProviderSessionIdentity.mint(now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(ProviderSessionIdentity.version(of: earlier) == 7)
        #expect(earlier.uuidString < later.uuidString)
        #expect(ProviderSessionIdentity.mint() != ProviderSessionIdentity.mint())
    }

    @Test("An automation's derived identity is stable per job, agent and account, and differs otherwise")
    func derived() {
        let first = ProviderSessionIdentity.derived(jobID: "job-1", agentID: "main", accountID: "acct")
        #expect(first == ProviderSessionIdentity.derived(jobID: "job-1", agentID: "main", accountID: "acct"))
        #expect(first != ProviderSessionIdentity.derived(jobID: "job-2", agentID: "main", accountID: "acct"))
        #expect(first != ProviderSessionIdentity.derived(jobID: "job-1", agentID: "main", accountID: nil))
        #expect(ProviderSessionIdentity.version(of: first) == 8)
    }

    @Test("A new conversation has one; a decoded legacy conversation has none until back-filled")
    func conversationField() throws {
        let conversation = ModelConversation(model: model())
        let id = try #require(conversation.providerSessionID)
        let data = try JSONEncoder().encode(conversation)
        #expect(try JSONDecoder().decode(ModelConversation.self, from: data).providerSessionID == id)
        guard case .object(var fields) = try JSONDecoder().decode(JSON.self, from: data) else {
            Issue.record("expected an object")
            return
        }
        fields.removeValue(forKey: "providerSessionID")
        let legacy = try JSONDecoder().decode(ModelConversation.self, from: JSONEncoder().encode(JSON.object(fields)))
        #expect(legacy.providerSessionID == nil)
    }

    @Test("The catalog resource payload carries it; a row without it hydrates without one")
    func resourcePayload() throws {
        let conversation = ModelConversation(model: model())
        let json = try #require(SessionCatalogResourceCodec.encode(conversation))
        #expect(SessionCatalogResourceCodec.decode(json)?.providerSessionID == conversation.providerSessionID)
        var record = SessionCatalogRecord(modelConversation: conversation)
        record.resourceJSON = json
        var hydrated = ModelConversation(model: model())
        SessionCatalogResourceCodec.hydrateResourceFields(from: record, into: &hydrated)
        #expect(hydrated.providerSessionID == conversation.providerSessionID)
        record.resourceJSON = #"{"tags":["x"]}"#
        SessionCatalogResourceCodec.hydrateResourceFields(from: record, into: &hydrated)
        #expect(hydrated.providerSessionID == nil)
    }

    @Test("A branch gets its own identity, and the dispatch parameters carry the conversation's")
    func branchAndDispatch() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let fixture = try HarnessConversationTestFixtures.makeLocalPersistenceStack(label: "provider-session")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = HarnessRuntimeSession(container: fixture.stack.modelContainer, harnessSessionPersistenceOverride: fixture.local)
        try await session.createConversation(with: model(), userSystemPrompt: "sys")
        let parentID = try #require(await session.currentConversationID)
        let parent = try #require(await session.testing_modelConversation(conversationID: parentID))
        let parentSession = try #require(parent.providerSessionID)

        let params = await session.orchestratorRuntimeService.orchestratorAdditionalParameters(for: parent)
        #expect(ProviderSessionAffinityWire.sessionID(from: params) == parentSession)
        let wire = try #require(ProviderSessionAffinityWire.extract(from: params))
        #expect(wire.name == "prompt_cache_key")
        #expect(wire.value == parentSession.uuidString.lowercased())

        let userMessage = Message(id: UUID(), role: .user, content: "branch me", timestamp: Date(), toolCalls: [])
        await session.testing_applyOrchestratorMessages([userMessage])
        let lifecycle = await session.conversationDomainServices.lifecycle
        let childID = try await lifecycle.branchConversation(conversationID: parentID, userMessageID: userMessage.id, selectionBehavior: .adoptChild)
        let child = try #require(await session.testing_modelConversation(conversationID: childID))
        #expect(child.providerSessionID != nil)
        #expect(child.providerSessionID != parentSession)
        #expect(await session.testing_modelConversation(conversationID: parentID)?.providerSessionID == parentSession)
        let childRecord = try fixture.local.catalogConversation(id: childID)
        #expect(SessionCatalogResourceCodec.decode(childRecord?.resourceJSON)?.providerSessionID == child.providerSessionID)

        let copyID = try await lifecycle.copyConversation(from: parentID, to: model(), systemPrompt: "sys")
        let copy = try #require(await session.testing_modelConversation(conversationID: copyID))
        #expect(copy.providerSessionID != nil)
        #expect(copy.providerSessionID != parentSession)
        #expect(copy.providerSessionID != child.providerSessionID)
    }

    @Test("A conversation without one is back-filled once, persisted, and every caller sees the same value")
    func backfill() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let fixture = try HarnessConversationTestFixtures.makeLocalPersistenceStack(label: "provider-session-backfill")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = HarnessRuntimeSession(container: fixture.stack.modelContainer, harnessSessionPersistenceOverride: fixture.local)
        try await session.createConversation(with: model(), userSystemPrompt: "sys")
        let id = try #require(await session.currentConversationID)
        await session.testing_clearProviderSessionID(conversationID: id)
        let legacy = try #require(await session.testing_modelConversation(conversationID: id))
        #expect(legacy.providerSessionID == nil)

        async let first = session.orchestratorRuntimeService.orchestratorAdditionalParameters(for: legacy)
        async let second = session.orchestratorRuntimeService.orchestratorAdditionalParameters(for: legacy)
        let (a, b) = await (first, second)
        let minted = try #require(ProviderSessionAffinityWire.sessionID(from: a))
        #expect(ProviderSessionAffinityWire.sessionID(from: b) == minted)
        #expect(await session.testing_modelConversation(conversationID: id)?.providerSessionID == minted)
        let record = try fixture.local.catalogConversation(id: id)
        #expect(SessionCatalogResourceCodec.decode(record?.resourceJSON)?.providerSessionID == minted)
    }
}
