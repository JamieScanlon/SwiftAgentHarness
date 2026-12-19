import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("HarnessWorkspaceResolver (LS2)")
struct HarnessWorkspaceResolverTests {
    private func makeConversation(cwd: String?) -> ModelConversation {
        var conversation = ModelConversation(
            model: Model(
                protocol: .openAIAPI,
                modelName: "test",
                serverURL: URL(string: "http://localhost:1")!,
                capabilities: [.completion],
                modelProtocol: .openAIAPI
            ),
            messages: [],
            systemPrompt: "sys"
        )
        conversation.workspace = cwd.map { .gateway(root: $0) }
        return conversation
    }

    @Test("recorded cwd wins for side-effecting resolve")
    func recordedCwdWins() throws {
        let conversation = makeConversation(cwd: "/trusted/workspace")
        let resolved = try HarnessWorkspaceResolver.resolveForSideEffects(
            conversation: conversation,
            policy: .default
        )
        #expect(resolved == "/trusted/workspace")
    }

    @Test("nil cwd fails closed when ambient fallback is disabled")
    func nilCwdFailsClosed() {
        let conversation = makeConversation(cwd: nil)
        #expect(throws: ConversationServiceError.harnessWorkspaceNotRecorded(conversationID: conversation.id)) {
            _ = try HarnessWorkspaceResolver.resolveForSideEffects(
                conversation: conversation,
                policy: .default
            )
        }
    }

    @Test("prompt context resolve never uses ambient fallback")
    func promptContextRecordedOnly() {
        let conversation = makeConversation(cwd: nil)
        #expect(HarnessWorkspaceResolver.resolveForPromptContext(conversation: conversation) == nil)
    }

    @Test("a workspace is trimmed, and needs both a device and a root")
    func workspaceNormalizes() {
        #expect(WorkspaceRef.gateway(root: "  /a/b  ", projectId: " ").normalized() == .gateway(root: "/a/b"))
        #expect(WorkspaceRef.gateway(root: "   ").normalized() == nil)
        #expect(WorkspaceRef(deviceId: "", root: "/a").normalized() == nil)
    }

    @Test("files on another device are never looked for on this one, even with the ambient fallback on")
    func otherDevice() {
        var conversation = makeConversation(cwd: nil)
        conversation.workspace = WorkspaceRef(deviceId: "laptop", root: "/")
        #expect(HarnessWorkspaceResolver.resolveForPromptContext(conversation: conversation) == nil)
        #expect(throws: ConversationServiceError.workspaceOnAnotherDevice(
            conversationID: conversation.id,
            deviceID: "laptop"
        )) {
            _ = try HarnessWorkspaceResolver.resolveForSideEffects(
                conversation: conversation,
                policy: HarnessWorkspacePolicy(allowAmbientWorkspaceFallback: true)
            )
        }
    }

    @Test("sanctioned ambient resolves when policy allows fallback")
    func ambientFallbackWhenPolicyAllows() throws {
        let conversation = makeConversation(cwd: nil)
        let policy = HarnessWorkspacePolicy(allowAmbientWorkspaceFallback: true)
        guard HarnessWorkspaceResolver.ambientIfKnown() != nil else {
            return
        }
        let resolved = try HarnessWorkspaceResolver.resolveForSideEffects(
            conversation: conversation,
            policy: policy
        )
        #expect(!resolved.isEmpty)
        #expect(resolved != "/")
    }
}
