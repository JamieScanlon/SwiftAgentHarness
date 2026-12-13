import EasyJSON
import Foundation
import Vapor

/// The standing-grant ledger over REST, and a person's overrule of a reviewer denial.
///
/// - `GET /approvals/grants?automation=<id>` lists grants, newest first.
/// - `DELETE /approvals/grants/:id` revokes one; revoking twice returns the same row.
/// - `POST /conversations/:id/tool-approvals/overrule` lets one denied operation run once.
struct APILayerStandingGrantsModule: APILayerRESTEndpointModule {
    let moduleName: String = "standing-grants"

    private struct GrantListResponse: Encodable {
        var grants: [StandingGrant]
    }

    private struct OverruleRequest: Content {
        var toolName: String
        var arguments: JSON
        var route: ToolApprovalRoute?
        var decidedBy: String?
    }

    func registerRoutes(on api: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        let grantsPath = api.grouped("approvals", "grants")

        grantsPath.get { req async -> Response in
            let (forbidden, owner) = dependencies.tenancyResolveCollectionOwnerScope(explicitOwner: nil)
            if let forbidden { return forbidden }
            let automationID = (try? req.query.get(String.self, at: "automation"))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let rows = try await dependencies.conversation.apiListStandingGrants(
                    automationID: automationID?.isEmpty == false ? automationID : nil,
                    ownerAccountID: owner
                )
                return Self.json(GrantListResponse(grants: rows))
            } catch {
                return Self.failure(error, dependencies: dependencies)
            }
        }

        grantsPath.delete(":grantID") { req async -> Response in
            guard let grantID = req.parameters.get("grantID")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !grantID.isEmpty else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Invalid grant ID")
            }
            let (forbidden, owner) = dependencies.tenancyResolveCollectionOwnerScope(explicitOwner: nil)
            if let forbidden { return forbidden }
            do {
                guard let grant = try await dependencies.conversation.apiRevokeStandingGrant(
                    id: grantID,
                    by: owner?.uuidString ?? "api.rest",
                    ownerAccountID: owner
                ) else {
                    return APILayerRESTErrorResponse.error(status: .notFound, message: "Standing grant not found")
                }
                return Self.json(grant)
            } catch {
                return Self.failure(error, dependencies: dependencies)
            }
        }

        let conversationsPath = api.grouped("conversations")
        conversationsPath.post(":id", "tool-approvals", "overrule") { req async -> Response in
            guard let raw = req.parameters.get("id"), let conversationID = UUID(uuidString: raw) else {
                return APILayerRESTErrorResponse.invalidConversationID()
            }
            if let forbidden = await dependencies.tenancyRespondIfConversationAccessForbidden(conversationID: conversationID) {
                return forbidden
            }
            guard let body = try? req.content.decode(OverruleRequest.self) else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Expected OverruleRequest JSON body")
            }
            do {
                let overruled = try await dependencies.conversation.apiOverruleReviewerDenial(
                    conversationID: conversationID,
                    toolName: body.toolName,
                    arguments: body.arguments,
                    route: body.route ?? .user,
                    decidedBy: APISessionContext.authenticatedOwnerAccountID?.uuidString ?? body.decidedBy
                )
                guard overruled else {
                    return APILayerRESTErrorResponse.error(
                        status: .notFound,
                        message: "No reviewer denial of this operation to overrule"
                    )
                }
                await dependencies.notifyConversationStateChanged(conversationID)
                return Response(status: .ok)
            } catch {
                return Self.failure(error, dependencies: dependencies)
            }
        }
    }

    private static func json<T: Encodable>(_ value: T) -> Response {
        guard let data = try? JSONEncoder.sahISO8601.encode(value) else {
            return APILayerRESTErrorResponse.error(status: .internalServerError, message: "Could not encode response")
        }
        var headers = HTTPHeaders()
        headers.add(name: .contentType, value: "application/json")
        return Response(status: .ok, headers: headers, body: .init(data: data))
    }

    private static func failure(_ error: Error, dependencies: APILayerRouteDependencies) -> Response {
        switch error {
        case ToolApprovalOverruleError.ownerRequired:
            return APILayerRESTErrorResponse.error(status: .forbidden, message: "An authenticated owner is required")
        case is APILayerConversationAPIError:
            return APILayerRESTErrorResponse.error(status: .notImplemented, message: "Standing grants not supported")
        case is APILayerConversationRouteError:
            return APILayerRESTErrorResponse.error(status: .notFound, message: "Conversation not found")
        default:
            if APILayerConversationRouteError.representsConversationNotFound(error) {
                return APILayerRESTErrorResponse.error(status: .notFound, message: "Conversation not found")
            }
            dependencies.logger.error("standing grant route failed: \(error)")
            return APILayerRESTErrorResponse.error(status: .badRequest, message: "\(error)")
        }
    }
}
