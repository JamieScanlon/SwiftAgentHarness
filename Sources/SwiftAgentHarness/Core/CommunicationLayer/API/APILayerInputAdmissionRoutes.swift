import CryptoKit
import Foundation
import Vapor

/// Error body for admission failures on `POST /messages`, `GET|DELETE /inputs`.
struct InputAdmissionErrorBody: Codable, Sendable, Equatable {
    var code: String
    var message: String
    var conversationID: UUID?
    var activeRunId: UUID?
    /// Legacy spelling of `activeRunId`, kept for clients of the pre-admission `run_in_progress` body.
    var activeRunID: UUID?
    var maxPending: Int?
    var inputId: UUID?
    var lifecycle: String?
    /// Only an owner is told which guardrail fired.
    var guardrailIds: [String]?
    /// Why a run chain's opener could not be acted for, such as `no_requester_capture`.
    var reason: String?
}

/// `GET /conversations/{id}/inputs` entry. `content` and `idempotencyKey` are present only for the submitter or an owner.
struct PendingInputWire: Codable, Sendable, Equatable {
    var inputId: UUID
    var conversationId: UUID
    var delivery: InputDelivery
    var targetRunId: UUID?
    var content: PendingInputContent?
    /// The input's `TrustLevel`; absent for a direct API caller.
    var trust: String?
    var principal: String
    var runOptions: PendingInputRunOptions?
    var idempotencyKey: String?
    /// Milliseconds since the epoch.
    var acceptedAt: Int64
    var state: PendingInputState
    var heldReason: String?

    init(_ input: PendingInput, revealContent: Bool) {
        inputId = input.inputId
        conversationId = input.conversationId
        delivery = input.delivery
        targetRunId = input.targetRunId
        content = revealContent ? input.content : nil
        trust = input.submitter.inputTrustRaw
        principal = input.submitter.principal
        runOptions = input.runOptions
        idempotencyKey = revealContent ? input.idempotencyKey : nil
        acceptedAt = Int64((input.acceptedAt.timeIntervalSince1970 * 1000).rounded())
        state = input.state
        heldReason = input.heldReason
    }
}

struct PendingInputListResponse: Codable, Sendable, Equatable {
    var inputs: [PendingInputWire]
}

struct WithdrawPendingInputResponse: Codable, Sendable, Equatable {
    var inputId: UUID
    var disposition: String
}

private extension String {
    var nilIfEmptyRequestID: String? { isEmpty ? nil : self }
}

/// HTTP mapping for input admission: principal and origin resolution, idempotency, errors, and the `/inputs` routes.
enum APIInputAdmissionHTTP {
    static let idempotencyKeyHeader = "Idempotency-Key"

    /// How far to trust an input, decided by how it arrived: an in-process caller says, an authenticated owner is the
    /// owner typing, and any other direct caller has no level (it ranks as a user).
    ///
    /// A network caller's own claim can only lower that. Someone relaying another person's words can say so; nobody
    /// can raise themselves.
    static func trust(claimed raw: String?, source: InProcessInputSource?) -> TrustLevel? {
        if let source { return source.trust }
        let arrived: TrustLevel? = APISessionContext.device == nil && APISessionContext.authenticatedOwnerAccountID == nil
            ? nil
            : .userDirect
        guard let claim = TrustLevel.decoding(stored: raw), claim.risk > TrustLevel.userDirect.risk else { return arrived }
        return claim
    }

    /// The submitting principal. An authenticated account wins; otherwise the channel sender, else the local caller.
    static func principal(originSenderID: String?) -> String {
        if let account = APISessionContext.authenticatedOwnerAccountID {
            return "account:\(account.uuidString.lowercased())"
        }
        if let sender = originSenderID?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty, sender != "*" {
            return "sender:\(sender)"
        }
        return InputSubmitter.localPrincipal
    }

    /// The more restrictive of the requested origin and what the trust value implies. A body can narrow, never widen.
    static func origin(requested: InputOrigin?, inputTrustRaw: String?) -> InputOrigin {
        let implied: InputOrigin = InputTrustRank.resolve(inputTrustRaw: inputTrustRaw, senderIsOwner: nil, origin: .interactive) == nil
            ? .trigger
            : .interactive
        return [implied, requested ?? .interactive].max { restrictiveness($0) < restrictiveness($1) } ?? implied
    }

