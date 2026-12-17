import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private struct FixedAutomationLookup: AutomationDefinitionLookup {
    let definition: AutomationDefinition

    func definition(for reference: AutomationReference) async -> AutomationDefinition? {
        reference == definition.reference ? definition : nil
    }
}

@Suite("Approvals raised by an automation's run")
struct AutomationApprovalRoutingTests {
    private let toolName = ConversationsToolProvider.listConversationsToolName
    private let reference = AutomationReference(kind: .schedule, id: "nightly")

    private var definition: AutomationDefinition {
        AutomationDefinition(
            reference: reference, name: "Nightly report", generation: 0,
            prompt: "list the conversations from last night", senderVerdict: "system"
        )
    }

    private func session(gate: ToolApprovalClassifierGate? = nil, toolCallID: String) throws -> HarnessRuntimeSession {
        HarnessRuntimeSession(
            container: try section6Container(),
            toolPolicy: ToolPolicyConfiguration(
                approvalRequiredToolNames: [toolName],
                approvalTimeoutMilliseconds: 200
            ),
            llmFactory: ScriptedLLMFactory(
                llm: ScriptedToolThenAnswerLLM(toolName: toolName, toolCallID: toolCallID, finalAssistantText: "done")
            ),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence(),
            toolApprovalClassifierGate: gate
        )
    }

