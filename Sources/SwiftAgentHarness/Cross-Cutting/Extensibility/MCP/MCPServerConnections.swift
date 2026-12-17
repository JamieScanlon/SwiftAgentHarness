import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitMCP

/// One MCP server as SwiftAgentKit's manager connects it. The client is looked up by name for every request, so a
/// reconnect, which replaces it, needs nothing here.
public struct SwiftAgentKitMCPServerSession: MCPServerSession {
    public let serverName: String
    private let manager: MCPManager
    private let defaultTimeout: TimeInterval

    /// `defaultTimeout` is for a server whose configuration sets no limit for calls.
    public init(serverName: String, manager: MCPManager, defaultTimeout: TimeInterval = 300) {
        self.serverName = serverName
        self.manager = manager
        self.defaultTimeout = defaultTimeout
    }

    public func listTools(cursor: String?) async throws -> MCPListPage<MCPToolDescriptor> {
        let client = try await client()
        // The client waits for a list without a limit of its own.
        return try await withToolCallTimeout(client.connectionTimeout) { try await client.listTools(cursor: cursor) }
    }

    public func callToolRaw(
        name: String,
        arguments: JSONValue,
        inputResponses: [String: JSONValue]?,
        requestState: String?
    ) async throws -> MCPCallToolOutcome {
        let client = try await client()
        let limits = [await client.toolCallTimeout, await manager.toolCallTimeout]
        let timeout = limits.compactMap { $0 }.first { $0 > 0 } ?? defaultTimeout
        return try await client.callToolRaw(
            name: name, arguments: arguments, inputResponses: inputResponses, requestState: requestState,
            timeout: .seconds(timeout)
        )
    }

    private func client() async throws -> MCPClient {
        for client in await manager.clients where await client.name == serverName { return client }
        throw MCPClient.MCPClientError.notConnected
    }
}

/// What the operator decides about one server, beyond how to reach it.
public struct MCPServerOptions: Sendable {
    public var resendPolicy: MCPCallResendPolicy
    /// The directories the server is told about when it asks for roots.
    public var roots: [MCPRoot]
    /// Result types of extensions the client negotiated, which count as final.
    public var negotiatedResultTypes: Set<String>
    /// The server's own log messages from this level up go to the harness's logger. `nil` asks for none.
    public var logLevel: MCPServerLogLevel?

    public init(
        resendPolicy: MCPCallResendPolicy = MCPCallResendPolicy(),
        roots: [MCPRoot] = [],
        negotiatedResultTypes: Set<String> = [],
        logLevel: MCPServerLogLevel? = nil
    ) {
        self.resendPolicy = resendPolicy
        self.roots = roots
        self.negotiatedResultTypes = negotiatedResultTypes
        self.logLevel = logLevel
    }
}

