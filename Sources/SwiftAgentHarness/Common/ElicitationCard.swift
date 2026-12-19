import EasyJSON
import Foundation
import SwiftAgentKit

/// A question a third party (an MCP server) asks through a tool call, for a surface to show a person.
///
/// The call waits on it parked. Answer it by signalling ``id`` on the run: `POST
/// /conversations/{conversationID}/runs/{runID}/signals/{id}` with an ``ElicitationAnswer`` as the value. The answer
/// goes back to the server that asked and nowhere else.
public struct ElicitationCard: Codable, Sendable, Equatable {
    public enum FieldType: String, Codable, Sendable {
        case string, number, integer, boolean
        /// Any number of ``Field/options``.
        case multiselect
    }

    public struct Option: Codable, Sendable, Equatable {
        public var value: String
        public var label: String

        public init(value: String, label: String) {
            self.value = value
            self.label = label
        }
    }

    public struct Field: Codable, Sendable, Equatable {
        public var name: String
        public var label: String
        public var description: String?
        public var type: FieldType
        public var required: Bool
        /// The allowed values, when the server listed them.
        public var options: [Option]?
        /// `email`, `uri`, `date` or `date-time`.
        public var format: String?
        public var defaultValue: JSONValue?

        public init(
            name: String,
            label: String,
            description: String? = nil,
            type: FieldType = .string,
            required: Bool = false,
            options: [Option]? = nil,
            format: String? = nil,
            defaultValue: JSONValue? = nil
        ) {
            self.name = name
            self.label = label
            self.description = description
            self.type = type
            self.required = required
            self.options = options
            self.format = format
            self.defaultValue = defaultValue
        }
    }

    /// The signal key that answers it.
    public var id: String
    /// The server that asks, as the operator configured it.
    public var serverName: String
    /// The harness's own line: who asks. Everything from the server is below it.
    public var heading: String
    /// The server's words. Show them as untrusted and never as the harness's own.
    public var untrustedMessage: String
    /// The form to fill in, in the order to show it; labels and descriptions are the server's words too.
    public var fields: [Field]
    /// A link to open instead of a form, such as a sign-in. Show its host before the person opens it.
    public var url: String?
    /// The harness's note on why it asks again, when the last answer didn't fit the form.
    public var notice: String?
    /// Where the answer goes; filled in when the card is shown.
    public var conversationID: UUID?
    public var runID: UUID?
    /// When the question lapses, in Unix milliseconds.
    public var expiresAtMs: Int64?

    public init(
        id: String,
        serverName: String,
        heading: String,
        untrustedMessage: String,
        fields: [Field] = [],
        url: String? = nil,
        notice: String? = nil,
        conversationID: UUID? = nil,
        runID: UUID? = nil,
        expiresAtMs: Int64? = nil
    ) {
        self.id = id
        self.serverName = serverName
        self.heading = heading
        self.untrustedMessage = untrustedMessage
        self.fields = fields
        self.url = url
        self.notice = notice
        self.conversationID = conversationID
        self.runID = runID
        self.expiresAtMs = expiresAtMs
    }

    /// The card in one block of text, for a surface with nothing better.
    public var textFallback: String {
        var lines = [heading]
        if let notice { lines.append(notice) }
        lines.append("The server says: \"\(untrustedMessage)\"")
        if let url { lines.append("Link: \(url)") }
        for field in fields {
            var line = "- \(field.label)"
            if let options = field.options { line += " (\(options.map(\.label).joined(separator: ", ")))" }
            if field.required { line += ", required" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

/// Body of `GET /conversations/{id}/elicitations`.
public struct PendingElicitationsResponse: Codable, Sendable, Equatable {
    public var elicitations: [ElicitationCard]

    public init(elicitations: [ElicitationCard]) {
        self.elicitations = elicitations
    }
}

/// A person's answer to an ``ElicitationCard``: the value of the signal that answers it.
public struct ElicitationAnswer: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case accept, decline, cancel
    }

    public var action: Action
    /// The form's values by field name, with `accept`.
    public var content: JSON?

    public init(action: Action, content: JSON? = nil) {
        self.action = action
        self.content = content
    }

    public init?(_ value: JSON) {
        guard case .object(let fields) = value, case .string(let raw)? = fields["action"], let action = Action(rawValue: raw)
        else { return nil }
        self.init(action: action, content: fields["content"])
    }

    public var json: JSON {
        var fields: [String: JSON] = ["action": .string(action.rawValue)]
        if let content { fields["content"] = content }
        return .object(fields)
    }

    public static func == (lhs: ElicitationAnswer, rhs: ElicitationAnswer) -> Bool {
        lhs.action == rhs.action && lhs.content.map(JSONValue.init) == rhs.content.map(JSONValue.init)
    }
}

/// How an elicitation ended, which is all the conversation's events say about it.
public enum ElicitationOutcome: String, Codable, Sendable {
    case answered, declined, expired
    /// The person sent a message instead.
    case superseded
    /// The run was cancelled.
    case cancelled

    init(reason: ParkWakeReason, signal: JSON?) {
        switch reason {
        case .signal:
            self = signal.flatMap(ElicitationAnswer.init).map { $0.action == .accept ? .answered : .declined } ?? .answered
        case .superseded: self = .superseded
        case .cancelled: self = .cancelled
        case .until, .deadline, .children: self = .expired
        }
    }
}
