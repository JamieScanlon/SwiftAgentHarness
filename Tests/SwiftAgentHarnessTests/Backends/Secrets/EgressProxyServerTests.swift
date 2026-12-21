import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
import Testing
@testable import SwiftAgentHarness

final class AuditLog: Sendable {
    private let storage = Mutex<[EgressAuditRecord]>([])
    var records: [EgressAuditRecord] { storage.withLock { $0 } }
    func append(_ record: EgressAuditRecord) { storage.withLock { $0.append(record) } }
}

@Suite("Egress proxy server")
struct EgressProxyServerTests {
    private static let host = "api.example.test"
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    private struct Fixture {
        let directory: URL
        let server: EgressProxyServer
        let upstream: EchoUpstream
        let grant: EgressGrant
        let placeholders: [String: String]
        let port: Int
        let audit: AuditLog

        var caPath: String { server.authority.paths.caCertificate }

        func send(_ request: String, host: String = EgressProxyServerTests.host, password: String? = nil, caPath: String? = nil) async throws -> ProxyClient.Response {
            try await ProxyClient.send(proxyPort: port, password: password ?? grant.proxyPassword, host: host, port: upstream.port, caPath: caPath ?? self.caPath, request: Data(request.utf8))
        }

        func stop() async {
            await server.stop()
            await upstream.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func fixture(
        traffic: EgressTrafficPolicy = .unrestricted,
        realAddressPolicy: Bool = false,
        respond: (@Sendable (EchoUpstream.Received) -> Data)? = nil
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("egress-\(UUID().uuidString)")
        let upstream = try await EchoUpstream(tlsHost: Self.host, directory: directory, respond: respond)
        let store = InMemorySecretStore()
        let scope = SecretOwnerScope(accountID: UUID())
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "API_KEY", value: SecretBytes("sk_REAL_value"), bindings: SecretBindings(hosts: [Self.host])), via: human)
        _ = try await store.write(scope: scope, entry: SecretWrite(name: "ELSEWHERE_KEY", value: SecretBytes("elsewhere_REAL"), bindings: SecretBindings(hosts: ["elsewhere.example.test"])), via: human)
        let snapshot = try await store.snapshot(scope: scope, names: nil)
        let grants = EgressGrantTable()
        let (grant, placeholders) = await grants.create(processID: "proc-1", snapshot: snapshot)
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.trustRoots = .certificates(try NIOSSLCertificate.fromPEMFile(upstream.authority!.paths.caCertificate))
        tls.applicationProtocols = ["http/1.1"]
        let upstreamPort = upstream.port
        let denied: @Sendable (String) -> Bool = { ip in realAddressPolicy && EgressAddressPolicy.isDenied(ip) }
        let resolve: @Sendable (String, Int) async throws -> [SocketAddress] = { _, _ in
            [try SocketAddress(ipAddress: "127.0.0.1", port: upstreamPort)]
        }
        let connector = EgressUpstreamConnector(
            resolve: resolve,
            isDeniedAddress: denied,
            tlsConfiguration: tls,
            connectTimeout: .seconds(5)
        )
        let audit = AuditLog()
        let authority = try EgressCertificateAuthority(directory: directory.appendingPathComponent("proxy-ca"), publicRootsPath: nil)
        let server = EgressProxyServer(
            grants: grants,
            authority: authority,
            configuration: .init(traffic: traffic, maximumBufferedBodyBytes: 4096),
            connector: connector,
            resolve: { grant, entry in try store.resolve(grant.snapshot, name: entry.name, capability: .egressProxy) },
            register: { _, _, _ in },
            audit: { audit.append($0) }
        )
        let port = try await server.start()
        return Fixture(directory: directory, server: server, upstream: upstream, grant: grant, placeholders: placeholders, port: port, audit: audit)
    }

