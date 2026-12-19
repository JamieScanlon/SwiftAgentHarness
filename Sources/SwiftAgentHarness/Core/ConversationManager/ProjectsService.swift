import Foundation

/// The projects this owner works on, and where each is checked out.
struct ProjectsService: Sendable {
    let persistenceDomain: ConversationPersistenceDomain
    let invalidateOrchestrator: @Sendable (UUID) async -> Void

    struct Project: Codable, Sendable, Equatable {
        struct Location: Codable, Sendable, Equatable {
            var deviceId: String
            var root: String
            var source: ProjectIdentity.Source
            var lastSeenAt: Date
        }

        var id: String
        var locations: [Location]
    }

    struct Assignment: Codable, Sendable, Equatable {
        var projectId: String
        var deviceId: String
        var root: String
        var updatedConversationIds: [UUID]
    }

    /// Every known project, the most recently used first.
    func list() async throws -> [Project] {
        let locations = try await persistenceDomain.projectLocations()
        return Dictionary(grouping: locations, by: \.projectID)
            .map { id, places in
                Project(id: id, locations: places.sorted { $0.lastSeenAt > $1.lastSeenAt }.map {
                    .init(deviceId: $0.deviceID, root: $0.root, source: $0.source, lastSeenAt: $0.lastSeenAt)
                })
            }
            .sorted {
                let (a, b) = ($0.locations.first?.lastSeenAt ?? .distantPast, $1.locations.first?.lastSeenAt ?? .distantPast)
                return a == b ? $0.id < $1.id : a > b
            }
    }

    /// Puts one checkout under another project, or under a new one when `projectID` is nil.
    ///
    /// The conversations at that checkout move with it. Memory stays with the project that had it.
    func assign(projectID: String?, deviceID: String, root: String) async throws -> Assignment {
        let assignment = try await persistenceDomain.assignProject(projectID: projectID, deviceID: deviceID, root: root)
        for id in assignment.updatedConversationIds { await invalidateOrchestrator(id) }
        return assignment
    }
}
