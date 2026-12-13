import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// A server whose handshake answers are scripted per request, recording the order it was asked in.
final class ScriptedEraProbe: MCPEraProbe {
    let transport: MCPTransportKind
    private let discovers: Mutex<[MCPHandshakeResult]>
    private let initializes: Mutex<[MCPHandshakeResult]>
    private let restartSucceeds: Bool
    let calls = Mutex<[String]>([])

    init(
        _ transport: MCPTransportKind,
        discover: [MCPHandshakeResult] = [],
        initialize: [MCPHandshakeResult] = [],
        restartSucceeds: Bool = true
    ) {
        self.transport = transport
        self.discovers = Mutex(discover)
        self.initializes = Mutex(initialize)
        self.restartSucceeds = restartSucceeds
    }

    func discover(versions: [String]) async -> MCPHandshakeResult {
        calls.withLock { $0.append("discover") }
        return discovers.withLock { $0.isEmpty ? .noAnswer : $0.removeFirst() }
    }

    func initialize() async -> MCPHandshakeResult {
        calls.withLock { $0.append("initialize") }
        return initializes.withLock { $0.isEmpty ? .noAnswer : $0.removeFirst() }
    }

    func restartProcess() async -> Bool {
        calls.withLock { $0.append("restart") }
        return restartSucceeds
    }

    var callLog: [String] { calls.withLock { $0 } }
}

@Suite("MCP era detection")
struct MCPEraDetectionTests {
    private let detector = MCPEraDetector()
    private let modern = "2026-07-28"
    private let legacy = "2025-11-25"

