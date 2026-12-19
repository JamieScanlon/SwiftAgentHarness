import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Egress core")
struct EgressCoreTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    @Test("Hosts normalize to lowercase ASCII without a trailing dot; IDNA hosts become punycode")
    func hosts() {
        #expect(EgressHostNormalizer.normalize("API.Example.COM.") == "api.example.com")
        #expect(EgressHostNormalizer.normalize("bücher.de") == "xn--bcher-kva.de")
        #expect(EgressHostNormalizer.normalize("[::1]") == "::1")
        #expect(EgressHostNormalizer.normalize("a.com/path") == nil)
        #expect(EgressHostNormalizer.normalize("") == nil)
        #expect(SecretOrigin.normalize("HTTPS://GitHub.com:443/login") == "https://github.com")
        #expect(SecretOrigin.normalize("https://app.local:8443") == "https://app.local:8443")
    }

    @Test("Placeholders round-trip under their key and fail when tampered with or sealed under another key")
    func placeholders() {
        let codec = EgressPlaceholderCodec()
        let entry = UUID(), grant = UUID()
        let token = codec.encode(entryID: entry, grantID: grant)
        #expect(token.hasPrefix("hp-sent-v1.") && token.hasSuffix(".end"))
        #expect(token.count == EgressPlaceholderCodec.tokenLength)
        let decoded = codec.decode(token)
        #expect(decoded?.entryID == entry && decoded?.grantID == grant)
        var tampered = Array(token)
        tampered[20] = tampered[20] == "A" ? "B" : "A"
        #expect(codec.decode(String(tampered)) == nil)
        #expect(EgressPlaceholderCodec().decode(token) == nil)
    }

    @Test("The scanner finds a placeholder split across chunks and flags placeholder-shaped garbage")
    func scanner() {
        let token = EgressPlaceholderCodec().encode(entryID: UUID(), grantID: UUID())
        let body = Data("{\"key\":\"\(token)\",\"n\":1}".utf8)
        for split in [1, 10, 15, 50, body.count - 3] {
            var scanner = EgressPlaceholderScanner()
            let pieces = scanner.feed(body.prefix(split)) + scanner.feed(body.dropFirst(split)) + scanner.finish()
            #expect(pieces.contains(.placeholder(token)), "split at \(split)")
            let literal = pieces.compactMap { if case .bytes(let d) = $0 { return String(decoding: d, as: UTF8.self) } else { return nil } }.joined()
            #expect(literal == "{\"key\":\"\",\"n\":1}")
        }
        #expect(EgressPlaceholderScanner.scanAll(Data("x hp-sent-v1.short.end".utf8)).contains(.malformed))
        #expect(EgressPlaceholderScanner.scanAll(Data("plain hp-sent-v1".utf8)) == [.bytes(Data("plain hp-sent-v1".utf8))])
    }

    @Test("SSRF ranges cover loopback, link-local, private, CGNAT, unique-local, mapped and benchmarking addresses")
    func ssrf() {
        for denied in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "198.18.0.5", "0.0.0.0", "::1", "fd00::1", "fe80::1", "::ffff:8.8.8.8", "::"] {
            #expect(EgressAddressPolicy.isDenied(denied), "\(denied)")
        }
        for allowed in ["8.8.8.8", "93.184.216.34", "2606:4700::1111"] {
            #expect(!EgressAddressPolicy.isDenied(allowed), "\(allowed)")
        }
    }

    @Test("Traffic policy: absent is unrestricted, a list allows those hosts, empty is lockdown; bound hosts are always reachable")
    func traffic() {
        #expect(EgressTrafficPolicy.unrestricted.allows("any.example", boundHosts: []))
        let list = EgressTrafficPolicy(allowlist: ["pypi.org"], bypass: ["pinned.example"])
        #expect(list.allows("pypi.org", boundHosts: []))
        #expect(!list.allows("evil.example", boundHosts: []))
        #expect(list.allows("pinned.example", boundHosts: []))
        #expect(list.isBypassed("pinned.example"))
        #expect(!EgressTrafficPolicy.sandboxDefault.allows("pypi.org", boundHosts: []))
        #expect(EgressTrafficPolicy.sandboxDefault.allows("api.stripe.com", boundHosts: ["api.stripe.com"]))
    }

    @Test("Grants authenticate by their own password, map aliases to the same placeholder, and revoke before closing")
    func grants() async throws {
        let store = InMemorySecretStore()
        let scope = SecretOwnerScope(accountID: UUID())
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "GITHUB_TOKEN", value: SecretBytes("ghp_x"), bindings: SecretBindings(hosts: ["api.github.com"]), aliases: ["GH_TOKEN"]), via: human)
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "BASE_URL", kind: .readable, value: SecretBytes("https://x")), via: human)
        let snapshot = try await store.snapshot(scope: scope, names: nil)
        let table = EgressGrantTable()
        let (a, placeholders) = await table.create(processID: "p1", snapshot: snapshot)
        let (b, _) = await table.create(processID: "p2", snapshot: snapshot)
        #expect(placeholders["GITHUB_TOKEN"] == placeholders["GH_TOKEN"])
        #expect(placeholders["BASE_URL"] == nil)
        #expect(await table.authenticate(proxyAuthorization: Self.basic(a.proxyPassword))?.id == a.id)
        #expect(await table.authenticate(proxyAuthorization: Self.basic("wrong")) == nil)
        let closed = Mutex(false)
        await table.onRevoke(a.id) { closed.withLock { $0 = true } }
        await table.revoke(a.id)
        #expect(closed.withLock { $0 })
        #expect(await table.authenticate(proxyAuthorization: Self.basic(a.proxyPassword)) == nil)
        #expect(await table.authenticate(proxyAuthorization: Self.basic(b.proxyPassword))?.id == b.id)
    }

    @Test("The redactor scrubs exact values and their normalized forms per owner, and every placeholder")
    func redaction() async {
        let registry = SecretRedactionRegistry(capacityPerOwner: 4)
        let a = SecretOwnerScope(accountID: UUID()), b = SecretOwnerScope(accountID: UUID())
        await registry.register(SecretBytes("pass\r\nword123"), name: "PW", owner: a)
        #expect(await registry.scrub("got password123 and pass\r\nword123", owner: a) == "got [redacted secret PW] and [redacted secret PW]")
        #expect(await registry.scrub("password123", owner: b) == "password123")
        let token = EgressPlaceholderCodec().encode(entryID: UUID(), grantID: UUID())
        #expect(await registry.scrub("TOKEN=\(token)", owner: b) == "TOKEN=\(SecretRedactionRegistry.placeholderMarker)")
        for short in ["abc", "482913", "94103-1", "12/2029"] {
            await registry.register(SecretBytes(short), name: "SHORT", owner: a)
            #expect(await registry.scrub("see \(short)", owner: a) == "see \(short)")
        }
        for i in 0..<6 { await registry.register(SecretBytes("value-number-\(i)"), name: "V\(i)", owner: b) }
        #expect(await registry.registeredCount(owner: b) == 4)
    }

    @Test("A card number is scrubbed however a page or the store groups it")
    func cardForms() async {
        let registry = SecretRedactionRegistry()
        await registry.register(SecretBytes("4242424242424242"), name: "VISA", owner: .local)
        await registry.register(SecretBytes("3782 822463 10005"), name: "AMEX", owner: .local)
        for text in ["4242424242424242", "4242 4242 4242 4242", "4242-4242-4242-4242"] {
            #expect(await registry.scrub("card \(text).", owner: .local) == "card [redacted secret VISA].")
        }
        for text in ["378282246310005", "3782 822463 10005"] {
            #expect(await registry.scrub(text, owner: .local) == "[redacted secret AMEX]")
        }
        #expect(await registry.scrub("4242 4242", owner: .local) == "4242 4242")
    }

    @Test("A binding is always a host name: IP literals are dropped like wildcards")
    func noAddressBindings() {
        #expect(SecretValidation.normalizedHosts(["API.example.com.", "10.0.0.1", "[::1]", "*.example.com"]) == ["api.example.com"])
    }

    static func basic(_ password: String) -> String {
        "Basic " + Data("grant:\(password)".utf8).base64EncodedString()
    }
}

