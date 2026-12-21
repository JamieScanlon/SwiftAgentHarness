import EasyJSON
import Foundation
import Vapor

/// The standing-grant ledger over REST, and a person's overrule of a reviewer denial.
///
/// - `GET /approvals/grants?automation=<id>` lists grants, newest first, and the operations recently denied because
///   nobody could be asked.
/// - `POST /approvals/grants/denied/:id/allow-always` mints the grant for one of those operations.
/// - `DELETE /approvals/grants/:id` revokes one; revoking twice returns the same row.
/// - `POST /conversations/:id/tool-approvals/overrule` lets one denied operation run once.
struct APILayerStandingGrantsModule: APILayerRESTEndpointModule {
    let moduleName: String = "standing-grants"

    private struct GrantListResponse: Encodable {
        var grants: [StandingGrant]
        var denied: [DeniedAutomationOperation]
    }

    private struct AllowDeniedRequest: Content {
        /// A name for the deciding person, recorded as an unverified label.
        var decidedBy: String?
        var expiresAt: String?
        var verification: ApprovingDevice.Verification?
    }

    private struct OverruleRequest: Content {
        var toolName: String
        var arguments: JSON
        var route: ToolApprovalRoute?
        var decidedBy: String?
        var verification: ApprovingDevice.Verification?
    }

    func registerRoutes(on api: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        let grantsPath = api.grouped("approvals", "grants")

        grantsPath.get { req async -> Response in
            let (forbidden, owner) = dependencies.tenancyResolveCollectionOwnerScope(explicitOwner: nil)
            if let forbidden { return forbidden }
            let automationID = (try? req.query.get(String.self, at: "automation"))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let filter = automationID?.isEmpty == false ? automationID : nil
            do {
                return Self.json(GrantListResponse(
                    grants: try await dependencies.conversation.apiListStandingGrants(
                        automationID: filter, ownerAccountID: owner
                    ),
                    denied: try await dependencies.conversation.apiListDeniedAutomationOperations(
                        automationID: filter, ownerAccountID: owner
                    )
                ))
            } catch {
                return Self.failure(error, dependencies: dependencies)
            }
        }

        grantsPath.post("denied", ":deniedID", "allow-always") { req async -> Response in
            guard let deniedID = req.parameters.get("deniedID")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !deniedID.isEmpty else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Invalid denied operation ID")
            }
            let (forbidden, owner) = dependencies.tenancyResolveCollectionOwnerScope(explicitOwner: nil)
            if let forbidden { return forbidden }
            var body = AllowDeniedRequest()
            if let length = req.body.data?.readableBytes, length > 0 {
                guard let decoded = try? req.content.decode(AllowDeniedRequest.self) else {
                    return APILayerRESTErrorResponse.error(status: .badRequest, message: "Expected AllowDeniedRequest JSON body")
                }
                body = decoded
            }
            var expiry: Date?
            if let raw = body.expiresAt {
                guard let date = ISO8601DateFormatter().date(from: raw) else {
                    return APILayerRESTErrorResponse.error(status: .badRequest, message: "expiresAt must be an ISO-8601 time")
                }
                expiry = date
            }
            do {
                return Self.json(try await dependencies.conversation.apiAllowDeniedAutomationOperation(
                    id: deniedID,
                    decidedBy: APISessionContext.approvalDecider(unverifiedLabel: body.decidedBy, verification: body.verification),
                    expiresAt: expiry,
                    ownerAccountID: owner
                ))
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
                    by: APISessionContext.approvalDecider(),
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
                    decidedBy: APISessionContext.approvalDecider(unverifiedLabel: body.decidedBy, verification: body.verification)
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
        case DeniedAutomationOperationError.notFound:
            return APILayerRESTErrorResponse.error(status: .notFound, message: "Denied operation not found")
        case DeniedAutomationOperationError.notGrantable:
            return APILayerRESTErrorResponse.error(status: .conflict, message: "This operation can't become a standing grant")
        case DeniedAutomationOperationError.notAuthorized:
            return APILayerRESTErrorResponse.error(status: .forbidden, message: "No approval authority over this automation")
        case let error as DeviceError:
            return APILayerDevicesModule.response(for: error)
        case ToolApprovalResolutionError.notAuthorized(let toolName):
            return APILayerDevicesModule.errorResponse(
                status: .forbidden, code: "ApprovalNotPermitted", message: "You may not decide about \(toolName)"
            )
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
