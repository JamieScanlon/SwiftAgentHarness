import Foundation

struct ChatRequest: Codable {

    let conversationID: String?
    /// Input text. Empty for `kind: "continue"`, which carries no content.
    let message: String
    let imageNames: [String]
    let includeTools: Bool?
    let includeAgents: Bool?
    /// Optional optimistic-append guard: must match the harness-visible id of the current active transcript tail (`Message.id` from list messages).
    let expectedPreviousTailHarnessMessageID: UUID?
    /// Optional user-input trust (same JSON key and semantics as SwiftAgentKit ``Message`` / `inputTrust`).
    let inputTrust: String?
    /// Optional interactive surface provenance (trigger/channel hosts).
    let originSurface: String?
    /// Optional sender id for provenance.
    let originSenderID: String?
    /// Optional sender-scoped **self-restriction**: `true` asserts the human behind this request is
    /// *not* the conversation owner.
    ///
    /// Negative-only by design. This field is attacker-controllable like every other field in this
    /// body, so it may only ever *lower* the sender's privilege. The affirmative verdict is resolved
    /// server-side from the authenticated principal and is never read from the wire — otherwise any
    /// caller that can reach `/api` could assert ownership and walk through control-plane tool
    /// policy.
    let originSenderIsNonOwner: Bool?
    /// `message` (default) or `continue`.
    let kind: InputKind?
    /// How to admit the input if a run is in flight. `nil` uses the conversation's `inputQueuePolicy`.
    let delivery: InputDelivery?
    /// Per-run overrides. Any of them makes a steer ineligible.
    let runOptions: ChatRequestRunOptions?
    /// Surface-class **self-restriction**: a trigger host marks its fires `trigger` so they never steer, and a
    /// channel host marks channel arrivals `channel`. Like `originSenderIsNonOwner`, it can only narrow what the
    /// input may do; a value that would widen it is ignored.
    let inputOrigin: InputOrigin?
    /// Body spelling of the `Idempotency-Key` header. Both present and different is `400 RequestIdMismatch`.
    let requestId: String?

    init(
        conversationID: String?,
        message: String,
        imageNames: [String],
        includeTools: Bool?,
        includeAgents: Bool?,
        expectedPreviousTailHarnessMessageID: UUID?,
        inputTrust: String?,
        originSurface: String?,
        originSenderID: String?,
        originSenderIsNonOwner: Bool?,
        kind: InputKind? = nil,
        delivery: InputDelivery? = nil,
        runOptions: ChatRequestRunOptions? = nil,
        inputOrigin: InputOrigin? = nil,
        requestId: String? = nil
    ) {
        self.conversationID = conversationID
        self.message = message
        self.imageNames = imageNames
        self.includeTools = includeTools
        self.includeAgents = includeAgents
        self.expectedPreviousTailHarnessMessageID = expectedPreviousTailHarnessMessageID
        self.inputTrust = inputTrust
        self.originSurface = originSurface
        self.originSenderID = originSenderID
        self.originSenderIsNonOwner = originSenderIsNonOwner
        self.kind = kind
        self.delivery = delivery
        self.runOptions = runOptions
        self.inputOrigin = inputOrigin
        self.requestId = requestId
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID
        case message
        case content
        case imageNames
        case includeTools
        case includeAgents
        case expectedPreviousTailHarnessMessageID
        case inputTrust
        case originSurface
        case originSenderID
        case originSenderIsNonOwner
        case kind
        case delivery
        case runOptions
        case inputOrigin
        case requestId
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try container.decodeIfPresent(String.self, forKey: .conversationID)
        let message = try container.decodeIfPresent(String.self, forKey: .message)
        let content = try? container.decodeIfPresent(String.self, forKey: .content)
        self.message = message ?? content ?? ""
        imageNames = try container.decodeIfPresent([String].self, forKey: .imageNames) ?? []
        includeTools = try container.decodeIfPresent(Bool.self, forKey: .includeTools)
        includeAgents = try container.decodeIfPresent(Bool.self, forKey: .includeAgents)
        expectedPreviousTailHarnessMessageID = try container.decodeIfPresent(UUID.self, forKey: .expectedPreviousTailHarnessMessageID)
        inputTrust = try container.decodeIfPresent(String.self, forKey: .inputTrust)
        originSurface = try container.decodeIfPresent(String.self, forKey: .originSurface)
        originSenderID = try container.decodeIfPresent(String.self, forKey: .originSenderID)
        originSenderIsNonOwner = try container.decodeIfPresent(Bool.self, forKey: .originSenderIsNonOwner)
        kind = try container.decodeIfPresent(InputKind.self, forKey: .kind)
        delivery = try container.decodeIfPresent(InputDelivery.self, forKey: .delivery)
        runOptions = try container.decodeIfPresent(ChatRequestRunOptions.self, forKey: .runOptions)
        inputOrigin = try container.decodeIfPresent(InputOrigin.self, forKey: .inputOrigin)
        requestId = try container.decodeIfPresent(String.self, forKey: .requestId)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(conversationID, forKey: .conversationID)
        try container.encode(message, forKey: .message)
        try container.encode(imageNames, forKey: .imageNames)
        try container.encodeIfPresent(includeTools, forKey: .includeTools)
        try container.encodeIfPresent(includeAgents, forKey: .includeAgents)
        try container.encodeIfPresent(expectedPreviousTailHarnessMessageID, forKey: .expectedPreviousTailHarnessMessageID)
        try container.encodeIfPresent(inputTrust, forKey: .inputTrust)
        try container.encodeIfPresent(originSurface, forKey: .originSurface)
        try container.encodeIfPresent(originSenderID, forKey: .originSenderID)
        try container.encodeIfPresent(originSenderIsNonOwner, forKey: .originSenderIsNonOwner)
        try container.encodeIfPresent(kind, forKey: .kind)
        try container.encodeIfPresent(delivery, forKey: .delivery)
        try container.encodeIfPresent(runOptions, forKey: .runOptions)
        try container.encodeIfPresent(inputOrigin, forKey: .inputOrigin)
        try container.encodeIfPresent(requestId, forKey: .requestId)
    }
}

/// `runOptions` on `POST /conversations/{id}/messages`.
struct ChatRequestRunOptions: Codable, Sendable, Equatable {
    /// Model slug for this run only.
    var model: String?
    var maxIterations: Int?
    var toolWhitelist: [String]?

    var pendingInputRunOptions: PendingInputRunOptions {
        PendingInputRunOptions(modelSlug: model, maxIterations: maxIterations, toolWhitelist: toolWhitelist)
    }
}
