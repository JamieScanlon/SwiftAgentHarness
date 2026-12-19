import CryptoKit
import Foundation

/// Destination hosts compared byte for byte: lowercase, IDNA to ASCII, no trailing dot, no port.
enum EgressHostNormalizer {
    static func normalize(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.contains("/"), !host.contains("@"), !host.contains(" ") else { return nil }
        if host.contains(":") {
            return isIPv6Literal(host) ? host : nil
        }
        if host.unicodeScalars.allSatisfy(\.isASCII) { return host }
        var components = URLComponents()
        components.host = host
        guard let encoded = components.encodedHost?.lowercased(), encoded.unicodeScalars.allSatisfy(\.isASCII), !encoded.contains("%") else { return nil }
        return encoded
    }

    private static func isIPv6Literal(_ host: String) -> Bool {
        var address = in6_addr()
        return host.withCString { inet_pton(AF_INET6, $0, &address) } == 1
    }
}

/// `hp-sent-v1.<base64url AEAD of {entry id, grant id}>.end`. The key lives in the proxy and changes at every start,
/// so a placeholder means nothing outside its grant or after a restart.
struct EgressPlaceholderCodec: Sendable {
    static let prefix = "hp-sent-v1."
    static let suffix = ".end"
    /// Nonce (12) + ciphertext (32) + tag (16), base64url without padding.
    static let bodyLength = 80
    static let tokenLength = prefix.utf8.count + bodyLength + suffix.utf8.count

    private let key: SymmetricKey

    init(key: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.key = key
    }

    func encode(entryID: UUID, grantID: UUID) -> String {
        var plain = Data()
        withUnsafeBytes(of: entryID.uuid) { plain.append(contentsOf: $0) }
        withUnsafeBytes(of: grantID.uuid) { plain.append(contentsOf: $0) }
        // ChaChaPoly sealing never fails for a valid key and in-memory input.
        let sealed = try! ChaChaPoly.seal(plain, using: key).combined
        return Self.prefix + Self.base64url(sealed) + Self.suffix
    }

    /// The entry and grant a placeholder names, or nil when it was tampered with or sealed under another key.
    func decode(_ token: String) -> (entryID: UUID, grantID: UUID)? {
        guard token.hasPrefix(Self.prefix), token.hasSuffix(Self.suffix) else { return nil }
        let body = String(token.dropFirst(Self.prefix.count).dropLast(Self.suffix.count))
        guard let data = Self.unbase64url(body),
              let box = try? ChaChaPoly.SealedBox(combined: data),
              let plain = try? ChaChaPoly.open(box, using: key), plain.count == 32 else { return nil }
        let bytes = [UInt8](plain)
        return (UUID(uuid: Self.tuple(bytes[0..<16])), UUID(uuid: Self.tuple(bytes[16..<32])))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func unbase64url(_ string: String) -> Data? {
        var base = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base.append("=") }
        return Data(base64Encoded: base)
    }

    private static func tuple(_ slice: ArraySlice<UInt8>) -> uuid_t {
        let b = Array(slice)
        return (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
    }
}

/// Finds placeholders in a byte stream, holding back a carry window so one split across chunks is still found.
struct EgressPlaceholderScanner {
    enum Piece: Equatable {
        case bytes(Data)
        case placeholder(String)
        /// Starts like a placeholder but isn't one: the request is refused.
        case malformed
    }

    private static let prefix = Array(EgressPlaceholderCodec.prefix.utf8)
    private static let suffix = Array(EgressPlaceholderCodec.suffix.utf8)
    private var carry: [UInt8] = []

    /// Pieces that are final; up to one token's worth of bytes may stay in the carry.
    mutating func feed(_ chunk: Data) -> [Piece] {
        carry.append(contentsOf: chunk)
        return drain(final: false)
    }

    mutating func finish() -> [Piece] {
        drain(final: true)
    }

    static func scanAll(_ data: Data) -> [Piece] {
        var scanner = EgressPlaceholderScanner()
        var merged: [Piece] = []
        for piece in scanner.feed(data) + scanner.finish() {
            if case .bytes(let next) = piece, case .bytes(let previous)? = merged.last {
                merged[merged.count - 1] = .bytes(previous + next)
            } else {
                merged.append(piece)
            }
        }
        return merged
    }

