import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization

/// Opens upstream connections. The destination is resolved here and every address is checked against the SSRF deny
/// ranges at connect time, so an allowed name that rebinds to an internal address is refused.
struct EgressUpstreamConnector: Sendable {
    var resolve: @Sendable (_ host: String, _ port: Int) async throws -> [SocketAddress]
    var isDeniedAddress: @Sendable (_ ipAddress: String) -> Bool
    var tlsConfiguration: TLSConfiguration
    var connectTimeout: TimeAmount

    static let internalAddress = EgressRefusal(status: 403, message: "The destination resolves only to internal addresses, which the egress proxy never reaches.")
    static let unreachable = EgressRefusal(status: 502, message: "The egress proxy couldn't reach the destination.")
    static let ipLiteralTLS = EgressRefusal(status: 403, message: "HTTPS through the egress proxy needs a hostname, not an IP address.")

    static var standard: EgressUpstreamConnector {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.applicationProtocols = ["http/1.1"]
        tls.certificateVerification = .fullVerification
        return EgressUpstreamConnector(resolve: systemResolve, isDeniedAddress: EgressAddressPolicy.isDenied, tlsConfiguration: tls, connectTimeout: .seconds(15))
    }

    /// - Parameter allowLoopbackLiteral: plain HTTP to a literal loopback address, for local dev servers; never used
    ///   with a substitution.
    func connect(host: String, port: Int, tls: Bool, allowLoopbackLiteral: Bool = false, group: any EventLoopGroup) async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        let isLiteral = Self.isIPLiteral(host)
        if tls && isLiteral { throw Self.ipLiteralTLS }
        let addresses: [SocketAddress]
        do { addresses = try await resolve(host, port) } catch { throw Self.unreachable }
        let allowed = addresses.filter { address in
            guard let ip = address.ipAddress else { return false }
            if allowLoopbackLiteral && isLiteral && EgressAddressPolicy.isLoopbackLiteral(host) { return true }
            return !isDeniedAddress(ip)
        }
        guard let target = allowed.first else { throw addresses.isEmpty ? Self.unreachable : Self.internalAddress }
        let context: NIOSSLContext?
        do { context = tls ? try NIOSSLContext(configuration: tlsConfiguration) : nil } catch { throw Self.unreachable }
        do {
            return try await ClientBootstrap(group: group)
                .connectTimeout(connectTimeout)
                .connect(to: target) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        if let context {
                            try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: context, serverHostname: host))
                        }
                        return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                    }
                }
        } catch {
            throw Self.unreachable
        }
    }

    static func isIPLiteral(_ host: String) -> Bool {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, bare, &v4) == 1 || inet_pton(AF_INET6, bare, &v6) == 1
    }

    @Sendable static func systemResolve(host: String, port: Int) async throws -> [SocketAddress] {
        try await NIOThreadPool.singleton.runIfActive {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            hints.ai_family = AF_UNSPEC
            var result: UnsafeMutablePointer<addrinfo>?
            let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard getaddrinfo(bare, String(port), &hints, &result) == 0, let first = result else { throw EgressUpstreamConnector.unreachable }
            defer { freeaddrinfo(first) }
            var addresses: [SocketAddress] = []
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let info = cursor {
                if let raw = info.pointee.ai_addr {
                    switch Int32(raw.pointee.sa_family) {
                    case AF_INET:
                        addresses.append(raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { SocketAddress($0.pointee, host: host) })
                    case AF_INET6:
                        addresses.append(raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { SocketAddress($0.pointee, host: host) })
                    default: break
                    }
                }
                cursor = info.pointee.ai_next
            }
            return addresses
        }
    }
}

/// What status and doctor output show about the proxy.
public struct EgressProxyHealth: Sendable, Equatable {
    public var listening: Bool
    public var port: Int?
    public var caExpiresAt: Date?
    /// Set once an interception worker failed; protected egress stays closed until restart.
    public var interceptionFailure: String?

