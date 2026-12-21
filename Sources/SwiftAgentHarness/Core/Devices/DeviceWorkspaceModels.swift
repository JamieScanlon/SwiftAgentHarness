import CryptoKit
import EasyJSON
import Foundation

/// The arguments of a ``DeviceInvoke/Kind/workspace`` call.
struct DeviceWorkspaceArguments: Codable, Sendable {
    /// The conversation's workspace: a folder the device offers, or one inside it.
    var root: String
    /// Keeps the background processes and instruction hints of one conversation apart from another's.
    var session: String
    /// What the tool itself takes.
    var arguments: JSON
}

/// Questions about a workspace that aren't tool calls. Every other name is a workspace tool's.
enum DeviceWorkspaceQuery: String, Sendable {
    /// Answers with a ``DeviceCheckout``.
    case checkout = "workspace.checkout"
    /// Takes the content hashes the Gateway already has, by path, and answers with ``DeviceInstructionFile``s.
    case instructions = "workspace.instructions"
}

/// The checkout a workspace belongs to, which only the machine that holds it can tell.
struct DeviceCheckout: Codable, Sendable, Equatable {
    /// The main repository's root, shared by its linked worktrees, or the folder itself outside a repository.
    var projectRoot: String
    /// From the remote or the first commit. Absent when neither names the project on other machines.
    var projectId: String?
}

/// One instruction file found on the device that holds the workspace.
public struct DeviceInstructionFile: Codable, Sendable, Equatable {
    public enum Scope: String, Codable, Sendable {
        case project
        /// Not checked in, so it exists only in this checkout on this device.
        case local
    }

    public var path: String
    public var scope: Scope
    /// SHA-256 of the whole file, in hex.
    public var contentHash: String
    /// Absent when the Gateway said it has this version already.
    public var content: String?

    init(path: String, scope: Scope, content: String) {
        self.path = path
        self.scope = scope
        contentHash = Self.hash(content)
        self.content = ProjectInstructionLoader.truncateIfNeeded(content, path: path)
    }

    static func hash(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The instruction files last read from a workspace on a device, kept for when the device is away.
struct DeviceInstructionRecord: Codable, Sendable, Equatable {
    var deviceId: String
    var root: String
    var files: [DeviceInstructionFile]
    var readAt: Date

    var key: String { Self.key(deviceId: deviceId, root: root) }
    static func key(deviceId: String, root: String) -> String { "\(deviceId):\(root)" }
}
