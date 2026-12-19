import Foundation
@testable import SwiftAgentHarness

extension MemorySessionContext {
    /// A context for a workspace on this machine.
    init(
        conversationID: UUID,
        cwd: String,
        canonicalGitRoot: String?,
        memoryDirectory: URL,
        userMemoryDirectory: URL? = nil,
        chatType: MemoryChatType = .direct,
        agentID: String? = nil,
        ownerAccountID: UUID? = nil
    ) {
        self.init(
            conversationID: conversationID,
            workspace: .gateway(root: cwd),
            canonicalGitRoot: canonicalGitRoot,
            memoryDirectory: memoryDirectory,
            userMemoryDirectory: userMemoryDirectory,
            chatType: chatType,
            agentID: agentID,
            ownerAccountID: ownerAccountID
        )
    }
}
