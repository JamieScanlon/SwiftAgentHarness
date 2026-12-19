import Foundation
import Vapor

/// Session context for in-process REST loopback (mirrors ``ClientSessionMiddleware`` + Bearer owner).
public struct EmbeddedHarnessAPISession: Sendable, Equatable {
    public var connectionNamespace: UUID?
    public var authorizationHeader: String?

    public init(connectionNamespace: UUID? = nil, authorizationHeader: String? = nil) {
        self.connectionNamespace = connectionNamespace
        self.authorizationHeader = authorizationHeader
    }
}

public struct EmbeddedSendMessageRequest: Sendable {
    public var message: String
    public var imageNames: [String]
    public var includeTools: Bool
    public var includeAgents: Bool
    public var expectedPreviousTailHarnessMessageID: UUID?
    public var inputTrust: String?
    public var ifMatch: String?
    public var originSurface: String?
    public var originSenderID: String?
    /// Sender-scoped **self-restriction**: `true` asserts the human behind this send is *not* the
    /// conversation owner. Deliberately negative-only — this value crosses an unauthenticated
    /// request body, so a caller may only ever lower its own privilege, never claim ownership.
    public var originSenderIsNonOwner: Bool?
    /// Surface-class self-restriction: trigger fires send `trigger`, channel arrivals `channel`.
    public var inputOrigin: InputOrigin?
    /// How to admit the input if a run is in flight; `nil` uses the conversation's policy.
    public var delivery: InputDelivery?
    public var kind: InputKind
    /// Sent as the `Idempotency-Key` header.
    public var idempotencyKey: String?
    /// The automation that fired this send. It stays in process: it travels beside the request, never in its body, so
    /// no network client can claim to be an automation.
    public var automation: AutomationReference?

    public init(
        message: String,
        imageNames: [String] = [],
        includeTools: Bool = true,
        includeAgents: Bool = true,
        expectedPreviousTailHarnessMessageID: UUID? = nil,
        inputTrust: String? = nil,
        ifMatch: String? = nil,
        originSurface: String? = nil,
        originSenderID: String? = nil,
        originSenderIsNonOwner: Bool? = nil,
        inputOrigin: InputOrigin? = nil,
        delivery: InputDelivery? = nil,
        kind: InputKind = .message,
        idempotencyKey: String? = nil,
        automation: AutomationReference? = nil
    ) {
        self.message = message
        self.imageNames = imageNames
        self.includeTools = includeTools
        self.includeAgents = includeAgents
        self.expectedPreviousTailHarnessMessageID = expectedPreviousTailHarnessMessageID
        self.inputTrust = inputTrust
        self.ifMatch = ifMatch
        self.originSurface = originSurface
        self.originSenderID = originSenderID
        self.originSenderIsNonOwner = originSenderIsNonOwner
        self.inputOrigin = inputOrigin
        self.delivery = delivery
        self.kind = kind
        self.idempotencyKey = idempotencyKey
        self.automation = automation
    }
}

/// What `POST /messages` did: `started` (`201`, with run and message ids) or `steer`/`followup` (`202`, queued).
public struct EmbeddedSendMessageResult: Sendable, Equatable {
    public var disposition: String
    public var inputID: UUID?
    public var runID: UUID?
    public var messageID: UUID?
    public var targetRunID: UUID?
    public var position: Int?

    public init(runID: UUID, messageID: UUID, inputID: UUID? = nil) {
        self.disposition = "started"
        self.inputID = inputID
        self.runID = runID
        self.messageID = messageID
        self.targetRunID = nil
        self.position = nil
    }

    public init(queued delivery: InputDelivery, inputID: UUID, targetRunID: UUID?, position: Int) {
        self.disposition = delivery.rawValue
        self.inputID = inputID
        self.runID = nil
        self.messageID = nil
        self.targetRunID = targetRunID
        self.position = position
    }

    public var isQueued: Bool { disposition != "started" }
}

public struct EmbeddedCreateConversationRequest: Sendable {
    public var modelRef: String
    public var userSystemPrompt: String
    public var topic: String?
    public var description: String?

    public init(
        modelRef: String,
        userSystemPrompt: String = "",
        topic: String? = nil,
        description: String? = nil
    ) {
        self.modelRef = modelRef
        self.userSystemPrompt = userSystemPrompt
        self.topic = topic
        self.description = description
    }
}

/// In-process mutation door: same REST routes and handler pipeline as socket clients.
public protocol HarnessMutationTransporting: Sendable {
    func createConversation(
        session: EmbeddedHarnessAPISession,
        request: EmbeddedCreateConversationRequest
    ) async throws -> UUID

    func sendMessage(
        session: EmbeddedHarnessAPISession,
        conversationID: UUID,
        request: EmbeddedSendMessageRequest
    ) async throws -> EmbeddedSendMessageResult

    func patchConversation(
        session: EmbeddedHarnessAPISession,
        conversationID: UUID,
        patch: ConversationPatch,
        ifMatch: String?
    ) async throws

    func resolveExecApproval(
        session: EmbeddedHarnessAPISession,
        approvalID: String,
        approved: Bool,
        durable: Bool,
        reason: String?
    ) async throws

    func cancelRun(
        session: EmbeddedHarnessAPISession,
        conversationID: UUID,
        runID: UUID,
        ifMatch: String?
    ) async throws
}

public enum HarnessMutationTransportError: Error, Sendable, Equatable {
    case notConfigured
    case unexpectedStatus(HTTPResponseStatus)
    case invalidResponse
}

/// Composition-root holder for the embedded mutation transport.
public actor HarnessMutationTransportHolder {
    public static let shared = HarnessMutationTransportHolder()

    private var transport: (any HarnessMutationTransporting)?

    private init() {}

    public func setTransport(_ transport: (any HarnessMutationTransporting)?) {
        self.transport = transport
    }

    public func currentTransport() -> (any HarnessMutationTransporting)? {
        transport
    }
}