    private mutating func drain(final: Bool) -> [Piece] {
        var pieces: [Piece] = []
        var literal: [UInt8] = []
        var index = 0
        func flushLiteral() {
            if !literal.isEmpty { pieces.append(.bytes(Data(literal))); literal.removeAll() }
        }
        while index < carry.count {
            if let start = Self.match(Self.prefix, in: carry, at: index) {
                switch start {
                case .full:
                    let tokenEnd = index + EgressPlaceholderCodec.tokenLength
                    if tokenEnd > carry.count {
                        if final {
                            flushLiteral(); pieces.append(.malformed); carry.removeAll(); return pieces
                        }
                        flushLiteral(); carry.removeFirst(index); return pieces
                    }
                    let candidate = Array(carry[index..<tokenEnd])
                    let bodyRange = Self.prefix.count..<(Self.prefix.count + EgressPlaceholderCodec.bodyLength)
                    let suffixOK = Array(candidate[bodyRange.upperBound...]) == Self.suffix
                    let bodyOK = candidate[bodyRange].allSatisfy(Self.isBase64url)
                    flushLiteral()
                    pieces.append(suffixOK && bodyOK ? .placeholder(String(decoding: candidate, as: UTF8.self)) : .malformed)
                    index = tokenEnd
                case .partial:
                    if final { literal.append(contentsOf: carry[index...]); index = carry.count; break }
                    flushLiteral(); carry.removeFirst(index); return pieces
                }
            } else {
                literal.append(carry[index])
                index += 1
            }
        }
        flushLiteral()
        carry.removeAll()
        return pieces
    }

    private enum PrefixMatch { case full, partial }

    private static func match(_ prefix: [UInt8], in buffer: [UInt8], at index: Int) -> PrefixMatch? {
        let available = buffer.count - index
        let length = min(prefix.count, available)
        for offset in 0..<length where buffer[index + offset] != prefix[offset] { return nil }
        return length == prefix.count ? .full : .partial
    }

    private static func isBase64url(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F
    }
}

/// One managed process's access: its own proxy password and a fixed snapshot of entries and bindings.
struct EgressGrant: Sendable {
    struct Entry: Sendable, Equatable {
        var name: String
        var entryID: UUID
        var hosts: [String]
        var version: String
        var aliases: [String]
        var gitHosts: [String]
    }

    let id: UUID
    let processID: String
    let proxyPassword: String
    let owner: SecretOwnerScope
    let entries: [Entry]
    let snapshot: SecretSnapshot
    let createdAt: Date
    var revokedAt: Date?

