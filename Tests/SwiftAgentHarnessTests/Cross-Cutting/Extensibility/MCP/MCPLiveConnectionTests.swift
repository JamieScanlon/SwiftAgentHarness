#if canImport(Network)
import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP
import Synchronization
import Testing
@testable import SwiftAgentHarness

private struct GrantedSignIn: OAuthCallbackReceiver {
    var state: String
    func waitForCallback(timeout: TimeInterval) async throws -> OAuthCallbackServer.CallbackResult {
        .init(authorizationCode: "code", state: state, error: nil, errorDescription: nil)
    }
}

/// The MCP client against real servers: a process over stdio and a socket over HTTP, in both protocol eras.
@Suite("MCP over live connections")
struct MCPLiveConnectionTests {
    private static func call(_ name: String, _ arguments: JSON = .object([:])) -> ToolCall {
        ToolCall(name: name, arguments: arguments, id: "call-1")
    }

    private static func answer(_ provider: MCPHarnessToolProvider, _ park: ToolPark, _ answer: ElicitationAnswer) async throws -> ToolResult {
        let wake = ToolParkWake(
            reason: .signal, signal: ToolParkSignal(key: park.signals[0], value: answer.json), checkpoint: park.checkpoint
        )
        return try await ToolParkWake.$current.withValue(wake) { try await provider.executeTool(call("ignored")) }
    }

    // MARK: - Eras

    @Test("A modern HTTP server: one probe, then every request names its protocol, and the era is remembered")
    func modernHTTP() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        let connections = try await setup.connect(http: ["web": server.entry()])
        let provider = await connections.toolProvider()
        #expect(await provider.availableTools().map(\.name) == ["mcp__web__echo"])
        let result = try await provider.executeTool(Self.call("mcp__web__echo", .object(["n": .integer(1)])))
        #expect(result.success)
        #expect(result.content == "done")

        #expect(server.count("initialize") == 0)
        let sent = try #require(server.last("tools/call"))
        #expect(sent.params["arguments"] == ["n": 1])
        #expect(sent.headers["mcp-protocol-version"] == "2026-07-28")
        #expect(sent.headers["mcp-method"] == "tools/call")
        #expect(sent.headers["mcp-name"] == "echo")
        #expect(sent.headers["mcp-session-id"] == nil)
        let meta = try #require(sent.params["_meta"])
        #expect(meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28")
        #expect(meta["io.modelcontextprotocol/clientInfo"] != nil)
        #expect(meta["io.modelcontextprotocol/clientCapabilities"]?["elicitation"] != nil)
        #expect(meta["io.modelcontextprotocol/clientCapabilities"]?["sampling"] == nil)
        #expect(meta["io.modelcontextprotocol/logLevel"] == nil)

        let first = await connections.counters.snapshot(server: "web")
        #expect(first.era == .modern)
        #expect(first.eraSource == .probe)
        #expect(first.version == "2026-07-28")
        await connections.shutdown()

