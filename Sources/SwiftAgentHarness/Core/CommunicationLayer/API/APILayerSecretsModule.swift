import Foundation
import Vapor

/// The answer path for masked credential prompts. Answers go straight to the secret store: they are never a
/// conversation event, never replayed to other subscribers, and never logged.
struct APILayerSecretsModule: APILayerRESTEndpointModule {
    let moduleName: String = "secrets.requests"

    struct AnswerBody: Content {
        var action: String
        var value: String?
        var identifier: String?
        var hosts: [String]?
        var origins: [String]?
    }

    func registerRoutes(on api: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        let conversations = api.grouped("conversations")

        conversations.get(":id", "secret-requests") { req async -> Response in
            guard let id = req.parameters.get("id").flatMap(UUID.init(uuidString:)) else {
                return APILayerRESTErrorResponse.invalidConversationID()
            }
            if let forbidden = await dependencies.tenancyRespondIfConversationAccessForbidden(conversationID: id) { return forbidden }
            guard let secrets = await dependencies.conversation.apiSecrets() else { return Self.unavailable() }
            return Self.json(["requestIDs": await secrets.pendingRequestIDs(conversationID: id)])
        }

        conversations.post(":id", "secret-requests", ":requestID") { req async -> Response in
            guard let id = req.parameters.get("id").flatMap(UUID.init(uuidString:)) else {
                return APILayerRESTErrorResponse.invalidConversationID()
            }
            if let forbidden = await dependencies.tenancyRespondIfConversationAccessForbidden(conversationID: id) { return forbidden }
            guard let requestID = req.parameters.get("requestID"), !requestID.isEmpty else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Invalid secret request ID")
            }
            guard let secrets = await dependencies.conversation.apiSecrets() else { return Self.unavailable() }
            guard let body = try? req.content.decode(AnswerBody.self) else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Expected {\"action\": \"answer\" | \"skip\"}")
            }
            let principal = SecretPrincipal(kind: .human, id: APISessionContext.authenticatedOwnerAccountID?.uuidString ?? "local")
            do {
                switch body.action {
                case "answer":
                    guard let value = body.value, !value.isEmpty else {
                        return APILayerRESTErrorResponse.error(status: .badRequest, message: "\"answer\" needs a non-empty value")
                    }
                    try await secrets.answer(
                        requestID: requestID,
                        conversationID: id,
                        answer: SecretRequestAnswer(value: SecretBytes(value), identifier: body.identifier, hosts: body.hosts ?? [], origins: body.origins ?? []),
                        answeredBy: principal
                    )
                case "skip":
                    try await secrets.skip(requestID: requestID, conversationID: id)
                default:
                    return APILayerRESTErrorResponse.error(status: .badRequest, message: "Expected {\"action\": \"answer\" | \"skip\"}")
                }
                return Response(status: .ok)
            } catch let error as SecretAnswerError {
                return APILayerRESTErrorResponse.error(status: error == .unknownRequest ? .notFound : .conflict, message: error.description)
            } catch let error as SecretStoreError {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: error.description)
            } catch {
                return APILayerRESTErrorResponse.error(status: .internalServerError, message: SecretStoreError.backendFailure.description)
            }
        }
    }

    private static func unavailable() -> Response {
        APILayerRESTErrorResponse.error(status: .notFound, message: "Secrets are not available on this host")
    }

    private static func json(_ value: some Encodable) -> Response {
        guard let data = try? JSONEncoder().encode(value) else { return Response(status: .internalServerError) }
        var headers = HTTPHeaders()
        headers.add(name: .contentType, value: "application/json")
        return Response(status: .ok, headers: headers, body: .init(data: data))
    }
}