    /// Bound hosts across every entry, which are always reachable for this grant.
    var boundHosts: Set<String> { Set(entries.flatMap(\.hosts)) }
}

/// The placeholders and proxy settings one grant puts into a child's environment.
struct EgressGrantEnvironment: Sendable, Equatable {
    var placeholders: [String: String]
    var proxyURL: String
    var caBundlePath: String?
    var proxyCAPath: String?
    var gitHelperHosts: [String: String]
}

enum EgressGrantError: Error, Equatable {
    case noProxy
    case processOutlivesHarness
}

/// Every live grant. The process supervisor creates them after approval and revokes them before it kills a process.
actor EgressGrantTable {
    private var grants: [UUID: EgressGrant] = [:]
    private var byPassword: [String: UUID] = [:]
    private var closers: [UUID: [@Sendable () async -> Void]] = [:]
    let codec: EgressPlaceholderCodec

    init(codec: EgressPlaceholderCodec = EgressPlaceholderCodec()) {
        self.codec = codec
    }

    /// A grant over `snapshot`'s protected entries.
    func create(processID: String, snapshot: SecretSnapshot, now: Date = Date()) -> (grant: EgressGrant, placeholders: [String: String]) {
        let id = UUID()
        let password = EgressPlaceholderCodec.base64url(Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }))
        let entries = snapshot.metas.filter { $0.kind == .protected }.map { meta in
            EgressGrant.Entry(name: meta.name, entryID: UUID(), hosts: meta.bindings.hosts, version: meta.version, aliases: meta.aliases, gitHosts: meta.gitHosts)
        }
        let grant = EgressGrant(id: id, processID: processID, proxyPassword: password, owner: snapshot.owner, entries: entries, snapshot: snapshot, createdAt: now)
        grants[id] = grant
        byPassword[password] = id
        var placeholders: [String: String] = [:]
        for entry in entries {
            let token = codec.encode(entryID: entry.entryID, grantID: id)
            placeholders[entry.name] = token
            for alias in entry.aliases { placeholders[alias] = token }
        }
        return (grant, placeholders)
    }

    /// The live grant a `Proxy-Authorization` header names.
    func authenticate(proxyAuthorization header: String?) -> EgressGrant? {
        guard let header, header.lowercased().hasPrefix("basic "),
              let decoded = Data(base64Encoded: String(header.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
              let text = String(data: decoded, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else { return nil }
        let password = String(text[text.index(after: colon)...])
        guard let id = byPassword[password], let grant = grants[id], grant.revokedAt == nil else { return nil }
        return grant
    }

    func grant(id: UUID) -> EgressGrant? { grants[id] }

    func onRevoke(_ grantID: UUID, close: @escaping @Sendable () async -> Void) {
        closers[grantID, default: []].append(close)
    }

    /// Fences the grant first, then closes its connections, upstream requests and tunnels.
    func revoke(_ grantID: UUID, now: Date = Date()) async {
        guard var grant = grants[grantID], grant.revokedAt == nil else { return }
        grant.revokedAt = now
        grants[grantID] = grant
        byPassword[grant.proxyPassword] = nil
        let pending = closers.removeValue(forKey: grantID) ?? []
        for close in pending { await close() }
    }

    func revokeAll() async {
        for id in Array(grants.keys) { await revoke(id) }
    }

    func liveCount() -> Int { grants.values.filter { $0.revokedAt == nil }.count }
}

/// Addresses no proxied request may connect to, checked after DNS resolution so rebinding through an allowed name
/// can't reach them.
enum EgressAddressPolicy {
    static func isDenied(_ address: String) -> Bool {
        var v4 = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }
            return isDeniedV4(b)
        }
        var v6 = in6_addr()
        if address.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return true }
            if b.allSatisfy({ $0 == 0 }) { return true }
            if b[0..<15].allSatisfy({ $0 == 0 }), b[15] == 1 { return true }
            if b[0] & 0xFE == 0xFC { return true }
            if b[0] == 0xFE, b[1] & 0xC0 == 0x80 { return true }
            if b[0] == 0x20, b[1] == 0x01, b[2] == 0x00, b[3] == 0x02, b[4] == 0x00, b[5] == 0x00 { return true }
            if b[0] == 0x00, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B { return isDeniedV4(Array(b[12..<16])) }
            return false
        }
        return true
    }

    static func isLoopbackLiteral(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "::1" || host == "localhost"
    }

    private static func isDeniedV4(_ b: [UInt8]) -> Bool {
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return true
        case (169, 254): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (100, 64...127): return true
        case (198, 18...19): return true
        case (192, 0) where b[2] == 0: return true
        case (224...255, _): return true
        default: return false
        }
    }
}

/// Where any request may go, separate from where a credential may go.
struct EgressTrafficPolicy: Sendable, Equatable {
    /// `nil` is unrestricted, a list allows those hosts, and an empty list allows only the grant's bound hosts.
    var allowlist: [String]?
    /// Certificate-pinned clients get a blind tunnel to these hosts; nothing inside is substituted.
    var bypass: [String]

    init(allowlist: [String]? = nil, bypass: [String] = []) {
        self.allowlist = allowlist.map(SecretValidation.normalizedHosts)
        self.bypass = SecretValidation.normalizedHosts(bypass)
    }

    /// Sandboxes running untrusted code default to lockdown.
    static let sandboxDefault = EgressTrafficPolicy(allowlist: [])
    static let unrestricted = EgressTrafficPolicy()

    func allows(_ host: String, boundHosts: Set<String>) -> Bool {
        if boundHosts.contains(host) || bypass.contains(host) { return true }
        guard let allowlist else { return true }
        return allowlist.contains(host)
    }

    func isBypassed(_ host: String) -> Bool { bypass.contains(host) }
}

/// One audit line per proxied request: names and destinations, never values or placeholders.
struct EgressAuditRecord: Sendable, Equatable {
    var grantID: UUID?
    var processID: String?
    var host: String
    var substituted: [String]
    var outcome: String
    var bytes: Int
}
