import CryptoKit
import Foundation

public enum MCPTransportKind: String, Sendable, Codable, Equatable {
    case stdio
    case streamableHTTP
}

/// Protocol revisions by era. Revisions are dates, so they order as strings.
public enum MCPProtocolVersions {
    public static let firstModern = "2026-07-28"
    public static let clientModern = ["2026-07-28"]
    public static let clientLegacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public static func era(of version: String) -> MCPProtocolEra {
        version >= firstModern ? .modern : .legacy
    }
}

/// What one handshake attempt came back with.
public enum MCPHandshakeResult: Sendable, Equatable {
    /// `initialize` or `server/discover` answered with this revision.
    case answered(version: String)
    /// A recognized modern error: the server speaks the modern era.
    case modernError(MCPModernError)
    /// A rejection that isn't a modern error. Over HTTP `code` is the response status, which decides what the
    /// rejection means; over stdio it is the JSON-RPC error code.
    case rejected(code: Int?)
    /// No answer within the bound, or the process exited.
    case noAnswer
}

/// The handshake primitives a transport offers. The detector decides which to try and what the answers mean.
public protocol MCPEraProbe: Sendable {
    var transport: MCPTransportKind { get }
    /// A modern request (`server/discover`) offering these revisions.
    func discover(versions: [String]) async -> MCPHandshakeResult
    /// A legacy `initialize`.
    func initialize() async -> MCPHandshakeResult
    /// Starts a stdio server's process again. `false` when it can't be started.
    func restartProcess() async -> Bool
}

public struct MCPDetectionAttempt: Sendable, Equatable, Codable {
    public var request: String
    public var outcome: String
}

public struct MCPEraVerdict: Sendable, Equatable {
    public var era: MCPProtocolEra
    public var version: String
    public var source: MCPEraSource
    public var attempts: [MCPDetectionAttempt]
    public var elapsed: Duration
}

public enum MCPEraDetectionError: Error, Sendable, Equatable, LocalizedError {
    /// Nothing answered, or what answered says nothing about the era: an HTTP `404`, `405`, `429` or `5xx`. Worth
    /// retrying with backoff.
    case connectionFailed(server: String, attempts: [MCPDetectionAttempt])
    /// An HTTP `401` or `403`: authorize, then detect again.
    case authorizationRequired(server: String, status: Int, attempts: [MCPDetectionAttempt])
    /// A pinned era the server doesn't speak.
    case pinnedEraRefused(server: String, pin: MCPProtocolEra, attempts: [MCPDetectionAttempt])
    /// No revision both sides support.
    case noCommonVersion(server: String, serverVersions: [String], clientVersions: [String])

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let server, _):
            return "MCP server \(server) didn't answer the handshake."
        case .authorizationRequired(let server, let status, _):
            return "MCP server \(server) needs authorization (HTTP \(status))."
        case .pinnedEraRefused(let server, let pin, _):
            let other = pin == .modern ? "legacy" : "modern"
            return "MCP server \(server) is pinned to the \(pin.rawValue) protocol but didn't accept it. "
                + "Set its protocol to \"auto\" or \"\(other)\"."
        case .noCommonVersion(let server, let serverVersions, let clientVersions):
            return "MCP server \(server) supports \(serverVersions.joined(separator: ", ")); "
                + "this client supports \(clientVersions.joined(separator: ", "))."
        }
    }

    /// Whether connecting again later, with nothing changed, can succeed.
    public var isRetryable: Bool {
        if case .connectionFailed = self { return true }
        return false
    }
}

/// A detection that failed, with whether it showed the remembered era to be wrong on the way.
struct MCPEraDetectionFailure: Error {
    var error: any Error
    var contradictsRemembered: Bool
}

/// Decides a server's protocol era from handshake attempts: modern-first over HTTP, legacy-first over stdio, the
/// pinned era only when pinned, and a remembered verdict tried first and re-probed once when it no longer holds.
public struct MCPEraDetector: Sendable {
    public var clientModernVersions: [String]

