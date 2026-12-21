import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("State a host keeps beside its catalog")
struct DurableHostStateTests {
    private static func recordDenied(_ ledger: StandingGrantLedger) async {
        await ledger.recordDenied(
            definition: AutomationDefinition(
                reference: AutomationReference(kind: .schedule, id: "nightly"), name: "Nightly", generation: 0,
                prompt: "tidy up", senderVerdict: "owner"
            ),
            binding: ToolCallApprovalBinding.from(call: ToolCallRequest(id: "c1", name: "bash", arguments: .object(["command": .string("ls")]))),
            operation: "ls", scopeLine: "line", grantable: true, conversationID: UUID(), toolCallID: "c1", now: Date()
        )
    }

    private static func gate(store: (any ApprovalReviewerStateStoring)? = nil) -> ToolApprovalClassifierGate {
        ToolApprovalClassifierGate(
            dispatcher: GatekeeperFixtures.dispatcher(
                provider: GatekeeperFixtures.provider(pClear: 0.02, concern: .destructive, counter: CallCounter())
            ),
            configuration: ToolApprovalClassifierConfiguration(
                policy: GatekeeperFixtures.policy(), denyPolicy: GatekeeperFixtures.denyPolicy()
            ),
            stateStore: store
        )
    }

    private static func deny(_ gate: ToolApprovalClassifierGate, conversationID: UUID) async {
        _ = await gate.review(ToolApprovalClassifierInput(
            conversationID: conversationID, toolName: "bash", arguments: .object(["command": .string("rm -rf a")]),
            route: .user, isElevated: false, transcript: [GatekeeperFixtures.userMessage("Clean up.")]
        ), canAskPerson: true)
    }

    private static func dependencies(
        in root: URL, gate: ToolApprovalClassifierGate? = nil, secrets: (any SecretStoreBackend)? = nil
    ) async throws -> ConversationRuntimeDependencies {
        let domain = ConversationPersistenceDomain.makeForTesting(
            container: try HarnessConversationTestFixtures.makeInMemoryContainer(),
            logger: nil,
            harnessSessionPersistenceOverride: try LocalHarnessSessionPersistence(root: root)
        )
        let compaction = CompactionConcurrencyCoordinator()
        let (session, _) = HarnessRuntimeSession.makeProduction(
            persistenceDomain: domain,
            logger: nil,
            configuration: .lockedDownBaseline,
            conversationTransformer: NoOpConversationTransformer(),
            llmFactory: StandardModelLLMFactory(),
            registryEntryProvider: nil,
            rankedRegistryEntriesProvider: nil,
            delegateCostTracker: nil,
            callScheduler: ModelCallScheduler(),
            invocationCoordinator: ModelInvocationCoordinator(),
            compactionCoordinator: compaction,
            contextEngine: DefaultContextEngine(compactionCoordinator: compaction, logger: nil),
            modeRegistry: ModeRegistryTestSupport.makePort(),
            toolApprovalClassifierGate: gate,
            secretStore: secrets
        )
        return await session.runtimeDependencies
    }

    private static func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("host-state-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("a host over a catalog on disk keeps grants and the reviewer's denials across a restart without being told to")
    func survivesRestart() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let conversationID = UUID()

        let firstGate = Self.gate()
        let first = try await Self.dependencies(in: root, gate: firstGate)
        await Self.recordDenied(StandingGrantLedger(store: first.standingGrantStore))
        await Self.deny(firstGate, conversationID: conversationID)

        let secondGate = Self.gate()
        let second = try await Self.dependencies(in: root, gate: secondGate)
        #expect(await second.standingGrantStore.deniedOperations().map(\.operation) == ["ls"])
        #expect(await secondGate.state(for: conversationID).streak.count == 1)
    }

    @Test("secrets go to an encrypted file beside the catalog, and reading an empty store creates no key")
    func secretsBesideCatalog() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let deps = try await Self.dependencies(in: root)
        #expect(deps.persistenceDomain.stateDirectory == root)
        #expect(try await deps.secrets.list(owner: .local).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("secrets.key").path))

        let human = try #require(HumanChannel.operatorEntry(.settingsPage, operatorID: "op"))
        func store() -> EncryptedFileSecretStore {
            EncryptedFileSecretStore(
                url: root.appendingPathComponent("secrets.json"),
                keyProvider: FileSecretKeyProvider(url: root.appendingPathComponent("test.key"))
            )
        }
        _ = try await store().write(scope: .local, entry: SecretWrite(name: "API_KEY", value: SecretBytes("v")), via: human)
        let restarted = try await Self.dependencies(in: root, secrets: store())
        #expect(try await restarted.secrets.list(owner: .local).map(\.name) == ["API_KEY"])
    }

    @Test("a store the host chose is used as it is, and a catalog in memory writes no files")
    func hostChoiceAndInMemory() async throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let chosen = InMemoryApprovalReviewerStateStore()
        let gate = Self.gate(store: chosen)
        _ = try await Self.dependencies(in: root, gate: gate)
        let conversationID = UUID()
        await Self.deny(gate, conversationID: conversationID)
        #expect(await chosen.state(for: conversationID).streak.count == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("approvals").path))

        let inMemory = ConversationPersistenceDomain.makeForTesting(
            container: try HarnessConversationTestFixtures.makeInMemoryContainer(),
            logger: nil,
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        #expect(inMemory.stateDirectory == nil)
    }
}