    public func caExpiresSoon(now: Date = Date(), within: TimeInterval = 3 * 24 * 3600) -> Bool {
        caExpiresAt.map { $0.timeIntervalSince(now) < within } ?? false
    }
}

/// The local egress proxy: authenticates each process's grant, applies traffic policy, intercepts TLS for bound and
/// allowed hosts, substitutes placeholders, and forwards over HTTPS without following redirects.
final class EgressProxyServer: Sendable {
    struct Configuration: Sendable {
        var traffic: EgressTrafficPolicy
        /// Loopback for local children; a container bridge address otherwise. Never `0.0.0.0`.
        var bindHost: String = "127.0.0.1"
        var maximumBufferedBodyBytes: Int = 100 * 1024 * 1024
        var uploadDeadline: Duration = .seconds(300)
        var memoryBudgetBytes: Int = 512 * 1024 * 1024
    }

    let grants: EgressGrantTable
    let authority: EgressCertificateAuthority
    let configuration: Configuration
    private let path: EgressRequestPath
    private let connector: EgressUpstreamConnector
    private let budget: EgressMemoryBudget
    private let audit: @Sendable (EgressAuditRecord) -> Void
    private let logger: Logger?
    private let group: any EventLoopGroup
    private let state = Mutex<State>(State())

    private struct State {
        var serverChannel: (any Channel)?
        var acceptTask: Task<Void, Never>?
        var port: Int?
        var interceptionFailure: String?
        var connections: [UUID: [ObjectIdentifier: any Channel]] = [:]
        var revokeHooked: Set<UUID> = []
    }

    init(
        grants: EgressGrantTable,
        authority: EgressCertificateAuthority,
        configuration: Configuration,
        connector: EgressUpstreamConnector = .standard,
        resolve: @escaping @Sendable (EgressGrant, EgressGrant.Entry) async throws -> SecretBytes,
        register: @escaping @Sendable (SecretBytes, String, SecretOwnerScope) async -> Void,
        audit: @escaping @Sendable (EgressAuditRecord) -> Void = { _ in },
        logger: Logger? = nil,
        group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) {
        self.grants = grants
        self.authority = authority
        self.configuration = configuration
        self.connector = connector
        self.audit = audit
        self.logger = logger
        self.group = group
        self.budget = EgressMemoryBudget(limit: configuration.memoryBudgetBytes)
        self.path = EgressRequestPath(
            grants: grants,
            traffic: configuration.traffic,
            maximumBufferedBodyBytes: configuration.maximumBufferedBodyBytes,
            resolve: resolve,
            register: register
        )
    }

    var health: EgressProxyHealth {
        state.withLock { EgressProxyHealth(listening: $0.serverChannel != nil, port: $0.port, caExpiresAt: authority.expiresAt, interceptionFailure: $0.interceptionFailure) }
    }

    /// `http://grant:<password>@host:port` for a grant's child environment.
    func proxyURL(for grant: EgressGrant) -> String? {
        guard let port = state.withLock({ $0.port }) else { return nil }
        return "http://grant:\(grant.proxyPassword)@\(configuration.bindHost):\(port)"
    }

    @discardableResult
    func start() async throws -> Int {
        if let port = state.withLock({ $0.port }) { return port }
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .bind(host: configuration.bindHost, port: 0) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        let port = server.channel.localAddress?.port ?? 0
        let task = Task<Void, Never> { [self] in
            _ = try? await server.executeThenClose { inbound in
                await withDiscardingTaskGroup { group in
                    do {
                        for try await connection in inbound {
                            group.addTask { await self.serve(connection) }
                        }
                    } catch {}
                }
            }
        }
        state.withLock {
            $0.serverChannel = server.channel
            $0.acceptTask = task
            $0.port = port
        }
        return port
    }

