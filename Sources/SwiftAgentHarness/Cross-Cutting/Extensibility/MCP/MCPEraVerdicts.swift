import CryptoKit
import Foundation
import SwiftAgentKitMCP

/// What a persisted era verdict is keyed by: the command, arguments and environment variable names of a stdio
/// server, or the URL and header names of a remote one. Values are never part of it, and editing any of these
/// discards the old verdict.
public enum MCPServerConfigKey {
    public static func stdio(command: String, arguments: [String], environmentNames: [String]) -> String {
        hash(["stdio", command] + arguments + ["env"] + environmentNames.sorted())
    }

    public static func remote(url: String, headerNames: [String]) -> String {
        hash(["http", url, "headers"] + headerNames.map { $0.lowercased() }.sorted())
    }

    private static func hash(_ parts: [String]) -> String {
        let joined = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct MCPStoredEraVerdict: Sendable, Codable, Equatable {
    public var era: MCPProtocolEra
    public var version: String
    public var recordedAt: Date
}

public protocol MCPEraVerdictStoring: Sendable {
    func verdict(forConfigKey key: String) async -> MCPStoredEraVerdict?
    func record(_ verdict: MCPStoredEraVerdict, forConfigKey key: String) async
    func forget(configKey key: String) async
}

public actor InMemoryMCPEraVerdictStore: MCPEraVerdictStoring {
    private var verdicts: [String: MCPStoredEraVerdict] = [:]

    public init() {}

    public func verdict(forConfigKey key: String) -> MCPStoredEraVerdict? { verdicts[key] }
    public func record(_ verdict: MCPStoredEraVerdict, forConfigKey key: String) { verdicts[key] = verdict }
    public func forget(configKey key: String) { verdicts.removeValue(forKey: key) }
}

/// Verdicts in one JSON file, by default `~/.swiftAgentHarness/mcp/era-verdicts.json`.
public actor FileMCPEraVerdictStore: MCPEraVerdictStoring {
    private let url: URL
    private var cache: [String: MCPStoredEraVerdict]?

    public init(url: URL? = nil) {
        self.url = url ?? FileManager.default.sahHomeDirectory
            .appendingPathComponent(".swiftAgentHarness/mcp/era-verdicts.json")
    }

    public func verdict(forConfigKey key: String) -> MCPStoredEraVerdict? { load()[key] }

    public func record(_ verdict: MCPStoredEraVerdict, forConfigKey key: String) {
        var all = load()
        all[key] = verdict
        save(all)
    }

    public func forget(configKey key: String) {
        var all = load()
        guard all.removeValue(forKey: key) != nil else { return }
        save(all)
    }

    private func load() -> [String: MCPStoredEraVerdict] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([String: MCPStoredEraVerdict].self, from: $0) } ?? [:]
        cache = loaded
        return loaded
    }

    private func save(_ all: [String: MCPStoredEraVerdict]) {
        cache = all
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? encoder.encode(all) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
