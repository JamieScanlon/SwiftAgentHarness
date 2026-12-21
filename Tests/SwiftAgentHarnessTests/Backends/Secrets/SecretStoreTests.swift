import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Secret store")
struct SecretStoreTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!
    private let scope = SecretOwnerScope(accountID: UUID())

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("secrets-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Listings carry metadata and never a value; snapshots resolve only with a capability")
    func listAndResolve() async throws {
        let store = InMemorySecretStore()
        let meta = try await store.write(scope: scope, entry: SecretWrite(name: "STRIPE_API_KEY", value: SecretBytes("sk_test_123"), bindings: SecretBindings(hosts: ["API.Stripe.com.", "*.evil.com"])), via: human)
        #expect(meta.bindings.hosts == ["api.stripe.com"])
        #expect(meta.updatedBy.kind == .operator)
        let listed = try await store.list(scope: scope)
        #expect(listed.map(\.name) == ["STRIPE_API_KEY"])
        let encoded = String(decoding: try JSONEncoder().encode(listed), as: UTF8.self)
        #expect(!encoded.contains("sk_test_123"))
        let snapshot = try await store.snapshot(scope: scope, names: nil)
        let value = try store.resolve(snapshot, name: "STRIPE_API_KEY", capability: .egressProxy)
        #expect(value.utf8String == "sk_test_123")
        #expect("\(value)" == "<redacted secret>")
        #expect(try await store.list(scope: SecretOwnerScope(accountID: UUID())).isEmpty)
    }

    @Test("Names, empty protected values and oversized values are refused; whitespace is kept exactly")
    func validation() async throws {
        let store = InMemorySecretStore()
        await #expect(throws: SecretStoreError.invalidName("lower")) { _ = try await store.write(scope: scope, entry: SecretWrite(name: "lower", value: SecretBytes("x")), via: human) }
        await #expect(throws: SecretStoreError.emptyProtectedValue("EMPTY")) { _ = try await store.write(scope: scope, entry: SecretWrite(name: "EMPTY", value: SecretBytes("")), via: human) }
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "BLANK_OK", kind: .readable, value: SecretBytes("")), via: human)
        await #expect(throws: SecretStoreError.self) { _ = try await store.write(scope: scope, entry: SecretWrite(name: "BIG", value: SecretBytes(Data(count: 70_000))), via: human) }
        let pem = "-----BEGIN KEY-----\n  abc\r\n-----END KEY-----\n"
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "PEM_KEY", value: SecretBytes(pem)), via: human)
        let snapshot = try await store.snapshot(scope: scope, names: ["PEM_KEY"])
        #expect(try store.resolve(snapshot, name: "PEM_KEY", capability: .credentialResolver).utf8String == pem)
    }

    @Test("Snapshots are coherent: a later write doesn't change one already taken")
    func coherentSnapshots() async throws {
        let store = InMemorySecretStore()
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "TOKEN", value: SecretBytes("one"), bindings: SecretBindings(hosts: ["a.example"])), via: human)
        let before = try await store.snapshot(scope: scope, names: nil)
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "TOKEN", value: SecretBytes("two"), bindings: SecretBindings(hosts: ["b.example"])), via: human)
        #expect(try store.resolve(before, name: "TOKEN", capability: .egressProxy).utf8String == "one")
        #expect(before.meta(named: "TOKEN")?.bindings.hosts == ["a.example"])
    }

    @Test("Delete is soft and the entry is purged after the retention window")
    func softDelete() async throws {
        let clock = SecretTestClock()
        let store = InMemorySecretStore(now: { clock.now })
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "OLD", value: SecretBytes("v")), via: human)
        try await store.delete(scope: scope, name: "OLD", by: SecretPrincipal(kind: .human, id: "u"))
        #expect(try await store.list(scope: scope).isEmpty)
        await #expect(throws: SecretStoreError.notFound("OLD")) { try await store.delete(scope: scope, name: "OLD", by: SecretPrincipal(kind: .human, id: "u")) }
        clock.advance(SecretLedger.retention + 1)
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "NEW", value: SecretBytes("v")), via: human)
        #expect(try await store.list(scope: scope).map(\.name) == ["NEW"])
    }

    @Test("The encrypted file store keeps values sealed at rest and reopens them with its key")
    func encryptedFile() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keyURL = dir.appendingPathComponent("store.key")
        let storeURL = dir.appendingPathComponent("secrets.json")
        let store = EncryptedFileSecretStore(url: storeURL, keyProvider: FileSecretKeyProvider(url: keyURL))
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "GITHUB_TOKEN", value: SecretBytes("ghp_secretvalue"), aliases: ["GH_TOKEN"]), via: human)
        let raw = try String(contentsOf: storeURL, encoding: .utf8)
        #expect(!raw.contains("ghp_secretvalue"))
        #expect(raw.contains("GITHUB_TOKEN"))
        let keyAttributes = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        #expect((keyAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let storeAttributes = try FileManager.default.attributesOfItem(atPath: storeURL.path)
        #expect((storeAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let reopened = EncryptedFileSecretStore(url: storeURL, keyProvider: FileSecretKeyProvider(url: keyURL))
        let snapshot = try await reopened.snapshot(scope: scope, names: nil)
        #expect(try reopened.resolve(snapshot, name: "GITHUB_TOKEN", capability: .egressProxy).utf8String == "ghp_secretvalue")

        let wrongKey = EncryptedFileSecretStore(url: storeURL, keyProvider: FileSecretKeyProvider(url: dir.appendingPathComponent("other.key")))
        await #expect(throws: SecretStoreError.backendFailure) { _ = try await wrongKey.list(scope: scope) }
    }

    @Test("A reopened store keeps an entry's dates, so a deleted entry is purged when its retention ends")
    func datesSurviveReopening() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = SecretTestClock()
        func open() -> EncryptedFileSecretStore {
            EncryptedFileSecretStore(
                url: dir.appendingPathComponent("secrets.json"),
                keyProvider: FileSecretKeyProvider(url: dir.appendingPathComponent("secrets.key")),
                now: { clock.now }
            )
        }
        let written = try await open().write(scope: scope, entry: SecretWrite(name: "KEPT", value: SecretBytes("v")), via: human)
        let reread = try #require(try await open().list(scope: scope).first)
        #expect(abs(reread.updatedAt.timeIntervalSince(written.updatedAt)) < 0.001)

        _ = try await open().write(scope: scope, entry: SecretWrite(name: "OLD", value: SecretBytes("v")), via: human)
        try await open().delete(scope: scope, name: "OLD", by: SecretPrincipal(kind: .human, id: "u"))
        clock.advance(SecretLedger.retention + 1)
        _ = try await open().write(scope: scope, entry: SecretWrite(name: "NEW", value: SecretBytes("v")), via: human)
        let raw = try String(contentsOf: dir.appendingPathComponent("secrets.json"), encoding: .utf8)
        #expect(!raw.contains("OLD"))
    }

    @Test("Only trusted surfaces mint a human channel")
    func humanChannel() {
        #expect(HumanChannel.operatorEntry(.maskedPrompt, operatorID: "x") == nil)
        #expect(HumanChannel.operatorEntry(.cliFileInput, operatorID: "x")?.surface == .cliFileInput)
        #expect(SecretStoreError.backendFailure.description == "The secret store couldn't complete the operation.")
    }
}

final class SecretTestClock: Sendable {
    private let current = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { current.withLock { $0 += seconds } }
}