    /// Revokes every grant (closing their connections), stops listening, and removes the CA files.
    func stop() async {
        await grants.revokeAll()
        let (channel, task) = state.withLock { state -> ((any Channel)?, Task<Void, Never>?) in
            defer {
                state.serverChannel = nil
                state.acceptTask = nil
                state.port = nil
            }
            return (state.serverChannel, state.acceptTask)
        }
        try? await channel?.close()
        task?.cancel()
        let open = state.withLock { state -> [any Channel] in
            defer { state.connections = [:] }
            return state.connections.values.flatMap(\.values)
        }
        for channel in open { try? await channel.close() }
        authority.remove()
    }

    // MARK: Connections

    private func serve(_ connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>) async {
        let channel = connection.channel
        var trackedGrant: UUID?
        defer { if let trackedGrant { untrack(channel, grant: trackedGrant) } }
        try? await connection.executeThenClose { inbound, outbound in
            let reader = EgressByteReader(inbound.makeAsyncIterator())
            guard let headData = try await reader.readHead(), let head = EgressRequestHead.parse(headData) else {
                try await outbound.write(Self.buffer(EgressHTTPWire.refusal(EgressRefusal(status: 400, message: "Malformed request."))))
                return
            }
            if head.method.uppercased() == "CONNECT" {
                guard let (host, port) = Self.authority(head.target, defaultPort: 443) else {
                    try await outbound.write(Self.buffer(EgressHTTPWire.refusal(EgressRefusal(status: 400, message: "CONNECT needs host:port."))))
                    return
                }
                let admitted: EgressRequestPath.Admitted
                do {
                    admitted = try await path.admit(proxyAuthorization: head.header("Proxy-Authorization"), host: host, scheme: "https")
                } catch let refusal as EgressRefusal {
                    self.record(nil, host: host, substituted: [], outcome: "refused \(refusal.status)", bytes: 0)
                    try await outbound.write(Self.buffer(EgressHTTPWire.refusal(refusal)))
                    return
                }
                trackedGrant = admitted.grant.id
                await track(channel, grant: admitted.grant.id)
                if admitted.bypass {
                    try await blindTunnel(reader: reader, outbound: outbound, admitted: admitted, port: port)
                } else {
                    try await intercept(connection: connection, reader: reader, outbound: outbound, admitted: admitted, port: port)
                }
            } else {
                guard let url = URLComponents(string: head.target), url.scheme?.lowercased() == "http", let host = url.host else {
                    try await outbound.write(Self.buffer(EgressHTTPWire.refusal(EgressRefusal(status: 400, message: "Send HTTPS through CONNECT; plain requests need an absolute http:// URL."))))
                    return
                }
                let admitted: EgressRequestPath.Admitted
                do {
                    admitted = try await path.admit(proxyAuthorization: head.header("Proxy-Authorization"), host: host, scheme: "http")
                    guard EgressAddressPolicy.isLoopbackLiteral(admitted.host) else {
                        throw EgressRefusal(status: 403, message: "Plain HTTP through the egress proxy only reaches a literal loopback address. Use https for \(admitted.host).")
                    }
                } catch let refusal as EgressRefusal {
                    self.record(nil, host: host, substituted: [], outcome: "refused \(refusal.status)", bytes: 0)
                    try await outbound.write(Self.buffer(EgressHTTPWire.refusal(refusal)))
                    return
                }
                trackedGrant = admitted.grant.id
                await track(channel, grant: admitted.grant.id)
                try await exchange(head: head, reader: reader, outbound: outbound, admitted: admitted, scheme: "http", port: url.port ?? 80, tunneled: false, clientChannel: channel)
            }
        }
    }

    private func blindTunnel(
        reader: EgressByteReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
        admitted: EgressRequestPath.Admitted,
        port: Int
    ) async throws {
        let upstream: NIOAsyncChannel<ByteBuffer, ByteBuffer>
        do {
            upstream = try await connector.connect(host: admitted.host, port: port, tls: false, group: group)
        } catch let refusal as EgressRefusal {
            record(admitted.grant, host: admitted.host, substituted: [], outcome: "refused \(refusal.status)", bytes: 0)
            try await outbound.write(Self.buffer(EgressHTTPWire.refusal(refusal)))
            return
        }
        await track(upstream.channel, grant: admitted.grant.id)
        defer { untrack(upstream.channel, grant: admitted.grant.id) }
        try await outbound.write(Self.buffer(EgressHTTPWire.response(status: 200, reason: "Connection Established", close: false)))
        record(admitted.grant, host: admitted.host, substituted: [], outcome: "tunnel", bytes: 0)
        try await upstream.executeThenClose { upstreamInbound, upstreamOutbound in
            try await Self.pipe(clientReader: reader, clientOutbound: outbound, upstreamReader: EgressByteReader(upstreamInbound.makeAsyncIterator()), upstreamOutbound: upstreamOutbound)
        }
    }

