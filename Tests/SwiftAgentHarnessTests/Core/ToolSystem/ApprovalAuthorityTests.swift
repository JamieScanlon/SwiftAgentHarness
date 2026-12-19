import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Who may decide an approval")
struct ApprovalAuthorityTests {
    private func opener(_ principal: String, verdict: Bool? = nil, origin: InputOrigin = .interactive) -> RequesterCapture {
        RequesterCapture(submitter: InputSubmitter(
            principal: principal, inputTrustRaw: nil, senderIsOwner: verdict, origin: origin, authSource: .embeddedHost
        ))
    }

    @Test("The owner decides everything; someone who demonstrably isn't decides nothing, even on their own run")
    func owner() {
        let authority = ApprovalAuthority()
        #expect(authority.covers(principal: "account:a", ownerVerdict: true, opener: nil, risk: .elevated))
        #expect(!authority.covers(principal: "account:b", ownerVerdict: false, opener: opener("account:b"), risk: .read))
    }

    @Test("Where nobody is known to be the owner, the host and whoever opened the run decide")
    func noOwnerMapping() {
        let authority = ApprovalAuthority()
        let local = InputSubmitter.localPrincipal
        #expect(authority.covers(principal: local, ownerVerdict: nil, opener: opener("sender:x"), risk: .elevated))
        #expect(authority.covers(principal: "sender:x", ownerVerdict: nil, opener: opener("sender:x"), risk: .execute))
        #expect(!authority.covers(principal: "sender:y", ownerVerdict: nil, opener: opener("sender:x"), risk: .read))
        #expect(!authority.covers(principal: "sender:x", ownerVerdict: nil, opener: nil, risk: .read))
        #expect(!authority.covers(principal: "sender:x", ownerVerdict: nil, opener: opener("sender:x", verdict: false), risk: .read))
    }

    @Test("A listed approver decides up to their ceiling")
    func listed() {
        let authority = ApprovalAuthority(approvers: [ApprovalApprover(principal: "account:b", ceiling: .write)])
        #expect(authority.covers(principal: "account:b", ownerVerdict: false, opener: nil, risk: .write))
        #expect(!authority.covers(principal: "account:b", ownerVerdict: false, opener: nil, risk: .execute))
        #expect(!authority.covers(principal: "account:c", ownerVerdict: false, opener: nil, risk: .read))
    }

    @Test("Approvers come from approvals.approvers; an entry without a principal or a known ceiling lets nobody in")
    func parsing() {
        let policy = ToolPolicyConfiguration.load(fromPromptConfigRoot: [
            "toolPolicy": [String: Any](),
            "approvals": ["approvers": [
                ["principal": " account:b ", "ceiling": "write"],
                ["principal": "account:c", "ceiling": "everything"],
                ["principal": "account:d"],
                ["principal": " ", "ceiling": "read"],
            ]],
        ])
        #expect(policy.approvalApprovers == [ApprovalApprover(principal: "account:b", ceiling: .write)])
        #expect(ToolPolicyConfiguration.load(fromPromptConfigRoot: ["toolPolicy": [String: Any]()]).approvalApprovers.isEmpty)
        #expect(ToolPolicyConfiguration.load(fromPromptConfigRoot: [
            "approvals": ["approvers": [["principal": "account:b", "ceiling": "read"]]],
        ]).approvalApprovers.count == 1)
        #expect(PromptConfigDocument.knownTopLevelKeys.contains("approvals"))
    }
}

@Suite("Deciding approvals under the conversation's authority")
struct ApprovalDeciderRuntimeTests {
    private struct Fixture {
        let session: HarnessRuntimeSession
        let service: ToolApprovalRuntimeService
        let conversationID: UUID
        let runID = UUID()
        let owner: UUID
        let call = ToolCallRequest(id: "c1", name: "bash", arguments: .object(["command": .string("make")]))

        func ask(risk: RiskClass = .write) async {
            _ = await service.registerPendingToolApproval(
                conversationID: conversationID, runID: runID, call: call, route: .user, isElevated: false
            )
            _ = await service.stateStore.place(
                ToolCallPlacement(risk: risk), callIn: conversationID, conversationID: conversationID, runID: runID,
                binding: ToolCallApprovalBinding.from(call: call), route: .user
            )
        }