    /// Creates the automation's host conversation the way the trigger dispatcher does, then runs one fire.
    private func fire(
        _ manager: HarnessRuntimeSession,
        router: (any AutomationApprovalRouting)? = nil,
        beforeRun: (UUID) async throws -> Void = { _ in }
    ) async throws -> ([RuntimeLifecycleEventPayload], [Message]) {
        let publisher = Section6ConversationEventCapture()
        await manager.setConversationTopicPublisher(publisher)
        await manager.installAutomationDefinitionLookup(FixedAutomationLookup(definition: definition))
        if let router {
            await manager.installAutomationApprovalRouter(router)
        }
        let hostID = try await manager.createConversation(with: section6Model(), userSystemPrompt: "automation", origin: .system)
        try await manager.stampTriggerHostConversation(
            conversationID: hostID,
            trigger: HarnessTrigger(
                id: "nightly-1", source: .cron, payload: definition.prompt,
                initiator: TriggerInitiator(kind: .system), trust: .system
            ),
            sessionKey: "cron:isolated:nightly"
        )
        try await beforeRun(hostID)
        let response = try #require(await AutomationRunTestSupport.send(
            manager, definition.prompt, conversationID: hostID, automation: reference
        ))
        await awaitStreamingRunSettled(manager, response: response, timeoutMS: 15_000)
        return (await publisher.runtimeLifecycleEvents(for: hostID), try await manager.listMessages(conversationID: hostID))
    }

    @Test("With no approval surface for the owner, the call is denied at once and the result names the fix")
    func noSurfaceDenies() async throws {
        let manager = try session(toolCallID: "call_no_surface")
        let (lifecycle, messages) = try await fire(manager, router: StaticAutomationApprovalRouter(available: false))
        #expect(!lifecycle.contains { $0.name == .toolApprovalRequired })
        let result = try #require(messages.first { $0.role == .tool && $0.toolCallId == "call_no_surface" })
        #expect(result.content.hasPrefix("Denied: no approval surface is connected for \u{201C}Nightly report\u{201D}'s owner"))
        #expect(result.content.contains("grants ledger"))
        let denied = try #require(await manager.deniedAutomationOperations(automation: reference).first)
        #expect(denied.binding == ToolCallApprovalBinding.from(toolName: toolName, arguments: .object([:])))
        #expect(denied.toolCallID == "call_no_surface")
        #expect(denied.grantable)
    }

    @Test("The card says up front what allow always would mint")
    func scopeLineOnCard() async throws {
        let manager = try session(toolCallID: "call_scope_line")
        let (lifecycle, _) = try await fire(manager, router: StaticAutomationApprovalRouter(available: true))
        let required = try #require(lifecycle.first { $0.name == .toolApprovalRequired && $0.toolName == toolName })
        let expected = AutomationApprovalText.scopeLine(
            automationName: "Nightly report", toolName: toolName, arguments: .object([:]),
            workingDirectory: nil, grantable: true
        )
        #expect(required.approvalPresentation?.blocks.contains(.context(expected)) == true)
        let buttons = required.approvalPresentation?.blocks.compactMap { block -> [ApprovalButton]? in
            if case .buttons(let buttons) = block { buttons } else { nil }
        }.first ?? []
        #expect(buttons.map(\.id).contains(ApprovalDecision.allowAlways.rawValue))
        #expect(expected.contains("on every future run, until you revoke it or the automation changes"))
    }

    @Test("The reviewer judges an automation's call against the automation's own prompt")
    func reviewerSeesAutomationPrompt() async throws {
        // No unstamped user messages count, so the automation's prompt is the only request to judge against.
        let gate = ToolApprovalClassifierGate(
            dispatcher: GatekeeperFixtures.dispatcher(provider: GatekeeperFixtures.provider(pClear: 0.97)),
            configuration: ToolApprovalClassifierConfiguration(policy: GatekeeperFixtures.policy())
        )
        let manager = try session(gate: gate, toolCallID: "call_reviewer_automation")
        let (lifecycle, _) = try await fire(manager)
        #expect(!lifecycle.contains { $0.name == .toolApprovalRequired })
        guard case .object(let state)? = await gate.records.first?.request?.state,
              case .string(let prompt)? = state["automation_prompt"] else {
            Issue.record("expected the automation's prompt in the reviewer's state")
            return
        }
        #expect(prompt == definition.prompt)
    }

    @Test("A later fire runs the granted operation without a card, cites the grant and counts the use")
    func grantCoversLaterFire() async throws {
        let manager = try session(toolCallID: "call_granted")
        let binding = ToolCallApprovalBinding.from(toolName: toolName, arguments: .object([:]))
        let (lifecycle, messages) = try await fire(manager) { hostID in
            let service = await manager.services.toolApprovalRuntimeService
            _ = await service.standingGrants.mint(
                definition: definition, binding: binding, operation: "`\(toolName)`",
                decision: StandingGrantMintingDecision(
                    decidedBy: .host, decidedAt: Date(), approvalID: "earlier", conversationID: hostID, toolCallID: "earlier"
                ),
                expiresAt: nil
            )
        }
        #expect(!lifecycle.contains { $0.name == .toolApprovalRequired })
        let dispatched = try #require(lifecycle.first { $0.name == .toolDispatched && $0.toolName == toolName })
        #expect(dispatched.approval?.provenanceSource == ToolPriorDecisionSource.standingGrant.rawValue)
        let used = try #require(lifecycle.first { $0.name == .approvalGrantUsed })
        #expect(used.approval?.useCount == 1)
        #expect(used.approval?.ruleScope == "automation:nightly")
        let result = try #require(messages.first { $0.role == .tool && $0.toolCallId == "call_granted" })
        #expect(!result.content.contains("Tool dispatch denied"))
        #expect(await manager.standingGrants().first?.useCount == 1)
    }
}

@Suite("Automation approval text and single flight")
struct AutomationApprovalUnitTests {
    @Test("The scope line names the automation and the exact command, shortened only for display")
    func scopeLine() {
        let line = AutomationApprovalText.scopeLine(
            automationName: "Nightly report", toolName: "bash",
            arguments: .object(["command": .string("/usr/bin/git pull --ff-only")]),
            workingDirectory: "~/reports", grantable: true
        )
        #expect(line == "\u{201C}Always allow\u{201D} lets \u{201C}Nightly report\u{201D} run `/usr/bin/git pull --ff-only` in `~/reports` on every future run, until you revoke it or the automation changes.")
        let long = AutomationApprovalText.scopeLine(
            automationName: "N", toolName: "bash",
            arguments: .object(["command": .string("echo " + String(repeating: "x", count: 300))]),
            workingDirectory: nil, grantable: true
        )
        #expect(long.contains("\u{2026}`"))
        let notGrantable = AutomationApprovalText.scopeLine(
            automationName: "Nightly report", toolName: "bash",
            arguments: .object(["command": .string("python3 -c 1")]), workingDirectory: nil, grantable: false
        )
        #expect(notGrantable == "This operation can't become a standing grant for \u{201C}Nightly report\u{201D}: it can only be allowed once.")
    }