    private func intercept(
        connection: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
        reader: EgressByteReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
        admitted: EgressRequestPath.Admitted,
        port: Int
    ) async throws {
        if let failure = state.withLock({ $0.interceptionFailure }) {
            try await outbound.write(Self.buffer(EgressHTTPWire.refusal(EgressRefusal(status: 503, message: "Protected egress is closed until the harness restarts: \(failure)"))))
            return
        }
        guard await !reader.hasBuffered else { return }
        let context: NIOSSLContext
        do {
            context = try authority.serverContext(for: admitted.host)
        } catch {
            state.withLock { $0.interceptionFailure = "certificate preparation failed for \(admitted.host)" }
            logger?.error("Egress proxy certificate preparation failed; protected egress closed until restart")
            try await outbound.write(Self.buffer(EgressHTTPWire.refusal(EgressRefusal(status: 503, message: "Protected egress is closed until the harness restarts: certificate preparation failed."))))
            return
        }
        let channel = connection.channel
        let established = Self.buffer(EgressHTTPWire.response(status: 200, reason: "Connection Established", close: false))
        // The acknowledgement must leave before the TLS handler is in place, and the handler must be in place before
        // the client's hello is read; doing both in one event-loop turn guarantees the order.
        try await channel.eventLoop.submit {
            channel.writeAndFlush(established, promise: nil)
            try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context), position: .first)
        }.get()
        guard let headData = try await reader.readHead(), let head = EgressRequestHead.parse(headData) else { return }
        try await exchange(head: head, reader: reader, outbound: outbound, admitted: admitted, scheme: "https", port: port, tunneled: true, clientChannel: channel)
    }

    /// One request and its response. The client connection ends with the exchange (or becomes a pipe after `101`).
    private func exchange(
        head: EgressRequestHead,
        reader: EgressByteReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>,
        outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
        admitted: EgressRequestPath.Admitted,
        scheme: String,
        port: Int,
        tunneled: Bool,
        clientChannel: any Channel
    ) async throws {
        func refuse(_ refusal: EgressRefusal, names: [String] = []) async throws {
            record(admitted.grant, host: admitted.host, substituted: names, outcome: "refused \(refusal.status)", bytes: 0)
            try await outbound.write(Self.buffer(EgressHTTPWire.refusal(refusal)))
        }
        guard let framing = head.framing else {
            try await refuse(EgressRefusal(status: 400, message: "The request's framing headers are invalid or conflict."))
            return
        }
        let request = EgressRequest(
            method: head.method,
            scheme: scheme,
            host: admitted.host,
            port: port,
            target: head.target,
            headers: head.headers.map { ($0.name, $0.value) },
            framing: framing
        )
        var rewritten: EgressRequest
        var names: [String]
        do {
            (rewritten, names) = try await path.substituteHead(request, admitted: admitted, tunnelHost: tunneled ? admitted.host : nil)
        } catch let refusal as EgressRefusal {
            try await refuse(refusal)
            return
        }
        rewritten.target = Self.originForm(rewritten.target)

        let maximum = configuration.maximumBufferedBodyBytes
        var bufferedBody: Data?
        var reserved = 0
        defer { if reserved > 0 { let budget = self.budget; let amount = reserved; Task { await budget.release(amount) } } }
        switch framing {
        case .none:
            break
        case .fixed(let length) where length <= maximum:
            guard await budget.reserve(length) else { try await refuse(.overBudget); return }
            reserved = length
            // A slow upload holds budget; past the deadline the connection is closed, which ends the read.
            let deadline = configuration.uploadDeadline
            let timer = Task { [clientChannel] in
                try await Task.sleep(for: deadline)
                try? await clientChannel.close()
            }
            let body = try await reader.read(exactly: length)
            timer.cancel()
            do {
                let (substituted, bodyNames) = try await path.substituteBufferedBody(body, request: rewritten, admitted: admitted)
                for name in bodyNames where !names.contains(name) { names.append(name) }
                bufferedBody = substituted
                if !bodyNames.isEmpty { rewritten = EgressRequestPath.reframed(rewritten, bodyLength: substituted.count) }
            } catch let refusal as EgressRefusal {
                try await refuse(refusal, names: names)
                return
            }
        case .fixed:
            if rewritten.contentEncoding != "identity" && admitted.grant.boundHosts.contains(admitted.host) {
                try await refuse(.bodyTooLarge(limit: maximum), names: names)
                return
            }
        case .chunked where rewritten.contentEncoding != "identity":
            var collected = Data()
            do {
                while let chunk = try await reader.readChunk() {
                    collected.append(chunk)
                    guard collected.count <= maximum else { throw EgressRefusal.bodyTooLarge(limit: maximum) }
                }
                guard await budget.reserve(collected.count) else { throw EgressRefusal.overBudget }
                reserved = collected.count
                let (substituted, bodyNames) = try await path.substituteBufferedBody(collected, request: rewritten, admitted: admitted)
                for name in bodyNames where !names.contains(name) { names.append(name) }
                bufferedBody = EgressHTTPWire.chunk(substituted) + EgressHTTPWire.lastChunk
            } catch let refusal as EgressRefusal {
                try await refuse(refusal, names: names)
                return
            }
        case .chunked:
            break
        }

        let upstream: NIOAsyncChannel<ByteBuffer, ByteBuffer>
        do {
            upstream = try await connector.connect(host: admitted.host, port: port, tls: scheme == "https", allowLoopbackLiteral: scheme == "http", group: group)
        } catch let refusal as EgressRefusal {
            try await refuse(refusal, names: names)
            return
        }
        await track(upstream.channel, grant: admitted.grant.id)
        defer { untrack(upstream.channel, grant: admitted.grant.id) }

        try await upstream.executeThenClose { upstreamInbound, upstreamOutbound in
            var sent = 0
            try await upstreamOutbound.write(Self.buffer(EgressHTTPWire.serialize(rewritten)))
            switch framing {
            case .none:
                break
            case .fixed(let length):
                if let bufferedBody {
                    try await upstreamOutbound.write(Self.buffer(bufferedBody))
                    sent = bufferedBody.count
                } else {
                    var scanner = EgressPlaceholderScanner()
                    var remaining = length
                    while remaining > 0, let chunk = try await reader.next() {
                        let piece = chunk.prefix(remaining)
                        remaining -= piece.count
                        for item in scanner.feed(Data(piece)) {
                            guard case .bytes(let bytes) = item else {
                                try await refuse(.bodyTooLarge(limit: maximum), names: names)
                                return
                            }
                            try await upstreamOutbound.write(Self.buffer(bytes))
                            sent += bytes.count
                        }
                    }
                    for item in scanner.finish() {
                        guard case .bytes(let bytes) = item else {
                            try await refuse(.bodyTooLarge(limit: maximum), names: names)
                            return
                        }
                        try await upstreamOutbound.write(Self.buffer(bytes))
                        sent += bytes.count
                    }
                }
            case .chunked:
                if let bufferedBody {
                    try await upstreamOutbound.write(Self.buffer(bufferedBody))
                    sent = bufferedBody.count
                } else {
                    var substituter = EgressBodySubstituter(authorizer: admitted.authorizer)
                    do {
                        while let chunk = try await reader.readChunk() {
                            let out = try await substituter.feed(chunk)
                            try await upstreamOutbound.write(Self.buffer(EgressHTTPWire.chunk(out)))
                            sent += out.count
                        }
                        let tail = try await substituter.finish()
                        try await upstreamOutbound.write(Self.buffer(EgressHTTPWire.chunk(tail) + EgressHTTPWire.lastChunk))
                        sent += tail.count
                        for name in substituter.substituted where !names.contains(name) { names.append(name) }
                    } catch let refusal as EgressRefusal {
                        try await refuse(refusal, names: names)
                        return
                    }
                }
            }

            let upstreamReader = EgressByteReader(upstreamInbound.makeAsyncIterator())
            guard let responseHead = try await upstreamReader.readHead() else {
                try await refuse(EgressUpstreamConnector.unreachable, names: names)
                return
            }
            let (closing, status) = EgressHTTPWire.closingResponseHead(responseHead)
            try await outbound.write(Self.buffer(closing))
            record(admitted.grant, host: admitted.host, substituted: names, outcome: "forwarded \(status)", bytes: sent)
            if status == 101 {
                try await Self.pipe(clientReader: reader, clientOutbound: outbound, upstreamReader: upstreamReader, upstreamOutbound: upstreamOutbound)
            } else {
                while let chunk = try await upstreamReader.next() {
                    try await outbound.write(Self.buffer(chunk))
                }
            }
        }
    }

    // MARK: Revocation

    private func track(_ channel: any Channel, grant: UUID) async {
        let needsHook = state.withLock { state -> Bool in
            state.connections[grant, default: [:]][ObjectIdentifier(channel)] = channel
            return state.revokeHooked.insert(grant).inserted
        }
        guard needsHook else { return }
        await grants.onRevoke(grant) { [weak self] in
            guard let self else { return }
            let open = self.state.withLock { state -> [any Channel] in
                state.revokeHooked.remove(grant)
                return state.connections.removeValue(forKey: grant).map { Array($0.values) } ?? []
            }
            for channel in open { try? await channel.close() }
        }
        if await grants.grant(id: grant)?.revokedAt != nil { try? await channel.close() }
    }

    private func untrack(_ channel: any Channel, grant: UUID) {
        state.withLock { state in
            state.connections[grant]?[ObjectIdentifier(channel)] = nil
        }
    }

    // MARK: Helpers

    private func record(_ grant: EgressGrant?, host: String, substituted: [String], outcome: String, bytes: Int) {
        audit(EgressAuditRecord(grantID: grant?.id, processID: grant?.processID, host: host, substituted: substituted, outcome: outcome, bytes: bytes))
    }

    private static func pipe(
        clientReader: EgressByteReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>,
        clientOutbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
        upstreamReader: EgressByteReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>,
        upstreamOutbound: NIOAsyncChannelOutboundWriter<ByteBuffer>
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let chunk = try await clientReader.next() { try await upstreamOutbound.write(buffer(chunk)) }
            }
            group.addTask {
                while let chunk = try await upstreamReader.next() { try await clientOutbound.write(buffer(chunk)) }
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    static func buffer(_ data: Data) -> ByteBuffer {
        ByteBuffer(bytes: data)
    }

    static func authority(_ target: String, defaultPort: Int) -> (String, Int)? {
        if target.hasPrefix("[") {
            guard let close = target.firstIndex(of: "]") else { return nil }
            let host = String(target[target.index(after: target.startIndex)..<close])
            let rest = target[target.index(after: close)...]
            if rest.isEmpty { return (host, defaultPort) }
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port) else { return nil }
            return (host, port)
        }
        let parts = target.split(separator: ":", omittingEmptySubsequences: false)
        guard let host = parts.first, !host.isEmpty, parts.count <= 2 else { return nil }
        guard parts.count == 2 else { return (String(host), defaultPort) }
        guard let port = Int(parts[1]), (1...65535).contains(port) else { return nil }
        return (String(host), port)
    }

    static func originForm(_ target: String) -> String {
        guard target.contains("://"), let components = URLComponents(string: target) else { return target }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return components.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
    }
}
