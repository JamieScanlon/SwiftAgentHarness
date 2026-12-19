import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP

/// How one input round ended, for the tool's details and the counters.
public struct MCPInputRound: Sendable, Equatable, Codable {
    /// The kinds asked for this round: `elicitation`, `roots`, `sampling` or the unknown method's name.
    public var kinds: [String]
    public var refused: [String]
}

public enum MCPInputLoopEnding: String, Sendable, Equatable {
    case complete
    case boundReached = "bound-reached"
    case unattended
    /// A person was asked and nobody answered before the deadline.
    case expired
    /// The server asked for a credential in a form.
    case credentialRefused = "credential-refused"
    /// The server asked for something this client doesn't do, such as sampling.
    case refused
    case unknownResultType = "unknown-result-type"
}

/// A question a server has for a person. `url` is set for a link to open, `requestedSchema` for a form.
public struct MCPElicitation: Sendable, Equatable, Codable {
    public var message: String
    public var requestedSchema: JSONValue?
    public var url: String?

    public init(message: String, requestedSchema: JSONValue? = nil, url: String? = nil) {
        self.message = message
        self.requestedSchema = requestedSchema
        self.url = url
    }
}

/// A loop that waits for a person: the rounds so far, the questions still open this round, the answers already in
/// hand as the protocol writes them, and the server's state. It holds server state and answers, so it is only ever
/// stored encrypted.
public struct MCPSuspendedInput: Sendable, Equatable, Codable {
    /// Includes the round that waits.
    public var rounds: [MCPInputRound]
    public var questions: [String: MCPElicitation]
    public var responses: [String: JSONValue]
    public var requestState: String?

    /// The question to ask now; they are asked in the order of their keys.
    public var pending: String? { questions.keys.filter { responses[$0] == nil }.min() }
    public var pendingQuestion: MCPElicitation? { pending.flatMap { questions[$0] } }
}

public enum MCPInputLoopResult: Sendable, Equatable {
    case completed(MCPCallToolOutcome, rounds: [MCPInputRound])
    /// A person has to answer ``MCPSuspendedInput/pendingQuestion`` before the call can go on.
    case awaitingPerson(MCPSuspendedInput)
    /// The call failed with a fixed message for the model.
    case failed(message: String, ending: MCPInputLoopEnding, rounds: [MCPInputRound])

    public var rounds: [MCPInputRound] {
        switch self {
        case .completed(_, let rounds), .failed(_, _, let rounds): return rounds
        case .awaitingPerson(let suspended): return suspended.rounds
        }
    }

    /// `nil` while the loop waits for a person.
    public var ending: MCPInputLoopEnding? {
        switch self {
        case .completed: return .complete
        case .awaitingPerson: return nil
        case .failed(_, let ending, _): return ending
        }
    }
}

/// Answers a modern server's `input_required` results inside one dispatch: roots from the operator's configuration, a
/// bounded number of rounds, and a failure on sampling, an unknown request or a result type the client didn't
/// negotiate. The protocol has no way to send a refusal back, so refusing a request ends the call. An elicitation
/// suspends the loop, which goes on with the person's answer. `requestState` is echoed byte for byte and
/// never inspected.
public struct MCPInputRequestLoop: Sendable {
    public typealias Send = @Sendable (_ inputResponses: [String: JSONValue]?, _ requestState: String?) async throws -> MCPCallToolOutcome

    public var serverName: String
    public var maxRounds: Int
    /// Result types of extensions the client negotiated, which count as final.
    public var negotiatedResultTypes: Set<String>
    /// The roots configured for this server; never chosen by the model or the server.
    public var roots: [MCPRoot]

    public init(
        serverName: String,
        maxRounds: Int = 10,
        negotiatedResultTypes: Set<String> = [],
        roots: [MCPRoot] = []
    ) {
        self.serverName = serverName
        self.maxRounds = maxRounds
        self.negotiatedResultTypes = negotiatedResultTypes
        self.roots = roots
    }

    public static func boundReachedText(rounds: Int) -> String {
        "The MCP server kept asking for input after \(rounds) rounds, so the call was stopped."
    }

    public static let unattendedText = "The MCP server needs input from a person to finish this call, and nobody is present to answer."