    @Test("Removing a decision drops its button and keeps the rest of the card")
    func removingDecision() {
        let card = ApprovalPresentation.standard(title: "Run it?", context: ["why"])
        let trimmed = card.removingDecision(.allowAlways)
        let ids = trimmed.blocks.compactMap { block -> [String]? in
            if case .buttons(let buttons) = block { buttons.map(\.id) } else { nil }
        }.first
        #expect(ids == [ApprovalDecision.allowOnce.rawValue, ApprovalDecision.deny.rawValue])
        #expect(trimmed.blocks.contains(.context("why")))
        let bare = ApprovalPresentation(blocks: [.text("t"), .buttons([ApprovalButton(id: "allowAlways", label: "x")])])
        #expect(bare.removingDecision(.allowAlways).blocks == [.text("t")])
    }

    @Test("An automation's approval context says whether allow always could mint a grant")
    func contextGrantability() async throws {
        let session = HarnessRuntimeSession(
            container: try section6Container(),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let reference = AutomationReference(kind: .schedule, id: "nightly")
        await session.installAutomationDefinitionLookup(FixedAutomationLookup(definition: AutomationDefinition(
            reference: reference, name: "Nightly report", generation: 0, prompt: "p", senderVerdict: "system"
        )))
        await session.installAutomationApprovalRouter(StaticAutomationApprovalRouter(available: false))
        let hostID = try await session.createConversation(with: section6Model(), userSystemPrompt: "a", origin: .system)
        let service = await session.services.toolApprovalRuntimeService
        let plain = ToolCallRequest(id: "a", name: "bash", arguments: .object(["command": .string("git status")]))
        func context(_ call: ToolCallRequest, runID: UUID, isHumanOnly: Bool = false) async -> AutomationApprovalContext? {
            await service.automationApprovalContext(
                conversationID: hostID, runID: runID, call: call, route: .user, isHumanOnly: isHumanOnly
            )
        }
        let person = await AutomationRunTestSupport.openRun(session, conversationID: hostID, automation: nil)
        #expect(await context(plain, runID: person) == nil)
        let fire = await AutomationRunTestSupport.openRun(session, conversationID: hostID, automation: reference)
        let granted = try #require(await context(plain, runID: fire))
        #expect(granted.grantable)
        #expect(!granted.canAskPerson)
        let eval = ToolCallRequest(id: "b", name: "bash", arguments: .object(["command": .string("python3 -c 1")]))
        #expect(await context(eval, runID: fire)?.grantable == false)
        #expect(await context(plain, runID: fire, isHumanOnly: true)?.grantable == false)
    }

    @Test("A second card for the same automation waits until the first is answered; others don't")
    func singleFlight() async {
        let slots = AutomationApprovalSingleFlight()
        let nightly = AutomationReference(kind: .schedule, id: "nightly")
        let deploys = AutomationReference(kind: .webhook, id: "deploys")
        #expect(await slots.acquire(nightly))
        #expect(await slots.acquire(deploys))
        let second = Task { await slots.acquire(nightly) }
        try? await Task.sleep(for: .milliseconds(20))
        await slots.release(nightly)
        #expect(await second.value)
        #expect(await slots.isHeld(nightly))
        await slots.release(nightly)
        #expect(await !slots.isHeld(nightly))
        await slots.release(nightly)
        #expect(await !slots.isHeld(nightly))
    }

    @Test("A cancelled waiter gives up without holding the slot")
    func cancelledWaiter() async {
        let slots = AutomationApprovalSingleFlight()
        let nightly = AutomationReference(kind: .schedule, id: "nightly")
        #expect(await slots.acquire(nightly))
        let waiter = Task { await slots.acquire(nightly) }
        try? await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        #expect(await waiter.value == false)
        await slots.release(nightly)
        #expect(await !slots.isHeld(nightly))
    }
}