    private static func restrictiveness(_ origin: InputOrigin) -> Int {
        switch origin {
        case .interactive: 0
        case .channel: 1
        case .trigger: 2
        }
    }

    static func senderOwnershipVerdict(
        conversationID: UUID,
        originSenderIsNonOwner: Bool?,
        dependencies: APILayerRouteDependencies
    ) async -> Bool? {
        // The body may only ever *lower* the sender's privilege. A channel message from a non-owner
        // crosses this route inside the harness's own loopback POST, where the principal check
        // cannot see the human who actually spoke — the self-restriction is how that fact survives
        // the hop. Any other caller setting it merely restricts itself.
        if originSenderIsNonOwner == true { return false }
        let device = APISessionContext.device
        guard device != nil || APISessionContext.authenticatedOwnerAccountID != nil,
              let conversation = await dependencies.conversation.apiGetConversation(id: conversationID)
        else { return nil }
        if let device { return device.owns(conversationOwnedBy: conversation.ownerAccountID) }
        guard let senderPrincipal = APISessionContext.authenticatedOwnerAccountID else { return nil }
        return ConversationOwnerResolution.isOwner(
            conversationOwnerAccountID: conversation.ownerAccountID,
            authenticatedOwnerAccountID: senderPrincipal
        )
    }

    /// The caller of a queue read, withdraw, or cancel, as the queue's ownership checks see it.
    static func requester(conversationID: UUID, dependencies: APILayerRouteDependencies) async -> InputSubmitter {
        InputSubmitter(
            principal: principal(originSenderID: nil),
            inputTrustRaw: nil,
            senderIsOwner: await senderOwnershipVerdict(
                conversationID: conversationID,
                originSenderIsNonOwner: nil,
                dependencies: dependencies
            ),
            origin: .interactive
        )
    }

    static func idempotencyKey(from headers: HTTPHeaders) -> String? {
        guard let raw = headers.first(name: idempotencyKeyHeader)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        return raw
    }

    /// The request id from the `Idempotency-Key` header or the body's `requestId`. Both present and different is
    /// `400 RequestIdMismatch`.
    static func requestID(headers: HTTPHeaders, bodyRequestID: String?) throws -> String? {
        let header = idempotencyKey(from: headers)
        let body = bodyRequestID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyRequestID
        if let header, let body, header != body {
            throw InputAdmissionError.requestIdMismatch
        }
        return header ?? body
    }

    /// The grant an input arrived under: the authenticated account's session, else what an in-process caller names
    /// (its automation, trigger, or the channel binding that mapped the sender), else the embedded host.
    static func authSource(source: InProcessInputSource?, origin: InputOrigin) -> InputAuthSource {
        if let automation = source?.automation { return automation.authSource }
        if let device = APISessionContext.device { return .deviceSession(device.sessionId) }
        if let account = APISessionContext.authenticatedOwnerAccountID {
            return InputAuthSource(kind: .session, ref: account.uuidString.lowercased())
        }
        guard let source else { return .embeddedHost }
        let surface = source.surface?.trimmingCharacters(in: .whitespacesAndNewlines)
        if origin == .trigger {
            return InputAuthSource(kind: .trigger, ref: surface ?? "unknown")
        }
        if let sender = source.senderID?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty, sender != "*" {
            return InputAuthSource(kind: .channelBinding, ref: "\(surface ?? "channel"):\(sender)")
        }
        return .embeddedHost
    }