    public init(clientModernVersions: [String] = MCPProtocolVersions.clientModern) {
        self.clientModernVersions = clientModernVersions
    }

    public func detect(
        server: String,
        pin: MCPProtocolPin,
        remembered: MCPProtocolEra?,
        probe: any MCPEraProbe
    ) async throws -> MCPEraVerdict {
        do {
            return try await detectTracking(server: server, pin: pin, remembered: remembered, probe: probe)
        } catch let failure as MCPEraDetectionFailure {
            throw failure.error
        }
    }

    func detectTracking(
        server: String,
        pin: MCPProtocolPin,
        remembered: MCPProtocolEra?,
        probe: any MCPEraProbe
    ) async throws -> MCPEraVerdict {
        let clock = ContinuousClock()
        let start = clock.now
        var trace = Trace()
        func verdict(_ era: MCPProtocolEra, _ version: String, _ source: MCPEraSource) -> MCPEraVerdict {
            MCPEraVerdict(era: era, version: version, source: source, attempts: trace.attempts, elapsed: clock.now - start)
        }
        switch pin {
        case .modern:
            guard let version = try await modern(server: server, probe: probe, trace: &trace) else {
                throw MCPEraDetectionError.pinnedEraRefused(server: server, pin: .modern, attempts: trace.attempts)
            }
            return verdict(.modern, version, .pin)
        case .legacy:
            let result = trace.record("initialize", await probe.initialize())
            try checkVerdict(result, server: server, probe: probe, trace: trace)
            guard case .answered(let version) = result, MCPProtocolVersions.era(of: version) == .legacy else {
                throw MCPEraDetectionError.pinnedEraRefused(server: server, pin: .legacy, attempts: trace.attempts)
            }
            return verdict(.legacy, version, .pin)
        case .auto:
            break
        }
        // A remembered verdict that no longer holds costs one probe; its failed attempt stands in for the probe's
        // first request when the two are the same request.
        var prior: MCPHandshakeResult?
        // Only an answer in other terms disproves a remembered verdict; silence doesn't.
        var contradicted = false
        switch remembered {
        case .modern?:
            let result = trace.record("server/discover", await probe.discover(versions: clientModernVersions))
            switch result {
            case .answered(let version):
                return verdict(.modern, version, .remembered)
            case .modernError(let error):
                return verdict(.modern, try negotiate(server: server, error: error, probe: probe, trace: &trace), .remembered)
            case .rejected, .noAnswer:
                try checkVerdict(result, server: server, probe: probe, trace: trace)
                contradicted = result != .noAnswer
                if probe.transport == .streamableHTTP { prior = result }
            }
        case .legacy?:
            let result = trace.record("initialize", await probe.initialize())
            try checkVerdict(result, server: server, probe: probe, trace: trace)
            if case .answered(let version) = result, MCPProtocolVersions.era(of: version) == .legacy {
                return verdict(.legacy, version, .remembered)
            }
            contradicted = result != .noAnswer
            if probe.transport == .stdio { prior = result }
        case nil:
            break
        }
        do {
            let (era, version) = try await probeOnce(server: server, probe: probe, trace: &trace, prior: prior)
            return verdict(era, version, .probe)
        } catch {
            throw MCPEraDetectionFailure(error: error, contradictsRemembered: contradicted)
        }
    }

    /// Throws when an HTTP response gives no verdict: `401`/`403` start authorization, and anything but a `400` is a
    /// connection error. Over stdio every rejection is a verdict of its own.
    private func checkVerdict(_ result: MCPHandshakeResult, server: String, probe: any MCPEraProbe, trace: Trace) throws {
        guard probe.transport == .streamableHTTP else { return }
        switch result {
        case .answered, .modernError, .rejected(code: 400):
            return
        case .rejected(code: let status?) where status == 401 || status == 403:
            throw MCPEraDetectionError.authorizationRequired(server: server, status: status, attempts: trace.attempts)
        case .rejected, .noAnswer:
            throw MCPEraDetectionError.connectionFailed(server: server, attempts: trace.attempts)
        }
    }