/// The MCP servers a host connects, and what the harness keeps about each: the era it was found to speak, its counters
/// and the operator's options. Every conversation shares the connections; ``toolProvider(principal:spiller:)`` offers
/// their tools.
///
/// ``connect(configFileURL:)`` starts the servers of an MCP configuration file. A host that makes its own `MCPManager`
/// passes it to ``init(manager:options:eraVerdicts:counters:logger:)`` instead. Its servers can then ask people for
/// input only if the host declared that on its clients before connecting them.
public actor MCPServerConnections {
    public private(set) var manager: MCPManager
    public nonisolated let counters: MCPServerCounters

    private let options: [String: MCPServerOptions]
    private let eraVerdicts: (any MCPEraVerdictStoring)?
    private let logger: Logger?
    private let connectionTimeout: TimeInterval
    private let oauthHandler: MCPOAuthHandler?
    private var defaultCallTimeout: TimeInterval = 300
    private var configured: [String: ConfiguredServer] = [:]
    /// The client last seen for each server. A server stays here when its connection is lost, so its tools don't come
    /// and go with it.
    private var clients: [String: MCPClient] = [:]
    private var declaredElicitation: Set<String> = []
    private var providers: [String: MCPHarnessToolProvider] = [:]

    private struct ConfiguredServer {
        var verdictKey: String
        /// The era to expect when nothing is remembered.
        var expectedEra: MCPProtocolEra
        var isPinned: Bool
    }

    /// - Parameters:
    ///   - options: By server name.
    ///   - eraVerdicts: Where the era found for each server is kept between runs.
    public init(
        connectionTimeout: TimeInterval = 30,
        options: [String: MCPServerOptions] = [:],
        eraVerdicts: any MCPEraVerdictStoring = FileMCPEraVerdictStore(),
        oauthHandler: MCPOAuthHandler? = nil,
        logger: Logger? = nil
    ) {
        self.init(
            manager: MCPManager(connectionTimeout: connectionTimeout, logger: logger), connectionTimeout: connectionTimeout,
            options: options, eraVerdicts: eraVerdicts, oauthHandler: oauthHandler, logger: logger
        )
    }

    /// Takes up the servers of a manager the host connects itself.
    public init(manager: MCPManager, options: [String: MCPServerOptions] = [:], logger: Logger? = nil) {
        self.init(
            manager: manager, connectionTimeout: 30, options: options, eraVerdicts: nil, oauthHandler: nil, logger: logger
        )
    }

    private init(
        manager: MCPManager, connectionTimeout: TimeInterval, options: [String: MCPServerOptions],
        eraVerdicts: (any MCPEraVerdictStoring)?, oauthHandler: MCPOAuthHandler?, logger: Logger?
    ) {
        self.manager = manager
        self.connectionTimeout = connectionTimeout
        self.options = options
        self.eraVerdicts = eraVerdicts
        self.oauthHandler = oauthHandler
        self.logger = logger
        counters = MCPServerCounters(logger: logger)
    }

    /// Connects the servers of an MCP configuration file, in place of any connected before. A server that can't be
    /// reached is left out; see `MCPManager.connectionFailures`.
    /// - Throws: When the file can't be read.
    public func connect(configFileURL: URL) async throws {
        let config = try MCPConfigHelper.parseMCPConfig(fileURL: configFileURL)
        await manager.shutdown()
        clients = [:]
        declaredElicitation = []
        configured = Self.servers(in: config)
        let manager = MCPManager(
            connectionTimeout: connectionTimeout,
            logger: logger,
            oauthHandler: oauthHandler,
            configureClient: { [weak self] in await self?.prepare($0) },
            rememberedEra: { [weak self] in await self?.rememberedEra(of: $0) }
        )
        self.manager = manager
        try await manager.initialize(configFileURL: configFileURL)
        await takeUpClients()
        for (server, failure) in await manager.connectionFailures where failure.detection?.contradictsRemembered == true {
            await forgetEra(of: server)
        }
        // What a client may be asked is settled when it connects, so a server that turned out to speak the modern era
        // is connected once more to learn that it can ask people. Its era is remembered from here on.
        for (server, client) in clients where !declaredElicitation.contains(server) {
            guard await client.connectionInfo?.era == .modern else { continue }
            _ = await manager.reconnectClient(named: server)
        }
        await takeUpClients()
    }

    /// The limit for a call to a server whose configuration sets none.
    func setDefaultCallTimeout(_ timeout: TimeInterval) {
        defaultCallTimeout = timeout
    }

    /// The provider that offers these servers' tools to one principal, the same one every time. `spiller` is used when
    /// the provider is first made.
    public func toolProvider(
        principal: String? = nil, spiller: MCPHarnessToolProvider.SpillerSource? = nil
    ) -> MCPHarnessToolProvider {
        if let provider = providers[principal ?? ""] { return provider }
        let provider = MCPHarnessToolProvider(
            serverSource: { [weak self] in await self?.bindings() ?? [] }, spiller: spiller, principal: principal,
            counters: counters
        )
        providers[principal ?? ""] = provider
        return provider
    }

    public func shutdown() async {
        await manager.shutdown()
        clients = [:]
    }

    // MARK: - Servers

    private func bindings() async -> [MCPServerBinding] {
        await takeUpClients()
        // By name, since the manager's order depends on which server answered first.
        return clients.keys.sorted().map { server in
            let options = options[server] ?? MCPServerOptions()
            return MCPServerBinding(
                session: SwiftAgentKitMCPServerSession(serverName: server, manager: manager, defaultTimeout: defaultCallTimeout),
                resendPolicy: options.resendPolicy,
                roots: options.roots,
                negotiatedResultTypes: options.negotiatedResultTypes
            )
        }
    }

    /// Notices clients that are new since the last time, at startup and after a reconnect, whoever asked for it.
    private func takeUpClients() async {
        guard await manager.state == .initialized else {
            clients = [:]
            return
        }
        for client in await manager.clients {
            let server = await client.name
            guard clients[server] !== client else { continue }
            let isReconnect = clients[server] != nil
            clients[server] = client
            await client.onListChanged([.tools]) { [weak self] _ in await self?.listChanged(server) }
            if let info = await client.connectionInfo {
                await counters.recordConnection(server: server, info: info)
                await rememberEra(info, of: server)
            }
            if let level = options[server]?.logLevel {
                let logger = logger
                // A legacy server has to confirm the level, which nothing here waits for.
                Task {
                    try? await client.setServerLogging(level: level) { message in
                        logger?.log(level: message.level.loggerLevel, "[MCP] \(server) logged: \(message.data.jsonString)")
                    }
                }
            }
            if isReconnect { await listChanged(server) }
        }
    }

    private func listChanged(_ server: String) async {
        for provider in providers.values { await provider.listChanged(server: server) }
    }

    // MARK: - Connecting

    /// Declares what a server may ask for, before its client connects. Only a modern server may ask people: its call
    /// ends while they answer, where a legacy server's would have to stay open for as long as that takes.
    private func prepare(_ client: MCPClient) async {
        let server = await client.name
        var kinds: Set<MCPInputRequest.Kind> = []
        let roots = options[server]?.roots ?? []
        if !roots.isEmpty { kinds.insert(.roots) }
        let era = await rememberedEra(of: server) ?? configured[server]?.expectedEra
        if era == .modern {
            kinds.formUnion([.formElicitation, .urlElicitation])
            declaredElicitation.insert(server)
        } else {
            declaredElicitation.remove(server)
        }
        guard !kinds.isEmpty else { return }
        let counters = counters
        await client.setInputRequestHandler(MCPInputRequestHandler(kinds: kinds) { request in
            if case .roots = request { return .roots(roots) }
            await counters.recordRefusedRequest(server: server, kind: "elicitation")
            return .refused(reason: "This client asks people only for servers that speak MCP 2026-07-28 or later.")
        })
    }

    private func rememberedEra(of server: String) async -> MCPProtocolEra? {
        guard let server = configured[server], !server.isPinned else { return nil }
        return await eraVerdicts?.verdict(forConfigKey: server.verdictKey)?.era
    }

    private func rememberEra(_ info: MCPServerConnectionInfo, of server: String) async {
        guard let server = configured[server], !server.isPinned else { return }
        let stored = await eraVerdicts?.verdict(forConfigKey: server.verdictKey)
        guard stored?.era != info.era || stored?.version != info.protocolVersion else { return }
        await eraVerdicts?.record(
            MCPStoredEraVerdict(era: info.era, version: info.protocolVersion, recordedAt: Date()),
            forConfigKey: server.verdictKey
        )
    }

    private func forgetEra(of server: String) async {
        guard let server = configured[server] else { return }
        await eraVerdicts?.forget(configKey: server.verdictKey)
    }

    private static func servers(in config: MCPConfig) -> [String: ConfiguredServer] {
        var servers: [String: ConfiguredServer] = [:]
        for server in config.serverBootCalls {
            servers[server.name] = ConfiguredServer(
                verdictKey: MCPServerConfigKey.stdio(
                    command: server.command, arguments: server.arguments,
                    environmentNames: fieldNames(server.environment) + fieldNames(config.globalEnvironment)
                ),
                expectedEra: server.protocolPin == .modern ? .modern : .legacy,
                isPinned: server.protocolPin != .auto
            )
        }
        for server in config.remoteServers {
            servers[server.name] = ConfiguredServer(
                verdictKey: MCPServerConfigKey.remote(
                    url: server.url, headerNames: [server.authType ?? ""] + fieldNames(server.authConfig)
                ),
                expectedEra: server.protocolPin == .legacy ? .legacy : .modern,
                isPinned: server.protocolPin != .auto
            )
        }
        return servers
    }

    private static func fieldNames(_ json: JSON?) -> [String] {
        guard case .object(let fields)? = json else { return [] }
        return Array(fields.keys)
    }
}

private extension MCPServerLogLevel {
    var loggerLevel: Logger.Level {
        switch self {
        case .debug: .debug
        case .info: .info
        case .notice: .notice
        case .warning: .warning
        case .error: .error
        case .critical, .alert, .emergency: .critical
        }
    }
}
