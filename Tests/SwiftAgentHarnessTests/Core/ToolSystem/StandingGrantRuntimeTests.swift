import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private actor MutableAutomationLookup: AutomationDefinitionLookup {
    var definitions: [AutomationReference: AutomationDefinition] = [:]

    func set(_ definition: AutomationDefinition?, for reference: AutomationReference) {
        definitions[reference] = definition
    }

    func definition(for reference: AutomationReference) -> AutomationDefinition? {
        definitions[reference]
    }
}

@Suite("Standing grants in the approval runtime")
struct StandingGrantRuntimeTests {
    private let reference = AutomationReference(kind: .schedule, id: "nightly")

    private func definition(generation: Int = 0) -> AutomationDefinition {
        AutomationDefinition(
            reference: reference, name: "Nightly report", generation: generation,
            prompt: "summarise the night's reports", senderVerdict: "owner"
        )
    }

    private struct Fixture {
        let session: HarnessRuntimeSession
        let service: ToolApprovalRuntimeService
        let lookup: MutableAutomationLookup
        let hostID: UUID
        /// The fire whose call was asked about; later fires are new runs.
        let runID = UUID()
    }

    /// A runtime session with an automation's host conversation, as the trigger dispatcher creates it.
    private func fixture(sessionKey: String = "cron:isolated:nightly", stamp: Bool = true) async throws -> Fixture {
        let session = HarnessRuntimeSession(
            container: try section6Container(),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let hostID = try await session.createConversation(
            with: section6Model(), userSystemPrompt: "automation", origin: .system
        )
        if stamp {
            try await session.stampTriggerHostConversation(
                conversationID: hostID,
                trigger: HarnessTrigger(
                    id: "nightly-1", source: .cron, payload: "summarise the night's reports",
                    initiator: TriggerInitiator(kind: .system), trust: .system
                ),
                sessionKey: sessionKey
            )
        }
        let lookup = MutableAutomationLookup()
        await lookup.set(definition(), for: reference)
        await session.installAutomationDefinitionLookup(lookup)
        return Fixture(session: session, service: await session.services.toolApprovalRuntimeService, lookup: lookup, hostID: hostID)
    }

    private func ask(_ fixture: Fixture, command: String, callID: String = "c1") async -> ToolCallRequest {
        let call = ToolCallRequest(id: callID, name: "bash", arguments: .object(["command": .string(command)]))
        _ = await fixture.service.registerPendingToolApproval(
            conversationID: fixture.hostID, runID: fixture.runID, call: call, route: .user, isElevated: false
        )
        return call
    }

    private func allowAlways(_ fixture: Fixture, expiresAt: Date? = nil) async throws {
        try await fixture.service.resolveToolApprovalForAPI(
            conversationID: fixture.hostID, runID: fixture.runID, toolName: "bash", route: .user,
            status: .approved, source: "api", reason: nil, durable: true, decidedBy: "alex", expiresAt: expiresAt
        )
    }

    /// What a later fire of the automation starts with.
    private func priorDecisions(_ fixture: Fixture) async -> ToolPriorDecisions {
        await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: UUID()
        ).priorDecisions
    }