    private func probeOnce(
        server: String,
        probe: any MCPEraProbe,
        trace: inout Trace,
        prior: MCPHandshakeResult?
    ) async throws -> (MCPProtocolEra, String) {
        switch probe.transport {
        case .streamableHTTP:
            let result: MCPHandshakeResult
            if let prior {
                result = prior
            } else {
                result = trace.record("server/discover", await probe.discover(versions: clientModernVersions))
            }
            try checkVerdict(result, server: server, probe: probe, trace: trace)
            switch result {
            case .answered(let version):
                return (.modern, version)
            case .modernError(let error):
                return (.modern, try negotiate(server: server, error: error, probe: probe, trace: &trace))
            case .rejected:
                let legacy = trace.record("initialize", await probe.initialize())
                try checkVerdict(legacy, server: server, probe: probe, trace: trace)
                if case .answered(let version) = legacy { return (.legacy, version) }
                throw MCPEraDetectionError.connectionFailed(server: server, attempts: trace.attempts)
            case .noAnswer:
                throw MCPEraDetectionError.connectionFailed(server: server, attempts: trace.attempts)
            }
        case .stdio:
            let result: MCPHandshakeResult
            if let prior {
                result = prior
            } else {
                result = trace.record("initialize", await probe.initialize())
            }
            switch result {
            case .answered(let version) where MCPProtocolVersions.era(of: version) == .legacy:
                return (.legacy, version)
            case .answered, .rejected, .modernError:
                if let version = try await modern(server: server, probe: probe, trace: &trace, restartOnce: true) {
                    return (.modern, version)
                }
                throw MCPEraDetectionError.connectionFailed(server: server, attempts: trace.attempts)
            case .noAnswer:
                throw MCPEraDetectionError.connectionFailed(server: server, attempts: trace.attempts)
            }
        }
    }

    /// A modern handshake: the revision on success, `nil` when the server doesn't read as modern.
    private func modern(
        server: String,
        probe: any MCPEraProbe,
        trace: inout Trace,
        restartOnce: Bool = false
    ) async throws -> String? {
        var result = trace.record("server/discover", await probe.discover(versions: clientModernVersions))
        if restartOnce, probe.transport == .stdio, result == .noAnswer || isNonModernRejection(result) {
            let restarted = await probe.restartProcess()
            trace.attempts.append(MCPDetectionAttempt(request: "restart", outcome: restarted ? "started" : "failed"))
            guard restarted else { return nil }
            result = trace.record("server/discover", await probe.discover(versions: clientModernVersions))
        }
        try checkVerdict(result, server: server, probe: probe, trace: trace)
        switch result {
        case .answered(let version):
            return version
        case .modernError(let error):
            return try negotiate(server: server, error: error, probe: probe, trace: &trace)
        case .rejected, .noAnswer:
            return nil
        }
    }

    private func isNonModernRejection(_ result: MCPHandshakeResult) -> Bool {
        if case .rejected = result { return true }
        return false
    }

    /// A modern error settles the era. `-32022` lists the server's revisions: pick a common one or fail naming both.
    private func negotiate(server: String, error: MCPModernError, probe: any MCPEraProbe, trace: inout Trace) throws -> String {
        guard case .unsupportedProtocolVersion(let supported) = error else {
            return clientModernVersions.first ?? MCPProtocolVersions.firstModern
        }
        guard let common = clientModernVersions.sorted(by: >).first(where: supported.contains) else {
            throw MCPEraDetectionError.noCommonVersion(server: server, serverVersions: supported, clientVersions: clientModernVersions)
        }
        trace.attempts.append(MCPDetectionAttempt(request: "negotiate", outcome: common))
        return common
    }

    private struct Trace {
        var attempts: [MCPDetectionAttempt] = []

