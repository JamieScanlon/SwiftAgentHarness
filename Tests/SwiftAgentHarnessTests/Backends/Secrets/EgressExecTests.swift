import Foundation
import NIOCore
import NIOSSL
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Egress for exec")
struct EgressExecTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    @Test("The child gets proxy settings, loopback-only NO_PROXY, CA variables, placeholders under every name, and a git helper")
    func childEnvironment() {
        let env = EgressChildEnvironment.build(
            placeholders: ["GITHUB_TOKEN": "hp-sent-v1.x.end", "GH_TOKEN": "hp-sent-v1.x.end"],
            gitCredentials: [.init(host: "github.com", variable: "GITHUB_TOKEN")],
            proxyURL: "http://grant:pw@127.0.0.1:9000",
            caCertificatePath: "/ca.pem",
            combinedBundlePath: "/bundle.pem"
        )
        #expect(env["HTTPS_PROXY"] == "http://grant:pw@127.0.0.1:9000" && env["http_proxy"] == env["HTTPS_PROXY"])
        #expect(env["NO_PROXY"] == "127.0.0.1,localhost,::1")
        #expect(env["NODE_USE_ENV_PROXY"] == "1")
        #expect(env["SSL_CERT_FILE"] == "/bundle.pem" && env["GIT_SSL_CAINFO"] == "/bundle.pem")
        #expect(env["NODE_EXTRA_CA_CERTS"] == "/ca.pem")
        #expect(env["GH_TOKEN"] == "hp-sent-v1.x.end")
        #expect(env["GIT_CONFIG_COUNT"] == "2")
        #expect(env["GIT_CONFIG_KEY_0"] == "credential.https://github.com.helper" && env["GIT_CONFIG_VALUE_0"] == "")
        #expect(env["GIT_CONFIG_VALUE_1"]?.contains("$GITHUB_TOKEN") == true)
        #expect(EgressChildEnvironment.collisions(overlayKeys: ["HTTPS_PROXY", "GITHUB_TOKEN", "GIT_CONFIG_KEY_3", "EDITOR"], placeholderNames: ["GITHUB_TOKEN"]) == ["GITHUB_TOKEN", "GIT_CONFIG_KEY_3", "HTTPS_PROXY"])
    }

    @Test("Manifests declare egress; capabilities without it decode as none")
    func manifests() throws {
        #if os(macOS)
        #expect(SandboxBackendManifests.local.capabilities.egress == .proxied)
        #endif
        #expect(SandboxBackendManifests.docker.capabilities.egress == .direct)
        #expect(SandboxBackendManifests.ssh.capabilities.egress == .direct)
        let decoded = try JSONDecoder().decode(SandboxBackendCapabilities.self, from: Data(#"{"browser":true}"#.utf8))
        #expect(decoded.egress == SandboxEgressCapability.none && decoded.browser)
    }

    #if os(macOS)
    @Test("With a grant the seatbelt opens only the proxy's loopback port and the CA files")
    func seatbelt() {
        let plain = LocalSeatbelt.profile(workspaceRoot: "/w", memoryDirectory: nil, tmpDirectory: "/t")
        #expect(plain.contains("(deny network*)") && !plain.contains("network-outbound"))
        let egress = SandboxExecEgress(env: [:], proxyHost: "127.0.0.1", proxyPort: 4242, readablePaths: ["/c/ca.pem", "/c/bundle.pem"])
        let open = LocalSeatbelt.profile(workspaceRoot: "/w", memoryDirectory: nil, tmpDirectory: "/t", egress: egress)
        let lines = open.components(separatedBy: "\n")
        let deny = try! #require(lines.firstIndex(of: "(deny network*)"))
        let allow = try! #require(lines.firstIndex(of: "(allow network-outbound (remote ip \"localhost:4242\"))"))
        #expect(allow > deny)
        #expect(open.contains("(allow file-read* (literal \"/c/bundle.pem\"))"))
        #expect(!open.contains("ca-key"))
    }
    #endif

    private struct ServiceFixture {
        let service: SecretsService
        let context: SecretRunContext
        let upstream: EchoUpstream
        let directory: URL
    }

    private func serviceFixture(names: [(String, String, [String])], gitHosts: [String] = []) async throws -> ServiceFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("egress-exec-\(UUID().uuidString)")
        let upstream = try await EchoUpstream(tlsHost: "api.example.test", directory: directory)
        let store = InMemorySecretStore()
        let owner = SecretOwnerScope(accountID: UUID())
        for (name, value, hosts) in names {
            _ = try await store.write(scope: owner, entry: SecretWrite(name: name, value: SecretBytes(value), bindings: SecretBindings(hosts: hosts), gitHosts: gitHosts), via: human)
        }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.trustRoots = .certificates(try NIOSSLCertificate.fromPEMFile(upstream.authority!.paths.caCertificate))
        let port = upstream.port
        let resolve: @Sendable (String, Int) async throws -> [SocketAddress] = { _, _ in [try SocketAddress(ipAddress: "127.0.0.1", port: port)] }
        let connector = EgressUpstreamConnector(resolve: resolve, isDeniedAddress: { _ in false }, tlsConfiguration: tls, connectTimeout: .seconds(5))
        let service = SecretsService(store: store, makeProxy: { grants, settings, service in
            EgressProxyServer(
                grants: grants,
                authority: try EgressCertificateAuthority(directory: directory.appendingPathComponent("proxy-ca"), publicRootsPath: nil),
                configuration: .init(traffic: settings.traffic),
                connector: connector,
                resolve: { grant, entry in try store.resolve(grant.snapshot, name: entry.name, capability: .egressProxy) },
                register: { value, name, owner in await service.redactor.register(value, name: name, owner: owner) }
            )
        })
        let context = SecretRunContext(conversationID: UUID(), runID: UUID(), owner: owner, headless: false, isSubAgent: false)
        return ServiceFixture(service: service, context: context, upstream: upstream, directory: directory)
    }

    @Test("Only proxied backends get placeholders; others are told how many credentials were withheld")
    func provisioning() async throws {
        let f = try await serviceFixture(names: [("API_KEY", "sk_REAL", ["api.example.test"])], gitHosts: ["github.com"])
        defer { Task { await f.service.shutdown(); await f.upstream.stop(); try? FileManager.default.removeItem(at: f.directory) } }
        let direct = try #require(try await f.service.provisionExec(ExecEgressRequest(processID: "p1", capability: .direct, overlayKeys: []), context: f.context))
        #expect(direct.egress == nil && direct.withheld == 1)

        let proxied = try #require(try await f.service.provisionExec(ExecEgressRequest(processID: "p2", capability: .proxied, overlayKeys: []), context: f.context))
        let egress = try #require(proxied.egress)
        #expect(egress.env["API_KEY"]?.hasPrefix("hp-sent-v1.") == true)
        #expect(egress.env["HTTPS_PROXY"]?.hasPrefix("http://grant:") == true)
        #expect(egress.env["GIT_CONFIG_KEY_0"] == "credential.https://github.com.helper")
        #expect(!egress.env.values.contains { $0.contains("sk_REAL") })
        #expect(await f.service.grants.liveCount() == 1)
        await proxied.revoke()
        #expect(await f.service.grants.liveCount() == 0)

        await #expect(throws: EgressLaunchRefusal(collidingKeys: ["API_KEY", "HTTPS_PROXY"])) {
            _ = try await f.service.provisionExec(ExecEgressRequest(processID: "p3", capability: .proxied, overlayKeys: ["HTTPS_PROXY", "API_KEY", "EDITOR"]), context: f.context)
        }
        let health = try #require(await f.service.egressHealth)
        #expect(health.listening && health.port != nil)
    }

    @Test("A run with no protected secrets gets nothing, and shutdown revokes grants and removes the CA")
    func emptyAndShutdown() async throws {
        let f = try await serviceFixture(names: [])
        defer { Task { await f.upstream.stop(); try? FileManager.default.removeItem(at: f.directory) } }
        #expect(try await f.service.provisionExec(ExecEgressRequest(processID: "p", capability: .proxied, overlayKeys: []), context: f.context) == nil)

        let g = try await serviceFixture(names: [("API_KEY", "v", ["api.example.test"])])
        defer { Task { await g.upstream.stop(); try? FileManager.default.removeItem(at: g.directory) } }
        _ = try await g.service.provisionExec(ExecEgressRequest(processID: "p", capability: .proxied, overlayKeys: []), context: g.context)
        let caDirectory = try #require(await g.service.egressHealth).port.map { _ in g.directory.appendingPathComponent("proxy-ca").path }
        await g.service.shutdown()
        #expect(await g.service.grants.liveCount() == 0)
        #expect(caDirectory.map { !FileManager.default.fileExists(atPath: $0) } == true)
    }

    @Test("The supervisor revokes a grant while the process is still running, before it is killed, and on exit")
    func revokeBeforeKill() async throws {
        let registry = BashProcessRegistry()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ticks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let counts = Mutex<[Int]>([])
        let lines: @Sendable () -> Int = { ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").count }
        let id = try await registry.register(
            sessionSlug: "s",
            argv: ["/bin/sh", "-c", "while true; do echo t >> '\(file.path)'; sleep 0.02; done"],
            env: [:],
            cwd: nil,
            revokeEgress: {
                let before = lines()
                try? await Task.sleep(for: .milliseconds(150))
                counts.withLock { $0 = [before, lines()] }
            }
        )
        try await Task.sleep(for: .milliseconds(100))
        #expect(await registry.kill(id: id, sessionSlug: "s"))
        let observed = counts.withLock { $0 }
        #expect(observed.count == 2 && observed[1] > observed[0], "still writing while the grant was revoked")

        let exited = Mutex(false)
        let quick = try await registry.register(sessionSlug: "s", argv: ["/usr/bin/true"], env: [:], cwd: nil, revokeEgress: { exited.withLock { $0 = true } })
        _ = await registry.waitForCompletion(id: quick, sessionSlug: "s", timeoutSeconds: 5)
        for _ in 0..<100 where !exited.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(exited.withLock { $0 })
        #expect(await !registry.hasLiveGrant(id: quick))
    }

    #if os(macOS)
    @Test("A sandboxed child with a grant reaches the upstream only through the proxy, which substitutes the real value")
    func sandboxedChildThroughProxy() async throws {
        guard LocalExecArgv.isSandboxAvailable, FileManager.default.isExecutableFile(atPath: "/usr/bin/curl") else { return }
        let f = try await serviceFixture(names: [("API_KEY", "sk_REAL_child", ["api.example.test"])])
        defer { Task { await f.service.shutdown(); await f.upstream.stop(); try? FileManager.default.removeItem(at: f.directory) } }
        let provision = try #require(try await f.service.provisionExec(ExecEgressRequest(processID: "child", capability: .proxied, overlayKeys: []), context: f.context))
        let workspace = f.directory.appendingPathComponent("ws")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let handle = LocalSandboxBackendHandle(params: CreateSandboxBackendParams(
            sessionKey: "s", scopeKey: "egress-\(UUID().uuidString.prefix(8))", workspaceDir: workspace.path, agentWorkspaceDir: workspace.path,
            config: SandboxConfig(mode: .all, scope: .agent, backend: "local", sandboxingActive: true)
        ))
        let command = "/usr/bin/curl -sS -H \"Authorization: Bearer $API_KEY\" https://api.example.test:\(f.upstream.port)/check"
        let spec = try await handle.buildExecSpec(params: SandboxBuildExecSpecParams(command: command, egress: provision.egress))
        let result = try await ShellProcessRunner.runSupervised(argv: spec.argv, env: spec.env, cwd: spec.cwd, stdin: nil, timeoutSeconds: 30, usePty: false, inheritHostEnvironment: false)
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        #expect(result.exitCode == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(f.upstream.received.first?.head.contains("Authorization: Bearer sk_REAL_child") == true)
        #expect(stdout.contains("sk_REAL_child"), "the echo shows what the destination received")

        let bypass = "/usr/bin/curl -sS --noproxy '*' https://api.example.test:\(f.upstream.port)/direct"
        let directSpec = try await handle.buildExecSpec(params: SandboxBuildExecSpecParams(command: bypass, egress: provision.egress))
        let direct = try await ShellProcessRunner.runSupervised(argv: directSpec.argv, env: directSpec.env, cwd: directSpec.cwd, stdin: nil, timeoutSeconds: 30, usePty: false, inheritHostEnvironment: false)
        #expect(direct.exitCode != 0, "the seatbelt allows no network but the proxy")
        await provision.revoke()
    }
    #endif
}