    /// Digest of what the request asks for, compared when a request id repeats. The body's own `requestId` is left
    /// out so the header and body spellings of the same request match.
    static func bodyDigest(_ request: ChatRequest, requestID: String?) -> String {
        let canonical = ChatRequest(
            conversationID: request.conversationID,
            message: request.message,
            imageNames: request.imageNames,
            includeTools: request.includeTools,
            includeAgents: request.includeAgents,
            expectedPreviousTailHarnessMessageID: request.expectedPreviousTailHarnessMessageID,
            inputTrust: request.inputTrust,
            originSurface: request.originSurface,
            originSenderID: request.originSenderID,
            originSenderIsNonOwner: request.originSenderIsNonOwner,
            kind: request.kind,
            delivery: request.delivery,
            runOptions: request.runOptions,
            inputOrigin: request.inputOrigin
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(canonical)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func bodyDigest(_ body: ByteBuffer?) -> String {
        let bytes = body.map { Data($0.readableBytesView) } ?? Data()
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func json<T: Encodable>(_ status: HTTPStatus, _ payload: T, extraHeaders: HTTPHeaders = HTTPHeaders()) -> Response {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else {
            return Response(status: .internalServerError)
        }
        var headers = extraHeaders
        headers.replaceOrAdd(name: .contentType, value: "application/json")
        return Response(status: status, headers: headers, body: .init(data: data))
    }

    /// Maps admission failures to their HTTP status and body. `nil` for errors this layer does not own.
    /// `callerIsOwner` is the verdict for whoever sent the request; anything but a known owner gets no guardrail ids.
    static func errorResponse(
        for error: Error,
        conversationID: UUID,
        resourceURL: String,
        ifMatch: String?,
        callerIsOwner: Bool? = nil
    ) -> Response? {
        if case let ConversationServiceError.conversationRunInProgress(_, activeRunID) = error {
            return errorResponse(for: InputAdmissionError.runInProgress(activeRunID: activeRunID), conversationID: conversationID, resourceURL: resourceURL, ifMatch: ifMatch)
        }
        guard let admission = error as? InputAdmissionError else { return nil }
        var body = InputAdmissionErrorBody(code: admission.code, message: message(for: admission), conversationID: conversationID)
        let status: HTTPStatus
        switch admission {
        case let .runInProgress(activeRunID):
            body.activeRunId = activeRunID
            body.activeRunID = activeRunID
            status = .conflict
        case .runNotInFlight, .nothingToContinue:
            status = .conflict
        case let .inputQueueFull(maxPending):
            body.maxPending = maxPending
            status = .conflict
        case let .inputPinned(inputID):
            body.inputId = inputID
            status = .conflict
        case let .conversationNotActive(lifecycle):
            body.lifecycle = lifecycle.rawValue
            status = .conflict
        case .continueForbidden:
            status = .forbidden
        case let .withdrawForbidden(inputID):
            body.inputId = inputID
            status = .forbidden
        case let .inputNotFound(inputID):
            body.inputId = inputID
            status = .notFound
        case .idempotencyKeyReused:
            status = .unprocessableEntity
        case let .inputBlocked(guardrailIDs):
            if callerIsOwner == true { body.guardrailIds = guardrailIDs }
            status = .unprocessableEntity
        case .invalidRequest, .requestIdMismatch:
            status = .badRequest
        case let .requesterNotAuthorized(reason):
            body.reason = reason
            status = .forbidden
        case let .shuttingDown(retryAfterSeconds), let .authorityUnavailable(retryAfterSeconds):
            var headers = HTTPHeaders()
            headers.replaceOrAdd(name: .retryAfter, value: String(retryAfterSeconds))
            return json(.serviceUnavailable, body, extraHeaders: headers)
        case let .runPreconditionFailed(currentRunID):
            return APILayer.preconditionFailedResponse(
                currentETag: APILayer.runETag(runID: currentRunID),
                yourVersion: ifMatch,
                resourceUrl: resourceURL
            )
        }
        return json(status, body)
    }

    private static func message(for error: InputAdmissionError) -> String {
        switch error {
        case .runInProgress: "A run is in flight and the input was not admitted."
        case .runNotInFlight: "No run is in flight to steer."
        case .inputQueueFull(let maxPending): "The pending-input queue is full (maxPending \(maxPending))."
        case .nothingToContinue: "The latest run has nothing to continue and no input is held."
        case .continueForbidden: "Only the run chain's original sender or an owner may continue it."
        case .idempotencyKeyReused: "Idempotency-Key was reused with a different request body."
        case .inputPinned: "The input already caused tool calls to be skipped and will be delivered."
        case .inputNotFound: "No pending input with that id."
        case .withdrawForbidden: "Only the submitter or an owner may withdraw this input."
        case .invalidRequest(let reason): reason
        case .conversationNotActive(let lifecycle): "Conversation is \(lifecycle.rawValue)."
        case .runPreconditionFailed: "The asserted run is not the one in flight."
        case .inputBlocked: "This message wasn't sent to the assistant because a guardrail blocked it."
        case .shuttingDown: "The process is shutting down. Retry with the same request id."
        case .requesterNotAuthorized(InputAdmissionError.noRequesterCapture):
            "Nobody is on record as having opened this run, so it can't be continued. Send new input instead."
        case .requesterNotAuthorized(let reason): "The run chain's original requester is no longer authorized (\(reason))."
        case .authorityUnavailable: "The original requester's authority can't be checked right now. Retry with the same request id."
        case .requestIdMismatch: "The Idempotency-Key header and the requestId field differ."
        }
    }

    // MARK: - Routes

    static func registerInputRoutes(on conversationsPath: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        conversationsPath.get(":id", "inputs") { req async -> Response in
            guard let conversationID = req.parameters.get("id").flatMap(UUID.init(uuidString:)) else {
                return APILayerRESTErrorResponse.invalidConversationID()
            }
            if let forbidden = await dependencies.tenancyRespondIfConversationAccessForbidden(conversationID: conversationID) {
                return forbidden
            }
            guard await dependencies.conversation.apiGetConversation(id: conversationID) != nil else {
                return APILayerRESTErrorResponse.error(status: .notFound, message: "Conversation not found")
            }
            let requester = await requester(conversationID: conversationID, dependencies: dependencies)
            let inputs = await dependencies.runtime.apiListPendingInputs(conversationID: conversationID)
            let payload = PendingInputListResponse(
                inputs: inputs.map { input in
                    PendingInputWire(
                        input,
                        revealContent: requester.isOwner || requester.principal == input.submitter.principal
                    )
                }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(payload) else {
                return Response(status: .internalServerError)
            }
            // Queue state changes without any log append, so the validator hashes the bytes served.
            let etag = "\"inputs-\(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())\""
            if APILayer.ifNoneMatchSatisfied(currentETag: etag, headerValue: APILayer.ifNoneMatchHeader(from: req.headers)) {
                var headers = HTTPHeaders()
                headers.replaceOrAdd(name: .eTag, value: etag)
                headers.replaceOrAdd(name: .cacheControl, value: "no-cache")
                return Response(status: .notModified, headers: headers)
            }
            var headers = HTTPHeaders()
            headers.replaceOrAdd(name: .contentType, value: "application/json")
            headers.replaceOrAdd(name: .cacheControl, value: "no-cache")
            APILayer.addETag(etag, to: &headers)
            return Response(status: .ok, headers: headers, body: .init(data: data))
        }

        conversationsPath.delete(":id", "inputs", ":inputId") { req async -> Response in
            guard let conversationID = req.parameters.get("id").flatMap(UUID.init(uuidString:)) else {
                return APILayerRESTErrorResponse.invalidConversationID()
            }
            guard let inputID = req.parameters.get("inputId").flatMap(UUID.init(uuidString:)) else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Invalid input ID")
            }
            if let forbidden = await dependencies.tenancyRespondIfConversationAccessForbidden(conversationID: conversationID) {
                return forbidden
            }
            let resourceURL = "/api/conversations/\(conversationID.uuidString)/inputs/\(inputID.uuidString)"
            let requester = await requester(conversationID: conversationID, dependencies: dependencies)
            do {
                let withdrawn = try await dependencies.runtime.apiWithdrawPendingInput(
                    conversationID: conversationID,
                    inputID: inputID,
                    requester: requester
                )
                await dependencies.notifyConversationStateChanged(conversationID)
                return json(.ok, WithdrawPendingInputResponse(inputId: withdrawn.inputId, disposition: "withdrawn"))
            } catch {
                return errorResponse(for: error, conversationID: conversationID, resourceURL: resourceURL, ifMatch: nil)
                    ?? APILayerRESTErrorResponse.error(status: .badRequest, message: "\(error)")
            }
        }
    }
}