    @Test("A placeholder in a header is replaced on the way out; the audit names the secret, never its value")
    func headerSubstitution() async throws {
        let f = try await fixture()
        defer { Task { await f.stop() } }
        let token = try #require(f.placeholders["API_KEY"])
        let response = try await f.send("GET /v1/items?x=1 HTTP/1.1\r\nHost: \(Self.host)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        #expect(response.status == 200)
        #expect(response.head.contains("Connection: close"))
        let forwarded = try #require(f.upstream.received.first)
        #expect(forwarded.head.hasPrefix("GET /v1/items?x=1 HTTP/1.1"))
        #expect(forwarded.head.contains("Authorization: Bearer sk_REAL_value"))
        #expect(!forwarded.head.contains("hp-sent-v1") && !forwarded.head.lowercased().contains("proxy-authorization"))
        let record = try #require(f.audit.records.last)
        #expect(record.substituted == ["API_KEY"] && record.outcome == "forwarded 200" && record.processID == "proc-1")
        #expect(!"\(record)".contains("sk_REAL") && !"\(record)".contains("hp-sent"))
    }

    @Test("Fixed-length, chunked (split placeholder) and gzip bodies are substituted and reframed")
    func bodies() async throws {
        let f = try await fixture()
        defer { Task { await f.stop() } }
        let token = try #require(f.placeholders["API_KEY"])
        let fixed = "{\"key\":\"\(token)\"}"
        _ = try await f.send("POST /a HTTP/1.1\r\nHost: \(Self.host)\r\nContent-Length: \(fixed.utf8.count)\r\n\r\n\(fixed)")
        let first = try #require(f.upstream.received.last)
        #expect(String(decoding: first.body, as: UTF8.self) == "{\"key\":\"sk_REAL_value\"}")
        #expect(first.head.contains("Content-Length: \(first.body.count)"))

        let body = "token=\(token)&n=1"
        let split = 40
        let a = String(body.prefix(split)), b = String(body.dropFirst(split))
        let chunked = "\(String(a.utf8.count, radix: 16))\r\n\(a)\r\n\(String(b.utf8.count, radix: 16))\r\n\(b)\r\n0\r\n\r\n"
        _ = try await f.send("POST /b HTTP/1.1\r\nHost: \(Self.host)\r\nTransfer-Encoding: chunked\r\n\r\n\(chunked)")
        let second = try #require(f.upstream.received.last)
        #expect(String(decoding: second.body, as: UTF8.self) == "token=sk_REAL_value&n=1")
        #expect(second.head.contains("Transfer-Encoding: chunked"))

        let gz = try EgressContentCoding.encode(Data(fixed.utf8), encoding: "gzip")
        var request = Data("POST /c HTTP/1.1\r\nHost: \(Self.host)\r\nContent-Encoding: gzip\r\nContent-Length: \(gz.count)\r\n\r\n".utf8)
        request.append(gz)
        _ = try await ProxyClient.send(proxyPort: f.port, password: f.grant.proxyPassword, host: Self.host, port: f.upstream.port, caPath: f.caPath, request: request)
        let third = try #require(f.upstream.received.last)
        #expect(try EgressContentCoding.decode(third.body, encoding: "gzip", limit: 1 << 20) == Data("{\"key\":\"sk_REAL_value\"}".utf8))
    }

    @Test("Wrong proxy credentials get 407, an unbound secret 403 naming the fix, and nothing reaches the upstream")
    func refusals() async throws {
        let f = try await fixture()
        defer { Task { await f.stop() } }
        let wrong = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n", password: "nope")
        #expect(wrong.status == 407)
        let other = try #require(f.placeholders["ELSEWHERE_KEY"])
        let unbound = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\nX-Api-Key: \(other)\r\n\r\n")
        #expect(unbound.status == 403)
        #expect(unbound.body.contains("secrets store set ELSEWHERE_KEY --allow-host \(Self.host)"))
        let tampered = try #require(f.placeholders["API_KEY"]).replacingOccurrences(of: "hp-sent-v1.A", with: "hp-sent-v1.B")
        let forged = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\nX: hp-sent-v1.\(String(repeating: "A", count: 80)).end \(tampered)\r\n\r\n")
        #expect(forged.status == 403)
        let mismatch = try await f.send("GET / HTTP/1.1\r\nHost: evil.example.test\r\n\r\n")
        #expect(mismatch.status == 400)
        #expect(f.upstream.received.isEmpty)
    }

    @Test("Lockdown traffic policy refuses hosts no secret is bound to at CONNECT")
    func trafficPolicy() async throws {
        let f = try await fixture(traffic: .sandboxDefault)
        defer { Task { await f.stop() } }
        let refused = try await f.send("GET / HTTP/1.1\r\nHost: random.example.test\r\n\r\n", host: "random.example.test")
        #expect(refused.status == 403)
        #expect(refused.body.contains("random.example.test"))
        let allowed = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n")
        #expect(allowed.status == 200)
    }

    @Test("Addresses are checked at connect time: a name resolving to loopback is refused")
    func ssrf() async throws {
        let f = try await fixture(realAddressPolicy: true)
        defer { Task { await f.stop() } }
        let response = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n")
        #expect(response.status == 403)
        #expect(response.body.contains("internal addresses"))
        #expect(f.upstream.received.isEmpty)
    }

    @Test("Redirects are relayed to the client, never followed by the proxy")
    func redirects() async throws {
        let f = try await fixture { _ in Data("HTTP/1.1 302 Found\r\nLocation: https://elsewhere.example.test/\r\nContent-Length: 0\r\n\r\n".utf8) }
        defer { Task { await f.stop() } }
        let response = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n")
        #expect(response.status == 302)
        #expect(response.head.contains("Location: https://elsewhere.example.test/"))
        #expect(f.upstream.received.count == 1)
    }

    @Test("A bypassed host gets a blind tunnel: no interception, and the placeholder travels unchanged")
    func bypass() async throws {
        let f = try await fixture(traffic: EgressTrafficPolicy(allowlist: nil, bypass: [Self.host]))
        defer { Task { await f.stop() } }
        let token = try #require(f.placeholders["API_KEY"])
        let response = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\nAuthorization: Bearer \(token)\r\n\r\n", caPath: f.upstream.authority!.paths.caCertificate)
        #expect(response.status == 200)
        #expect(f.upstream.received.first?.head.contains(token) == true)
        #expect(f.audit.records.last?.outcome == "tunnel")
    }

    @Test("Revoking a grant closes its connections and refuses new ones")
    func revocation() async throws {
        let f = try await fixture()
        defer { Task { await f.stop() } }
        let ok = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n")
        #expect(ok.status == 200)
        await f.server.grants.revoke(f.grant.id)
        let after = try await f.send("GET / HTTP/1.1\r\nHost: \(Self.host)\r\n\r\n")
        #expect(after.status == 407)
    }

    @Test("Revocation fences first, then closes a tunnel that is open and idle")
    func revocationClosesOpenTunnel() async throws {
        let f = try await fixture()
        defer { Task { await f.stop() } }
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: f.port) { channel in
                channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
            }
        let auth = Data("grant:\(f.grant.proxyPassword)".utf8).base64EncodedString()
        let grants = f.server.grants
        let grantID = f.grant.id
        let closed: Bool = try await channel.executeThenClose { inbound, outbound in
            let reader = EgressByteReader(inbound.makeAsyncIterator())
            try await outbound.write(ByteBuffer(string: "CONNECT \(Self.host):443 HTTP/1.1\r\nProxy-Authorization: Basic \(auth)\r\n\r\n"))
            let head = try await reader.readHead()
            #expect(head.map { ProxyClient.status(of: String(decoding: $0, as: UTF8.self)) } == 200)
            Task {
                try await Task.sleep(for: .milliseconds(50))
                await grants.revoke(grantID)
            }
            return try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    do { while try await reader.next() != nil {} } catch {}
                    return true
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    return false
                }
                defer { group.cancelAll() }
                return try await group.next() ?? false
            }
        }
        #expect(closed)
    }

    @Test("The CA key is private to the harness, the bundle adds the proxy CA, and stopping removes them")
    func authorityFiles() async throws {
        let f = try await fixture()
        let directory = f.server.authority.paths.directory
        let key = (directory as NSString).appendingPathComponent("ca-key.pem")
        let keyMode = try FileManager.default.attributesOfItem(atPath: key)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? Int
        #expect(keyMode == 0o600 && dirMode == 0o700)
        let bundle = try String(contentsOfFile: f.server.authority.paths.combinedBundle, encoding: .utf8)
        #expect(bundle.contains(try String(contentsOfFile: f.caPath, encoding: .utf8)))
        #expect(f.server.health.listening && f.server.health.interceptionFailure == nil)
        #expect(!f.server.health.caExpiresSoon())
        await f.stop()
        #expect(!FileManager.default.fileExists(atPath: directory))
    }
}

