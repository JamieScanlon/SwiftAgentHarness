import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Code mode — host services and the store")
struct CodeModeHostServicesTests {
    private static let catalog = CodeModeCatalog(
        entries: [CodeModeCatalogTests.readFile, CodeModeCatalogTests.listIssues],
        deferredNames: []
    )

    private static func request(_ fields: [String: JSON]) -> JSON {
        .object(fields)
    }

    private static func services(
        base: [String: CodeModeStoreValue] = [:],
        provenance: CodeModeProvenance = CodeModeProvenance()
    ) -> CodeModeHostServices {
        CodeModeHostServices(catalog: catalog, committedStore: base, provenance: provenance)
    }

    @Test("Writes are buffered and read back before they are committed")
    func bufferedWrites() throws {
        let services = Self.services(base: ["kept": CodeModeStoreValue(valueJSON: "1", untrusted: false)])
        let stored = services.respond(to: Self.request(["op": .string("store"), "key": .string("a"), "value": .string("[1,2]")]))
        #expect((try? stored.get()) == .some(nil))
        #expect(try services.respond(to: Self.request(["op": .string("load"), "key": .string("a")])).get() == "\"[1,2]\"")
        #expect(try services.respond(to: Self.request(["op": .string("load"), "key": .string("kept")])).get() == "\"1\"")
        #expect(try services.respond(to: Self.request(["op": .string("load"), "key": .string("missing")])).get() == nil)
        #expect(services.pendingWrites == ["a": CodeModeStoreValue(valueJSON: "[1,2]", untrusted: false)])
    }

    @Test("A value over the per-value cap and a store over the total cap are refused")
    func caps() {
        let services = Self.services()
        let big = String(repeating: "x", count: CodeModeStore.maxValueBytes + 1)
        guard case .failure(let error) = services.respond(to: Self.request(["op": .string("store"), "key": .string("k"), "value": .string(big)])) else {
            Issue.record("expected the oversized value to be refused")
            return
        }
        #expect(error.message.contains("at most"))

        let quarter = String(repeating: "y", count: CodeModeStore.maxValueBytes - 16)
        for index in 0..<4 {
            let result = services.respond(to: Self.request(["op": .string("store"), "key": .string("k\(index)"), "value": .string(quarter)]))
            #expect((try? result.get()) == .some(nil))
        }
        let over = services.respond(to: Self.request(["op": .string("store"), "key": .string("k4"), "value": .string(quarter)]))
        guard case .failure(let total) = over else {
            Issue.record("expected the store's total cap to refuse the write")
            return
        }
        #expect(total.message.contains("may hold at most"))
        #expect(services.pendingWrites.count == 4)
    }

    @Test("A value written after untrusted content is tainted, and loading it taints the reader")
    func provenance() throws {
        let tainted = CodeModeProvenance()
        tainted.markUntrusted()
        let writer = Self.services(provenance: tainted)
        _ = writer.respond(to: Self.request(["op": .string("store"), "key": .string("page"), "value": .string("\"hi\"")]))
        #expect(writer.pendingWrites["page"]?.untrusted == true)

        let reader = CodeModeProvenance()
        let later = Self.services(base: writer.pendingWrites, provenance: reader)
        _ = try later.respond(to: Self.request(["op": .string("load"), "key": .string("other")])).get()
        #expect(!reader.isUntrusted)
        _ = try later.respond(to: Self.request(["op": .string("load"), "key": .string("page")])).get()
        #expect(reader.isUntrusted)
    }

