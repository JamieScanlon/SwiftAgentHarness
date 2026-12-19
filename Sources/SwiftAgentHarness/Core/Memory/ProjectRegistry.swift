import Foundation
import Logging

/// One place a project is checked out.
struct ProjectLocationRecord: Codable, Sendable, Equatable {
    var deviceID: String
    /// The checkout's root: the main repository for a git project, and the workspace path itself otherwise.
    var root: String
    var projectID: String
    var source: ProjectIdentity.Source
    var firstSeenAt: Date
    var lastSeenAt: Date
}

/// Gives each workspace its project id the first time it is attached, and remembers it.
struct ProjectRegistry {
    let persistence: any HarnessSessionPersistence
    var configHome: URL = MemoryConfigHome.resolve()
    var logger: Logger?

    /// The workspace with its project id filled in.
    ///
    /// The id is decided once per checkout and then read back, so adding or renaming a remote later doesn't move a
    /// project away from its memory. For a workspace on another device, `checkout` is what that device said about it;
    /// without it a workspace that isn't known yet stays without an id.
    func attach(_ workspace: WorkspaceRef, checkout: DeviceCheckout? = nil, now: Date = Date()) -> WorkspaceRef {
        guard workspace.isOnGateway else { return attachRemote(workspace, checkout, now: now) }
        var attached = workspace
        let path = (workspace.root as NSString).standardizingPath
        attached.root = path
        let checkout = ProjectIdentity.checkout(at: path)
        let id = projectID(
            deviceID: WorkspaceRef.gatewayDeviceID,
            root: checkout.projectRoot,
            now: now,
            derive: { ProjectIdentity.derive(from: checkout) }
        )
        attached.projectId = id
        if let id {
            ProjectDirectoryAdoption.adopt(
                legacyKey: AgentMemoryPathResolver.pathKey(
                    canonicalGitRoot: GitRootResolver.canonicalGitRoot(for: path),
                    cwd: path
                ),
                into: ProjectIdentity.directoryKey(forProjectID: id),
                configHome: configHome,
                logger: logger
            )
        }
        return attached
    }

    private func attachRemote(_ workspace: WorkspaceRef, _ checkout: DeviceCheckout?, now: Date) -> WorkspaceRef {
        let reported = checkout?.projectId ?? workspace.projectId
        guard checkout != nil || reported != nil else { return lookUp(workspace) }
        var attached = workspace
        attached.projectId = projectID(
            deviceID: workspace.deviceId,
            root: checkout?.projectRoot ?? workspace.root,
            now: now,
            derive: { reported.map { ProjectIdentity.Derived(id: $0, source: .device) } }
        )
        var unnamed = workspace
        unnamed.projectId = nil
        // Whatever the conversation kept before its device could be asked.
        ProjectDirectoryAdoption.adopt(
            legacyKey: unnamed.projectDirectoryKey, into: attached.projectDirectoryKey, configHome: configHome, logger: logger
        )
        return attached
    }

    /// The workspace with the id it already has, if any. Changes nothing, so it is safe beside a running Gateway.
    func lookUp(_ workspace: WorkspaceRef) -> WorkspaceRef {
        var found = workspace
        if let path = workspace.gatewayRoot {
            found.root = (path as NSString).standardizingPath
        }
        let root = workspace.isOnGateway ? ProjectIdentity.checkout(at: found.root).projectRoot : found.root
        let known = (try? persistence.projectLocations()) ?? []
        found.projectId = known.first { $0.deviceID == workspace.deviceId && $0.root == root }?.projectID ?? workspace.projectId
        return found
    }

    /// Puts one checkout under an id the user chose, which keeps it apart from others with the same remote.
    func assign(projectID: String, deviceID: String, root: String, now: Date = Date()) throws -> ProjectLocationRecord {
        let existing = try persistence.projectLocations().first { $0.deviceID == deviceID && $0.root == root }
        let location = ProjectLocationRecord(
            deviceID: deviceID,
            root: root,
            projectID: projectID,
            source: .user,
            firstSeenAt: existing?.firstSeenAt ?? now,
            lastSeenAt: now
        )
        try persistence.recordProjectLocation(location)
        return location
    }

    private func projectID(
        deviceID: String,
        root: String,
        now: Date,
        derive: () -> ProjectIdentity.Derived?
    ) -> String? {
        let known: [ProjectLocationRecord]
        do {
            known = try persistence.projectLocations()
        } catch {
            // Without a project table a minted id would be lost, so only an id that can be worked out again is used.
            return derive()?.id
        }
        var location: ProjectLocationRecord
        if let existing = known.first(where: { $0.deviceID == deviceID && $0.root == root }) {
            location = existing
            location.lastSeenAt = now
        } else {
            let derived = derive() ?? ProjectIdentity.Derived(id: ProjectIdentity.mint(), source: .minted)
            location = ProjectLocationRecord(
                deviceID: deviceID,
                root: root,
                projectID: derived.id,
                source: derived.source,
                firstSeenAt: now,
                lastSeenAt: now
            )
        }
        do {
            try persistence.recordProjectLocation(location)
        } catch {
            logger?.error("[ProjectRegistry] could not record a project location: \(error)")
        }
        return location.projectID
    }
}
