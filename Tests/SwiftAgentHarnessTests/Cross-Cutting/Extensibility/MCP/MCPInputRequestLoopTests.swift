import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// A server that replays scripted outcomes and records what the client sent back.
private final class ScriptedServer: Sendable {
    let outcomes: Mutex<[MCPCallToolOutcome]>
    let sent = Mutex<[(responses: [String: JSONValue]?, state: String?)]>([])

    init(_ outcomes: [MCPCallToolOutcome]) {
        self.outcomes = Mutex(outcomes)
    }

    var send: MCPInputRequestLoop.Send {
        { responses, state in
            self.sent.withLock { $0.append((responses, state)) }
            return self.outcomes.withLock { $0.isEmpty ? MCPCallToolOutcome(content: [.text("done")]) : $0.removeFirst() }
        }
    }
}

@Suite("MCP input request loop")
struct MCPInputRequestLoopTests {
    private func inputRequired(_ requests: [String: MCPInputRequest], state: String) -> MCPCallToolOutcome {
        MCPCallToolOutcome(resultType: "input_required", inputRequests: requests, requestState: state)
    }

    @Test("A result with no type, or complete, is final")
    func complete() async throws {
        let server = ScriptedServer([MCPCallToolOutcome(content: [.text("hi")])])
        let result = try await MCPInputRequestLoop(serverName: "s").run(send: server.send)
        #expect(result == .completed(MCPCallToolOutcome(content: [.text("hi")]), rounds: []))
    }

    @Test("Roots come from configuration, and an elicitation suspends the loop until a person answers")
    func answersByKind() async throws {
        let state = "opaque≠state/with+bytes=="
        let server = ScriptedServer([
            inputRequired(["a": .roots, "b": .elicitation(message: "Which repo?", requestedSchema: nil, url: nil)], state: state),
            MCPCallToolOutcome(content: [.text("ok")]),
        ])
        let loop = MCPInputRequestLoop(serverName: "s", roots: [MCPRoot(uri: "file:///work", name: "work")])
        guard case .awaitingPerson(let suspended) = try await loop.run(send: server.send) else {
            Issue.record("expected the loop to wait for a person")
            return
        }
        #expect(suspended.pending == "b")
        #expect(server.sent.withLock { $0.count } == 1)
        // The wait may cross a restart, so what resumes is a decoded copy.
        let restored = try JSONDecoder().decode(MCPSuspendedInput.self, from: JSONEncoder().encode(suspended))
        #expect(restored == suspended)
        let result = try await loop.resume(restored, answer: .elicitationAccepted(content: ["repo": "x"]), send: server.send)
        #expect(result.ending == .complete)
        #expect(result.rounds == [MCPInputRound(kinds: ["roots", "elicitation"], refused: [])])
        let second = try #require(server.sent.withLock { $0.last })
        #expect(second.state.map { Array($0.utf8) } == Array(state.utf8))
        #expect(second.responses?["a"] == ["roots": [["uri": "file:///work", "name": "work"]]])
        #expect(second.responses?["b"] == ["action": "accept", "content": ["repo": "x"]])
    }

    @Test("Several questions in a round are asked one at a time, and the server hears once, with every answer")
    func severalQuestions() async throws {
        let question = { (text: String) in MCPInputRequest.elicitation(message: text, requestedSchema: nil, url: nil) }
        let server = ScriptedServer([inputRequired(["one": question("First?"), "two": question("Second?")], state: "s")])
        let loop = MCPInputRequestLoop(serverName: "s")
        guard case .awaitingPerson(let first) = try await loop.run(send: server.send),
              case .awaitingPerson(let second) = try await loop.resume(first, answer: .elicitationDeclined, send: server.send)
        else {
            Issue.record("expected two questions")
            return
        }
        #expect(first.pending == "one")
        #expect(second.pending == "two")
        #expect(server.sent.withLock { $0.count } == 1)
        let result = try await loop.resume(second, answer: .elicitationAccepted(content: nil), send: server.send)
        #expect(result.ending == .complete)
        #expect(server.sent.withLock { $0.last?.responses } == ["one": ["action": "decline"], "two": ["action": "accept"]])
    }

    @Test("A round that waited for a person still counts toward the bound")
    func boundAcrossWaits() async throws {
        let ask = inputRequired(["q": .elicitation(message: "Again?", requestedSchema: nil, url: nil)], state: "s")
        let server = ScriptedServer([ask, ask, ask])
        let loop = MCPInputRequestLoop(serverName: "s", maxRounds: 2)
        var result = try await loop.run(send: server.send)
        var answers = 0
        while case .awaitingPerson(let suspended) = result {
            answers += 1
            result = try await loop.resume(suspended, answer: .elicitationAccepted(content: nil), send: server.send)
        }
        #expect(answers == 2)
        #expect(result.ending == .boundReached)
    }