    @Test("Discovery requests answer from the catalog")
    func discovery() throws {
        let services = Self.services()
        let listed = try #require(try services.respond(to: Self.request(["op": .string("listTools")])).get())
        #expect(listed.contains("\"namespace\":\"core\""))
        let local = try #require(try services.respond(to: Self.request(["op": .string("listTools"), "namespace": .string("core")])).get())
        #expect(local.contains("read_file"))
        let found = try #require(try services.respond(to: Self.request([
            "op": .string("searchTools"), "query": .string("issues"), "options": .object(["limit": .integer(1)]),
        ])).get())
        #expect(found.contains("mcp__github__list_issues"))
        let described = try #require(try services.respond(to: Self.request([
            "op": .string("describeTool"), "names": .array([.string("read_file")]),
        ])).get())
        #expect(described.contains("path"))
        guard case .failure = services.respond(to: Self.request(["op": .string("fetch")])) else {
            Issue.record("unknown operations should fail")
            return
        }
    }

    @Test("Later commits replace earlier values key by key")
    func fold() {
        let state = CodeModeStore.fold([
            CodeModeStoreCommittedEventPayload(outerCallID: "a", entries: [
                "x": CodeModeStoreValue(valueJSON: "1", untrusted: false),
                "y": CodeModeStoreValue(valueJSON: "2", untrusted: false),
            ]),
            CodeModeStoreCommittedEventPayload(outerCallID: "b", entries: ["x": CodeModeStoreValue(valueJSON: "3", untrusted: true)]),
        ])
        #expect(state == [
            "x": CodeModeStoreValue(valueJSON: "3", untrusted: true),
            "y": CodeModeStoreValue(valueJSON: "2", untrusted: false),
        ])
    }

    @Test("Commits persist as conversation events and fold into the committed store")
    func persistence() async throws {
        let container = try HarnessTestModelContainer.makeInMemory()
        let domain = ConversationPersistenceDomain.makeForTesting(
            container: container,
            logger: nil,
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let conversationID = try await domain.createConversation(
            with: Model(
                id: UUID(),
                protocol: .ollama,
                modelName: "code-mode:test",
                serverURL: URL(string: "http://localhost:11434")!,
                capabilities: [],
                modelProtocol: .ollama
            ),
            userSystemPrompt: "sys",
            topic: nil,
            description: nil,
            metadata: nil,
            interactionMode: .chat,
            modeProfileID: nil
        ).id
        try await domain.commitStore([:], outerCallID: "empty", conversationID: conversationID)
        #expect(await domain.codeStoreCommits(conversationID: conversationID).isEmpty)

        try await domain.commitStore(["k": CodeModeStoreValue(valueJSON: "1", untrusted: false)], outerCallID: "c1", conversationID: conversationID)
        try await domain.commitStore(["k": CodeModeStoreValue(valueJSON: "2", untrusted: false)], outerCallID: "c2", conversationID: conversationID)
        #expect(await domain.committedStore(conversationID: conversationID) == ["k": CodeModeStoreValue(valueJSON: "2", untrusted: false)])
        #expect(await domain.committedStore(conversationID: UUID()).isEmpty)
    }

    @Test("Store commits are inherited by branches up to the fork point")
    func branchInheritance() {
        #expect(
            DerivedArtifactContractMatrix.branchInheritanceRule(forPersistedKind: ConversationEventKind.codeStoreCommitted.rawValue)
                == .rawPrefixScoped
        )
    }

    @Test("Journals round-trip through the catalog's run state and are removed")
    func persistedJournals() async throws {
        let container = try HarnessTestModelContainer.makeInMemory()
        let persistence = InMemoryHarnessSessionPersistence()
        let domain = ConversationPersistenceDomain.makeForTesting(
            container: container,
            logger: nil,
            harnessSessionPersistenceOverride: persistence
        )
        let store = PersistedCodeModeJournalStore(domain: domain)
        let conversationID = UUID()
        let journal = CodeModeJournal(start: CodeModeJournal.Start(
            outerCallID: "toolu/01",
            start: ProgramStart(source: "return 1", seed: 7, startedAt: Date(timeIntervalSince1970: 1_800_000_000), limits: ProgramLimits()),
            engineFingerprint: "test",
            declarationsHash: "hash"
        ))
        try await store.save(journal, conversationID: conversationID)
        let loaded = try #require(await store.journal(conversationID: conversationID, outerCallID: "toolu/01"))
        #expect(loaded.start.start.source == "return 1")
        #expect(loaded.start.start.seed == 7)
        let key = CatalogCodeModeJournalStore.key(for: conversationID)
        #expect(try persistence.getStateMetaValue(key: key) != nil)
        await store.remove(conversationID: conversationID, outerCallID: "toolu/01")
        #expect(await store.journal(conversationID: conversationID, outerCallID: "toolu/01") == nil)
        #expect(try persistence.getStateMetaValue(key: key) == nil, "no empty value is left behind")
    }
}
