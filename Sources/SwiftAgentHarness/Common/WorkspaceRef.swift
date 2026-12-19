import Foundation

/// Where a conversation's files live: a root path on one named device.
///
/// A path alone names a place on one machine, so the device is part of the address. The machine the Gateway
/// runs on is a device too, with the reserved id ``gatewayDeviceID``.
public struct WorkspaceRef: Codable, Sendable, Equatable, Hashable {
    /// The reserved id of the machine the Gateway itself runs on.
    public static let gatewayDeviceID = "gateway"

    /// The device that holds the checkout.
    public var deviceId: String
    /// Canonical root path on that device.
    public var root: String
    /// Stable project id, shared by every worktree and clone. `nil` until the workspace is first attached.
    public var projectId: String?

    public init(deviceId: String, root: String, projectId: String? = nil) {
        self.deviceId = deviceId
        self.root = root
        self.projectId = projectId
    }

    /// A workspace on the Gateway's own disk.
    public static func gateway(root: String, projectId: String? = nil) -> WorkspaceRef {
        WorkspaceRef(deviceId: gatewayDeviceID, root: root, projectId: projectId)
    }

    public var isOnGateway: Bool { deviceId == Self.gatewayDeviceID }

    /// The root when it is a path on the Gateway's disk, and `nil` when another device holds the files.
    public var gatewayRoot: String? { isOnGateway ? root : nil }

    /// Trims the fields. Returns `nil` when there is no root, or no device to resolve it on.
    public func normalized() -> WorkspaceRef? {
        let root = root.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty, !device.isEmpty else { return nil }
        let project = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkspaceRef(deviceId: device, root: root, projectId: project?.isEmpty == false ? project : nil)
    }

    /// The trimmed workspace, or an error saying why it can't be used.
    func validated() throws -> WorkspaceRef {
        guard let workspace = normalized() else {
            throw ConversationServiceError.invalidWorkspace(reason: "A workspace needs a device and a root path.")
        }
        // A relative path would be resolved against whatever directory the process happens to be in.
        guard !workspace.isOnGateway || workspace.root.hasPrefix("/") || workspace.root.hasPrefix("~") else {
            throw ConversationServiceError.invalidWorkspace(reason: "The workspace root must be an absolute path.")
        }
        return workspace
    }

    /// Same device and root. The project id is derived from those, so it doesn't count as a difference.
    public func isSameLocation(as other: WorkspaceRef?) -> Bool {
        deviceId == other?.deviceId && root == other?.root
    }
}
