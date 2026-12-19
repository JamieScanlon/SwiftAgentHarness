#if canImport(Network)
import Foundation
import Network
import SwiftAgentKit
import SwiftAgentKitMCP
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// One message a live server received.
struct LiveMCPRequest: Sendable {
    /// Names in lowercase; empty over stdio.
    var headers: [String: String] = [:]
    var path = ""
    var body: JSONValue

    var method: String { body["method"]?.stringValue ?? "" }
    var params: JSONValue { body["params"] ?? [:] }
    var tool: String? { params["name"]?.stringValue }

    func result(_ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": body["id"] ?? .null, "result": result]
    }

    func error(_ code: Int, _ message: String, data: JSONValue? = nil) -> JSONValue {
        var error: [String: JSONValue] = ["code": .int(code), "message": .string(message)]
        error["data"] = data
        return ["jsonrpc": "2.0", "id": body["id"] ?? .null, "error": .object(error)]
    }

    func text(_ text: String) -> JSONValue {
        result(["resultType": "complete", "content": [["type": "text", "text": .string(text)]]])
    }

    func tools(_ names: [String], next: String? = nil, ttlMs: Int = 600_000) -> JSONValue {
        tools(names.map { ["name": .string($0), "inputSchema": ["type": "object"]] }, next: next, ttlMs: ttlMs)
    }

    func tools(_ tools: [JSONValue], next: String? = nil, ttlMs: Int = 600_000) -> JSONValue {
        var fields: [String: JSONValue] = [
            "resultType": "complete", "tools": .array(tools), "ttlMs": .int(ttlMs), "cacheScope": "public",
        ]
        if let next { fields["nextCursor"] = .string(next) }
        return result(.object(fields))
    }
}

/// An MCP server on localhost over HTTP, answering with what `handler` returns, or as a plain server of its era would.
final class LiveMCPHTTPServer: Sendable {
    enum Reply: Sendable {
        case json(JSONValue, status: Int = 200, headers: [String: String] = [:])
        case status(Int, headers: [String: String] = [:])
        /// Events on a stream, which then ends properly, is cut off, or stays open.
        case stream([JSONValue], end: End = .clean)
        /// A request to the client on the call's stream, and the call's result once the client has answered it.
        case asking(JSONValue, then: JSONValue)
        case never

        enum End: Sendable { case clean, dropped, open }
    }

    typealias Handler = @Sendable (LiveMCPRequest) async -> Reply?

    private let listener: NWListener
    private let received = Mutex<[LiveMCPRequest]>([])
    private let connections = Mutex<[NWConnection]>([])
    private let handler: Mutex<Handler>
    private let isModern: Mutex<Bool>
    let port: UInt16

    var url: String { "http://127.0.0.1:\(port)/mcp" }
    var requests: [LiveMCPRequest] { received.withLock { $0 } }
    var methods: [String] { requests.map(\.method) }
    func count(_ method: String) -> Int { methods.filter { $0 == method }.count }
    func last(_ method: String) -> LiveMCPRequest? { requests.last { $0.method == method } }
    func forgetRequests() { received.withLock { $0 = [] } }

    /// Speaks the other era from now on, as after an upgrade.
    func speak(_ era: MCPProtocolEra) { isModern.withLock { $0 = era == .modern } }
    func handle(_ handler: @escaping Handler) { self.handler.withLock { $0 = handler } }

