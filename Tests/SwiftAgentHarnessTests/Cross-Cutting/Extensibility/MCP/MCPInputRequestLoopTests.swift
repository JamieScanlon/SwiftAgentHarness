import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

private struct FixedElicitor: MCPElicitationAnswering {
    let answer: MCPElicitationAnswer

    func answer(serverName: String, message: String, requestedSchema: MCPValue?, url: String?) async -> MCPElicitationAnswer {
        answer
    }
}

/// A server that replays scripted outcomes and records what the client sent back.
private final class ScriptedServer: Sendable {
    let outcomes: Mutex<[MCPCallToolOutcome]>
    let sent = Mutex<[(responses: [String: MCPInputResponse]?, state: String?)]>([])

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
        let result = try await MCPInputRequestLoop().run(serverName: "s", send: server.send)
        #expect(result == .completed(MCPCallToolOutcome(content: [.text("hi")]), rounds: []))
    }

    @Test("Roots come from configuration, elicitation from a person, sampling is refused; state is echoed exactly")
    func answersByKind() async throws {
        let state = "opaque≠state/with+bytes=="
        let server = ScriptedServer([
            inputRequired(["a": .roots, "b": .elicitation(message: "Which repo?", requestedSchema: nil, url: nil), "c": .sampling], state: state),
            MCPCallToolOutcome(content: [.text("ok")]),
        ])
        let loop = MCPInputRequestLoop(
            roots: [MCPRoot(uri: "file:///work", name: "work")],
            elicitor: FixedElicitor(answer: .accept(content: .object(["repo": .string("x")])))
        )
        let result = try await loop.run(serverName: "s", send: server.send)
        #expect(result.ending == .complete)
        #expect(result.rounds == [MCPInputRound(kinds: ["roots", "elicitation", "sampling"], refused: ["sampling"])])
        let second = try #require(server.sent.withLock { $0.last })
        #expect(second.state == state)
        #expect(second.responses?["a"] == .roots([MCPRoot(uri: "file:///work", name: "work")]))
        #expect(second.responses?["b"] == .elicitation(.accept(content: .object(["repo": .string("x")]))))
        #expect(second.responses?["c"] == .refused(reason: MCPInputRequestLoop.samplingRefusal))
    }

    @Test("With nobody to answer an elicitation, the call fails saying input was required")
    func unattended() async throws {
        let server = ScriptedServer([inputRequired(["q": .elicitation(message: "Sign in", requestedSchema: nil, url: "https://x")], state: "s")])
        let result = try await MCPInputRequestLoop().run(serverName: "s", send: server.send)
        #expect(result == .failed(message: MCPInputRequestLoop.unattendedText, ending: .unattended,
                                  rounds: [MCPInputRound(kinds: ["elicitation"], refused: [])]))
        #expect(server.sent.withLock { $0.count } == 1)
    }

    @Test("A server that keeps asking is stopped at the bound")
    func bound() async throws {
        let server = ScriptedServer(Array(repeating: inputRequired(["r": .roots], state: "s"), count: 10))
        let result = try await MCPInputRequestLoop(maxRounds: 3).run(serverName: "s", send: server.send)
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
        let failed = try await MCPInputRequestLoop().run(serverName: "s", send: unknown.send)
        #expect(failed == .failed(message: MCPInputRequestLoop.unknownResultTypeText("task_pending"), ending: .unknownResultType, rounds: []))
        let negotiated = ScriptedServer([MCPCallToolOutcome(resultType: "task_pending", content: [.text("queued")])])
        let completed = try await MCPInputRequestLoop(negotiatedResultTypes: ["task_pending"]).run(serverName: "s", send: negotiated.send)
        #expect(completed.ending == .complete)
    }

    @Test("Unknown input methods are refused, not guessed at")
    func unknownMethod() async throws {
        let server = ScriptedServer([inputRequired(["x": .unknown(method: "telepathy/read")], state: "s")])
        let result = try await MCPInputRequestLoop().run(serverName: "s", send: server.send)
        #expect(result.rounds == [MCPInputRound(kinds: ["telepathy/read"], refused: ["telepathy/read"])])
        #expect(server.sent.withLock { $0.last?.responses?["x"] } == .refused(reason: "This client doesn't answer telepathy/read."))
    }
}

@Suite("MCP call re-send policy")
struct MCPCallResendPolicyTests {
    @Test("Only declared tools, or trusted read-only and idempotent annotations, may be re-sent")
    func policy() {
        let readOnly = MCPToolAnnotations(readOnlyHint: true)
        let idempotent = MCPToolAnnotations(idempotentHint: true)
        let destructive = MCPToolAnnotations(destructiveHint: true)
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
