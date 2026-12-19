import EasyJSON
import Foundation
import Logging

/// The Gateway's view of workspaces whose files are on one of the owner's devices.
actor DeviceWorkspaces {
    /// Instruction files as of the last time the device was reached.
    struct Instructions: Sendable, Equatable {
        var files: [DeviceInstructionFile]
        var deviceName: String
        /// When the files were read, if the device couldn't be reached this time.
        var staleSince: Date?
        /// The device has never been reached, so whether there are any files is unknown.
        var isMissing = false
    }

    private static let patience: TimeInterval = 10
    private static let maxFiles = 64

    private let devices: DeviceService
    private let calls: DeviceCalls
    private let store: any DeviceStoring
    private let logger: Logger?

    init(devices: DeviceService, calls: DeviceCalls, store: any DeviceStoring, logger: Logger? = nil) {
        self.devices = devices
        self.calls = calls
        self.store = store
        self.logger = logger
    }

    /// Refuses a workspace on a device that isn't the owner's, may not host, or doesn't offer that folder. Whether the
    /// device is connected doesn't matter.
    nonisolated func admit(_ workspace: WorkspaceRef, principal: String) async throws {
        guard !workspace.isOnGateway else { return }
        func refusal(_ reason: String) -> ConversationServiceError { .invalidWorkspace(reason: reason) }
        guard let device = try? await devices.device(workspace.deviceId), device.principal == principal, !device.isRevoked else {
            throw refusal("No enrolled device has the id \(workspace.deviceId).")
        }
        guard device.grants.mayHost else { throw refusal("\(device.name) isn't allowed to host workspaces.") }
        let root = workspace.root
        guard root.hasPrefix("/"), !root.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
            throw refusal("The workspace root must be an absolute path on the device.")
        }
        let offered = await devices.capabilities(of: device.deviceId)?.workspaces ?? []
        guard offered.contains(where: { root == $0.root || root.hasPrefix($0.root.hasSuffix("/") ? $0.root : $0.root + "/") }) else {
            throw refusal("\(device.name) doesn't offer the folder \(root).")
        }
    }

    /// Which project the workspace belongs to; `nil` while the device can't be asked.
    func checkout(of workspace: WorkspaceRef) async -> DeviceCheckout? {
        await ask(.checkout, about: workspace, session: "", arguments: .object([:]))
    }

    /// The workspace's instruction files. When the device is away, the ones it sent last.
    func instructions(for workspace: WorkspaceRef, conversationID: UUID) async -> Instructions {
        let key = DeviceInstructionRecord.key(deviceId: workspace.deviceId, root: workspace.root)
        let saved = try? await store.deviceInstructions(key: key)
        let name = (try? await devices.device(workspace.deviceId))?.name ?? workspace.deviceId
        let known = Dictionary((saved?.files ?? []).map { ($0.path, $0.contentHash) }, uniquingKeysWith: { $1 })
        let found: [DeviceInstructionFile]? = await ask(
            .instructions, about: workspace, session: conversationID.uuidString, arguments: (try? JSON(encoding: known)) ?? .object([:])
        )
        guard let found else {
            return Instructions(files: saved?.files ?? [], deviceName: name, staleSince: saved?.readAt, isMissing: saved == nil)
        }
        let previous = Dictionary((saved?.files ?? []).map { ($0.path, $0) }, uniquingKeysWith: { $1 })
        let files = found.prefix(Self.maxFiles).compactMap { file -> DeviceInstructionFile? in
            guard file.content == nil else { return file }
            return previous[file.path].flatMap { $0.contentHash == file.contentHash ? $0 : nil }
        }
        let record = DeviceInstructionRecord(deviceId: workspace.deviceId, root: workspace.root, files: files, readAt: Date())
        do {
            try await store.saveDeviceInstructions(record)
        } catch {
            logger?.error("[Devices] could not keep a workspace's instruction files: \(error)")
        }
        return Instructions(files: files, deviceName: name)
    }

    func isReachable(_ workspace: WorkspaceRef) async -> Bool { await calls.isReachable(workspace.deviceId) }

    private func ask<Answer: Decodable>(
        _ query: DeviceWorkspaceQuery, about workspace: WorkspaceRef, session: String, arguments: JSON
    ) async -> Answer? {
        guard !workspace.isOnGateway else { return nil }
        do {
            let result = try await calls.invoke(
                workspace.deviceId,
                kind: .workspace,
                name: query.rawValue,
                arguments: try JSON(encoding: DeviceWorkspaceArguments(root: workspace.root, session: session, arguments: arguments)),
                deadline: Date().addingTimeInterval(Self.patience)
            )
            guard case .result(_, let answer) = result else { return nil }
            if let error = answer.error { logger?.warning("[Devices] \(query.rawValue) failed: \(error)") }
            return try answer.value?.decoded(as: Answer.self)
        } catch {
            logger?.warning("[Devices] \(query.rawValue) could not be answered: \(error)")
            return nil
        }
    }
}
