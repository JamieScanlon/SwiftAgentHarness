import Foundation

/// A masked credential prompt. Surfaces that can render a masked field with transport straight to the harness render
/// it natively; every other surface gets a link to one that can, never a text prompt.
public struct SecretInputBlock: Codable, Sendable, Equatable {
    public struct Requester: Codable, Sendable, Equatable {
        public var agent: String
        public var conversation: String
        public init(agent: String, conversation: String) {
            self.agent = agent
            self.conversation = conversation
        }
    }

    public struct Destinations: Codable, Sendable, Equatable {
        public var hosts: [String]
        public var origins: [String]
        public var editable: Bool
        public init(hosts: [String], origins: [String], editable: Bool = true) {
            self.hosts = hosts
            self.origins = origins
            self.editable = editable
        }
    }

    public struct Existing: Codable, Sendable, Equatable {
        public var updatedAt: Date
        public var updatedBy: String
        public init(updatedAt: Date, updatedBy: String) {
            self.updatedAt = updatedAt
            self.updatedBy = updatedBy
        }
    }

    public struct Field: Codable, Sendable, Equatable {
        public enum ID: String, Codable, Sendable { case identifier, secret, code }
        public var id: ID
        public var masked: Bool
        public var multiline: Bool
        public init(id: ID, masked: Bool) {
            self.id = id
            self.masked = masked
            self.multiline = false
        }
    }

    public var requestId: String
    public var label: String
    public var requester: Requester
    public var reason: String
    public var destinations: Destinations
    public var existing: Existing?
    public var fields: [Field]
    /// A trusted surface that renders the masked field, for surfaces that can't.
    public var answerURL: String?

    public init(
        requestId: String,
        label: String,
        requester: Requester,
        reason: String,
        destinations: Destinations,
        existing: Existing? = nil,
        fields: [Field] = [Field(id: .secret, masked: true)],
        answerURL: String? = nil
    ) {
        self.requestId = requestId
        self.label = label
        self.requester = requester
        self.reason = reason
        self.destinations = destinations
        self.existing = existing
        self.fields = fields
        self.answerURL = answerURL
    }

    /// The degradation: a link, or a visible blocker when there is nowhere to link to. Never a request for the value.
    public var textFallback: String {
        if let answerURL {
            return "\(label) is needed: \(reason). Enter it here (not in chat): \(answerURL)"
        }
        return "\(label) is needed: \(reason). This surface can't take a credential safely, so the request was cancelled. Store it with the CLI or the settings page."
    }
}
