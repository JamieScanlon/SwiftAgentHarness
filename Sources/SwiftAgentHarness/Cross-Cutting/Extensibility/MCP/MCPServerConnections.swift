import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitMCP

/// The server refused a call because it no longer knew the connection, which has been replaced since.
struct MCPConnectionReplacedError: Error {
    var refusal: any Error
}

/// One MCP server as SwiftAgentKit's manager connects it. The client is looked up by name for every request, so a
/// reconnect, which replaces it, needs nothing here.
public struct SwiftAgentKitMCPServerSession: MCPServerSession {
    /// Connects the server again in place of `client`, or of none, and throws when it can't be reached.
    typealias Reconnect = @Sendable (_ client: MCPClient?) async throws -> Void

    public let serverName: String
    private let manager: MCPManager
    private let defaultTimeout: TimeInterval
    private let reconnect: Reconnect?

    /// `defaultTimeout` is for a server whose configuration sets no limit for calls.
    public init(serverName: String, manager: MCPManager, defaultTimeout: TimeInterval = 300) {
        self.init(serverName: serverName, manager: manager, defaultTimeout: defaultTimeout, reconnect: nil)
    }

    init(serverName: String, manager: MCPManager, defaultTimeout: TimeInterval, reconnect: Reconnect?) {
        self.serverName = serverName
        self.manager = manager
        self.defaultTimeout = defaultTimeout
        self.reconnect = reconnect
    }

    public func listTools(cursor: String?) async throws -> MCPListPage<MCPToolDescriptor> {
        try await client().listTools(cursor: cursor)
    }

    public func callToolRaw(
        name: String,
        arguments: JSONValue,
        inputResponses: [String: JSONValue]?,
        requestState: String?
    ) async throws -> MCPCallToolOutcome {
        // Nothing has been sent yet, so a lost connection can be replaced without repeating anything.
        if let reconnect {
            let current = try? await client()
            if await current?.state != .connected { try await reconnect(current) }
        }
        let client = try await client()
        let limits = [await client.toolCallTimeout, await manager.toolCallTimeout]
        let timeout = limits.compactMap { $0 }.first { $0 > 0 } ?? defaultTimeout
        do {
            return try await client.callToolRaw(
                name: name, arguments: arguments, inputResponses: inputResponses, requestState: requestState,
                timeout: .seconds(timeout)
            )
        } catch let refusal {
            guard let reconnect, await isForgotten(client, after: refusal) else { throw refusal }
            do { try await reconnect(client) } catch { throw refusal }
            throw MCPConnectionReplacedError(refusal: refusal)
        }
    }

    private func client() async throws -> MCPClient {
        for client in await manager.clients where await client.name == serverName { return client }
        throw MCPClient.MCPClientError.notConnected
    }

    /// Whether the server lost a legacy connection's session, as by a restart, which the client doesn't notice: after
    /// a call, such a server refuses a plain read as well.
    private func isForgotten(_ client: MCPClient, after refusal: any Error) async -> Bool {
        guard Self.isRefusal(refusal), await client.connectionInfo?.era == .legacy else { return false }
        do {
            _ = try await client.listTools(timeout: .seconds(5))
            return false
        } catch {
            return Self.isRefusal(error)
        }
    }

