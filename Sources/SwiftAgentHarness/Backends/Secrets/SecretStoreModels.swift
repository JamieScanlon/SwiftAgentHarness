import Foundation

/// Whose secrets these are. Entries and the redaction registry are keyed by it, so one tenant's values never meet
/// another's.
public struct SecretOwnerScope: Sendable, Hashable, Codable {
    public var accountID: UUID?
    public var agentID: String?

    public init(accountID: UUID? = nil, agentID: String? = nil) {
        self.accountID = accountID
        self.agentID = agentID
    }

    /// The single local operator's scope.
    public static let local = SecretOwnerScope()

    var storageKey: String { "\(accountID?.uuidString ?? "-")|\(agentID ?? "-")" }
}

/// Who changed an entry.
public struct SecretPrincipal: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable { case human, `operator`, system }
    public var kind: Kind
    public var id: String

    public init(kind: Kind, id: String) {
        self.kind = kind
        self.id = id
    }
}

public enum SecretKind: String, Sendable, Codable {
    /// Write-only after saving: usable only through a resolved reference, egress substitution or a fill.
    case protected
    /// Plaintext the operator chose to hand to commands. The agent can print it.
    case readable
}

public enum SecretForm: String, Sendable, Codable {
    case token, login, card, address
    case totpSeed = "totp-seed"
}

/// A native app a fill may target: bundle id plus code-signing identity.
public struct SecretAppIdentity: Sendable, Hashable, Codable {
    public var bundleID: String
    public var codeSigningIdentity: String

    public init(bundleID: String, codeSigningIdentity: String) {
        self.bundleID = bundleID
        self.codeSigningIdentity = codeSigningIdentity
    }
}

/// Where a secret may go: exact hosts for egress substitution, exact origins and apps for fills.
public struct SecretBindings: Sendable, Hashable, Codable {
    public var hosts: [String]
    public var origins: [String]
    public var apps: [SecretAppIdentity]

    public init(hosts: [String] = [], origins: [String] = [], apps: [SecretAppIdentity] = []) {
        self.hosts = hosts
        self.origins = origins
        self.apps = apps
    }

    public static let none = SecretBindings()
}

/// What a listing returns. It has no value field, so no code path can leak one through it.
public struct SecretMeta: Sendable, Hashable, Codable {
    public var name: String
    public var kind: SecretKind
    public var bindings: SecretBindings
    public var form: SecretForm?
    public var loginIdentifier: String?
    public var aliases: [String]
    public var gitHosts: [String]
    public var owner: SecretOwnerScope
    public var version: String
    public var updatedAt: Date
    public var updatedBy: SecretPrincipal
    public var deletedAt: Date?

    public init(
        name: String,
        kind: SecretKind,
        bindings: SecretBindings = .none,
        form: SecretForm? = nil,
        loginIdentifier: String? = nil,
        aliases: [String] = [],
        gitHosts: [String] = [],
        owner: SecretOwnerScope,
        version: String,
        updatedAt: Date,
        updatedBy: SecretPrincipal,
        deletedAt: Date? = nil
    ) {
        self.name = name
        self.kind = kind
        self.bindings = bindings
        self.form = form
        self.loginIdentifier = loginIdentifier
        self.aliases = aliases
        self.gitHosts = gitHosts
        self.owner = owner
        self.version = version
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
        self.deletedAt = deletedAt
    }
}

/// A reference config can hold in place of a value.
public struct SecretRef: Sendable, Hashable, Codable {
    public var source: String
    public var provider: String
    public var id: String

    public init(source: String = "store", provider: String = "builtin", id: String) {
        self.source = source
        self.provider = provider
        self.id = id
    }

    public static func store(_ name: String) -> SecretRef { SecretRef(id: name) }
}

/// A resolved value. Not `Codable`, and it describes itself as redacted, so it can't be logged or encoded by accident.
public struct SecretBytes: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let data: Data

    init(_ data: Data) { self.data = data }
    init(_ string: String) { self.data = Data(string.utf8) }

    public var description: String { "<redacted secret>" }
    public var debugDescription: String { "<redacted secret>" }
    var count: Int { data.count }
    var utf8String: String? { String(data: data, encoding: .utf8) }
}

/// A new or replacement entry, as a human entered it.
public struct SecretWrite: Sendable {
    public var name: String
    public var kind: SecretKind
    public var value: SecretBytes
    public var bindings: SecretBindings
    public var form: SecretForm?
    public var loginIdentifier: String?
    public var aliases: [String]
    public var gitHosts: [String]

    public init(
        name: String,
        kind: SecretKind = .protected,
        value: SecretBytes,
        bindings: SecretBindings = .none,
        form: SecretForm? = nil,
        loginIdentifier: String? = nil,
        aliases: [String] = [],
        gitHosts: [String] = []
    ) {
        self.name = name
        self.kind = kind
        self.value = value
        self.bindings = bindings
        self.form = form
        self.loginIdentifier = loginIdentifier
        self.aliases = aliases
        self.gitHosts = gitHosts
    }
}

/// The trusted surfaces a value may arrive from. Only the answer route, the settings API and the CLI mint one, so a
/// tool call can't write a value.
public struct HumanChannel: Sendable, Equatable {
    public enum Surface: String, Sendable, Codable {
        case maskedPrompt = "masked-prompt"
        case settingsPage = "settings-page"
        case cliMaskedInput = "cli-masked-input"
        case cliFileInput = "cli-file-input"
    }

    public let surface: Surface
    public let principal: SecretPrincipal

    fileprivate init(surface: Surface, principal: SecretPrincipal) {
        self.surface = surface
        self.principal = principal
    }

