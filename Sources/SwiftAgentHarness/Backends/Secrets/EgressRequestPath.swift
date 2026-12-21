import Foundation

/// A request as the proxy sees it, after the tunnel or the absolute-form URL fixed its destination.
struct EgressRequest: Sendable, Equatable {
    enum Framing: Sendable, Equatable { case none, fixed(Int), chunked }

    var method: String
    var scheme: String
    var host: String
    var port: Int
    /// Path and query, as sent.
    var target: String
    var headers: [(name: String, value: String)]
    var framing: Framing

    static func == (lhs: EgressRequest, rhs: EgressRequest) -> Bool {
        lhs.method == rhs.method && lhs.scheme == rhs.scheme && lhs.host == rhs.host && lhs.port == rhs.port
            && lhs.target == rhs.target && lhs.framing == rhs.framing
            && lhs.headers.map { "\($0.name):\($0.value)" } == rhs.headers.map { "\($0.name):\($0.value)" }
    }

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var contentEncoding: String {
        (header("Content-Encoding") ?? "identity").trimmingCharacters(in: .whitespaces).lowercased()
    }
}

/// Why a request was refused before anything was forwarded.
struct EgressRefusal: Error, Sendable, Equatable {
    var status: Int
    var message: String

    static func unauthenticated() -> EgressRefusal {
        EgressRefusal(status: 407, message: "Proxy authentication is missing, wrong or revoked.")
    }

    static func trafficDenied(_ host: String) -> EgressRefusal {
        EgressRefusal(status: 403, message: "Requests to \(host) aren't allowed by this sandbox's traffic policy. To allow it, add \(host) to the egress allowlist in the operator settings.")
    }

    static func notBound(_ name: String, host: String) -> EgressRefusal {
        EgressRefusal(status: 403, message: "\(name) is not allowed for \(host). To allow it: secrets store set \(name) --allow-host \(host)")
    }

    static func unknownPlaceholder(_ host: String) -> EgressRefusal {
        EgressRefusal(status: 403, message: "The request to \(host) carries a secret placeholder that is unknown, tampered with, expired or from another process. Nothing was sent.")
    }

    static func plainHTTP(_ name: String, host: String) -> EgressRefusal {
        EgressRefusal(status: 403, message: "\(name) can't be sent to \(host) over plain HTTP. Use https.")
    }

    static func undecodableBody(_ encoding: String, host: String) -> EgressRefusal {
        EgressRefusal(status: 415, message: "The body's \(encoding) encoding can't be scanned for secret placeholders, and \(host) is bound to a secret in this grant. Send it uncompressed.")
    }

    static func bodyTooLarge(limit: Int) -> EgressRefusal {
        EgressRefusal(status: 413, message: "A fixed-length body over \(limit / (1024 * 1024)) MiB can't carry a secret placeholder. Send it chunked or smaller.")
    }

    static let overBudget = EgressRefusal(status: 503, message: "The egress proxy is out of buffer memory. Retry shortly.")

    static func tunnelMismatch(_ host: String) -> EgressRefusal {
        EgressRefusal(status: 400, message: "A request inside the tunnel to \(host) named another destination.")
    }

    static let resolutionFailed = EgressRefusal(status: 502, message: "The secret store couldn't supply a bound value. Nothing was sent.")
}

/// The checks every placeholder passes, in the fixed order: in this grant, bound to this host, over HTTPS, and only
/// then resolved.
struct EgressPlaceholderAuthorizer: Sendable {
    let grant: EgressGrant
    let codec: EgressPlaceholderCodec
    let host: String
    let scheme: String
    let resolve: @Sendable (EgressGrant, EgressGrant.Entry) async throws -> SecretBytes
    let register: @Sendable (SecretBytes, String, SecretOwnerScope) async -> Void

    func entry(for token: String) throws -> EgressGrant.Entry {
        guard let decoded = codec.decode(token), decoded.grantID == grant.id,
              let entry = grant.entries.first(where: { $0.entryID == decoded.entryID }) else {
            throw EgressRefusal.unknownPlaceholder(host)
        }
        guard entry.hosts.contains(host) else { throw EgressRefusal.notBound(entry.name, host: host) }
        guard scheme == "https" else { throw EgressRefusal.plainHTTP(entry.name, host: host) }
        return entry
    }