    public static let expiredText = "The MCP server needed input from a person to finish this call. They were asked, and nobody answered in time."

    public static func credentialRefusedText(serverName: String) -> String {
        "The MCP server \(serverName) asked for a password, key, token or code in a plain form, so the person wasn't asked and the call was stopped. "
            + "If it is needed, ask for it with \(SecretsToolProvider.requestToolName), which hides what they type. Never ask for it in chat."
    }

    public static func refusedText(_ kinds: [String]) -> String {
        "The MCP server asked this client for \(kinds.joined(separator: ", ")), which it doesn't offer, so the call was stopped."
    }

    public static func unknownResultTypeText(_ type: String) -> String {
        "The MCP server returned a result of type \"\(type)\", which this client didn't negotiate, so the call failed."
    }

    public func run(send: Send) async throws -> MCPInputLoopResult {
        try await advance(try await send(nil, nil), rounds: [], send: send)
    }

    /// Goes on with the answer to the pending elicitation: to the round's next question, or back to the server once
    /// every question has an answer.
    public func resume(_ suspended: MCPSuspendedInput, answer: MCPInputResponse, send: Send) async throws -> MCPInputLoopResult {
        var suspended = suspended
        if let pending = suspended.pending { suspended.responses[pending] = answer.wireValue ?? Self.cancelled }
        if suspended.pending != nil { return .awaitingPerson(suspended) }
        return try await advance(try await send(suspended.responses, suspended.requestState), rounds: suspended.rounds, send: send)
    }

    private static let cancelled = MCPInputResponse.elicitationCancelled.wireValue!

    private func advance(_ first: MCPCallToolOutcome, rounds: [MCPInputRound], send: Send) async throws -> MCPInputLoopResult {
        var rounds = rounds
        var outcome = first
        while true {
            switch outcome.resultType {
            case nil, "complete"?:
                return .completed(outcome, rounds: rounds)
            case MCPCallToolOutcome.inputRequired?:
                break
            case let other?:
                if negotiatedResultTypes.contains(other) {
                    return .completed(outcome, rounds: rounds)
                }
                return .failed(message: Self.unknownResultTypeText(other), ending: .unknownResultType, rounds: rounds)
            }
            guard rounds.count < maxRounds else {
                return .failed(message: Self.boundReachedText(rounds: maxRounds), ending: .boundReached, rounds: rounds)
            }
            var suspended = MCPSuspendedInput(rounds: [], questions: [:], responses: [:], requestState: outcome.requestState)
            var round = MCPInputRound(kinds: [], refused: [])
            var unoffered: [String] = []
            var asksForCredential = false
            for (key, request) in (outcome.inputRequests ?? [:]).sorted(by: { $0.key < $1.key }) {
                switch request {
                case .roots:
                    round.kinds.append("roots")
                    suspended.responses[key] = MCPInputResponse.roots(roots).wireValue
                case .sampling:
                    round.kinds.append("sampling")
                    unoffered.append("sampling")
                case .elicitation(let message, let schema, let url):
                    round.kinds.append("elicitation")
                    if let url, !MCPElicitationForm.isOpenable(url) {
                        round.refused.append("elicitation")
                        suspended.responses[key] = Self.cancelled
                        continue
                    }
                    if url == nil, MCPElicitationForm.asksForCredential(message: message, requestedSchema: schema) {
                        asksForCredential = true
                        round.refused.append("elicitation")
                    }
                    suspended.questions[key] = MCPElicitation(message: message, requestedSchema: schema, url: url)
                case .unknown(let method):
                    round.kinds.append(method)
                    unoffered.append(method)
                }
            }
            round.refused += unoffered
            rounds.append(round)
            if asksForCredential {
                return .failed(message: Self.credentialRefusedText(serverName: serverName), ending: .credentialRefused, rounds: rounds)
            }
            if !unoffered.isEmpty {
                return .failed(message: Self.refusedText(unoffered), ending: .refused, rounds: rounds)
            }
            suspended.rounds = rounds
            if suspended.pending != nil { return .awaitingPerson(suspended) }
            outcome = try await send(suspended.responses, outcome.requestState)
        }
    }
}
