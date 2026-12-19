import Foundation
import Testing
import SwiftAgentHarnessProviders
@testable import SwiftAgentHarness

@Suite("Auth profiles that reference stored secrets", .serialized)
struct AuthProfileSecretRefTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    private static let file = """
    {
      "default": {
        "openai": { "apiKey": { "source": "store", "provider": "builtin", "id": "OPENAI_KEY" } },
        "anthropic": { "keys": [ { "id": "primary", "apiKey": { "id": "ANTHROPIC_KEY" } }, { "id": "plain", "apiKey": "sk-plain" } ] }
      },
      "work": { "openai": { "accessToken": { "source": "vault", "id": "WORK_KEY" } } }
    }
    """.data(using: .utf8)!

    private func service(values: [String: String]) async throws -> SecretsService {
        let store = InMemorySecretStore()
        for (name, value) in values {
            _ = try await store.write(scope: .local, entry: SecretWrite(name: name, value: SecretBytes(value)), via: human)
        }
        return SecretsService(store: store)
    }

    private func activate(_ store: AuthProfileStore, _ service: SecretsService) async {
        await store.secretSnapshot?.activate(store.secretReferences()) { ref in try await service.resolveReference(ref, owner: .local) }
    }

    @Test("The file's references, nested in key arrays and under any label, are listed once each")
    func references() {
        let seed = AuthProfile(id: "seed", providerID: "openai", authType: .apiKey, apiKeyRef: .store("OPENAI_KEY"))
        let store = AuthProfileStore(environment: [:], authProfilesFileData: Self.file, seedProfiles: [seed])
        let ids = store.secretReferences().map(\.id).sorted()
        #expect(ids == ["ANTHROPIC_KEY", "OPENAI_KEY", "WORK_KEY"])
    }

    @Test("An activated reference becomes the profile's key, remembers its source, and is registered for redaction")
    func resolves() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let service = try await service(values: ["OPENAI_KEY": "sk-from-store", "ANTHROPIC_KEY": "sk-ant-store"])
        let store = AuthProfileStore(environment: [:], authProfilesFileData: Self.file, secretSnapshot: AuthSecretSnapshot())
        await activate(store, service)
        let openai = try store.resolveCredential(providerID: "openai")
        #expect(openai.bearerToken == "sk-from-store")
        #expect(openai.profile.apiKeyRef == .store("OPENAI_KEY"))
        let anthropic = try store.resolveCredentialPool(providerID: "anthropic")
        #expect(Set(anthropic.compactMap(\.apiKey)) == ["sk-ant-store", "sk-plain"])
        #expect(await service.redactor.scrub("key=sk-from-store", owner: .local) == "key=[redacted secret OPENAI_KEY]")
        let unresolved = try #require(store.secretSnapshot).unresolvedReferences
        #expect(unresolved.keys.map(\.id) == ["WORK_KEY"])
        #expect(unresolved.values.first?.contains("vault") == true)
    }

    @Test("A reference that doesn't resolve leaves its profile out, so the pool falls through to other sources")
    func unresolved() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let service = try await service(values: [:])
        let store = AuthProfileStore(environment: ["OPENAI_API_KEY": "sk-env"], authProfilesFileData: Self.file, secretSnapshot: AuthSecretSnapshot())
        await activate(store, service)
        let resolved = try store.resolveCredential(providerID: "openai")
        #expect(resolved.bearerToken == "sk-env")
        #expect(resolved.profile.source == .env)
        #expect(store.secretSnapshot?.unresolvedReferences[.store("OPENAI_KEY")]?.contains("no stored secret") == true)

        let alone = AuthProfileStore(environment: [:], authProfilesFileData: Self.file, secretSnapshot: AuthSecretSnapshot())
        await activate(alone, service)
        #expect(throws: AuthProfileStoreError.self) { try alone.resolveCredential(providerID: "openai") }
    }

    @Test("Without activation a reference never resolves to anything, even the reference's name")
    func beforeActivation() throws {
        ProviderTestManifestSupport.prepareRegistry()
        let store = AuthProfileStore(environment: [:], authProfilesFileData: Self.file, secretSnapshot: AuthSecretSnapshot())
        #expect(throws: AuthProfileStoreError.self) { try store.resolveCredential(providerID: "openai") }
        let pool = try store.resolveCredentialPool(providerID: "anthropic")
        #expect(pool.map(\.apiKey) == ["sk-plain"])
    }

    @Test("Seed profiles can carry a reference instead of a key")
    func seeds() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let service = try await service(values: ["OPENAI_KEY": "sk-seeded"])
        let seed = AuthProfile(id: "seed", providerID: "openai", authType: .apiKey, apiKeyRef: .store("OPENAI_KEY"), source: .config)
        let store = AuthProfileStore(environment: [:], seedProfiles: [seed], secretSnapshot: AuthSecretSnapshot())
        await activate(store, service)
        #expect(try store.resolveCredential(providerID: "openai").bearerToken == "sk-seeded")
    }

    @Test("Activation replaces the snapshot, so a deleted secret stops resolving at the next activation")
    func reactivation() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let backing = InMemorySecretStore()
        _ = try await backing.write(scope: .local, entry: SecretWrite(name: "OPENAI_KEY", value: SecretBytes("sk-1")), via: human)
        let service = SecretsService(store: backing)
        let store = AuthProfileStore(environment: [:], authProfilesFileData: Self.file, secretSnapshot: AuthSecretSnapshot())
        await activate(store, service)
        #expect(try store.resolveCredential(providerID: "openai").bearerToken == "sk-1")
        try await backing.delete(scope: .local, name: "OPENAI_KEY", by: SecretPrincipal(kind: .operator, id: "op"))
        await activate(store, service)
        #expect(throws: AuthProfileStoreError.self) { try store.resolveCredential(providerID: "openai") }
    }

    @Test("The runtime gives the standard factory's auth store a snapshot of its own, and keeps a host's")
    func runtimeAttachesSnapshot() {
        let attached = ConversationRuntimeDependencies.attachingAuthSecretSnapshot(to: StandardModelLLMFactory(authProfileStore: AuthProfileStore(environment: [:])))
        #expect((attached as? StandardModelLLMFactory)?.authProfileStore.secretSnapshot != nil)
        let mine = AuthSecretSnapshot()
        let kept = ConversationRuntimeDependencies.attachingAuthSecretSnapshot(to: StandardModelLLMFactory(authProfileStore: AuthProfileStore(environment: [:], secretSnapshot: mine)))
        #expect((kept as? StandardModelLLMFactory)?.authProfileStore.secretSnapshot === mine)
    }

    @Test("An auth profile with a reference still decodes from records written before references existed")
    func codable() throws {
        let legacy = #"{"id":"a","providerID":"openai","authType":"api-key","apiKey":"k","priority":0,"lastStatus":"ok","source":"env"}"#
        let decoded = try JSONDecoder().decode(AuthProfile.self, from: Data(legacy.utf8))
        #expect(decoded.apiKeyRef == nil)
        let withRef = AuthProfile(id: "b", providerID: "openai", authType: .apiKey, apiKeyRef: .store("K"))
        let roundTripped = try JSONDecoder().decode(AuthProfile.self, from: JSONEncoder().encode(withRef))
        #expect(roundTripped.apiKeyRef == .store("K"))
    }
}
