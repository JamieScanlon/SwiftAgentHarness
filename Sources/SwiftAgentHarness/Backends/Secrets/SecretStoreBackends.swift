import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

/// The entries both built-in backends keep, with the write, delete and purge rules in one place.
struct SecretLedger: Sendable {
    struct Record: Sendable, Codable {
        var meta: SecretMeta
        var value: Data
    }

    var records: [String: [String: Record]] = [:]
    static let retention: TimeInterval = 30 * 24 * 3600

    func live(_ scope: SecretOwnerScope) -> [Record] {
        (records[scope.storageKey] ?? [:]).values.filter { $0.meta.deletedAt == nil }
    }

    func list(_ scope: SecretOwnerScope) -> [SecretMeta] {
        live(scope).map(\.meta).sorted { $0.name < $1.name }
    }

    func snapshot(_ scope: SecretOwnerScope, names: [String]?, now: Date) -> SecretSnapshot {
        let wanted = names.map(Set.init)
        var entries: [String: (meta: SecretMeta, value: SecretBytes)] = [:]
        for record in live(scope) where wanted?.contains(record.meta.name) ?? true {
            entries[record.meta.name] = (record.meta, SecretBytes(record.value))
        }
        return SecretSnapshot(owner: scope, takenAt: now, entries: entries)
    }

    mutating func write(_ scope: SecretOwnerScope, entry: SecretWrite, principal: SecretPrincipal, now: Date) throws -> SecretMeta {
        try SecretValidation.validate(entry)
        let meta = SecretMeta(
            name: entry.name,
            kind: entry.kind,
            bindings: SecretBindings(
                hosts: SecretValidation.normalizedHosts(entry.bindings.hosts),
                origins: SecretValidation.normalizedOrigins(entry.bindings.origins),
                apps: entry.bindings.apps
            ),
            form: entry.form,
            loginIdentifier: entry.loginIdentifier,
            aliases: entry.aliases,
            gitHosts: SecretValidation.normalizedHosts(entry.gitHosts),
            owner: scope,
            version: UUID().uuidString.lowercased(),
            updatedAt: now,
            updatedBy: principal
        )
        records[scope.storageKey, default: [:]][entry.name] = Record(meta: meta, value: entry.value.data)
        purge(now: now)
        return meta
    }

    mutating func delete(_ scope: SecretOwnerScope, name: String, principal: SecretPrincipal, now: Date) throws {
        guard var record = records[scope.storageKey]?[name], record.meta.deletedAt == nil else { throw SecretStoreError.notFound(name) }
        record.meta.deletedAt = now
        record.meta.updatedBy = principal
        record.meta.version = UUID().uuidString.lowercased()
        record.value = Data()
        records[scope.storageKey]?[name] = record
        purge(now: now)
    }

    mutating func purge(now: Date) {
        for key in records.keys {
            records[key] = records[key]?.filter { _, record in
                guard let deletedAt = record.meta.deletedAt else { return true }
                return now.timeIntervalSince(deletedAt) < Self.retention
            }
        }
    }
}

/// A store that lives only as long as the process.
public actor InMemorySecretStore: SecretStoreBackend {
    private var ledger = SecretLedger()
    private let now: @Sendable () -> Date

    public init() { self.now = { Date() } }
    init(now: @escaping @Sendable () -> Date) { self.now = now }

    public func list(scope: SecretOwnerScope) async throws -> [SecretMeta] { ledger.list(scope) }

    public func snapshot(scope: SecretOwnerScope, names: [String]?) async throws -> SecretSnapshot {
        ledger.snapshot(scope, names: names, now: now())
    }

    public func write(scope: SecretOwnerScope, entry: SecretWrite, via channel: HumanChannel) async throws -> SecretMeta {
        try ledger.write(scope, entry: entry, principal: channel.principal, now: now())
    }

    public func delete(scope: SecretOwnerScope, name: String, by principal: SecretPrincipal) async throws {
        try ledger.delete(scope, name: name, principal: principal, now: now())
    }
}

/// Where the built-in store's encryption key lives.
public protocol SecretStoreKeyProviding: Sendable {
    func loadOrCreateKey() throws -> SymmetricKey
}

/// A key in a `0600` file beside the store. A backup of the data directory carries the key with it.
public struct FileSecretKeyProvider: SecretStoreKeyProviding {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func loadOrCreateKey() throws -> SymmetricKey {
        if let data = try? Data(contentsOf: url), data.count == 32 { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw SecretStoreError.backendFailure
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: data)
        try handle.close()
        return key
    }
}

#if canImport(Security)
/// A key in the login keychain. A backup of the data directory can't open the store, and neither can an unattended run
/// while the user is logged out.
public struct KeychainSecretKeyProvider: SecretStoreKeyProviding {
    public let service: String
    public let account: String

    public init(service: String = "SwiftAgentHarness.secrets", account: String = "store-key") {
        self.service = service
        self.account = account
    }