    /// Whether the server answered and said no, as opposed to being slow, down or overloaded: then the connection may
    /// still be good, and replacing it would cut off other calls.
    private static func isRefusal(_ error: any Error) -> Bool {
        switch error {
        case is MCPCallError, is MCPClient.MCPClientError, is ToolCallTimeoutError, is MCPRequestTimeoutError, is CancellationError:
            return false
        case RemoteTransport.RemoteTransportError.serverError(let status, _):
            return (400..<500).contains(status) && ![401, 403, 429].contains(status)
        default:
            return !(error is RemoteTransport.RemoteTransportError)
        }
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
/// A server whose connection is gone is connected again when one of its tools is called, before the call is sent. One
/// that couldn't be reached at startup is tried again in the background while its tools are asked for. Failed attempts
/// are spaced out, and a server that needs a person to sign in is left alone until somebody connects it.
///
/// ``connect(configFileURL:)`` starts the servers of an MCP configuration file. A host that makes its own `MCPManager`
/// passes it to ``init(manager:options:eraVerdicts:counters:logger:)`` instead. Its servers can then ask people for
/// input only if the host declared that on its clients before connecting them.
public actor MCPServerConnections {
    /// Whether the running task belongs to a reconnect that nobody asked for. A host's `MCPOAuthHandler` can check it
    /// before it opens a browser; without one, no browser opens then.
    @TaskLocal public static var isReconnectingOnItsOwn = false

    public private(set) var manager: MCPManager
    public nonisolated let counters: MCPServerCounters

    private let options: [String: MCPServerOptions]
    private let eraVerdicts: (any MCPEraVerdictStoring)?
    private let logger: Logger?
    private let connectionTimeout: TimeInterval
    private let oauthHandler: MCPOAuthHandler?
    private let makeDefaultOAuthHandler: @Sendable () -> MCPOAuthHandler
    private let backoff: MCPRetryBackoff
    private var failedReconnects: [String: FailedReconnects] = [:]
    private var backgroundReconnects: Set<String> = []
    private var defaultCallTimeout: TimeInterval = 300
    private var configured: [String: ConfiguredServer] = [:]
    /// The client last seen for each server. A server stays here when its connection is lost, so its tools don't come
    /// and go with it.
    private var clients: [String: MCPClient] = [:]
    private var providers: [String: MCPHarnessToolProvider] = [:]

    private struct FailedReconnects {
        var count: Int
        var last: ContinuousClock.Instant
    }

    private struct ConfiguredServer {
        var verdictKey: String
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

    init(
        manager: MCPManager, connectionTimeout: TimeInterval, options: [String: MCPServerOptions],
        eraVerdicts: (any MCPEraVerdictStoring)?, oauthHandler: MCPOAuthHandler?, logger: Logger?,
        backoff: MCPRetryBackoff = MCPRetryBackoff(),
        makeDefaultOAuthHandler: @escaping @Sendable () -> MCPOAuthHandler = { MCPInteractiveSignIn().makeHandler() }
    ) {
        self.backoff = backoff
        self.makeDefaultOAuthHandler = makeDefaultOAuthHandler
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
        failedReconnects = [:]
        configured = Self.servers(in: config)
        let manager = MCPManager(
            connectionTimeout: connectionTimeout,
            logger: logger,
            oauthHandler: oauthHandler ?? makeDefaultOAuthHandler(),
            configureClient: { [weak self] in await self?.prepare($0) },
            rememberedEra: { [weak self] in await self?.rememberedEra(of: $0) }
        )
        self.manager = manager
        try await manager.initialize(configFileURL: configFileURL)
        await takeUpClients()
        for (server, failure) in await manager.connectionFailures where failure.detection?.contradictsRemembered == true {
            await forgetEra(of: server)
        }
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
        if await manager.state == .initialized {
            for server in configured.keys where clients[server] == nil { reconnectInBackground(server) }
        }
        // By name, since the manager's order depends on which server answered first.
        return clients.keys.sorted().map { server in
            let options = options[server] ?? MCPServerOptions()
            return MCPServerBinding(
                session: SwiftAgentKitMCPServerSession(
                    serverName: server, manager: manager, defaultTimeout: defaultCallTimeout,
                    reconnect: { [weak self] in try await self?.reconnect(server, replacing: $0) }
                ),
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
            await client.onSubscriptionReopen { [weak self] _ in await self?.subscriptionReopened(server) }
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

    /// A change announced while the subscription was down never arrived, so the list is read again.
    private func subscriptionReopened(_ server: String) async {
        await counters.recordSubscriptionReopened(server: server)
        await listChanged(server)
    }

    // MARK: - Reconnecting

    /// Connects a lost server again in place of `client`, unless that has been done already or it is too soon after an
    /// attempt that failed. Attempts at the same time share one connection.
    private func reconnect(_ server: String, replacing client: MCPClient?) async throws {
        let manager = manager
        guard await manager.state == .initialized else { throw MCPClient.MCPClientError.notConnected }
        for current in await manager.clients where await current.name == server {
            if current !== client, await current.state == .connected { return }
        }
        if let failure = await manager.connectionFailures[server], Self.needsSignIn(failure) {
            throw Self.signInNeeded
        }
        let failures = failedReconnects[server]
        if let failures, failures.last.duration(to: .now) < backoff.delay(afterFailures: failures.count) {
            throw MCPClient.MCPClientError.notConnected
        }
        let isConnected = await Self.$isReconnectingOnItsOwn.withValue(true) { await manager.reconnectClient(named: server) }
        try Task.checkCancellation()
        guard manager === self.manager else { throw MCPClient.MCPClientError.notConnected }
        guard isConnected else {
            // Calls that shared the attempt count it once.
            failedReconnects[server] = FailedReconnects(count: (failures?.count ?? 0) + 1, last: .now)
            let needsSignIn = await manager.connectionFailures[server].map(Self.needsSignIn) ?? false
            throw needsSignIn ? Self.signInNeeded : MCPClient.MCPClientError.notConnected
        }
        failedReconnects[server] = nil
        await takeUpClients()
    }

    /// For a server that never connected: it has no tools to call, so nothing else would ask for it, and the tool list
    /// doesn't wait for it.
    private func reconnectInBackground(_ server: String) {
        guard backgroundReconnects.insert(server).inserted else { return }
        Task {
            try? await reconnect(server, replacing: nil)
            backgroundReconnects.remove(server)
        }
    }

    private static var signInNeeded: MCPClient.MCPClientError {
        .connectionFailed(MCPSignInNeededError().localizedDescription)
    }

    private static func needsSignIn(_ failure: MCPManager.ConnectionFailure) -> Bool {
        if [401, 403].contains(failure.httpStatus) { return true }
        if case .authenticationFailed? = failure.error as? RemoteTransport.RemoteTransportError { return true }
        return failure.error is MCPSignInNeededError || failure.error is OAuthError || failure.error is OAuthManualFlowRequired
    }

    // MARK: - Connecting

    /// Declares what a server may ask for, before its client connects. Only a modern server may ask people: its call
    /// ends while they answer, where a legacy server's would have to stay open for as long as that takes.
    private func prepare(_ client: MCPClient) async {
        let server = await client.name
        let roots = options[server]?.roots ?? []
        let kinds: Set<MCPInputRequest.Kind> = roots.isEmpty ? [] : [.roots]
        let handler = MCPInputRequestHandler(
            legacyKinds: kinds, modernKinds: kinds.union([.formElicitation, .urlElicitation])
        ) { request in
            guard case .roots = request else { return .refused(reason: "This client doesn't answer this request.") }
            return .roots(roots)
        }
        await client.setInputRequestHandler(handler)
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
                isPinned: server.protocolPin != .auto
            )
        }
        for server in config.remoteServers {
            servers[server.name] = ConfiguredServer(
                verdictKey: MCPServerConfigKey.remote(
                    url: server.url, headerNames: [server.authType ?? ""] + fieldNames(server.authConfig)
                ),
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