@Suite("Egress request path")
struct EgressRequestPathTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    private struct Fixture {
        let path: EgressRequestPath
        let grant: EgressGrant
        let placeholders: [String: String]
        let resolved: ResolvedLog
        let auth: String
    }

    private func fixture(traffic: EgressTrafficPolicy = .unrestricted) async throws -> Fixture {
        let store = InMemorySecretStore()
        let scope = SecretOwnerScope(accountID: UUID())
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "STRIPE_API_KEY", value: SecretBytes("sk_live_REAL"), bindings: SecretBindings(hosts: ["api.stripe.com"])), via: human)
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "OTHER_KEY", value: SecretBytes("other_REAL"), bindings: SecretBindings(hosts: ["other.example"])), via: human)
        let snapshot = try await store.snapshot(scope: scope, names: nil)
        let table = EgressGrantTable()
        let (grant, placeholders) = await table.create(processID: "p", snapshot: snapshot)
        let resolved = ResolvedLog()
        let path = EgressRequestPath(
            grants: table,
            traffic: traffic,
            maximumBufferedBodyBytes: 1024,
            resolve: { grant, entry in
                resolved.append(entry.name)
                return try store.resolve(grant.snapshot, name: entry.name, capability: .egressProxy)
            },
            register: { _, _, _ in }
        )
        return Fixture(path: path, grant: grant, placeholders: placeholders, resolved: resolved, auth: EgressCoreTests.basic(grant.proxyPassword))
    }

    private func request(host: String, target: String = "/v1/products", headers: [(String, String)] = []) -> EgressRequest {
        EgressRequest(method: "POST", scheme: "https", host: host, port: 443, target: target, headers: headers.map { (name: $0.0, value: $0.1) }, framing: .none)
    }

    @Test("A bound placeholder is substituted in headers, URL, Basic credentials and body; the proxy header is stripped")
    func substitutes() async throws {
        let f = try await fixture()
        let token = f.placeholders["STRIPE_API_KEY"]!
        let admitted = try await f.path.admit(proxyAuthorization: f.auth, host: "API.STRIPE.COM", scheme: "https")
        let basic = "Basic " + Data("\(token):".utf8).base64EncodedString()
        let (head, names) = try await f.path.substituteHead(
            request(host: "api.stripe.com", target: "/v1/x?key=\(token)", headers: [("Authorization", "Bearer \(token)"), ("Proxy-Authorization", f.auth), ("X-Basic", "none")]),
            admitted: admitted,
            tunnelHost: "api.stripe.com"
        )
        #expect(head.header("Authorization") == "Bearer sk_live_REAL")
        #expect(head.header("Proxy-Authorization") == nil)
        #expect(head.target == "/v1/x?key=sk_live_REAL")
        #expect(names == ["STRIPE_API_KEY"])
        let (basicHead, _) = try await f.path.substituteHead(request(host: "api.stripe.com", headers: [("Authorization", basic)]), admitted: admitted, tunnelHost: nil)
        #expect(basicHead.header("Authorization") == "Basic " + Data("sk_live_REAL:".utf8).base64EncodedString())
        let (body, bodyNames) = try await f.path.substituteBufferedBody(Data("amount=1&key=\(token)".utf8), request: head, admitted: admitted)
        #expect(String(decoding: body, as: UTF8.self) == "amount=1&key=sk_live_REAL")
        #expect(bodyNames == ["STRIPE_API_KEY"])
        #expect(EgressRequestPath.reframed(head, bodyLength: body.count).header("Content-Length") == String(body.count))
    }

    @Test("Authorization comes before resolution: an unbound host, another grant's placeholder or plain HTTP never loads the value")
    func authorizeBeforeResolve() async throws {
        let f = try await fixture()
        let token = f.placeholders["STRIPE_API_KEY"]!
        let evil = try await f.path.admit(proxyAuthorization: f.auth, host: "evil.example", scheme: "https")
        await #expect(throws: EgressRefusal.notBound("STRIPE_API_KEY", host: "evil.example")) {
            _ = try await f.path.substituteHead(self.request(host: "evil.example", headers: [("Authorization", "Bearer \(token)")]), admitted: evil, tunnelHost: nil)
        }
        let plain = try await f.path.admit(proxyAuthorization: f.auth, host: "api.stripe.com", scheme: "http")
        await #expect(throws: EgressRefusal.plainHTTP("STRIPE_API_KEY", host: "api.stripe.com")) {
            _ = try await f.path.substituteHead(self.request(host: "api.stripe.com", headers: [("Authorization", "Bearer \(token)")]), admitted: plain, tunnelHost: nil)
        }
        let foreign = EgressPlaceholderCodec().encode(entryID: UUID(), grantID: f.grant.id)
        let stripe = try await f.path.admit(proxyAuthorization: f.auth, host: "api.stripe.com", scheme: "https")
        await #expect(throws: EgressRefusal.unknownPlaceholder("api.stripe.com")) {
            _ = try await f.path.substituteBufferedBody(Data("k=\(foreign)".utf8), request: self.request(host: "api.stripe.com"), admitted: stripe)
        }
        #expect(f.resolved.names.isEmpty)
    }

    @Test("Missing proxy credentials get 407; traffic policy refuses with the setting to change")
    func admission() async throws {
        let f = try await fixture(traffic: EgressTrafficPolicy(allowlist: []))
        await #expect(throws: EgressRefusal.unauthenticated()) { _ = try await f.path.admit(proxyAuthorization: nil, host: "api.stripe.com", scheme: "https") }
        await #expect(throws: EgressRefusal.trafficDenied("pypi.org")) { _ = try await f.path.admit(proxyAuthorization: f.auth, host: "pypi.org", scheme: "https") }
        _ = try await f.path.admit(proxyAuthorization: f.auth, host: "api.stripe.com", scheme: "https")
    }

    @Test("Inside a tunnel the request can't name another host")
    func tunnelHost() async throws {
        let f = try await fixture()
        let admitted = try await f.path.admit(proxyAuthorization: f.auth, host: "api.stripe.com", scheme: "https")
        await #expect(throws: EgressRefusal.tunnelMismatch("api.stripe.com")) {
            _ = try await f.path.substituteHead(self.request(host: "api.stripe.com", headers: [("Host", "evil.example")]), admitted: admitted, tunnelHost: "api.stripe.com")
        }
    }

    @Test("Bodies: compressed to a bound host refused, compressed elsewhere passed through, oversized with a placeholder refused")
    func framing() async throws {
        let f = try await fixture()
        let token = f.placeholders["STRIPE_API_KEY"]!
        let stripe = try await f.path.admit(proxyAuthorization: f.auth, host: "api.stripe.com", scheme: "https")
        let gzip = request(host: "api.stripe.com", headers: [("Content-Encoding", "gzip")])
        await #expect(throws: EgressRefusal.undecodableBody("gzip", host: "api.stripe.com")) { _ = try await f.path.substituteBufferedBody(Data([1, 2]), request: gzip, admitted: stripe) }
        let open = try await f.path.admit(proxyAuthorization: f.auth, host: "cdn.example", scheme: "https")
        let passed = try await f.path.substituteBufferedBody(Data([1, 2]), request: request(host: "cdn.example", headers: [("Content-Encoding", "gzip")]), admitted: open)
        #expect(passed.body == Data([1, 2]))
        let big = Data(repeating: 0x61, count: 2000) + Data(token.utf8)
        await #expect(throws: EgressRefusal.bodyTooLarge(limit: 1024)) { _ = try await f.path.substituteBufferedBody(big, request: self.request(host: "api.stripe.com"), admitted: stripe) }
    }

    @Test("A streamed body is substituted chunk by chunk and a refused placeholder never leaves the carry")
    func streamed() async throws {
        let f = try await fixture()
        let token = f.placeholders["STRIPE_API_KEY"]!
        let stripe = try await f.path.admit(proxyAuthorization: f.auth, host: "api.stripe.com", scheme: "https")
        var substituter = EgressBodySubstituter(authorizer: stripe.authorizer)
        let body = Data("a=\(token)&b=\(token)".utf8)
        var out = Data()
        for chunk in stride(from: 0, to: body.count, by: 7).map({ body[$0..<min($0 + 7, body.count)] }) {
            out += try await substituter.feed(Data(chunk))
        }
        out += try await substituter.finish()
        #expect(String(decoding: out, as: UTF8.self) == "a=sk_live_REAL&b=sk_live_REAL")

        let other = f.placeholders["OTHER_KEY"]!
        var refusing = EgressBodySubstituter(authorizer: stripe.authorizer)
        let first = try await refusing.feed(Data("x=1&y=\(other.prefix(30))".utf8))
        #expect(!String(decoding: first, as: UTF8.self).contains("hp-sent"))
        await #expect(throws: EgressRefusal.notBound("OTHER_KEY", host: "api.stripe.com")) { _ = try await refusing.feed(Data(other.dropFirst(30).utf8)) }
    }
}

final class ResolvedLog: Sendable {
    private let storage = Mutex<[String]>([])
    var names: [String] { storage.withLock { $0 } }
    func append(_ name: String) { storage.withLock { $0.append(name) } }
}
