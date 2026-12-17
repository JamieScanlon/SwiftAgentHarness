import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Automation identity of sub-agent runs")
struct AutomationSubAgentIdentityTests {
    private let nightly = AutomationReference(kind: .schedule, id: "nightly")

    private func session() async throws -> HarnessRuntimeSession {
        HarnessRuntimeSession(
            container: try section6Container(),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
    }

    private func child(
        of parentID: UUID, in session: HarnessRuntimeSession, modeProfileID: String? = nil, spawned: Bool = true
    ) async throws -> ModelConversation {
        try await session.services.agentRuntimeSessionService.deps.persistenceDomain.createIsolatedSubAgent(
            parentConversationID: parentID,
            selectedModel: section6Model(),
            userSystemPrompt: "child",
            metadata: spawned ? .object(["subAgentLifecycleID": .string("spawn-1")]) : nil,
            interactionMode: .chat,
            modeProfileID: modeProfileID
        )
    }

    @Test("A sub-agent spawned by an automation's run works for the automation; one spawned by a person's turn doesn't")
    func spawnedByRun() async throws {
        let session = try await session()
        let parentID = try await session.createConversation(with: section6Model(), userSystemPrompt: "x")
        let spawned = try await child(of: parentID, in: session)
        let runtime = await session.services.agentRuntimeSessionService
        #expect(await runtime.automationDelegating(to: spawned) == nil)
        await AutomationRunTestSupport.openRun(session, conversationID: parentID, automation: nil)
        #expect(await runtime.automationDelegating(to: spawned) == nil)
        await AutomationRunTestSupport.openRun(session, conversationID: parentID, automation: nightly)
        #expect(await runtime.automationDelegating(to: spawned) == nightly)
        let unrelated = try await child(of: parentID, in: session, spawned: false)
        #expect(await runtime.automationDelegating(to: unrelated) == nil)
    }

    @Test("A delegated fire's worker works for the automation its host was created for, with no run open in the host")
    func delegatedFire() async throws {
        let session = try await session()
        let hostID = try await session.createConversation(with: section6Model(), userSystemPrompt: "x", origin: .system)
        try await session.stampTriggerHostConversation(
            conversationID: hostID,
            trigger: HarnessTrigger(
                id: "nightly-1", source: .cron, payload: "p", initiator: TriggerInitiator(kind: .system), trust: .system
            ),
            sessionKey: "cron:delegated:nightly"
        )
        let runtime = await session.services.agentRuntimeSessionService
        let worker = try await child(of: hostID, in: session, modeProfileID: TriggerDelegatePrompts.modeProfileID)
        #expect(await runtime.automationDelegating(to: worker) == nightly)
        let other = try await child(of: hostID, in: session)
        #expect(await runtime.automationDelegating(to: other) == nil)
    }
}