        let again = try await setup.connect(http: ["web": server.entry()])
        #expect(await again.counters.snapshot(server: "web").eraSource == .remembered)
        await again.shutdown()
    }

    @Test("A legacy HTTP server is found by its refusal, with status 400 or 200, and remembered", arguments: [400, 200])
    func legacyHTTP(status: Int) async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.legacy) { request in
            request.method == "server/discover" ? .json(request.error(-32601, "Method not found"), status: status) : nil
        }
        let connections = try await setup.connect(http: ["web": server.entry()])
        #expect(await connections.counters.snapshot(server: "web").era == .legacy)
        #expect(try await connections.toolProvider().executeTool(Self.call("mcp__web__echo")).content == "done")
        await connections.shutdown()

        server.forgetRequests()
        let again = try await setup.connect(http: ["web": server.entry()])
        #expect(server.count("server/discover") == 0)
        #expect(await again.counters.snapshot(server: "web").eraSource == .remembered)
        // Nothing a legacy server asks of a person could be answered, so it isn't told that it may.
        #expect(server.last("initialize")?.params["capabilities"]?["elicitation"] == nil)
        await again.shutdown()
    }

    @Test("Any other status is a failure to connect, with its status, and settles no era", arguments: [404, 503])
    func refusedHTTP(status: Int) async throws {
        let verdicts = InMemoryMCPEraVerdictStore()
        let setup = try LiveMCPSetup(verdicts: verdicts)
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.legacy) { _ in .status(status) }
        let connections = try await setup.connect(http: ["web": server.entry()])
        #expect(server.count("initialize") == 0)
        #expect(await connections.manager.connectionFailures["web"]?.httpStatus == status)
        #expect(await connections.toolProvider().availableTools().isEmpty)
        #expect(await verdicts.verdict(forConfigKey: MCPServerConfigKey.remote(url: server.url, headerNames: [""])) == nil)
    }

    @Test("A server with no version in common fails naming both sides, and never falls back")
    func noCommonVersion() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern) { request in
            .json(request.error(-32022, "Unsupported protocol version", data: ["supported": ["2031-01-01"]]), status: 400)
        }
        let connections = try await setup.connect(http: ["web": server.entry()])
        let failure = try #require(await connections.manager.connectionFailures["web"])
        #expect(failure.error.localizedDescription.contains("2031-01-01"))
        #expect(failure.error.localizedDescription.contains("2026-07-28"))
        #expect(server.count("initialize") == 0)
    }

    @Test("A remembered era that no longer holds is probed once and replaced")
    func staleVerdict() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.legacy)
        await (try await setup.connect(http: ["web": server.entry()])).shutdown()
        server.speak(.modern)
        // An upgraded server refuses what it no longer speaks.
        server.handle { $0.method == "initialize" ? .json($0.error(-32601, "Method not found"), status: 400) : nil }
        let upgraded = try await setup.connect(http: ["web": server.entry()])
        #expect(await upgraded.counters.snapshot(server: "web").era == .modern)
        await upgraded.shutdown()
        server.forgetRequests()
        let third = try await setup.connect(http: ["web": server.entry()])
        #expect(server.count("initialize") == 0)
        #expect(await third.counters.snapshot(server: "web").eraSource == .remembered)
        await third.shutdown()
    }

    @Test("A pinned era is the only one tried", arguments: [MCPProtocolPin.modern, .legacy])
    func pinned(pin: MCPProtocolPin) async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(pin == .modern ? .legacy : .modern)
        let connections = try await setup.connect(http: ["web": server.entry(["protocol": .string(pin.rawValue)])])
        #expect(await connections.manager.connectionFailures["web"] != nil)
        #expect(server.count(pin == .modern ? "initialize" : "server/discover") == 0)
    }

    @Test("A stdio process of either era is settled, called and remembered", arguments: ["legacy", "modern", "quits-after-refusing"])
    func stdio(kind: String) async throws {
        let setup = try LiveMCPSetup()
        let process = try LiveMCPStdioServer()
        defer { setup.remove(); process.remove() }
        let era: MCPProtocolEra = kind == "legacy" ? .legacy : .modern
        let connections = try await setup.connect(stdio: ["local": process.entry(kind)])
        #expect(await connections.counters.snapshot(server: "local").era == era)
        let provider = await connections.toolProvider()
        #expect(await provider.availableTools().map(\.name) == ["ask", "echo", "grow", "quit"].map { "mcp__local__\($0)" })
        #expect(try await provider.executeTool(Self.call("mcp__local__echo")).content == "done")

        // A modern server that refused to initialize may have quit, and is started again just for that.
        #expect(process.methods.filter { $0 == "start" }.count == (kind == "quits-after-refusing" ? 2 : 1))

        // Only a modern server may ask, and it is told so even when its era was a surprise.
        let asked = try await provider.executeTool(Self.call("mcp__local__ask"))
        if era == .modern {
            let park = try #require(ToolPark(result: asked))
            let given = ElicitationAnswer(action: .accept, content: .object(["team": .string("core")]))
            #expect(try await Self.answer(provider, park, given).content == "core / s1")
        } else {
            #expect(asked.content == "cannot ask")
        }
        await connections.shutdown()

        let before = process.methods.filter { $0 == "start" }.count
        let again = try await setup.connect(stdio: ["local": process.entry(kind)])
        #expect(await again.counters.snapshot(server: "local").eraSource == .remembered)
        #expect(process.methods.filter { $0 == "start" }.count == before + 1)
        await again.shutdown()
    }

    // MARK: - Asking people

    @Test("An answer given after a restart reaches the server over a new connection, with its state byte for byte")
    func elicitationAcrossRestart() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let state = "opaque≠state/+== \u{1F512}"
        let server = try await LiveMCPHTTPServer(.modern) { request in
            guard request.method == "tools/call" else { return nil }
            if let responses = request.params["inputResponses"] { return .json(request.text(responses.jsonString)) }
            return .json(request.result([
                "resultType": "input_required", "requestState": .string(state),
                "inputRequests": [
                    "dirs": ["method": "roots/list"],
                    "q": ["method": "elicitation/create", "params": ["mode": "form", "message": "Which repo?", "requestedSchema": [
                        "type": "object", "properties": ["repo": ["type": "string"]], "required": ["repo"],
                    ]]],
                ],
            ]))
        }
        let options = ["web": MCPServerOptions(roots: [MCPRoot(uri: "file:///work", name: "work")])]
        let first = try await setup.connect(http: ["web": server.entry()], options: options)
        let parked = try await first.toolProvider().executeTool(Self.call("mcp__web__echo", .object(["n": .integer(1)])))
        let park = try #require(ToolPark(result: parked))
        #expect(park.elicitation?.untrustedMessage == "Which repo?")
        await first.shutdown()

        let second = try await setup.connect(http: ["web": server.entry()], options: options)
        let given = ElicitationAnswer(action: .accept, content: .object(["repo": .string("core")]))
        let result = try await Self.answer(await second.toolProvider(), park, given)
        #expect(result.success)
        let sent = try #require(server.last("tools/call"))
        #expect(sent.params["requestState"]?.stringValue.map { Array($0.utf8) } == Array(state.utf8))
        #expect(sent.params["arguments"] == ["n": 1])
        #expect(sent.params["inputResponses"] == [
            "dirs": ["roots": [["uri": "file:///work", "name": "work"]]],
            "q": ["action": "accept", "content": ["repo": "core"]],
        ])
        await second.shutdown()
    }

    @Test("A legacy server isn't told it may ask people; if it does, it is refused and the call goes on")
    func legacyElicitation() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.legacy) { request in
            guard request.method == "tools/call" else { return nil }
            let question: JSONValue = ["jsonrpc": "2.0", "id": "q1", "method": "elicitation/create", "params": [
                "message": "Which repo?", "requestedSchema": ["type": "object", "properties": [:]],
            ]]
            return .asking(question, then: request.text("went on"))
        }
        let options = ["web": MCPServerOptions(roots: [MCPRoot(uri: "file:///work", name: "work")])]
        let connections = try await setup.connect(http: ["web": server.entry()], options: options)
        let declared = try #require(server.last("initialize")?.params["capabilities"])
        #expect(declared["elicitation"] == nil)
        #expect(declared["roots"] != nil)
        #expect(try await connections.toolProvider().executeTool(Self.call("mcp__web__echo")).content == "went on")
        #expect(server.requests.contains { $0.body["id"] == "q1" && $0.body["error"] != nil })
        await connections.shutdown()
    }

    // MARK: - Calls that may have run

    @Test("A call whose answer is lost is sent once and reads as outcome unknown", arguments: [MCPProtocolEra.modern, .legacy])
    func lostCall(era: MCPProtocolEra) async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(era) { $0.method == "tools/call" ? .stream([], end: .dropped) : nil }
        let connections = try await setup.connect(http: ["web": server.entry(["maxRetries": 3])])
        let result = try await connections.toolProvider().executeTool(Self.call("mcp__web__echo"))
        #expect(result.content == MCPCallResendPolicy.outcomeUnknownText)
        #expect(server.count("tools/call") == 1)
        await connections.shutdown()
    }

    @Test("A gateway error on a call is outcome unknown too; a tool declared safe to repeat goes out once more")
    func resentCall() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        server.handle { [weak server] request in
            request.method == "tools/call" && server?.count("tools/call") == 1 ? .status(502) : nil
        }
        let options = ["web": MCPServerOptions(resendPolicy: MCPCallResendPolicy(safeToRepeat: ["echo"]))]
        let connections = try await setup.connect(http: ["web": server.entry()], options: options)
        #expect(try await connections.toolProvider().executeTool(Self.call("mcp__web__echo")).content == "done")
        #expect(server.count("tools/call") == 2)
        #expect(await connections.counters.snapshot(server: "web").resentCalls == 1)
        await connections.shutdown()
    }

    @Test("A stdio server that quits during a call: outcome unknown, and the next call starts it again")
    func quitDuringCall() async throws {
        let setup = try LiveMCPSetup()
        let process = try LiveMCPStdioServer()
        defer { setup.remove(); process.remove() }
        let connections = try await setup.connect(stdio: ["local": process.entry("legacy")])
        let provider = await connections.toolProvider()
        _ = await provider.availableTools()
        let lost = try await provider.executeTool(Self.call("mcp__local__quit"))
        #expect(lost.content == MCPCallResendPolicy.outcomeUnknownText)
        #expect(process.methods.filter { $0 == "tools/call" }.count == 1)
        // Its tools stay declared, and reading the list doesn't start it: nothing needs it yet.
        #expect(await provider.availableTools().count == 4)
        #expect(process.methods.filter { $0 == "start" }.count == 1)
        let contents = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 { group.addTask { try await provider.executeTool(Self.call("mcp__local__echo")).content } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(contents == Array(repeating: "done", count: 5))
        #expect(process.methods.filter { $0 == "start" }.count == 2)
        #expect(process.methods.filter { $0 == "tools/call" }.count == 6)
        await connections.shutdown()
    }

    @Test("A call past its server's limit times out and isn't sent again; the next one connects again")
    func timeout() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern) { $0.method == "tools/call" && $0.params["arguments"]?["hang"] == true ? .never : nil }
        let connections = try await setup.connect(http: ["web": server.entry(["toolCallTimeout": 0.3])])
        let provider = await connections.toolProvider()
        await #expect(throws: ToolCallTimeoutError.self) {
            try await provider.executeTool(Self.call("mcp__web__echo", .object(["hang": .boolean(true)])))
        }
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content == "done")
        #expect(server.count("tools/call") == 2)
        #expect(server.count("server/discover") == 2)
        await connections.shutdown()
    }

    @Test("Calls to a server that stays down are spaced out, not sent, and go through once it is up again")
    func spacedReconnects() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        let connections = try await setup.connect(
            http: ["web": server.entry()], backoff: MCPRetryBackoff(initial: .milliseconds(700))
        )
        let provider = await connections.toolProvider()
        _ = await provider.availableTools()
        server.handle { _ in .status(503) }
        #expect(!(await connections.manager.reconnectClient(named: "web")))
        server.forgetRequests()
        for _ in 0..<5 {
            #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content.contains("the call wasn't made"))
        }
        #expect(server.methods == ["server/discover"])
        server.handle { _ in nil }
        #expect(await eventually { (try? await provider.executeTool(Self.call("mcp__web__echo")).content) == "done" })
        #expect(server.count("tools/call") == 1)
        await connections.shutdown()
    }

    @Test("A legacy server that forgot the session, as by a restart, is connected again, and the model decides about the call", arguments: [true, false])
    func forgottenSession(explains: Bool) async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let session = Mutex("one")
        let server = try await LiveMCPHTTPServer(.legacy) { request in
            let current = session.withLock { $0 }
            switch request.method {
            case "server/discover": return nil
            case "initialize":
                return .json(request.result([
                    "protocolVersion": "2025-11-25", "capabilities": ["tools": [:]], "serverInfo": ["name": "s", "version": "1"],
                ]), headers: ["Mcp-Session-Id": current])
            default:
                if request.headers["mcp-session-id"] == current { return nil }
                return explains ? .json(request.error(-32001, "Session not found"), status: 404) : .status(404)
            }
        }
        let connections = try await setup.connect(http: ["web": server.entry()])
        let provider = await connections.toolProvider()
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content == "done")
        session.withLock { $0 = "two" }
        server.forgetRequests()
        let refused = try await provider.executeTool(Self.call("mcp__web__echo"))
        #expect(!refused.success)
        #expect(refused.content.contains("call it again"))
        #expect(server.count("tools/call") == 1)
        // The first refusal ends the old session: nothing else is sent with it.
        #expect(server.requests.filter { $0.headers["mcp-session-id"] == "one" }.count == 1)
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content == "done")
        #expect(server.count("initialize") == 1)
        await connections.shutdown()
    }

    @Test("An error a legacy server answers a call with is no reason to connect again")
    func ordinaryError() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.legacy) { $0.method == "tools/call" ? .json($0.error(-32602, "No such thing")) : nil }
        let connections = try await setup.connect(http: ["web": server.entry()])
        let result = try await connections.toolProvider().executeTool(Self.call("mcp__web__echo"))
        #expect(result.content.contains("No such thing"))
        #expect(server.count("initialize") == 1)
        await connections.shutdown()
    }

    @Test("A legacy server that is down reads as unreachable, and its connection isn't replaced for that")
    func serverDown() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.legacy)
        let connections = try await setup.connect(http: ["web": server.entry()])
        let provider = await connections.toolProvider()
        _ = await provider.availableTools()
        let client = try #require(await connections.manager.clients.first)
        server.stop()
        for _ in 0..<2 {
            #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content.contains("the call wasn't made"))
        }
        #expect(await connections.manager.clients.first === client)
        await connections.shutdown()
    }

    @Test("A reconnect nobody asked for never opens a browser, and a server that needs a sign-in is then left alone")
    func signInNeeded() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        // The default recorder fails the test when a page is opened.
        let connections = try await setup.connect(http: ["web": server.entry()], backoff: MCPRetryBackoff(initial: .zero))
        let provider = await connections.toolProvider()
        _ = await provider.availableTools()
        server.handle { _ in .status(503) }
        #expect(!(await connections.manager.reconnectClient(named: "web")))
        server.requireSignIn()
        let result = try await provider.executeTool(Self.call("mcp__web__echo"))
        #expect(result.content.contains("needs a person to sign in"))
        // It got as far as the sign-in, so this isn't just a failure to find one.
        #expect(server.requests.contains { $0.path == "/register" })
        server.forgetRequests()
        for _ in 0..<3 {
            #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content.contains("needs a person to sign in"))
            _ = await provider.availableTools()
        }
        #expect(server.requests.isEmpty)
        // Once somebody has seen to it, calls go through again.
        server.handle { _ in nil }
        #expect(await connections.manager.reconnectClient(named: "web"))
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content == "done")
        await connections.shutdown()
    }

    @Test("A sign-in somebody asked for opens the page, takes the callback and gets its token")
    func interactiveSignIn() async throws {
        let server = try await LiveMCPHTTPServer(.modern) { request in
            request.path == "/token" ? .json(["access_token": "good", "token_type": "Bearer"]) : nil
        }
        let base = "http://127.0.0.1:\(server.port)"
        let redirect = try #require(URL(string: "http://127.0.0.1:4321/done"))
        let state = Mutex("")
        let signIn = MCPInteractiveSignIn(
            openPage: { page in
                let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems
                state.withLock { $0 = items?.first { $0.name == "state" }?.value ?? "" }
            },
            makeReceiver: { port, path in
                #expect(port == 4321)
                #expect(path == "/done")
                return GrantedSignIn(state: state.withLock { $0 })
            }
        )
        let token = try await signIn.makeAuthenticator().completeManualOAuthFlow(
            oauthFlowError: OAuthManualFlowRequired(
                authorizationURL: try #require(URL(string: base + "/authorize")), redirectURI: redirect, clientId: "c",
                additionalMetadata: ["authorization_endpoint": base + "/authorize", "token_endpoint": base + "/token"]
            ),
            clientId: "c", clientSecret: nil
        )
        #expect(token.accessToken == "good")
    }

    @Test("A server whose reconnect failed keeps its tools, makes no calls, and comes back when it is up again")
    func reconnectAfterFailedReconnect() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        let connections = try await setup.connect(http: ["web": server.entry()])
        let provider = await connections.toolProvider()
        _ = await provider.availableTools()
        server.handle { _ in .status(503) }
        for _ in 0..<2 { #expect(!(await connections.manager.reconnectClient(named: "web"))) }
        #expect(await connections.manager.connectionFailures["web"]?.httpStatus == 503)
        #expect(await provider.availableTools().map(\.name) == ["mcp__web__echo"])
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content.contains("the call wasn't made"))
        #expect(server.count("tools/call") == 0)
        server.handle { _ in nil }
        #expect(await connections.manager.reconnectClient(named: "web"))
        #expect(await connections.manager.connectionFailures["web"] == nil)
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content == "done")
        await connections.shutdown()
    }

    @Test("A server that was down at startup offers its tools, and may ask people, once it is up")
    func lateServer() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern) { _ in .status(503) }
        let connections = try await setup.connect(http: ["web": server.entry()])
        let provider = await connections.toolProvider()
        #expect(await provider.availableTools().isEmpty)
        server.handle { _ in nil }
        #expect(await eventually { await provider.availableTools().map(\.name) == ["mcp__web__echo"] })
        #expect(try await provider.executeTool(Self.call("mcp__web__echo")).content == "done")
        let meta = server.last("tools/call")?.params["_meta"]
        #expect(meta?["io.modelcontextprotocol/clientCapabilities"]?["elicitation"] != nil)
        #expect(await connections.counters.snapshot(server: "web").era == .modern)
        await connections.shutdown()
    }

    @Test("A server that hangs while it is tried again in the background doesn't hold up the tool list")
    func hangingBackgroundReconnect() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let up = try await LiveMCPHTTPServer(.modern)
        let down = try await LiveMCPHTTPServer(.modern) { _ in .status(503) }
        let connections = try await setup.connect(http: ["down": down.entry(), "up": up.entry()])
        down.forgetRequests()
        down.handle { _ in .never }
        let started = ContinuousClock.now
        #expect(await connections.toolProvider().availableTools().map(\.name) == ["mcp__up__echo"])
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(await eventually { down.count("server/discover") == 1 })
        await connections.shutdown()
    }

    @Test("Reconnects of one server at the same time share one attempt")
    func sharedReconnect() async throws {
        let setup = try LiveMCPSetup()
        let process = try LiveMCPStdioServer()
        defer { setup.remove(); process.remove() }
        let connections = try await setup.connect(stdio: ["local": process.entry("legacy")])
        let manager = await connections.manager
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<5 { group.addTask { await manager.reconnectClient(named: "local") } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results == Array(repeating: true, count: 5))
        #expect(process.methods.filter { $0 == "start" }.count == 2)
        await connections.shutdown()
    }

    // MARK: - Catalog and logs

    @Test("A stdio server's announced change reaches the next read of the tool list", arguments: ["legacy", "modern"])
    func listChanged(kind: String) async throws {
        let setup = try LiveMCPSetup()
        let process = try LiveMCPStdioServer()
        defer { setup.remove(); process.remove() }
        let connections = try await setup.connect(stdio: ["local": process.entry(kind)])
        let provider = await connections.toolProvider()
        #expect(await provider.availableTools().count == 4)
        if kind == "modern" { #expect(await eventually { process.methods.contains("subscriptions/listen") }) }
        _ = try await provider.executeTool(Self.call("mcp__local__grow"))
        #expect(await eventually { await provider.availableTools().map(\.name).contains("mcp__local__late") })
        await connections.shutdown()
    }

    @Test("A subscription that ends or is cut off is counted and opened again, and what was missed is read", arguments: [
        LiveMCPHTTPServer.Reply.End.clean, .dropped,
    ])
    func reopenedSubscription(end: LiveMCPHTTPServer.Reply.End) async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        // Every subscription ends at once, so none ever announces the change.
        let hasChanged = Mutex(false)
        server.handle { request in
            switch request.method {
            case "subscriptions/listen": return .stream([], end: end)
            case "tools/list": return .json(request.tools(hasChanged.withLock { $0 } ? ["echo", "late"] : ["echo"]))
            default: return nil
            }
        }
        let connections = try await setup.connect(http: ["web": server.entry()])
        let provider = await connections.toolProvider()
        #expect(await provider.availableTools().map(\.name) == ["mcp__web__echo"])
        hasChanged.withLock { $0 = true }
        #expect(await eventually { await provider.availableTools().map(\.name).contains("mcp__web__late") })
        #expect(await connections.counters.snapshot(server: "web").subscriptionReopenings >= 1)
        #expect(await eventually { server.count("subscriptions/listen") >= 2 })
        await connections.shutdown()
    }

    @Test("A tool list that never comes ends at the server's connection limit, and its connection stays usable")
    func listTimeout() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        let connections = try await setup.connect(http: ["web": server.entry(["connectionTimeout": 3])])
        server.handle { $0.method == "tools/list" ? .never : nil }
        let session = SwiftAgentKitMCPServerSession(serverName: "web", manager: await connections.manager)
        await #expect(throws: MCPRequestTimeoutError(method: "tools/list", timeout: 3)) {
            try await session.listTools(cursor: nil)
        }
        let outcome = try await session.callToolRaw(name: "echo", arguments: [:], inputResponses: nil, requestState: nil)
        #expect(outcome.content.count == 1)
        #expect(server.count("server/discover") == 1)
        await connections.shutdown()
    }

    @Test("Pages are all read with their own schemas, and one that never comes doesn't hold up the others")
    func catalog() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let schema: JSONValue = [
            "type": "object", "$defs": ["id": ["type": "string"]],
            "properties": ["id": ["$ref": "#/$defs/id"], "note": ["type": ["string", "null"], "default": .null]],
        ]
        let paged = try await LiveMCPHTTPServer(.modern) { request in
            guard request.method == "tools/list" else { return nil }
            if request.params["cursor"] == "two" { return .json(request.tools(["last"])) }
            return .json(request.tools([["name": "first", "title": "First", "inputSchema": schema, "annotations": ["readOnlyHint": true]]], next: "two"))
        }
        let stuck = try await LiveMCPHTTPServer(.modern)
        let connections = try await setup.connect(
            http: ["paged": paged.entry(), "stuck": stuck.entry(["connectionTimeout": 3])]
        )
        stuck.handle { $0.method == "tools/list" ? .never : nil }
        let provider = await connections.toolProvider()
        let tools = await provider.availableTools()
        #expect(tools.map(\.name) == ["mcp__paged__first", "mcp__paged__last"])
        let raw = try #require(await provider.rawSchema(for: tools[0]))
        #expect(JSONValue(raw)["properties"]?["id"] == ["type": "string"])
        let page = try await SwiftAgentKitMCPServerSession(serverName: "paged", manager: connections.manager).listTools(cursor: nil)
        #expect(page.items.first?.inputSchema == schema)
        #expect(page.items.first?.annotations?.readOnlyHint == true)
        #expect(page.ttlMs == 600_000)
        #expect(page.cacheScope == .shared)
        await connections.shutdown()
    }

    @Test("Everything a result holds arrives: nulls, unknown blocks, broken ones and the error flag")
    func wholeResult() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern) { request in
            guard request.method == "tools/call" else { return nil }
            return .json(request.result([
                "resultType": "complete", "isError": true, "structuredContent": [1, .null, "x"], "content": [
                    ["type": "text", "text": "one"], ["type": "hologram", "data": "zzz"], ["type": "image"],
                    ["type": "resource_link", "uri": "file:///a", "name": "a", "size": 12],
                ],
            ]))
        }
        let connections = try await setup.connect(http: ["web": server.entry()])
        let outcome = try await SwiftAgentKitMCPServerSession(serverName: "web", manager: connections.manager)
            .callToolRaw(name: "echo", arguments: ["keep": .null], inputResponses: nil, requestState: nil)
        #expect(server.last("tools/call")?.params["arguments"] == ["keep": .null])
        #expect(outcome.structuredContent == [1, .null, "x"])
        #expect(outcome.content.count == 4)
        #expect(outcome.content[1] == .unknown(type: "hologram"))
        #expect(outcome.content[2] == .image(data: nil, mimeType: nil))
        let result = try await connections.toolProvider().executeTool(Self.call("mcp__web__echo"))
        #expect(!result.success)
        #expect(result.content.contains("one"))
        #expect(result.content.contains("[unsupported MCP content hologram]"))
        await connections.shutdown()
    }

    @Test("A server is asked for its logs only when the operator wants them, and they stay out of results", arguments: [MCPProtocolEra.modern, .legacy])
    func logs(era: MCPProtocolEra) async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(era) { request in
            guard request.method == "tools/call" else { return nil }
            let log: JSONValue = ["jsonrpc": "2.0", "method": "notifications/message", "params": ["level": "warning", "data": "secret detail"]]
            return .stream([log, request.text("done")])
        }
        let connections = try await setup.connect(http: ["web": server.entry()], options: ["web": MCPServerOptions(logLevel: .warning)])
        let provider = await connections.toolProvider()
        _ = await provider.availableTools()
        if era == .legacy { #expect(await eventually { server.last("logging/setLevel")?.params["level"] == "warning" }) }
        let result = try await provider.executeTool(Self.call("mcp__web__echo"))
        #expect(result.content == "done")
        if era == .modern {
            #expect(await eventually {
                _ = try? await provider.executeTool(Self.call("mcp__web__echo"))
                return server.last("tools/call")?.params["_meta"]?["io.modelcontextprotocol/logLevel"] == "warning"
            })
        }
        await connections.shutdown()
    }

    // MARK: - Through the runtime

    @Test("A model calls a live server's tool through the whole runtime, by its prefixed name, exactly once")
    func wholeRuntime() async throws {
        let setup = try LiveMCPSetup()
        defer { setup.remove() }
        let server = try await LiveMCPHTTPServer(.modern)
        let connections = try await setup.connect(http: ["web": server.entry()])
        let model = ApprovalScriptedLLM(callToolName: "mcp__web__echo")
        let host = try await RestartRecoveryStore().boot(createConversation: true, model: model)
        await host.host.setMCPServerConnections(connections)
        let conversationID = try await host.conversationID()
        try await host.append("use the tool", conversationID: conversationID)
        #expect(await eventually { await model.toolResults.count == 1 })
        #expect(await model.toolResults.first?.contains("done") == true)
        #expect(server.count("tools/call") == 1)
        #expect(server.last("tools/call")?.tool == "echo")
        let offered = try await host.host.conversationToolModePolicyRuntimeService.listAvailableToolsForAPI(conversationID: conversationID)
        #expect(offered.filter { $0.name.hasSuffix("echo") }.map(\.name) == ["mcp__web__echo"])
        await connections.shutdown()
    }

    @Test("A host's own manager works the same, without asking people unless the host declared it")
    func hostManager() async throws {
        let server = try await LiveMCPHTTPServer(.modern)
        let client = MCPClient(name: "web")
        try await client.connectToRemoteServer(serverURL: try #require(URL(string: server.url)), maxRetries: 0)
        let manager = MCPManager()
        try await manager.initialize(clients: [client])
        let model = ApprovalScriptedLLM(callToolName: "mcp__web__echo")
        let host = try await RestartRecoveryStore().boot(createConversation: true, model: model)
        await host.host.setMCPManager(manager)
        try await host.append("use the tool", conversationID: try await host.conversationID())
        #expect(await eventually { await model.toolResults.count == 1 })
        #expect(await model.toolResults.first?.contains("done") == true)
        #expect(server.last("tools/call")?.params["_meta"]?["io.modelcontextprotocol/clientCapabilities"]?["elicitation"] == nil)
        await manager.shutdown()
    }
}
#endif
