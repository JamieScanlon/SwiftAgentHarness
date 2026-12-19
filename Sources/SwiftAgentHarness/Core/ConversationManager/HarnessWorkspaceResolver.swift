import Foundation

/// Controls when sanctioned ambient workspace discovery may backfill ``ModelConversation/workspace``.
public struct HarnessWorkspacePolicy: Sendable, Equatable {
    public var allowAmbientWorkspaceFallback: Bool

    public static let `default` = HarnessWorkspacePolicy(allowAmbientWorkspaceFallback: false)

    public init(allowAmbientWorkspaceFallback: Bool) {
        self.allowAmbientWorkspaceFallback = allowAmbientWorkspaceFallback
    }
}

/// Resolves the parts of a conversation's workspace that code on the Gateway may touch.
///
/// A workspace on another device has no path here, so everything in this type treats it as absent rather than
/// looking for the same path on the Gateway's disk.
enum HarnessWorkspaceResolver {
    /// The process's own directory, for hosts that opt in to using it.
    static func ambientIfKnown(fileManager: FileManager = .default) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let current = fileManager.currentDirectoryPath
        return [environment["SAH_SESSION_CWD"], environment["PWD"], current == "/" ? nil : current]
            .lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    /// Read-only prompt assembly: the recorded workspace only, never the ambient one.
    static func resolveForPromptContext(conversation: ModelConversation) -> String? {
        conversation.workspace?.gatewayRoot
    }

    /// Side-effecting paths: the recorded workspace, or the sanctioned ambient one when policy allows.
    static func resolveForSideEffects(
        conversation: ModelConversation,
        policy: HarnessWorkspacePolicy,
        fileManager: FileManager = .default
    ) throws -> String {
        if let workspace = conversation.workspace {
            guard let root = workspace.gatewayRoot else {
                throw ConversationServiceError.workspaceOnAnotherDevice(
                    conversationID: conversation.id,
                    deviceID: workspace.deviceId
                )
            }
            return root
        }
        guard policy.allowAmbientWorkspaceFallback,
              let ambient = ambientIfKnown(fileManager: fileManager) else {
            throw ConversationServiceError.harnessWorkspaceNotRecorded(conversationID: conversation.id)
        }
        return ambient
    }
}
