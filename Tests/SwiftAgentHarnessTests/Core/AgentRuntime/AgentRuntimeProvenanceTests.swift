import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("AgentRuntime provenance for flagged calls")
struct AgentRuntimeProvenanceTests {
    private let toolName = ConversationsToolProvider.listConversationsToolName

    private func session(
        toolPolicy: ToolPolicyConfiguration,
        toolCallID: String,
        gate: ToolApprovalClassifierGate? = nil
    ) throws -> HarnessRuntimeSession {
        HarnessRuntimeSession(
            container: try section6Container(),
            toolPolicy: toolPolicy,
            llmFactory: ScriptedLLMFactory(
                llm: ScriptedToolThenAnswerLLM(toolName: toolName, toolCallID: toolCallID, finalAssistantText: "done")
            ),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence(),
            toolApprovalClassifierGate: gate
        )
    }

    private func run(
        _ manager: HarnessRuntimeSession,
        beforeSend: (UUID) async throws -> Void = { _ in }
    ) async throws -> (UUID, [RuntimeLifecycleEventPayload], [Message]) {
        let publisher = Section6ConversationEventCapture()
        await manager.setConversationTopicPublisher(publisher)
        try await manager.createConversation(with: section6Model(), userSystemPrompt: "provenance")
        let conversationID = try #require(await manager.currentConversationID)
        try await beforeSend(conversationID)
        let response = try await manager.sendMessageAndStreamResponse(
            "list my recent conversations", images: [], conversationID: conversationID
        )
        await awaitStreamingRunSettled(manager, response: response, timeoutMS: 15_000)
        let lifecycle = await publisher.runtimeLifecycleEvents(for: conversationID)
        let messages = try await manager.listMessages(conversationID: conversationID)
        return (conversationID, lifecycle, messages)
    }

    @Test("A flagged call covered by an allow-always rule runs without a prompt and says which rule let it through")
    func allowAlwaysRule() async throws {
        let toolCallID = "call_rule_provenance"
        let manager = try session(
            toolPolicy: ToolPolicyConfiguration(approvalRequiredToolNames: [toolName], approvalTimeoutMilliseconds: 200),
            toolCallID: toolCallID
        )
        let (_, lifecycle, messages) = try await run(manager) { conversationID in
            let service = await manager.services.toolApprovalRuntimeService
            await service.grantDurableToolRule(toolName: self.toolName, conversationID: conversationID)
        }

        #expect(!lifecycle.contains { $0.name == .toolApprovalRequired })
        let toolResult = try #require(messages.first { $0.role == .tool && $0.toolCallId == toolCallID })
        #expect(toolResult.content.hasSuffix("Ran without asking: rule `\(toolName)` in host settings."))

        let dispatched = try #require(lifecycle.first { $0.name == .toolDispatched })
        #expect(dispatched.toolName == toolName)
        #expect(dispatched.toolCallID == toolCallID)
        #expect(dispatched.approval?.provenanceSource == "allow-always-rule")
        #expect(dispatched.approval?.ruleToken == toolName)
        #expect(dispatched.approval?.ruleScope == "host settings")
    }

    @Test("A call the base rules allow is never labelled, even when a rule also covers it")
    func unflaggedUnlabelled() async throws {
        let toolCallID = "call_unflagged"
        let manager = try session(toolPolicy: ToolPolicyConfiguration(), toolCallID: toolCallID)
        let (_, lifecycle, messages) = try await run(manager) { conversationID in
            let service = await manager.services.toolApprovalRuntimeService
            await service.grantDurableToolRule(toolName: self.toolName, conversationID: conversationID)
        }
        let toolResult = try #require(messages.first { $0.role == .tool && $0.toolCallId == toolCallID })
        #expect(!toolResult.content.contains("Ran without asking"))
        #expect(!lifecycle.contains { $0.name == .toolDispatched })
    }

    @Test("A durable rule cannot lift an availability block")
    func ruleCannotLiftFloor() async throws {
        let toolCallID = "call_floor"
        let manager = try session(
            toolPolicy: ToolPolicyConfiguration(
                escalationRequiredToolNames: [toolName],
                approvalRequiredToolNames: [toolName]
            ),
            toolCallID: toolCallID
        )
        let (_, lifecycle, messages) = try await run(manager) { conversationID in
            let service = await manager.services.toolApprovalRuntimeService
            await service.grantDurableToolRule(toolName: self.toolName, conversationID: conversationID)
        }
        #expect(!lifecycle.contains { $0.name == .toolDispatched })
        if let toolResult = messages.first(where: { $0.role == .tool && $0.toolCallId == toolCallID }) {
            #expect(toolResult.content.contains("denied"))
            #expect(!toolResult.content.contains("Ran without asking"))
        }
    }

    @Test("A reviewer allow is labelled with its receipt and covers that one call only")
    func reviewerAllow() async throws {
        let toolCallID = "call_reviewer_provenance"
        var configuration = ToolApprovalClassifierConfiguration(policy: GatekeeperFixtures.policy())
        configuration.includeUnstampedUserMessages = true
        let gate = ToolApprovalClassifierGate(
            dispatcher: GatekeeperFixtures.dispatcher(provider: GatekeeperFixtures.provider(pClear: 0.97)),
            configuration: configuration
        )
        let manager = try session(
            toolPolicy: ToolPolicyConfiguration(approvalRequiredToolNames: [toolName], approvalTimeoutMilliseconds: 200),
            toolCallID: toolCallID,
            gate: gate
        )
        let (conversationID, lifecycle, messages) = try await run(manager)

        let toolResult = try #require(messages.first { $0.role == .tool && $0.toolCallId == toolCallID })
        #expect(toolResult.content.contains("Ran without asking: the approval reviewer cleared it (receipt "))
        let dispatched = try #require(lifecycle.first { $0.name == .toolDispatched })
        #expect(dispatched.approval?.provenanceSource == "reviewer")
        #expect(dispatched.approval?.receiptID?.isEmpty == false)

        let service = await manager.services.toolApprovalRuntimeService
        let resolved = try #require(lifecycle.first { $0.name == .toolApprovalResolved })
        let leftover = await service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(),
            conversationID: conversationID,
            runID: resolved.runID
        )
        #expect(leftover.priorDecisions.reviewerAllowances.isEmpty)
        #expect(leftover.preApprovedCallBindings.isEmpty)
    }
}
