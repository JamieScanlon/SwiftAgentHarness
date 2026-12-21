import Foundation
import Vapor

/// Which checkouts belong to which project.
///
/// - `GET /projects` lists them.
/// - `PUT /projects/location` moves one checkout to another project, or to a new one.
struct APILayerProjectsModule: APILayerRESTEndpointModule {
    let moduleName: String = "projects"

    private struct ListResponse: Encodable {
        var projects: [ProjectsService.Project]
    }

    private struct AssignBody: Content {
        var deviceId: String?
        var root: String
        var projectId: String?
    }

    func registerRoutes(on api: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        let projectsPath = api.grouped("projects")

        projectsPath.get { _ async -> Response in
            if let forbidden = dependencies.tenancyRespondIfCreateMutationForbidden() { return forbidden }
            guard let projects = await dependencies.conversation.apiProjects() else { return Self.unavailable() }
            do {
                return Self.json(ListResponse(projects: try await projects.list()))
            } catch {
                return Self.failure(error, dependencies: dependencies)
            }
        }

        projectsPath.put("location") { req async -> Response in
            if let forbidden = dependencies.tenancyRespondIfCreateMutationForbidden() { return forbidden }
            guard let projects = await dependencies.conversation.apiProjects() else { return Self.unavailable() }
            guard let body = try? req.content.decode(AssignBody.self) else {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: "Expected {\"root\": path, \"deviceId\"?, \"projectId\"?}")
            }
            do {
                let assignment = try await projects.assign(
                    projectID: body.projectId,
                    deviceID: body.deviceId ?? WorkspaceRef.gatewayDeviceID,
                    root: body.root
                )
                for id in assignment.updatedConversationIds { await dependencies.notifyConversationStateChanged(id) }
                return Self.json(assignment)
            } catch let ConversationServiceError.invalidWorkspace(reason) {
                return APILayerRESTErrorResponse.error(status: .badRequest, message: reason)
            } catch {
                return Self.failure(error, dependencies: dependencies)
            }
        }
    }

    private static func unavailable() -> Response {
        APILayerRESTErrorResponse.error(status: .notFound, message: "Projects are not available on this host")
    }

    private static func failure(_ error: any Error, dependencies: APILayerRouteDependencies) -> Response {
        dependencies.logger.error("[APILayer] projects request failed: \(error)")
        return APILayerRESTErrorResponse.error(status: .internalServerError, message: "The project table could not be read or written")
    }

    private static func json(_ value: some Encodable) -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return Response(status: .internalServerError) }
        var headers = HTTPHeaders()
        headers.add(name: .contentType, value: "application/json")
        return Response(status: .ok, headers: headers, body: .init(data: data))
    }
}
