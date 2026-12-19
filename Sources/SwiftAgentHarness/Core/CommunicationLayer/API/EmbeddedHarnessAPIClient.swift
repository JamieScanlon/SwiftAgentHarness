import Foundation
import NIOCore
import Vapor

struct EmbeddedLoopbackHTTPResponse: Sendable {
    var status: HTTPResponseStatus
    var headers: HTTPHeaders
    var body: ByteBuffer

    init(status: HTTPResponseStatus, headers: HTTPHeaders, body: ByteBuffer) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public actor EmbeddedHarnessAPIClient: HarnessMutationTransporting {
    private let app: Application

    init(app: Application) {
        self.app = app
    }

    @discardableResult
    func send(
        method: HTTPMethod,
        path: String,
        session: EmbeddedHarnessAPISession,
        headers additionalHeaders: HTTPHeaders = [:],
        body: ByteBuffer? = nil,
        source: InProcessInputSource? = nil
    ) async throws -> EmbeddedLoopbackHTTPResponse {
        let normalizedPath = Self.normalizeAPIPath(path)
        var headers = additionalHeaders
        if let namespace = session.connectionNamespace {
            headers.replaceOrAdd(name: "X-SAH-Client-Session", value: namespace.uuidString)
        }
        if let authorization = session.authorizationHeader {
            headers.replaceOrAdd(name: .authorization, value: authorization)
        }
        return try await EmbeddedHarnessInProcessHTTP.perform(
            app: app,
            method: method,
            path: normalizedPath,
            headers: headers,
            body: body ?? ByteBufferAllocator().buffer(capacity: 0),
            source: source
        )
    }

    public func createConversation(
        session: EmbeddedHarnessAPISession,
        request: EmbeddedCreateConversationRequest
    ) async throws -> UUID {
        let payload: [String: Any?] = [
            "modelRef": request.modelRef,
            "userSystemPrompt": request.userSystemPrompt,
            "topic": request.topic,
            "description": request.description,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload.compactMapValues { $0 })
        var headers = HTTPHeaders()
        headers.contentType = .json
        let response = try await send(
            method: .POST,
            path: "/api/conversations",
            session: session,
            headers: headers,
            body: ByteBuffer(data: data)
        )
        guard response.status == .ok else {
            throw HarnessMutationTransportError.unexpectedStatus(response.status)
        }
        let body = Data(response.body.readableBytesView)
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let idString = json["conversationID"] as? String,
              let id = UUID(uuidString: idString)
        else {
            throw HarnessMutationTransportError.invalidResponse
        }
        return id
    }

    public func sendMessage(
        session: EmbeddedHarnessAPISession,
        conversationID: UUID,
        request: EmbeddedSendMessageRequest
    ) async throws -> EmbeddedSendMessageResult {
        var headers = HTTPHeaders()
        headers.contentType = .json
        var ifMatch = request.ifMatch
        if ifMatch == nil {
            ifMatch = try await EmbeddedHarnessAPIPreconditionSupport.messageTailIfMatch(
                client: self,
                session: session,
                conversationID: conversationID
            )
        }
        if let ifMatch {
            headers.replaceOrAdd(name: .ifMatch, value: ifMatch)
        }
        if let idempotencyKey = request.idempotencyKey {
            headers.replaceOrAdd(name: APIInputAdmissionHTTP.idempotencyKeyHeader, value: idempotencyKey)
        }
        let source = InProcessInputSource(
            trust: TrustLevel.decoding(stored: request.inputTrust) ?? .userDirect,
            surface: request.originSurface ?? InteractiveSurfaceID.cli,
            senderID: request.originSenderID,
            automation: request.automation
        )
        let chatRequest = ChatRequest(
            conversationID: conversationID.uuidString,
            message: request.message,
            imageNames: request.imageNames,
            includeTools: request.includeTools,
            includeAgents: request.includeAgents,
            expectedPreviousTailHarnessMessageID: request.expectedPreviousTailHarnessMessageID,
            inputTrust: source.trust?.rawValue,
            originSurface: source.surface,
            originSenderID: source.senderID,
            originSenderIsNonOwner: request.originSenderIsNonOwner,
            kind: request.kind == .message ? nil : request.kind,
            delivery: request.delivery,
            inputOrigin: request.inputOrigin
        )
        let encoder = JSONEncoder()
        let data = try encoder.encode(chatRequest)
        let response = try await send(
            method: .POST,
            path: "/api/conversations/\(conversationID.uuidString)/messages",
            session: session,
            headers: headers,
            body: ByteBuffer(data: data),
            source: source
        )
        guard response.status == .created || response.status == .ok || response.status == .accepted else {
            throw HarnessMutationTransportError.unexpectedStatus(response.status)
        }
        let body = Data(response.body.readableBytesView)
        if let decoded = try? JSONDecoder().decode(AppendInputResponseBody.self, from: body) {
            switch decoded.appendInputDisposition {
            case let .started(inputID, runID, messageID)?:
                return EmbeddedSendMessageResult(runID: runID, messageID: messageID, inputID: inputID)
            case let .queued(delivery, inputID, targetRunID, position)?:
                return EmbeddedSendMessageResult(queued: delivery, inputID: inputID, targetRunID: targetRunID, position: position)
            case nil:
                break
            }
        }
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let runString = json["runId"] as? String ?? json["runID"] as? String,
              let messageString = json["messageId"] as? String ?? json["messageID"] as? String,
              let runID = UUID(uuidString: runString),
              let messageID = UUID(uuidString: messageString)
        else {
            throw HarnessMutationTransportError.invalidResponse
        }
        return EmbeddedSendMessageResult(runID: runID, messageID: messageID)
    }

    public func patchConversation(
        session: EmbeddedHarnessAPISession,
        conversationID: UUID,
        patch: ConversationPatch,
        ifMatch: String?
    ) async throws {
        let data = try JSONEncoder().encode(patch)
        var headers = HTTPHeaders()
        headers.contentType = .json
        var ifMatch = ifMatch
        if ifMatch == nil {
            ifMatch = try await EmbeddedHarnessAPIPreconditionSupport.conversationControlPlaneIfMatch(
                client: self,
                session: session,
                conversationID: conversationID
            )
        }
        if let ifMatch {
            headers.replaceOrAdd(name: .ifMatch, value: ifMatch)
        }
        let response = try await send(
            method: .PATCH,
            path: "/api/conversations/\(conversationID.uuidString)",
            session: session,
            headers: headers,
            body: ByteBuffer(data: data)
        )
        guard response.status == .ok else {
            throw HarnessMutationTransportError.unexpectedStatus(response.status)
        }
    }

    public func resolveExecApproval(
        session: EmbeddedHarnessAPISession,
        approvalID: String,
        approved: Bool,
        durable: Bool,
        reason: String?
    ) async throws {
        try await resolveExecApproval(
            session: session, approvalID: approvalID, approved: approved, durable: durable, reason: reason, answeredOffTarget: false
        )
    }

    /// `answeredOffTarget` says the answer came from away from what the approval is about, such as a phone
    /// answering for a Mac.
    public func resolveExecApproval(
        session: EmbeddedHarnessAPISession,
        approvalID: String,
        approved: Bool,
        durable: Bool,
        reason: String?,
        answeredOffTarget: Bool
    ) async throws {
        struct Body: Encodable {
            var approved: Bool
            var durable: Bool
            var reason: String?
            var answeredOffTarget: Bool
        }
        let data = try JSONEncoder().encode(Body(approved: approved, durable: durable, reason: reason, answeredOffTarget: answeredOffTarget))
        var headers = HTTPHeaders()
        headers.contentType = .json
        let response = try await send(
            method: .POST,
            path: "/api/exec-approvals/\(approvalID)",
            session: session,
            headers: headers,
            body: ByteBuffer(data: data)
        )
        guard response.status == .ok else {
            throw HarnessMutationTransportError.unexpectedStatus(response.status)
        }
    }

    public func cancelRun(
        session: EmbeddedHarnessAPISession,
        conversationID: UUID,
        runID: UUID,
        ifMatch: String?
    ) async throws {
        let payload = ["runId": runID.uuidString]
        let data = try JSONSerialization.data(withJSONObject: payload)
        var headers = HTTPHeaders()
        headers.contentType = .json
        if let ifMatch {
            headers.replaceOrAdd(name: .ifMatch, value: ifMatch)
        }
        let response = try await send(
            method: .POST,
            path: "/api/conversations/\(conversationID.uuidString)/cancel",
            session: session,
            headers: headers,
            body: ByteBuffer(data: data)
        )
        guard response.status == .ok else {
            throw HarnessMutationTransportError.unexpectedStatus(response.status)
        }
    }

    private static func normalizeAPIPath(_ path: String) -> String {
        if path.hasPrefix("/api/") || path == "/api" {
            return path
        }
        if path.hasPrefix("/") {
            return "/api\(path)"
        }
        return "/api/\(path)"
    }

    func shutdown() async throws {
        try await app.asyncShutdown()
    }
}