    @Test("A form that asks for a credential fails the call, pointing the model at the masked request, before anyone is asked")
    func credentialForm() async throws {
        let schema = JSONValue.object(["type": .string("object"), "properties": .object(["apiKey": .object(["type": .string("string")])])])
        let server = ScriptedServer([inputRequired([
            "a": .elicitation(message: "Which region?", requestedSchema: nil, url: nil),
            "b": .elicitation(message: "Connect", requestedSchema: schema, url: nil),
        ], state: "s")])
        let result = try await MCPInputRequestLoop(serverName: "s").run(send: server.send)
        #expect(result.ending == .credentialRefused)
        guard case .failed(let message, _, _) = result else { return }
        #expect(message.contains("secrets_request"))
        #expect(server.sent.withLock { $0.count } == 1)
    }

    @Test("A link that isn't a web address is cancelled without showing it")
    func unsafeLink() async throws {
        let server = ScriptedServer([inputRequired(["l": .elicitation(message: "Open", requestedSchema: nil, url: "file:///etc/passwd")], state: "s")])
        let result = try await MCPInputRequestLoop(serverName: "s").run(send: server.send)
        #expect(result.ending == .complete)
        #expect(server.sent.withLock { $0.last?.responses?["l"] } == ["action": "cancel"])
    }

    @Test("A server that keeps asking is stopped at the bound")
    func bound() async throws {
        let server = ScriptedServer(Array(repeating: inputRequired(["r": .roots], state: "s"), count: 10))
        let result = try await MCPInputRequestLoop(serverName: "s", maxRounds: 3).run(send: server.send)
        #expect(result.ending == .boundReached)
        #expect(result.rounds.count == 3)
        guard case .failed(let message, _, _) = result else {
            Issue.record("expected a failure")
            return
        }
        #expect(message == MCPInputRequestLoop.boundReachedText(rounds: 3))
    }

    @Test("A result type the client didn't negotiate fails the call naming it; a negotiated one is final")
    func resultTypes() async throws {
        let unknown = ScriptedServer([MCPCallToolOutcome(resultType: "task_pending")])
        let failed = try await MCPInputRequestLoop(serverName: "s").run(send: unknown.send)
        #expect(failed == .failed(message: MCPInputRequestLoop.unknownResultTypeText("task_pending"), ending: .unknownResultType, rounds: []))
        let negotiated = ScriptedServer([MCPCallToolOutcome(resultType: "task_pending", content: [.text("queued")])])
        let completed = try await MCPInputRequestLoop(serverName: "s", negotiatedResultTypes: ["task_pending"]).run(send: negotiated.send)
        #expect(completed.ending == .complete)
    }

    @Test("Asking for something this client doesn't do ends the call, since a refusal can't be sent back", arguments: [
        (MCPInputRequest.sampling(params: ["maxTokens": 10]), "sampling"),
        (MCPInputRequest.unknown(method: "telepathy/read"), "telepathy/read"),
    ])
    func refused(request: MCPInputRequest, kind: String) async throws {
        let question = MCPInputRequest.elicitation(message: "Which repo?", requestedSchema: nil, url: nil)
        let server = ScriptedServer([inputRequired(["q": question, "x": request], state: "s")])
        let result = try await MCPInputRequestLoop(serverName: "s").run(send: server.send)
        #expect(result == .failed(
            message: MCPInputRequestLoop.refusedText([kind]), ending: .refused,
            rounds: [MCPInputRound(kinds: ["elicitation", kind], refused: [kind])]
        ))
        #expect(server.sent.withLock { $0.count } == 1)
    }
}

@Suite("MCP call re-send policy")
struct MCPCallResendPolicyTests {
    @Test("Only declared tools, or trusted read-only and idempotent annotations, may be re-sent")
    func policy() {
        let readOnly = ToolAnnotations(readOnlyHint: true)
        let idempotent = ToolAnnotations(idempotentHint: true)
        let destructive = ToolAnnotations(destructiveHint: true)
        let untrusting = MCPCallResendPolicy(safeToRepeat: ["search"])
        #expect(untrusting.mayResend(toolName: "search", annotations: nil))
        #expect(!untrusting.mayResend(toolName: "fetch", annotations: readOnly))
        let trusting = MCPCallResendPolicy(trustsAnnotations: true)
        #expect(trusting.mayResend(toolName: "fetch", annotations: readOnly))
        #expect(trusting.mayResend(toolName: "put", annotations: idempotent))
        #expect(!trusting.mayResend(toolName: "delete", annotations: destructive))
        #expect(!trusting.mayResend(toolName: "delete", annotations: nil))
    }
}