    public func loadOrCreateKey() throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        let key = SymmetricKey(size: .bits256)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key.withUnsafeBytes { Data($0) },
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw SecretStoreError.backendFailure }
        return key
    }
}
#endif

/// Uses the keychain where it is reachable, and a `0600` key file otherwise.
public struct DefaultSecretKeyProvider: SecretStoreKeyProviding {
    public let fallback: FileSecretKeyProvider
    /// The keychain item's account; each store of encrypted data has its own key.
    public let account: String

    public init(fallbackKeyURL: URL, account: String = "store-key") {
        self.fallback = FileSecretKeyProvider(url: fallbackKeyURL)
        self.account = account
    }

    public func loadOrCreateKey() throws -> SymmetricKey {
        #if canImport(Security)
        if let key = try? KeychainSecretKeyProvider(account: account).loadOrCreateKey() { return key }
        #endif
        return try fallback.loadOrCreateKey()
    }
}

/// The built-in store: entries in one file, each value sealed with AES-GCM under a key kept outside the file.
public actor EncryptedFileSecretStore: SecretStoreBackend {
    private struct Disk: Codable {
        var records: [String: [String: SealedRecord]]
    }

    private struct SealedRecord: Codable {
        var meta: SecretMeta
        var sealed: Data
    }

    private let url: URL
    private let keyProvider: any SecretStoreKeyProviding
    private let now: @Sendable () -> Date
    private var ledger: SecretLedger?
    private var key: SymmetricKey?

    public init(url: URL, keyProvider: any SecretStoreKeyProviding) {
        self.url = url
        self.keyProvider = keyProvider
        self.now = { Date() }
    }

    /// The store kept in `directory`, with its key in the keychain or, where that isn't reachable, in a `0600` file
    /// beside it. Neither is touched before the first entry is written.
    public init(directory: URL) {
        self.init(
            url: directory.appendingPathComponent("secrets.json", isDirectory: false),
            keyProvider: DefaultSecretKeyProvider(fallbackKeyURL: directory.appendingPathComponent("secrets.key", isDirectory: false))
        )
    }

    init(url: URL, keyProvider: any SecretStoreKeyProviding, now: @escaping @Sendable () -> Date) {
        self.url = url
        self.keyProvider = keyProvider
        self.now = now
    }

    public func list(scope: SecretOwnerScope) async throws -> [SecretMeta] {
        try loaded().list(scope)
    }

    public func snapshot(scope: SecretOwnerScope, names: [String]?) async throws -> SecretSnapshot {
        try loaded().snapshot(scope, names: names, now: now())
    }

    public func write(scope: SecretOwnerScope, entry: SecretWrite, via channel: HumanChannel) async throws -> SecretMeta {
        var ledger = try loaded()
        let meta = try ledger.write(scope, entry: entry, principal: channel.principal, now: now())
        try persist(ledger)
        return meta
    }

    public func delete(scope: SecretOwnerScope, name: String, by principal: SecretPrincipal) async throws {
        var ledger = try loaded()
        try ledger.delete(scope, name: name, principal: principal, now: now())
        try persist(ledger)
    }

    private func symmetricKey() throws -> SymmetricKey {
        if let key { return key }
        do {
            let loaded = try keyProvider.loadOrCreateKey()
            key = loaded
            return loaded
        } catch {
            throw SecretStoreError.backendFailure
        }
    }

    private func loaded() throws -> SecretLedger {
        if let ledger { return ledger }
        guard FileManager.default.fileExists(atPath: url.path) else {
            ledger = SecretLedger()
            return ledger!
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let disk = try decoder.decode(Disk.self, from: Data(contentsOf: url))
            let key = try symmetricKey()
            var result = SecretLedger()
            for (scope, entries) in disk.records {
                for (name, record) in entries {
                    let value = record.sealed.isEmpty ? Data() : try AES.GCM.open(AES.GCM.SealedBox(combined: record.sealed), using: key, authenticating: Data(name.utf8))
                    result.records[scope, default: [:]][name] = SecretLedger.Record(meta: record.meta, value: value)
                }
            }
            ledger = result
            return result
        } catch {
            throw SecretStoreError.backendFailure
        }
    }

    private func persist(_ updated: SecretLedger) throws {
        do {
            let key = try symmetricKey()
            var disk = Disk(records: [:])
            for (scope, entries) in updated.records {
                for (name, record) in entries {
                    let sealed = record.value.isEmpty ? Data() : try AES.GCM.seal(record.value, using: key, authenticating: Data(name.utf8)).combined ?? Data()
                    disk.records[scope, default: [:]][name] = SealedRecord(meta: record.meta, sealed: sealed)
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .secondsSince1970
            let data = try encoder.encode(disk)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = url.appendingPathExtension("tmp")
            FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.write(contentsOf: data)
            try handle.close()
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            ledger = updated
        } catch {
            throw SecretStoreError.backendFailure
        }
    }
}