    func value(for entry: EgressGrant.Entry) async throws -> SecretBytes {
        let value: SecretBytes
        do { value = try await resolve(grant, entry) } catch { throw EgressRefusal.resolutionFailed }
        await register(value, entry.name, grant.owner)
        return value
    }
}

/// Substitutes placeholders in a streamed body. Bytes that could still begin a placeholder stay in the carry, so a
/// refused placeholder never leaves.
struct EgressBodySubstituter {
    private var scanner = EgressPlaceholderScanner()
    private var cache: [String: Data] = [:]
    let authorizer: EgressPlaceholderAuthorizer
    private(set) var substituted: [String] = []

    init(authorizer: EgressPlaceholderAuthorizer) {
        self.authorizer = authorizer
    }

    mutating func feed(_ chunk: Data) async throws -> Data {
        try await render(scanner.feed(chunk))
    }

    mutating func finish() async throws -> Data {
        try await render(scanner.finish())
    }

    private mutating func render(_ pieces: [EgressPlaceholderScanner.Piece]) async throws -> Data {
        var output = Data()
        for piece in pieces {
            switch piece {
            case .bytes(let data): output.append(data)
            case .malformed: throw EgressRefusal.unknownPlaceholder(authorizer.host)
            case .placeholder(let token):
                if let cached = cache[token] { output.append(cached); continue }
                let entry = try authorizer.entry(for: token)
                let value = try await authorizer.value(for: entry).data
                cache[token] = value
                if !substituted.contains(entry.name) { substituted.append(entry.name) }
                output.append(value)
            }
        }
        return output
    }
}

/// The request path for one proxied request: authenticate, normalize, traffic policy, find placeholders, check the
/// binding, resolve, substitute.
struct EgressRequestPath: Sendable {
    let grants: EgressGrantTable
    let traffic: EgressTrafficPolicy
    let maximumBufferedBodyBytes: Int
    let resolve: @Sendable (EgressGrant, EgressGrant.Entry) async throws -> SecretBytes
    let register: @Sendable (SecretBytes, String, SecretOwnerScope) async -> Void

    init(
        grants: EgressGrantTable,
        traffic: EgressTrafficPolicy,
        maximumBufferedBodyBytes: Int = 100 * 1024 * 1024,
        resolve: @escaping @Sendable (EgressGrant, EgressGrant.Entry) async throws -> SecretBytes,
        register: @escaping @Sendable (SecretBytes, String, SecretOwnerScope) async -> Void
    ) {
        self.grants = grants
        self.traffic = traffic
        self.maximumBufferedBodyBytes = maximumBufferedBodyBytes
        self.resolve = resolve
        self.register = register
    }

    struct Admitted: Sendable {
        var grant: EgressGrant
        var host: String
        var authorizer: EgressPlaceholderAuthorizer
        var bypass: Bool
    }

    /// Steps 1–3 for a CONNECT or an absolute-form request: who is asking, where, and whether traffic may go there.
    func admit(proxyAuthorization: String?, host rawHost: String, scheme: String) async throws -> Admitted {
        guard let grant = await grants.authenticate(proxyAuthorization: proxyAuthorization) else { throw EgressRefusal.unauthenticated() }
        guard let host = EgressHostNormalizer.normalize(rawHost) else { throw EgressRefusal.trafficDenied(rawHost) }
        guard traffic.allows(host, boundHosts: grant.boundHosts) else { throw EgressRefusal.trafficDenied(host) }
        let authorizer = EgressPlaceholderAuthorizer(grant: grant, codec: await grants.codec, host: host, scheme: scheme, resolve: resolve, register: register)
        return Admitted(grant: grant, host: host, authorizer: authorizer, bypass: traffic.isBypassed(host))
    }