    /// A value typed into the settings page or the CLI by the operator.
    public static func operatorEntry(_ surface: Surface, operatorID: String) -> HumanChannel? {
        guard surface != .maskedPrompt else { return nil }
        return HumanChannel(surface: surface, principal: SecretPrincipal(kind: .operator, id: operatorID))
    }

    /// Minted by the secret-input answer route for a pending request it has matched.
    static func maskedPromptAnswer(answeredBy principal: SecretPrincipal) -> HumanChannel {
        HumanChannel(surface: .maskedPrompt, principal: principal)
    }
}

/// One coherent read: the names, values and bindings a run uses come from it together.
public struct SecretSnapshot: Sendable {
    public let owner: SecretOwnerScope
    public let takenAt: Date
    let entries: [String: (meta: SecretMeta, value: SecretBytes)]

    init(owner: SecretOwnerScope, takenAt: Date, entries: [String: (meta: SecretMeta, value: SecretBytes)]) {
        self.owner = owner
        self.takenAt = takenAt
        self.entries = entries
    }

    public var metas: [SecretMeta] { entries.values.map(\.meta).sorted { $0.name < $1.name } }
    public func meta(named name: String) -> SecretMeta? { entries[name]?.meta }

    /// The same snapshot with one entry added or replaced, everything else unchanged.
    func replacing(_ name: String, meta: SecretMeta, value: SecretBytes) -> SecretSnapshot {
        var updated = entries
        updated[name] = (meta, value)
        return SecretSnapshot(owner: owner, takenAt: takenAt, entries: updated)
    }
}

/// Held only by the three components allowed to turn a name into a value: the in-process credential resolver, the
/// egress proxy and the fill path. The Tool System never gets one.
public struct SecretResolutionCapability: Sendable {
    public enum Holder: String, Sendable { case credentialResolver, egressProxy, fillPath }
    public let holder: Holder
    fileprivate init(holder: Holder) { self.holder = holder }

    static let credentialResolver = SecretResolutionCapability(holder: .credentialResolver)
    static let egressProxy = SecretResolutionCapability(holder: .egressProxy)
    static let fillPath = SecretResolutionCapability(holder: .fillPath)
}

public enum SecretStoreError: Error, Equatable, CustomStringConvertible {
    case invalidName(String)
    case emptyProtectedValue(String)
    case valueTooLarge(String, limit: Int)
    case notFound(String)
    case backendFailure

    /// Fixed text: nothing a backend raised reaches a tool result, a log or an exception chain.
    public var description: String {
        switch self {
        case .invalidName(let name): return "\"\(name)\" isn't a valid secret name; use UPPER_SNAKE_CASE."
        case .emptyProtectedValue(let name): return "\(name) can't be saved empty."
        case .valueTooLarge(let name, let limit): return "\(name) is larger than the \(limit / 1024) KiB limit."
        case .notFound(let name): return "No secret named \(name)."
        case .backendFailure: return "The secret store couldn't complete the operation."
        }
    }
}

enum SecretValidation {
    static let maximumValueBytes = 64 * 1024

    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, ("A"..."Z").contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
    }

    static func validate(_ write: SecretWrite) throws {
        guard isValidName(write.name), write.aliases.allSatisfy(isValidName) else { throw SecretStoreError.invalidName(write.name) }
        if write.kind == .protected, write.value.data.isEmpty { throw SecretStoreError.emptyProtectedValue(write.name) }
        if write.value.count > maximumValueBytes { throw SecretStoreError.valueTooLarge(write.name, limit: maximumValueBytes) }
    }

    /// Exact host names only: lowercase ASCII or punycode, no port, no wildcard, no trailing dot, no IP literal (the
    /// proxy issues no certificate for an address, so such a binding could never be used).
    static func normalizedHosts(_ hosts: [String]) -> [String] {
        var seen = Set<String>()
        return hosts.compactMap { EgressHostNormalizer.normalize($0) }.filter {
            !$0.contains("*") && !EgressUpstreamConnector.isIPLiteral($0) && seen.insert($0).inserted
        }
    }

    /// Exact origins: `scheme://host[:port]`, lowercased, no path.
    static func normalizedOrigins(_ origins: [String]) -> [String] {
        var seen = Set<String>()
        return origins.compactMap { SecretOrigin.normalize($0) }.filter { seen.insert($0).inserted }
    }
}

enum SecretOrigin {
    static func normalize(_ raw: String) -> String? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = components.host.flatMap(EgressHostNormalizer.normalize), !host.contains("*") else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = components.port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }
}

/// The backend contract. `resolve` takes a capability only the three resolving components hold, and `write` takes a
/// ``HumanChannel`` only trusted surfaces mint.
public protocol SecretStoreBackend: Sendable {
    /// Names, kinds, bindings and timestamps of live entries. Never values.
    func list(scope: SecretOwnerScope) async throws -> [SecretMeta]
    func snapshot(scope: SecretOwnerScope, names: [String]?) async throws -> SecretSnapshot
    func write(scope: SecretOwnerScope, entry: SecretWrite, via channel: HumanChannel) async throws -> SecretMeta
    /// Soft delete; the entry is purged after the retention window.
    func delete(scope: SecretOwnerScope, name: String, by principal: SecretPrincipal) async throws
}

public extension SecretStoreBackend {
    func resolve(_ snapshot: SecretSnapshot, name: String, capability: SecretResolutionCapability) throws -> SecretBytes {
        guard let entry = snapshot.entries[name] else { throw SecretStoreError.notFound(name) }
        return entry.value
    }
}
