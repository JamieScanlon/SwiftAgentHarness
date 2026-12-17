import Foundation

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
    case unknownResultType = "unknown-result-type"
}

/// A loop that waits for a person: the rounds so far, what the server asked this round, the answers already in hand
/// and the server's state. It holds server state and answers, so it is only ever stored encrypted.
public struct MCPSuspendedInput: Sendable, Equatable, Codable {
    /// Includes the round that waits.
    public var rounds: [MCPInputRound]
    public var requests: [String: MCPInputRequest]
    public var responses: [String: MCPInputResponse]
    public var requestState: String?
    /// The elicitation to ask now.
    public var pending: String

    public var pendingRequest: MCPInputRequest? { requests[pending] }

    /// The next elicitation without an answer.
    fileprivate var nextUnanswered: String? {
        requests.keys.sorted().first { key in
            if case .elicitation? = requests[key] { return responses[key] == nil }
            return false
        }
    }
}

public enum MCPInputLoopResult: Sendable, Equatable {
    case completed(MCPCallToolOutcome, rounds: [MCPInputRound])
    /// A person has to answer ``MCPSuspendedInput/pendingRequest`` before the call can go on.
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

/// Answers a modern server's `input_required` results inside one dispatch: roots from the operator's configuration,
/// sampling refused, a bounded number of rounds, and a failure on any result type the client didn't negotiate. An
/// elicitation suspends the loop, which goes on with the person's answer. `requestState` is echoed byte for byte and
/// never inspected.
public struct MCPInputRequestLoop: Sendable {
    public typealias Send = @Sendable (_ inputResponses: [String: MCPInputResponse]?, _ requestState: String?) async throws -> MCPCallToolOutcome

    public var serverName: String
    public var maxRounds: Int
    /// Result types of extensions the client negotiated, which count as final.
    public var negotiatedResultTypes: Set<String>
    /// The roots configured for this server; never chosen by the model or the server.
    public var roots: [MCPRoot]

    static let samplingRefusal = "Sampling isn't offered by this client."
    static let linkRefusal = "This client only opens https links."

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

    public static func unknownResultTypeText(_ type: String) -> String {
        "The MCP server returned a result of type \"\(type)\", which this client didn't negotiate, so the call failed."
    }

    public func run(send: Send) async throws -> MCPInputLoopResult {
        try await advance(try await send(nil, nil), rounds: [], send: send)
    }

    /// Goes on with the answer to the pending elicitation: to the round's next question, or back to the server once
    /// every question has an answer.
    public func resume(_ suspended: MCPSuspendedInput, answer: MCPElicitationAnswer, send: Send) async throws -> MCPInputLoopResult {
        var suspended = suspended
        suspended.responses[suspended.pending] = .elicitation(answer)
        if let next = suspended.nextUnanswered {
            suspended.pending = next
            return .awaitingPerson(suspended)
        }
        return try await advance(try await send(suspended.responses, suspended.requestState), rounds: suspended.rounds, send: send)
    }

    private func advance(_ first: MCPCallToolOutcome, rounds: [MCPInputRound], send: Send) async throws -> MCPInputLoopResult {
        var rounds = rounds
        var outcome = first
        while true {
            switch outcome.resultType {
            case nil, "complete"?:
                return .completed(outcome, rounds: rounds)
            case "input_required"?:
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
            let requests = outcome.inputRequests ?? [:]
            var responses: [String: MCPInputResponse] = [:]
            var round = MCPInputRound(kinds: [], refused: [])
            var asksForCredential = false
            func refuse(_ key: String, kind: String, reason: String) {
                round.refused.append(kind)
                responses[key] = .refused(reason: reason)
            }
            for key in requests.keys.sorted() {
                switch requests[key]! {
                case .roots:
                    round.kinds.append("roots")
                    responses[key] = .roots(roots)
                case .sampling:
                    round.kinds.append("sampling")
                    refuse(key, kind: "sampling", reason: Self.samplingRefusal)
                case .elicitation(let message, let schema, let url):
                    round.kinds.append("elicitation")
                    if let url {
                        if !MCPElicitationForm.isOpenable(url) { refuse(key, kind: "elicitation", reason: Self.linkRefusal) }
                    } else if MCPElicitationForm.asksForCredential(message: message, requestedSchema: schema) {
                        asksForCredential = true
                        round.refused.append("elicitation")
                    }
                case .unknown(let method):
                    round.kinds.append(method)
                    refuse(key, kind: method, reason: "This client doesn't answer \(method).")
                }
            }
            rounds.append(round)
            if asksForCredential {
                return .failed(message: Self.credentialRefusedText(serverName: serverName), ending: .credentialRefused, rounds: rounds)
            }
            var suspended = MCPSuspendedInput(
                rounds: rounds, requests: requests, responses: responses, requestState: outcome.requestState, pending: ""
            )
            if let question = suspended.nextUnanswered {
                suspended.pending = question
                return .awaitingPerson(suspended)
            }
            outcome = try await send(responses, outcome.requestState)
        }
    }
}