        mutating func record(_ request: String, _ result: MCPHandshakeResult) -> MCPHandshakeResult {
            let outcome: String
            switch result {
            case .answered(let version): outcome = "answered \(version)"
            case .modernError(let error): outcome = "modern error \(error.code)"
            case .rejected(let code): outcome = code.map { "rejected \($0)" } ?? "rejected"
            case .noAnswer: outcome = "no answer"
            }
            attempts.append(MCPDetectionAttempt(request: request, outcome: outcome))
            return result
        }
    }
}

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

    public init(url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".swiftAgentHarness/mcp/era-verdicts.json")) {
        self.url = url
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

/// One configured server's connection: how it was reached and what it said about itself.
public struct MCPServerConnectionRecord: Sendable, Equatable {
    public var serverName: String
    public var transport: MCPTransportKind
    public var pin: MCPProtocolPin
    public var configKey: String
    public var era: MCPProtocolEra?
    public var version: String?
    public var eraSource: MCPEraSource?
    public var serverInfo: MCPServerInfo?
    public var capabilities: MCPValue?
    /// Untrusted server text; it reaches a prompt only the way deferred tool instructions do.
    public var instructions: String?
    public var detectionAttempts: [MCPDetectionAttempt]
    public var detectionElapsed: Duration?

    public init(
        serverName: String,
        transport: MCPTransportKind,
        pin: MCPProtocolPin = .auto,
        configKey: String,
        era: MCPProtocolEra? = nil,
        version: String? = nil,
        eraSource: MCPEraSource? = nil,
        serverInfo: MCPServerInfo? = nil,
        capabilities: MCPValue? = nil,
        instructions: String? = nil,
        detectionAttempts: [MCPDetectionAttempt] = [],
        detectionElapsed: Duration? = nil
    ) {
        self.serverName = serverName
        self.transport = transport
        self.pin = pin
        self.configKey = configKey
        self.era = era
        self.version = version
        self.eraSource = eraSource
        self.serverInfo = serverInfo
        self.capabilities = capabilities
        self.instructions = instructions
        self.detectionAttempts = detectionAttempts
        self.detectionElapsed = detectionElapsed
    }

    /// The record with a detection verdict applied.
    public func applying(_ verdict: MCPEraVerdict) -> MCPServerConnectionRecord {
        var copy = self
        copy.era = verdict.era
        copy.version = verdict.version
        copy.eraSource = verdict.source
        copy.detectionAttempts = verdict.attempts
        copy.detectionElapsed = verdict.elapsed
        return copy
    }
}

/// Connects a server's era: reads the remembered verdict, detects, and records the new one. A failure that shows the
/// remembered verdict wrong forgets it; one that says nothing about the era leaves it.
public struct MCPEraResolver: Sendable {
    public var detector: MCPEraDetector
    public var store: any MCPEraVerdictStoring

    public init(detector: MCPEraDetector = MCPEraDetector(), store: any MCPEraVerdictStoring) {
        self.detector = detector
        self.store = store
    }

    public func resolve(
        _ record: MCPServerConnectionRecord,
        probe: any MCPEraProbe,
        now: Date = Date()
    ) async throws -> MCPServerConnectionRecord {
        let remembered = record.pin == .auto ? await store.verdict(forConfigKey: record.configKey) : nil
        do {
            let verdict = try await detector.detectTracking(server: record.serverName, pin: record.pin, remembered: remembered?.era, probe: probe)
            if verdict.source != .pin, remembered?.era != verdict.era || remembered?.version != verdict.version {
                await store.record(MCPStoredEraVerdict(era: verdict.era, version: verdict.version, recordedAt: now), forConfigKey: record.configKey)
            }
            return record.applying(verdict)
        } catch let failure as MCPEraDetectionFailure {
            if remembered != nil, failure.contradictsRemembered {
                await store.forget(configKey: record.configKey)
            }
            throw failure.error
        }
    }
}
