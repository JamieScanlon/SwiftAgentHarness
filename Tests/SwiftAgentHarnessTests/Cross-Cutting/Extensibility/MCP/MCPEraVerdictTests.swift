import Foundation
import SwiftAgentKitMCP
import Testing
@testable import SwiftAgentHarness

@Suite("MCP era verdicts")
struct MCPEraVerdictTests {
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