    init(_ era: MCPProtocolEra, port: UInt16? = nil, _ handler: @escaping Handler = { _ in nil }) async throws {
        self.handler = Mutex(handler)
        isModern = Mutex(era == .modern)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: port.flatMap(NWEndpoint.Port.init) ?? .any)
        self.listener = listener
        self.port = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let result: Result<UInt16, any Error>
                switch state {
                case .ready: result = .success(listener.port!.rawValue)
                case .failed(let error): result = .failure(error)
                default: return
                }
                if resumed.withLock({ was in defer { was = true }; return !was }) { continuation.resume(with: result) }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: .global())
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.connections.withLock { $0.append(connection) }
            self?.read(connection, Data())
        }
    }

    deinit { stop() }

    func stop() {
        listener.cancel()
        connections.withLock { all in
            all.forEach { $0.cancel() }
            all = []
        }
    }

    private func standardReply(_ request: LiveMCPRequest) -> Reply {
        let modern = isModern.withLock { $0 }
        switch request.method {
        case "server/discover" where modern:
            return .json(request.result([
                "resultType": "complete", "supportedVersions": ["2026-07-28"],
                "capabilities": ["tools": ["listChanged": true], "logging": [:]], "ttlMs": 0, "cacheScope": "private",
            ]))
        case "server/discover":
            return .json(["error": "Bad Request: Missing session ID"], status: 400)
        case "initialize" where !modern:
            return .json(request.result([
                "protocolVersion": "2025-11-25", "capabilities": ["tools": ["listChanged": true], "logging": [:]],
                "serverInfo": ["name": "legacy", "version": "1"],
            ]))
        case "tools/list": return .json(request.tools(["echo"]))
        case "tools/call": return .json(request.text("done"))
        case "subscriptions/listen": return .stream([], end: .open)
        case "logging/setLevel": return .json(request.result([:]))
        case "initialize": return .json(request.error(-32601, "Method not found"), status: 404)
        case "" where !request.body.isNull: return .status(202)
        case let method where method.hasPrefix("notifications/"): return .status(202)
        default: return .status(405)
        }
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            if let request = Self.parse(buffer) {
                self.received.withLock { $0.append(request) }
                let handler = self.handler.withLock { $0 }
                Task { self.write(await handler(request) ?? self.standardReply(request), to: connection) }
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    private static func parse(_ data: Data) -> LiveMCPRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var headers: [String: String] = [:]
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let target = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = Data(data[end.upperBound...])
        guard body.count >= headers["content-length"].flatMap(Int.init) ?? 0 else { return nil }
        return LiveMCPRequest(headers: headers, path: target, body: (try? JSONDecoder().decode(JSONValue.self, from: body)) ?? .null)
    }

    private func write(_ reply: Reply, to connection: NWConnection) {
        let streamHead = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
        func chunk(_ event: String) -> String { String(event.utf8.count, radix: 16) + "\r\n\(event)\r\n" }
        var text: String
        var staysOpen = false
        switch reply {
        case .never:
            return
        case .status(let status, let headers):
            text = "HTTP/1.1 \(status) Status\r\nContent-Length: 0\r\n"
                + headers.map { "\($0): \($1)\r\n" }.joined() + "Connection: close\r\n\r\n"
        case .json(let body, let status, let headers):
            let json = body.jsonString
            text = "HTTP/1.1 \(status) Status\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\n"
                + headers.map { "\($0): \($1)\r\n" }.joined() + "Connection: close\r\n\r\n" + json
        case .asking(let question, let result):
            text = streamHead + chunk("data: \(question.jsonString)\n\n")
            staysOpen = true
            Task {
                guard await eventually({ self.requests.contains { $0.method.isEmpty && $0.body["id"] == question["id"] } }) else { return }
                let rest = chunk("data: \(result.jsonString)\n\n") + "0\r\n\r\n"
                connection.send(content: Data(rest.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        case .stream(let events, let end):
            text = streamHead + ([": open\n\n"] + events.map { "data: \($0.jsonString)\n\n" }).map(chunk).joined()
            if end == .clean { text += "0\r\n\r\n" }
            staysOpen = end == .open
        }
        connection.send(content: Data(text.utf8), completion: .contentProcessed { [staysOpen] _ in
            if !staysOpen { connection.cancel() }
        })
    }
}

extension LiveMCPHTTPServer {
    /// Refuses everything without a sign-in from now on, and plays its own authorization server.
    func requireSignIn() {
        let base = "http://127.0.0.1:\(port)"
        handle { request in
            if request.path.contains("oauth-protected-resource") {
                return .json(["resource": .string(base + "/mcp"), "authorization_servers": [.string(base)]])
            }
            if request.path.contains("oauth-authorization-server") {
                return .json([
                    "issuer": .string(base), "authorization_endpoint": .string(base + "/authorize"),
                    "token_endpoint": .string(base + "/token"), "registration_endpoint": .string(base + "/register"),
                    "code_challenge_methods_supported": ["S256"], "response_types_supported": ["code"],
                    "grant_types_supported": ["authorization_code"],
                ])
            }
            if request.path == "/register" {
                return .json(["client_id": "c", "redirect_uris": ["http://localhost:8080/oauth/callback"]], status: 201)
            }
            let challenge = "Bearer resource_metadata=\"\(base)/.well-known/oauth-protected-resource\""
            return .status(401, headers: ["WWW-Authenticate": challenge])
        }
    }
}

/// An MCP server in a process of its own, over stdio. `kind` is an era, or `quits-after-refusing` for a modern server
/// that refuses to initialize and exits. Every message it gets, and every start, goes to a log.
struct LiveMCPStdioServer {
    let directory: URL
    var script: URL { directory.appendingPathComponent("server.pl") }
    private var log: URL { directory.appendingPathComponent("log") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(Self.source.utf8).write(to: script)
    }

    func entry(_ kind: String, options: [String: JSONValue] = [:]) -> JSONValue {
        .object(options.merging([
            "command": "/usr/bin/perl", "args": [.string(script.path), .string(kind), .string(log.path)],
        ]) { $1 })
    }

    var methods: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
    use strict; use warnings; use JSON::PP; use IO::Handle;
    my ($kind, $log) = @ARGV;
    my $json = JSON::PP->new->utf8->canonical;
    STDOUT->autoflush(1);
    sub note { open(my $f, '>>', $log) or die; print $f "$_[0]\n"; close $f }
    sub put { print $json->encode($_[0]), "\n" }
    my $extra = 0;
    my $listen;
    note('start');
    while (my $line = <STDIN>) {
        my $m = eval { $json->decode($line) } or next;
        my $method = $m->{method} // 'response';
        note($method);
        next unless exists $m->{id} && exists $m->{method};
        my $reply = sub { put({ jsonrpc => '2.0', id => $m->{id}, result => $_[0] }) };
        my $fail = sub { put({ jsonrpc => '2.0', id => $m->{id}, error => { code => $_[0], message => $_[1] } }) };
        my $text = sub { $reply->({ resultType => 'complete', content => [{ type => 'text', text => $_[0] }] }) };
        my $modern = $kind ne 'legacy';
        if ($method eq 'initialize') {
            if ($modern) {
                $fail->(-32601, 'Method not found');
                exit 1 if $kind eq 'quits-after-refusing';
                next;
            }
            $reply->({ protocolVersion => '2025-11-25', capabilities => { tools => { listChanged => JSON::PP::true } },
                serverInfo => { name => 'live', version => '1' } });
        } elsif ($method eq 'server/discover' && $modern) {
            $reply->({ resultType => 'complete', supportedVersions => ['2026-07-28'], ttlMs => 0, cacheScope => 'private',
                capabilities => { tools => { listChanged => JSON::PP::true } } });
        } elsif ($method eq 'subscriptions/listen' && $modern) {
            $listen = $m->{id};
            put({ jsonrpc => '2.0', method => 'notifications/subscriptions/acknowledged', params => {
                _meta => { 'io.modelcontextprotocol/subscriptionId' => $listen },
                notifications => { toolsListChanged => JSON::PP::true } } });
        } elsif ($method eq 'tools/list') {
            my @names = ('ask', 'echo', 'grow', 'quit', $extra ? ('late') : ());
            $reply->({ resultType => 'complete', ttlMs => 600000, cacheScope => 'public',
                tools => [map { { name => $_, inputSchema => { type => 'object' } } } @names] });
        } elsif ($method eq 'tools/call') {
            my $tool = $m->{params}{name};
            if ($tool eq 'quit') { exit 0 }
            if ($tool eq 'grow') {
                $extra = 1;
                $text->('grown');
                my $params = $modern ? { _meta => { 'io.modelcontextprotocol/subscriptionId' => $listen } } : undef;
                put({ jsonrpc => '2.0', method => 'notifications/tools/list_changed', $params ? (params => $params) : () });
            } elsif ($tool eq 'ask') {
                my $can = $m->{params}{_meta}{'io.modelcontextprotocol/clientCapabilities'}{elicitation};
                if (my $answers = $m->{params}{inputResponses}) {
                    $text->($answers->{q}{content}{team} . ' / ' . $m->{params}{requestState});
                } elsif (!$can) { $text->('cannot ask') }
                else {
                    $reply->({ resultType => 'input_required', requestState => 's1', inputRequests => { q => {
                        method => 'elicitation/create', params => { mode => 'form', message => 'Which team?', requestedSchema => {
                            type => 'object', properties => { team => { type => 'string' } }, required => ['team'] } } } } });
                }
            } else { $text->('done') }
        } else { $fail->(-32601, 'Method not found') }
    }
    """#
}

/// A configuration file with the given servers, and connections made from it.
struct LiveMCPSetup {
    let directory: URL
    let verdicts: any MCPEraVerdictStoring

    init(verdicts: any MCPEraVerdictStoring = InMemoryMCPEraVerdictStore()) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-mcp-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.verdicts = verdicts
    }

    func connect(
        stdio: [String: JSONValue] = [:], http: [String: JSONValue] = [:], options: [String: MCPServerOptions] = [:],
        timeout: TimeInterval = 10, backoff: MCPRetryBackoff = MCPRetryBackoff(), signIn: MCPInteractiveSignIn? = nil
    ) async throws -> MCPServerConnections {
        let file = directory.appendingPathComponent("\(UUID().uuidString).json")
        try JSONEncoder().encode(JSONValue.object(["mcpServers": .object(stdio), "remoteServers": .object(http)])).write(to: file)
        let signIn = signIn ?? MCPInteractiveSignIn(openPage: { Issue.record("A browser was opened at \($0)") })
        let connections = MCPServerConnections(
            manager: MCPManager(), connectionTimeout: timeout, options: options, eraVerdicts: verdicts, oauthHandler: nil,
            logger: nil, backoff: backoff, makeDefaultOAuthHandler: { signIn.makeHandler(tokenStorage: InMemoryTokenStorage()) }
        )
        try await connections.connect(configFileURL: file)
        return connections
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

extension LiveMCPHTTPServer {
    /// This server's entry in a configuration file. Retries are off, since they wait a second and more.
    func entry(_ options: [String: JSONValue] = [:]) -> JSONValue {
        .object(options.merging(["url": .string(url), "maxRetries": 0]) { $1 })
    }
}

/// Whether `condition` comes to hold within ten seconds.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
#endif