    @Test("HTTP is modern-first: a success or a modern error reads as modern")
    func httpModern() async throws {
        let probe = ScriptedEraProbe(.streamableHTTP, discover: [.answered(version: modern)])
        let verdict = try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: probe)
        #expect(verdict.era == .modern)
        #expect(verdict.source == .probe)
        #expect(probe.callLog == ["discover"])
        let viaError = ScriptedEraProbe(.streamableHTTP, discover: [.modernError(.headerMismatch)])
        #expect(try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: viaError).era == .modern)
        #expect(viaError.callLog == ["discover"])
    }

    @Test("HTTP: a non-modern 4xx falls back to initialize")
    func httpLegacy() async throws {
        let probe = ScriptedEraProbe(.streamableHTTP, discover: [.rejected(code: 400)], initialize: [.answered(version: legacy)])
        let verdict = try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: probe)
        #expect(verdict.era == .legacy)
        #expect(verdict.version == legacy)
        #expect(probe.callLog == ["discover", "initialize"])
        #expect(verdict.attempts.map(\.outcome) == ["rejected 400", "answered \(legacy)"])
    }

    @Test("-32022 is never a fallback signal: negotiate a common version or fail naming both sides")
    func unsupportedVersion() async throws {
        let common = ScriptedEraProbe(.streamableHTTP, discover: [.modernError(.unsupportedProtocolVersion(supported: ["2026-07-28", "2027-01-01"]))])
        let verdict = try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: common)
        #expect(verdict.era == .modern)
        #expect(verdict.version == "2026-07-28")
        #expect(!common.callLog.contains("initialize"))
        let none = ScriptedEraProbe(.streamableHTTP, discover: [.modernError(.unsupportedProtocolVersion(supported: ["2027-01-01"]))])
        await #expect(throws: MCPEraDetectionError.noCommonVersion(server: "s", serverVersions: ["2027-01-01"], clientVersions: ["2026-07-28"])) {
            try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: none)
        }
        #expect(!none.callLog.contains("initialize"))
    }

    @Test("stdio is legacy-first: a legacy answer settles it in one round trip")
    func stdioLegacy() async throws {
        let probe = ScriptedEraProbe(.stdio, initialize: [.answered(version: legacy)])
        let verdict = try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: probe)
        #expect(verdict.era == .legacy)
        #expect(probe.callLog == ["initialize"])
    }

    @Test("stdio: a rejected initialize, or a modern answer, is confirmed with server/discover")
    func stdioModern() async throws {
        let rejected = ScriptedEraProbe(.stdio, discover: [.answered(version: modern)], initialize: [.rejected(code: -32601)])
        #expect(try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: rejected).era == .modern)
        #expect(rejected.callLog == ["initialize", "discover"])
        let modernAnswer = ScriptedEraProbe(.stdio, discover: [.answered(version: modern)], initialize: [.answered(version: modern)])
        #expect(try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: modernAnswer).era == .modern)
    }

    @Test("stdio: a server that exits after rejecting initialize is restarted once as modern, then fails")
    func stdioRestartOnce() async throws {
        let recovers = ScriptedEraProbe(.stdio, discover: [.noAnswer, .answered(version: modern)], initialize: [.rejected(code: nil)])
        #expect(try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: recovers).era == .modern)
        #expect(recovers.callLog == ["initialize", "discover", "restart", "discover"])
        let dead = ScriptedEraProbe(.stdio, discover: [.noAnswer, .noAnswer], initialize: [.rejected(code: nil)])
        await #expect(throws: MCPEraDetectionError.self) {
            try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: dead)
        }
        #expect(dead.callLog == ["initialize", "discover", "restart", "discover"])
    }

    @Test("stdio: no answer to initialize is a connection failure, not a verdict")
    func stdioNoAnswer() async {
        let probe = ScriptedEraProbe(.stdio, initialize: [.noAnswer])
        await #expect(throws: MCPEraDetectionError.self) {
            try await detector.detect(server: "s", pin: .auto, remembered: nil, probe: probe)
        }
        #expect(probe.callLog == ["initialize"])
    }

    @Test("A pinned era is the only one tried, and failing it names the fix")
    func pinned() async throws {
        let modernPinned = ScriptedEraProbe(.stdio, discover: [.answered(version: modern)])
        let verdict = try await detector.detect(server: "s", pin: .modern, remembered: .legacy, probe: modernPinned)
        #expect(verdict.source == .pin)
        #expect(modernPinned.callLog == ["discover"])
        let refused = ScriptedEraProbe(.streamableHTTP, discover: [.rejected(code: 400)], initialize: [.answered(version: legacy)])
        do {
            _ = try await detector.detect(server: "files", pin: .modern, remembered: nil, probe: refused)
            Issue.record("expected the pinned era to fail")
        } catch let error as MCPEraDetectionError {
            #expect(error.errorDescription?.contains("pinned to the modern protocol") == true)
            #expect(error.errorDescription?.contains("\"auto\" or \"legacy\"") == true)
        }
        #expect(refused.callLog == ["discover"])
        let legacyPinned = ScriptedEraProbe(.streamableHTTP, initialize: [.answered(version: legacy)])
        #expect(try await detector.detect(server: "s", pin: .legacy, remembered: nil, probe: legacyPinned).era == .legacy)
        #expect(legacyPinned.callLog == ["initialize"])
    }

    @Test("A remembered verdict is tried first; one that no longer holds costs a single re-probe")
    func remembered() async throws {
        let stillModern = ScriptedEraProbe(.stdio, discover: [.answered(version: modern)])
        let verdict = try await detector.detect(server: "s", pin: .auto, remembered: .modern, probe: stillModern)
        #expect(verdict.source == .remembered)
        #expect(stillModern.callLog == ["discover"])
        let downgraded = ScriptedEraProbe(.streamableHTTP, discover: [.rejected(code: 404)], initialize: [.answered(version: legacy)])
        let reprobed = try await detector.detect(server: "s", pin: .auto, remembered: .modern, probe: downgraded)
        #expect(reprobed.era == .legacy)
        #expect(reprobed.source == .probe)
        #expect(downgraded.callLog == ["discover", "initialize"])
        let upgraded = ScriptedEraProbe(.stdio, discover: [.answered(version: modern)], initialize: [.rejected(code: -32601)])
        let up = try await detector.detect(server: "s", pin: .auto, remembered: .legacy, probe: upgraded)
        #expect(up.era == .modern)
        #expect(upgraded.callLog == ["initialize", "discover"])
    }
}

