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

private actor RevocableAuthority: AutomationApprovalAuthorityChecking {
    private var withdrawn: Set<ApprovalPrincipal> = []

    func withdraw(_ principal: ApprovalPrincipal) { withdrawn.insert(principal) }

    func holdsApprovalAuthority(_ principal: ApprovalPrincipal, over automation: AutomationDefinition) -> Bool {
        !withdrawn.contains(principal)
    }
}

@Suite("Standing grants in the approval runtime")
struct StandingGrantRuntimeTests {
    private let reference = AutomationReference(kind: .schedule, id: "nightly")
    private let alex = ApprovalDeciderIdentity(principal: .account(UUID()), unverifiedLabel: "alex")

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
        let runID: UUID
    }

    /// A runtime session with a conversation and one open run in it: the automation's, or an interactive one.
    private func fixture(stamp: Bool = true, automation: Bool = true) async throws -> Fixture {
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
                sessionKey: "cron:isolated:nightly"
            )
        }
        let lookup = MutableAutomationLookup()
        await lookup.set(definition(), for: reference)
        await session.installAutomationDefinitionLookup(lookup)
        let runID = await AutomationRunTestSupport.openRun(
            session, conversationID: hostID, automation: automation ? reference : nil
        )
        return Fixture(
            session: session, service: await session.services.toolApprovalRuntimeService, lookup: lookup,
            hostID: hostID, runID: runID
        )
    }

    private func ask(_ fixture: Fixture, command: String, callID: String = "c1") async -> ToolCallRequest {
        let call = ToolCallRequest(id: callID, name: "bash", arguments: .object(["command": .string(command)]))
        _ = await fixture.service.registerPendingToolApproval(
            conversationID: fixture.hostID, runID: fixture.runID, call: call, route: .user, isElevated: false
        )
        return call
    }

    private func allowAlways(
        _ fixture: Fixture, by decider: ApprovalDeciderIdentity? = nil, expiresAt: Date? = nil
    ) async throws {
        try await fixture.service.resolveToolApprovalForAPI(
            conversationID: fixture.hostID, runID: fixture.runID, toolName: "bash", route: .user,
            status: .approved, source: "api", reason: nil, durable: true, decidedBy: decider ?? alex, expiresAt: expiresAt
        )
    }

    /// What a later fire of the automation starts with.
    private func priorDecisions(_ fixture: Fixture) async -> ToolPriorDecisions {
        let later = await AutomationRunTestSupport.openRun(fixture.session, conversationID: fixture.hostID, automation: reference)
        return await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: later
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
        #expect(grant.mintingDecision.decidedBy == alex)
        #expect(grant.expiresAt == expiry)
        #expect(grant.mintingDecision.conversationID == fixture.hostID)
        #expect(grant.mintingDecision.toolCallID == "c1")
        #expect(grant.mintingDecision.approvalID.contains(fixture.runID.uuidString))
        #expect(grant.operation.contains("git status"))

        let resolution = try #require(await fixture.service.toolApprovalResolution(
            conversationID: fixture.hostID, runID: fixture.runID, binding: grant.binding
        ))
        #expect(resolution.decision == .allowOnce)
        let later = await AutomationRunTestSupport.openRun(fixture.session, conversationID: fixture.hostID, automation: reference)
        let configuration = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: later
        )
        #expect(configuration.preApprovedToolRules.isEmpty)
        #expect(configuration.priorDecisions.standingGrants.first?.citation.mintedBy == alex.principal.displayName)
        #expect(configuration.priorDecisions.standingGrants.map(\.binding) == [grant.binding])
        #expect(configuration.priorDecisions.standingGrants.first?.citation.useNumber == 1)
        #expect(configuration.priorDecisions.standingGrants.first?.citation.automationName == "Nightly report")
    }

    @Test("A grant names how much its operation could change, and an elevated call gets none")
    func riskCeiling() async throws {
        func place(_ fixture: Fixture, _ call: ToolCallRequest, isElevated: Bool) async {
            let entry = ToolRegistryEntry(definition: ToolDefinition(name: "bash", description: "", parameters: [], type: .function), source: .local)
            _ = await fixture.service.placeCall(
                call, entry: entry, isElevated: isElevated, conversationID: fixture.hostID, approvalConversationID: fixture.hostID,
                runID: fixture.runID, route: .user
            )
        }
        let reading = try await fixture()
        await place(reading, await ask(reading, command: "git status"), isElevated: false)
        try await allowAlways(reading)
        let grant = try #require(await reading.session.standingGrants().first)
        #expect(grant.risk == .read)
        #expect(await priorDecisions(reading).standingGrants.map(\.riskCeiling) == [.read])

        let elevated = try await fixture()
        await place(elevated, await ask(elevated, command: "git status"), isElevated: true)
        try await allowAlways(elevated)
        #expect(await elevated.session.standingGrants().isEmpty)

        // A grant stored before classes were recorded.
        var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Any])
        stored["risk"] = nil
        let old = try JSONDecoder().decode(StandingGrant.self, from: JSONSerialization.data(withJSONObject: stored))
        #expect(old.riskCeiling == .execute)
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
        let revoked = try await fixture.session.revokeStandingGrant(id: grant.id, by: alex)
        #expect(revoked?.state == .revoked)
        #expect(await priorDecisions(fixture).standingGrants.isEmpty)
        let again = try await fixture.session.revokeStandingGrant(id: grant.id, by: .host)
        #expect(again?.revokedBy == alex)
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

    @Test("An interactive turn in the automation's own conversation still writes an ordinary rule")
    func interactiveTurn() async throws {
        let fixture = try await fixture(automation: false)
        _ = await ask(fixture, command: "git status")
        await #expect(throws: ToolApprovalResolutionError.notAuthorized(toolName: "bash")) { try await allowAlways(fixture) }
        try await allowAlways(fixture, by: .host)
        #expect(await fixture.session.standingGrants().isEmpty)
        let configuration = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: UUID()
        )
        #expect(!configuration.preApprovedToolRules.isEmpty)
    }

    @Test("A schedule threaded into a person's conversation mints grants that the person's own turns never use")
    func threadedSchedule() async throws {
        let fixture = try await fixture(stamp: false)
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        #expect(await fixture.session.standingGrants().first?.automation == reference)

        let person = await AutomationRunTestSupport.openRun(fixture.session, conversationID: fixture.hostID, automation: nil)
        let theirs = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.hostID, runID: person
        )
        #expect(theirs.priorDecisions.standingGrants.isEmpty)
        #expect(theirs.preApprovedToolRules.isEmpty)
        #expect(await priorDecisions(fixture).standingGrants.count == 1)
    }

    @Test("An answer that arrives after the automation's run ended still mints a grant, never a rule")
    func lateAnswer() async throws {
        let fixture = try await fixture()
        _ = await ask(fixture, command: "git status")
        await AutomationRunTestSupport.openRun(fixture.session, conversationID: fixture.hostID, automation: nil)
        try await allowAlways(fixture)
        #expect(await fixture.session.standingGrants().count == 1)
    }

    @Test("A tool tagged human-only never becomes a grant, whatever the answer says")
    func humanOnlyTag() async throws {
        let fixture = try await fixture()
        let call = ToolCallRequest(id: "c1", name: "bash", arguments: .object(["command": .string("git status")]))
        let context = try #require(await fixture.service.automationApprovalContext(
            conversationID: fixture.hostID, runID: fixture.runID, call: call, route: .user, isHumanOnly: true
        ))
        #expect(!context.grantable)
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        #expect(await fixture.session.standingGrants().isEmpty)
    }

    @Test("A grant dies when the person who minted it loses authority over the automation")
    func authorityWithdrawn() async throws {
        let fixture = try await fixture()
        let authority = RevocableAuthority()
        await fixture.session.installAutomationApprovalAuthority(authority)
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        #expect(await priorDecisions(fixture).standingGrants.count == 1)
        await authority.withdraw(alex.principal)
        #expect(await priorDecisions(fixture).standingGrants.isEmpty)
        let grant = try #require(await fixture.session.standingGrants().first)
        #expect(grant.state == .invalidated)
        #expect(grant.invalidation == .decisionWithdrawn)
    }

    @Test("Someone with no authority over the automation can't mint a grant")
    func mintingNeedsAuthority() async throws {
        let fixture = try await fixture()
        var owned = definition()
        owned.ownerAccountID = UUID()
        await fixture.lookup.set(owned, for: reference)
        _ = await ask(fixture, command: "git status")
        await #expect(throws: ToolApprovalResolutionError.notAuthorized(toolName: "bash")) { try await allowAlways(fixture) }
        #expect(await fixture.session.standingGrants().isEmpty)
    }

    @Test("Deleting the conversation the approval was raised in withdraws the decision")
    func conversationDeleted() async throws {
        let fixture = try await fixture()
        _ = await ask(fixture, command: "git status")
        try await allowAlways(fixture)
        let other = try await fixture.session.createConversation(with: section6Model(), userSystemPrompt: "x", origin: .system)
        try await fixture.session.deleteConversation(conversationID: fixture.hostID, hard: true)
        let run = await AutomationRunTestSupport.openRun(fixture.session, conversationID: other, automation: reference)
        #expect(await fixture.service.standingGrantCandidates(conversationID: other, runID: run).isEmpty)
        #expect(await fixture.session.standingGrants().first?.invalidation == .decisionWithdrawn)
    }

    @Test("A denied operation can be allowed from the ledger until the automation is edited")
    func allowDenied() async throws {
        let fixture = try await fixture()
        let call = ToolCallRequest(id: "c1", name: "bash", arguments: .object(["command": .string("git status")]))
        let context = try #require(await fixture.service.automationApprovalContext(
            conversationID: fixture.hostID, runID: fixture.runID, call: call, route: .user, isHumanOnly: false
        ))
        await fixture.service.recordUnansweredAutomationCall(context, conversationID: fixture.hostID, call: call)
        let row = try #require(await fixture.session.deniedAutomationOperations(automation: reference).first)
        #expect(row.scopeLine == context.scopeLine)

        await fixture.lookup.set(definition(generation: 1), for: reference)
        #expect(await fixture.session.deniedAutomationOperations().isEmpty)
        await #expect(throws: DeniedAutomationOperationError.notFound) {
            try await fixture.session.allowDeniedAutomationOperation(id: row.id, decidedBy: alex)
        }

        await fixture.lookup.set(definition(), for: reference)
        let grant = try await fixture.session.allowDeniedAutomationOperation(id: row.id, decidedBy: alex)
        #expect(grant.mintingDecision.decidedBy == alex)
        #expect(grant.mintingDecision.approvalID == row.id)
        #expect(await fixture.session.deniedAutomationOperations().isEmpty)
        #expect(await priorDecisions(fixture).standingGrants.map(\.binding) == [ToolCallApprovalBinding.from(call: call)])
    }

    @Test("Without an installed lookup no run is an automation's")
    func noLookup() async throws {
        let session = HarnessRuntimeSession(
            container: try section6Container(),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let hostID = try await session.createConversation(with: section6Model(), userSystemPrompt: "x", origin: .system)
        let runID = await AutomationRunTestSupport.openRun(session, conversationID: hostID, automation: reference)
        let service = await session.services.toolApprovalRuntimeService
        #expect(await service.automation(conversationID: hostID, runID: runID) == nil)
    }
}