    /// Steps 4–6 for the request line and headers. The proxy's own header is stripped; a `Basic` origin credential is
    /// decoded, checked and re-encoded.
    func substituteHead(_ request: EgressRequest, admitted: Admitted, tunnelHost: String?) async throws -> (request: EgressRequest, substituted: [String]) {
        if let tunnelHost {
            if let hostHeader = request.header("Host"), let named = EgressHostNormalizer.normalize(Self.stripPort(hostHeader)), named != tunnelHost {
                throw EgressRefusal.tunnelMismatch(tunnelHost)
            }
            if let absolute = URLComponents(string: request.target), let named = absolute.host.flatMap(EgressHostNormalizer.normalize), named != tunnelHost {
                throw EgressRefusal.tunnelMismatch(tunnelHost)
            }
        }
        var substituted: [String] = []
        func replace(_ text: String) async throws -> String {
            guard text.contains(EgressPlaceholderCodec.prefix) else { return text }
            var substituter = EgressBodySubstituter(authorizer: admitted.authorizer)
            let head = try await substituter.feed(Data(text.utf8))
            let tail = try await substituter.finish()
            for name in substituter.substituted where !substituted.contains(name) { substituted.append(name) }
            return String(decoding: head + tail, as: UTF8.self)
        }
        var rewritten = request
        rewritten.host = admitted.host
        rewritten.target = try await replace(request.target)
        var headers: [(name: String, value: String)] = []
        for header in request.headers where header.name.caseInsensitiveCompare("Proxy-Authorization") != .orderedSame {
            if header.name.caseInsensitiveCompare("Authorization") == .orderedSame,
               header.value.lowercased().hasPrefix("basic "),
               let decoded = Data(base64Encoded: String(header.value.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
               let text = String(data: decoded, encoding: .utf8), text.contains(EgressPlaceholderCodec.prefix) {
                let replaced = try await replace(text)
                headers.append((header.name, "Basic " + Data(replaced.utf8).base64EncodedString()))
            } else {
                headers.append((header.name, try await replace(header.value)))
            }
        }
        rewritten.headers = headers
        return (rewritten, substituted)
    }

    /// Step 4–6 for a body the proxy buffered whole. Compressed bodies to a bound host are refused, since a placeholder
    /// inside can't be found.
    func substituteBufferedBody(_ body: Data, request: EgressRequest, admitted: Admitted) async throws -> (body: Data, substituted: [String]) {
        let encoding = request.contentEncoding
        let bound = admitted.grant.boundHosts.contains(admitted.host)
        guard EgressContentCoding.canDecode(encoding) else {
            if bound { throw EgressRefusal.undecodableBody(encoding, host: admitted.host) }
            return (body, [])
        }
        guard body.count <= maximumBufferedBodyBytes else {
            if encoding != "identity" && bound { throw EgressRefusal.bodyTooLarge(limit: maximumBufferedBodyBytes) }
            if body.range(of: Data(EgressPlaceholderCodec.prefix.utf8)) != nil { throw EgressRefusal.bodyTooLarge(limit: maximumBufferedBodyBytes) }
            return (body, [])
        }
        let plain: Data
        do {
            plain = try EgressContentCoding.decode(body, encoding: encoding, limit: maximumBufferedBodyBytes)
        } catch EgressContentCoding.Failure.tooLarge {
            throw EgressRefusal.bodyTooLarge(limit: maximumBufferedBodyBytes)
        } catch {
            if bound { throw EgressRefusal.undecodableBody(encoding, host: admitted.host) }
            return (body, [])
        }
        var substituter = EgressBodySubstituter(authorizer: admitted.authorizer)
        let head = try await substituter.feed(plain)
        let tail = try await substituter.finish()
        guard !substituter.substituted.isEmpty else { return (body, []) }
        guard let reencoded = try? EgressContentCoding.encode(head + tail, encoding: encoding) else {
            throw EgressRefusal.undecodableBody(encoding, host: admitted.host)
        }
        return (reencoded, substituter.substituted)
    }

    /// The request with a recomputed `Content-Length` for a substituted fixed-length body.
    static func reframed(_ request: EgressRequest, bodyLength: Int) -> EgressRequest {
        var copy = request
        copy.headers = copy.headers.filter { $0.name.caseInsensitiveCompare("Content-Length") != .orderedSame }
        copy.headers.append(("Content-Length", String(bodyLength)))
        copy.framing = .fixed(bodyLength)
        return copy
    }

    static func stripPort(_ host: String) -> String {
        if host.hasPrefix("[") { return host.split(separator: "]").first.map { String($0) + "]" } ?? host }
        return host.split(separator: ":").first.map(String.init) ?? host
    }
}

/// A memory budget shared across grants; exhausted, the proxy answers `503` rather than growing.
actor EgressMemoryBudget {
    private let limit: Int
    private var used = 0

    init(limit: Int = 512 * 1024 * 1024) {
        self.limit = limit
    }

    func reserve(_ bytes: Int) -> Bool {
        guard used + bytes <= limit else { return false }
        used += bytes
        return true
    }

    func release(_ bytes: Int) {
        used = max(0, used - bytes)
    }
}