        func answer(by account: UUID, _ status: ToolApprovalResolutionStatus = .approved, durable: Bool = false) async throws {
            try await service.resolveToolApprovalForAPI(
                conversationID: conversationID, runID: runID, toolName: "bash", route: .user, status: status,
                source: "test", reason: nil, durable: durable,
                decidedBy: ApprovalDeciderIdentity(principal: .account(account), unverifiedLabel: nil)
            )
        }

        func decided() async -> ToolApprovalResolution? {
            await service.toolApprovalResolution(
                conversationID: conversationID, runID: runID, binding: ToolCallApprovalBinding.from(call: call)
            )
        }
    }

    private func fixture(approvers: [ApprovalApprover] = []) async throws -> Fixture {
        let session = HarnessRuntimeSession(
            container: try HarnessTestModelContainer.makeInMemory(),
            toolPolicy: ToolPolicyConfiguration(approvalApprovers: approvers),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let service = await session.services.toolApprovalRuntimeService
        let owner = UUID()
        let conversation = try await service.deps.persistenceDomain.createConversation(
            with: APILayerRESTRouteTestSupport.makeTestModel(), userSystemPrompt: "sys", topic: "t", description: nil,
            metadata: nil, interactionMode: .chat, ownerAccountID: owner
        )
        return Fixture(session: session, service: service, conversationID: conversation.id, owner: owner)
    }

    private func preApprovedRules(_ fixture: Fixture) async -> [ToolPolicyRule] {
        await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.conversationID, runID: UUID()
        ).preApprovedToolRules
    }

    @Test("Another account's answer is refused and leaves the question open; the owner's stands")
    func strangerRefused() async throws {
        let fixture = try await fixture()
        await fixture.ask()
        await #expect(throws: ToolApprovalResolutionError.notAuthorized(toolName: "bash")) {
            try await fixture.answer(by: UUID())
        }
        #expect(await fixture.decided()?.status != .approved)
        try await fixture.answer(by: fixture.owner)
        #expect(await fixture.decided()?.status == .approved)
    }

    @Test("A listed approver answers within their ceiling and not above it")
    func ceiling() async throws {
        let approver = UUID()
        let fixture = try await fixture(approvers: [
            ApprovalApprover(principal: "account:\(approver.uuidString.lowercased())", ceiling: .write),
        ])
        await fixture.ask(risk: .execute)
        await #expect(throws: ToolApprovalResolutionError.notAuthorized(toolName: "bash")) {
            try await fixture.answer(by: approver)
        }
        let second = try await self.fixture(approvers: [
            ApprovalApprover(principal: "account:\(approver.uuidString.lowercased())", ceiling: .write),
        ])
        await second.ask(risk: .write)
        try await second.answer(by: approver)
        #expect(await second.decided()?.status == .approved)
    }

    @Test("Allow always from a listed approver allows the one call and writes no rule; the owner's writes one")
    func noRuleFromApprover() async throws {
        let approver = UUID()
        let fixture = try await fixture(approvers: [
            ApprovalApprover(principal: "account:\(approver.uuidString.lowercased())", ceiling: .elevated),
        ])
        await fixture.ask()
        try await fixture.answer(by: approver, durable: true)
        #expect(await fixture.decided()?.decision == .allowOnce)
        #expect(await preApprovedRules(fixture).isEmpty)

        let owned = try await self.fixture()
        await owned.ask()
        try await owned.answer(by: owned.owner, durable: true)
        #expect(await !preApprovedRules(owned).isEmpty)
    }

    @Test("A second device's late answer is still told the first one stands, even after the call ran")
    func lateAnswerAfterUse() async throws {
        let fixture = try await fixture()
        await fixture.ask()
        try await fixture.answer(by: fixture.owner)
        let binding = ToolCallApprovalBinding.from(call: fixture.call)
        #expect(await fixture.service.claimAllowance(
            conversationID: fixture.conversationID, runID: fixture.runID, binding: binding
        ))
        await #expect(throws: ToolApprovalResolutionError.alreadyAnswered(.approved)) {
            try await fixture.answer(by: fixture.owner, .denied)
        }
    }
}
