import Foundation

/// Puts an MCP server's elicitation to a person and returns their answer. There is no implementation for runs with
/// nobody present: the loop fails the call instead.
public protocol MCPElicitationAnswering: Sendable {
    func answer(serverName: String, message: String, requestedSchema: MCPValue?, url: String?) async -> MCPElicitationAnswer
}

/// How one input round ended, for the tool's details and the counters.
public struct MCPInputRound: Sendable, Equatable {
    /// The kinds asked for this round: `elicitation`, `roots`, `sampling` or the unknown method's name.
    public var kinds: [String]
    public var refused: [String]
}

public enum MCPInputLoopEnding: String, Sendable, Equatable {
    case complete
    case boundReached = "bound-reached"
    case unattended
    case unknownResultType = "unknown-result-type"
}

public enum MCPInputLoopResult: Sendable, Equatable {
    case completed(MCPCallToolOutcome, rounds: [MCPInputRound])
    /// The call failed with a fixed message for the model.
    case failed(message: String, ending: MCPInputLoopEnding, rounds: [MCPInputRound])

    public var rounds: [MCPInputRound] {
        switch self {
        case .completed(_, let rounds), .failed(_, _, let rounds): return rounds
        }
    }

    public var ending: MCPInputLoopEnding {
        switch self {
        case .completed: return .complete
        case .failed(_, let ending, _): return ending
        }
    }
}

/// Answers a modern server's `input_required` results inside one dispatch: roots from the operator's configuration,
/// elicitation from a person, sampling refused, a bounded number of rounds, and a failure on any result type the
/// client didn't negotiate. `requestState` is echoed byte for byte and never inspected.
public struct MCPInputRequestLoop: Sendable {
    public typealias Send = @Sendable (_ inputResponses: [String: MCPInputResponse]?, _ requestState: String?) async throws -> MCPCallToolOutcome

    public var maxRounds: Int
    /// Result types of extensions the client negotiated, which count as final.
    public var negotiatedResultTypes: Set<String>
    /// The roots configured for this server; never chosen by the model or the server.
    public var roots: [MCPRoot]
    /// `nil` when nobody can answer, such as an unattended run.
    public var elicitor: (any MCPElicitationAnswering)?

    static let samplingRefusal = "Sampling isn't offered by this client."

    public init(
        maxRounds: Int = 10,
        negotiatedResultTypes: Set<String> = [],
        roots: [MCPRoot] = [],
        elicitor: (any MCPElicitationAnswering)? = nil
    ) {
        self.maxRounds = maxRounds
        self.negotiatedResultTypes = negotiatedResultTypes
        self.roots = roots
        self.elicitor = elicitor
    }

    public static func boundReachedText(rounds: Int) -> String {
        "The MCP server kept asking for input after \(rounds) rounds, so the call was stopped."
    }

    public static let unattendedText = "The MCP server needs input from a person to finish this call, and nobody is present to answer."

    public static func unknownResultTypeText(_ type: String) -> String {
        "The MCP server returned a result of type \"\(type)\", which this client didn't negotiate, so the call failed."
    }

    public func run(serverName: String, send: Send) async throws -> MCPInputLoopResult {
        var rounds: [MCPInputRound] = []
        var outcome = try await send(nil, nil)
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
            for key in requests.keys.sorted() {
                switch requests[key]! {
                case .roots:
                    round.kinds.append("roots")
                    responses[key] = .roots(roots)
                case .sampling:
                    round.kinds.append("sampling")
                    round.refused.append("sampling")
                    responses[key] = .refused(reason: Self.samplingRefusal)
                case .elicitation(let message, let schema, let url):
                    round.kinds.append("elicitation")
                    guard let elicitor else {
                        rounds.append(round)
                        return .failed(message: Self.unattendedText, ending: .unattended, rounds: rounds)
                    }
                    responses[key] = .elicitation(
                        await elicitor.answer(serverName: serverName, message: message, requestedSchema: schema, url: url)
                    )
                case .unknown(let method):
                    round.kinds.append(method)
                    round.refused.append(method)
                    responses[key] = .refused(reason: "This client doesn't answer \(method).")
                }
            }
            rounds.append(round)
            outcome = try await send(responses, outcome.requestState)
        }
    }
}