@Suite("Egress wire helpers")
struct EgressWireTests {
    @Test("gzip and deflate round-trip; corrupt data and oversized output are rejected")
    func coding() throws {
        let text = Data(String(repeating: "hello placeholder ", count: 200).utf8)
        for encoding in ["gzip", "deflate"] {
            let encoded = try EgressContentCoding.encode(text, encoding: encoding)
            #expect(encoded.count < text.count)
            #expect(try EgressContentCoding.decode(encoded, encoding: encoding, limit: 1 << 20) == text)
            #expect(throws: EgressContentCoding.Failure.tooLarge) { try EgressContentCoding.decode(encoded, encoding: encoding, limit: 100) }
        }
        #expect(throws: (any Error).self) { try EgressContentCoding.decode(Data([0x1f, 0x8b, 8, 0, 1, 2, 3]), encoding: "gzip", limit: 1 << 20) }
        #expect(!EgressContentCoding.canDecode("br"))
    }

    @Test("Request framing follows RFC 9112; authorities, origin form and closing response heads parse")
    func parsing() throws {
        let fixed = try #require(EgressRequestHead.parse(Data("POST / HTTP/1.1\r\nContent-Length: 5".utf8)))
        #expect(fixed.framing == .fixed(5))
        #expect(EgressRequestHead.parse(Data("POST / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6".utf8))?.framing == nil)
        #expect(EgressRequestHead.parse(Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 6".utf8))?.framing == .chunked)
        #expect(EgressRequestHead.parse(Data("POST / HTTP/1.1\r\nTransfer-Encoding: gzip".utf8))?.framing == nil)
        #expect(EgressRequestHead.parse(Data("GET / HTTP/1.1\r\nBad Header: x".utf8)) == nil)
        #expect(EgressProxyServer.authority("api.x.com:8443", defaultPort: 443)! == ("api.x.com", 8443))
        #expect(EgressProxyServer.authority("[::1]:443", defaultPort: 443)! == ("::1", 443))
        #expect(EgressProxyServer.authority("host:99999", defaultPort: 443) == nil)
        #expect(EgressProxyServer.originForm("https://api.x.com/v1/a?b=c") == "/v1/a?b=c")
        #expect(EgressProxyServer.originForm("/plain") == "/plain")
        let (head, status) = EgressHTTPWire.closingResponseHead(Data("HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5".utf8))
        #expect(status == 200)
        let text = String(decoding: head, as: UTF8.self)
        #expect(text.contains("Connection: close") && !text.contains("keep-alive"))
    }
}