    @Test("Allow always on an automation's run mints a grant for the exact operation instead of a rule")
    func mints() async throws {
        let fixture = try await fixture()
        let call = await ask(fixture, command: "git status")
        let expiry = Date().addingTimeInterval(86_400)
        try await allowAlways(fixture, expiresAt: expiry)

        let grants = await fixture.session.standingGrants()
        #expect(grants.count == 1)
        let grant = try #require(grants.first)
        #expect(grant.automation == reference)
        #expect(grant.scope == "automation:nightly")
        #expect(grant.binding == ToolCallApprovalBinding.from(call: call))
        #expect(grant.mintedBy == "alex")
        #expect(grant.expiresAt == expiry)
        #expect(grant.mintingRecord.conversationID == fixture.hostID)
        #expect(grant.mintingRecord.toolCallID == "c1")
        #expect(grant.operation.contains("git status"))

        let resolution = try #require(await fixture.service.toolApprovalResolution(
            conversationID: fixture.hostID, runID: fixture.runID, binding: grant.binding
        ))
        #expect(resolution.decision == .allowOnce)
        let configuration = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: UUID()
        )
        #expect(configuration.preApprovedToolRules.isEmpty)
        #expect(configuration.priorDecisions.standingGrants.map(\.binding) == [grant.binding])
        #expect(configuration.priorDecisions.standingGrants.first?.citation.useNumber == 1)
        #expect(configuration.priorDecisions.standingGrants.first?.citation.automationName == "Nightly report")
    }

    @Test("A later start under the grant is matched with its provenance and counted")
    func usesAreCounted() async throws {
        let fixture = try await fixture()
        let call = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        let decisions = await priorDecisions(fixture)
        let match = try #require(ToolPriorDecisionMatcher.match(
            call: call, entry: ToolRegistryEntry(definition: ToolDefinition(name: "bash", description: "", parameters: [], type: .function), source: .local), decisions: decisions, groupIndex: .empty
        ))
        #expect(match.source == .standingGrant)
        let grant = try #require(match.grant)

        let observe = AgentRuntimeSessionService.provenanceObserver(
            toolApproval: fixture.service,
            lifecycleEmitter: AgentRuntimeLifecycleEmitter { _, _ in },
            conversationID: fixture.hostID, runID: nil, iteration: 1, modelID: nil
        )
        await observe(call, match)
        await observe(call, match)
        #expect(await fixture.session.standingGrants().first?.useCount == 2)
        #expect(await priorDecisions(fixture).standingGrants.first?.citation.useNumber == 3)
        #expect(grant.automationName == "Nightly report")
    }

    @Test("Editing the automation invalidates its grants at the next start")
    func editInvalidates() async throws {
        let fixture = try await fixture()
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        await fixture.lookup.set(definition(generation: 1), for: reference)
        #expect(await priorDecisions(fixture).standingGrants.isEmpty)
        let grant = try #require(await fixture.session.standingGrants().first)
        #expect(grant.state == .invalidated)
        #expect(grant.invalidation == .definitionChanged)
    }

    @Test("Deleting the automation invalidates its grants")
    func deleteInvalidates() async throws {
        let fixture = try await fixture()
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        await fixture.lookup.set(nil, for: reference)
        #expect(await priorDecisions(fixture).standingGrants.isEmpty)
        #expect(await fixture.session.standingGrants().first?.invalidation == .automationDeleted)
    }

    @Test("A revoked grant stops authorizing; revoking again changes nothing")
    func revoke() async throws {
        let fixture = try await fixture()
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        let grant = try #require(await fixture.session.standingGrants().first)
        let revoked = try await fixture.session.revokeStandingGrant(id: grant.id, by: "alex")
        #expect(revoked?.state == .revoked)
        #expect(await priorDecisions(fixture).standingGrants.isEmpty)
        let again = try await fixture.session.revokeStandingGrant(id: grant.id, by: "sam")
        #expect(again?.revokedBy == "alex")
        #expect(try await fixture.session.revokeStandingGrant(id: "g-missing") == nil)
    }

    @Test("An operation that can't be granted is allowed once and nothing persists")
    func notGrantableAllowsOnce() async throws {
        let fixture = try await fixture()
        let call = await ask(fixture, command: "python3 -c 'print(1)'")
        try await allowAlways(fixture)
        #expect(await fixture.session.standingGrants().isEmpty)
        let configuration = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: UUID()
        )
        #expect(configuration.preApprovedToolRules.isEmpty)
        let resolution = await fixture.service.toolApprovalResolution(
            conversationID: fixture.hostID, runID: fixture.runID, binding: ToolCallApprovalBinding.from(call: call)
        )
        #expect(resolution?.decision == .allowOnce)
    }

    @Test("Outside an automation, allow always still writes an ordinary rule")
    func ordinaryConversation() async throws {
        let fixture = try await fixture(stamp: false)
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        #expect(await fixture.session.standingGrants().isEmpty)
        let configuration = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: UUID()
        )
        #expect(!configuration.preApprovedToolRules.isEmpty)
    }

    @Test("Without an installed lookup no run is an automation's")
    func noLookup() async throws {
        let session = HarnessRuntimeSession(
            container: try section6Container(),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let hostID = try await session.createConversation(with: section6Model(), userSystemPrompt: "x", origin: .system)
        try await session.stampTriggerHostConversation(
            conversationID: hostID,
            trigger: HarnessTrigger(id: "t", source: .cron, payload: "p", initiator: TriggerInitiator(kind: .system), trust: .system),
            sessionKey: "cron:isolated:nightly"
        )
        let service = await session.services.toolApprovalRuntimeService
        #expect(await service.automation(forConversation: hostID) == nil)
    }

    @Test("A sub-agent of an automation run belongs to the same automation")
    func subAgentRun() async throws {
        let fixture = try await fixture()
        let child = try await fixture.service.deps.persistenceDomain.createIsolatedSubAgent(
            parentConversationID: fixture.hostID, selectedModel: section6Model(), userSystemPrompt: "child",
            interactionMode: .chat
        )
        let found = await fixture.service.automation(forConversation: child.id)
        #expect(found?.reference == reference)
    }
}
