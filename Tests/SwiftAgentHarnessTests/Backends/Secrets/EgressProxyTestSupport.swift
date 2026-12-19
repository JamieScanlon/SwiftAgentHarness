import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
@testable import SwiftAgentHarness

/// A TLS (or plain) upstream on loopback that answers each request with what it received, so a test can see exactly
/// what the proxy forwarded.
final class EchoUpstream: Sendable {
    struct Received: Sendable {
        var head: String
        var body: Data
    }

    let port: Int
    let authority: EgressCertificateAuthority?
    private let channel: any Channel
    private let task: Task<Void, Never>
    private let log = ReceivedLog()

    var received: [Received] { log.items }

    final class ReceivedLog: Sendable {
        private let storage = Mutex<[Received]>([])
        var items: [Received] { storage.withLock { $0 } }
        func append(_ item: Received) { storage.withLock { $0.append(item) } }
    }

    /// - Parameter respond: builds the raw response from what arrived; the default echoes it in a 200.
    init(tlsHost: String?, directory: URL, respond: (@Sendable (Received) -> Data)? = nil) async throws {
        let authority = try tlsHost.map { _ in try EgressCertificateAuthority(directory: directory.appendingPathComponent("upstream-ca"), publicRootsPath: nil) }
        let context = try tlsHost.flatMap { try authority?.serverContext(for: $0) }
        self.authority = authority
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0) { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let context { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context)) }
                    return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        port = server.channel.localAddress?.port ?? 0
        channel = server.channel
        let log = self.log
        task = Task {
            _ = try? await server.executeThenClose { inbound in
                await withDiscardingTaskGroup { group in
                    do {
                        for try await connection in inbound {
                            group.addTask {
                                _ = try? await connection.executeThenClose { cin, cout in
                                    let reader = EgressByteReader(cin.makeAsyncIterator())
                                    guard let headData = try await reader.readHead(), let head = EgressRequestHead.parse(headData) else { return }
                                    var body = Data()
                                    switch head.framing {
                                    case .fixed(let length)?: body = try await reader.read(exactly: length)
                                    case .chunked?: while let chunk = try await reader.readChunk() { body.append(chunk) }
                                    default: break
                                    }
                                    let received = Received(head: String(decoding: headData, as: UTF8.self), body: body)
                                    log.append(received)
                                    let response = respond?(received) ?? EchoUpstream.echo(received)
                                    try await cout.write(ByteBuffer(bytes: response))
                                }
                            }
                        }
                    } catch {}
                }
            }
        }
    }

    static func echo(_ received: Received) -> Data {
        let text = received.head + "\n\n" + String(decoding: received.body, as: UTF8.self)
        return Data("HTTP/1.1 200 OK\r\nContent-Length: \(text.utf8.count)\r\n\r\n\(text)".utf8)
    }

    func stop() async {
        try? await channel.close()
        task.cancel()
        authority?.remove()
    }
}

/// A client that speaks to the proxy the way a child process would.
enum ProxyClient {
    struct Response: Sendable {
        var status: Int
        var head: String
        var body: String
    }

    /// CONNECT, then TLS trusting `caPath`, then one request. `connectStatus` is set when the CONNECT itself is refused.
    static func send(
        proxyPort: Int,
        password: String,
        host: String,
        port: Int,
        caPath: String,
        request: Data
    ) async throws -> Response {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: proxyPort) { channel in
                channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
            }
        let auth = Data("grant:\(password)".utf8).base64EncodedString()
        return try await channel.executeThenClose { inbound, outbound in
            let reader = EgressByteReader(inbound.makeAsyncIterator())
            try await outbound.write(ByteBuffer(string: "CONNECT \(host):\(port) HTTP/1.1\r\nHost: \(host):\(port)\r\nProxy-Authorization: Basic \(auth)\r\n\r\n"))
            guard let connectHead = try await reader.readHead() else { throw EgressByteReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>.Failure.truncated }
            let connectText = String(decoding: connectHead, as: UTF8.self)
            let connectStatus = status(of: connectText)
            guard connectStatus == 200 else {
                var body = Data()
                while let chunk = try await reader.next() { body.append(chunk) }
                return Response(status: connectStatus, head: connectText, body: String(decoding: body, as: UTF8.self))
            }
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.trustRoots = .certificates(try NIOSSLCertificate.fromPEMFile(caPath))
            let context = try NIOSSLContext(configuration: tls)
            let raw = channel.channel
            try await raw.eventLoop.submit {
                try raw.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: context, serverHostname: host), position: .first)
            }.get()
            try await outbound.write(ByteBuffer(bytes: request))
            var all = Data()
            while let chunk = try await reader.next() { all.append(chunk) }
            let text = String(decoding: all, as: UTF8.self)
            let parts = text.components(separatedBy: "\r\n\r\n")
            return Response(status: status(of: parts.first ?? ""), head: parts.first ?? "", body: parts.dropFirst().joined(separator: "\r\n\r\n"))
        }
    }

    static func status(of head: String) -> Int {
        head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    }
}