@Suite("MCP era verdicts")
struct MCPEraVerdictStoreTests {
    @Test("The configuration key changes with the command, arguments, env names, URL or header names, never values")
    func configKey() {
        let base = MCPServerConfigKey.stdio(command: "npx", arguments: ["srv"], environmentNames: ["A", "B"])
        #expect(base == MCPServerConfigKey.stdio(command: "npx", arguments: ["srv"], environmentNames: ["B", "A"]))
        #expect(base != MCPServerConfigKey.stdio(command: "npx", arguments: ["srv", "--x"], environmentNames: ["A", "B"]))
        #expect(base != MCPServerConfigKey.stdio(command: "npx", arguments: ["srv"], environmentNames: ["A"]))
        // Length-prefixed parts: moving a boundary changes the key.
        #expect(MCPServerConfigKey.stdio(command: "a", arguments: ["bc"], environmentNames: [])
            != MCPServerConfigKey.stdio(command: "ab", arguments: ["c"], environmentNames: []))
        let remote = MCPServerConfigKey.remote(url: "https://x/mcp", headerNames: ["Authorization"])
        #expect(remote == MCPServerConfigKey.remote(url: "https://x/mcp", headerNames: ["authorization"]))
        #expect(remote != MCPServerConfigKey.remote(url: "https://y/mcp", headerNames: ["Authorization"]))
    }

    @Test("The resolver records a new verdict, keeps a remembered one, and forgets one that fails")
    func resolver() async throws {
        let store = InMemoryMCPEraVerdictStore()
        let resolver = MCPEraResolver(store: store)
        let record = MCPServerConnectionRecord(serverName: "s", transport: .streamableHTTP, configKey: "k1")
        let first = try await resolver.resolve(record, probe: ScriptedEraProbe(.streamableHTTP, discover: [.answered(version: "2026-07-28")]))
        #expect(first.era == .modern)
        #expect(first.eraSource == .probe)
        #expect(await store.verdict(forConfigKey: "k1")?.era == .modern)
        let second = try await resolver.resolve(record, probe: ScriptedEraProbe(.streamableHTTP, discover: [.answered(version: "2026-07-28")]))
        #expect(second.eraSource == .remembered)
        await #expect(throws: MCPEraDetectionError.self) {
            try await resolver.resolve(record, probe: ScriptedEraProbe(.streamableHTTP, discover: [.noAnswer, .noAnswer]))
        }
        #expect(await store.verdict(forConfigKey: "k1") == nil)
    }

    @Test("A pinned connection neither reads nor writes remembered verdicts")
    func pinnedSkipsStore() async throws {
        let store = InMemoryMCPEraVerdictStore()
        await store.record(MCPStoredEraVerdict(era: .legacy, version: "2025-11-25", recordedAt: Date()), forConfigKey: "k")
        let record = MCPServerConnectionRecord(serverName: "s", transport: .stdio, pin: .modern, configKey: "k")
        let resolved = try await MCPEraResolver(store: store).resolve(record, probe: ScriptedEraProbe(.stdio, discover: [.answered(version: "2026-07-28")]))
        #expect(resolved.eraSource == .pin)
        #expect(await store.verdict(forConfigKey: "k")?.era == .legacy)
    }

    @Test("File verdicts survive a new store instance")
    func fileStore() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("era-\(UUID().uuidString)/verdicts.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        await FileMCPEraVerdictStore(url: url).record(MCPStoredEraVerdict(era: .modern, version: "2026-07-28", recordedAt: Date()), forConfigKey: "k")
        let reloaded = FileMCPEraVerdictStore(url: url)
        #expect(await reloaded.verdict(forConfigKey: "k")?.version == "2026-07-28")
        await reloaded.forget(configKey: "k")
        #expect(await FileMCPEraVerdictStore(url: url).verdict(forConfigKey: "k") == nil)
    }
}
