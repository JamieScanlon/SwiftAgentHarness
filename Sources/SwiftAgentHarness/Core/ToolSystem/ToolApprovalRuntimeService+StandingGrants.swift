import EasyJSON
import Foundation
import SwiftAgentKit

/// What a person's *allow always* did on an approval.
enum StandingGrantMintOutcome: Sendable, Equatable {
    /// The run isn't an automation's: allow-always writes an ordinary rule.
    case notAutomation
    case minted(StandingGrant)
    /// An automation's operation that can't be granted: it is allowed once.
    case notGrantable
}

public enum DeniedAutomationOperationError: Error, Sendable, Equatable {
    /// No such row the caller may see, or its automation or conversation is gone.
    case notFound
    /// The operation is one no standing grant may cover.
    case notGrantable
    /// The person holds no approval authority over the automation.
    case notAuthorized
}

extension ToolApprovalRuntimeService {
    func installAutomationDefinitionLookup(_ lookup: any AutomationDefinitionLookup) {
        automationLookup = lookup
    }

    func installAutomationApprovalRouter(_ router: any AutomationApprovalRouting) {
        automationApprovalRouter = router
    }

    func installAutomationApprovalAuthority(_ authority: any AutomationApprovalAuthorityChecking) {
        automationApprovalAuthority = authority
    }

    /// What an approval for `call` needs when `runID` is an automation's run; `nil` otherwise, or when the automation
    /// no longer exists (the ordinary path then applies).
    func automationApprovalContext(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isHumanOnly: Bool
    ) async -> AutomationApprovalContext? {
        guard let automation = await automation(conversationID: conversationID, runID: runID) else { return nil }
        let canAskPerson = await canReachOwner(of: automation.definition)
        if canAskPerson {
            await stateStore.noteAutomation(
                PendingApprovalAutomation(reference: automation.reference, isHumanOnly: isHumanOnly),
                conversationID: conversationID, runID: runID, binding: ToolCallApprovalBinding.from(call: call), route: route
            )
        }
        guard let definition = automation.definition else { return nil }
        let grantable = StandingGrantEligibility.isGrantable(
            toolName: call.name, arguments: call.arguments, isHumanOnly: isHumanOnly
        )
        return AutomationApprovalContext(
            definition: definition,
            canAskPerson: canAskPerson,
            grantable: grantable,
            scopeLine: AutomationApprovalText.scopeLine(
                automationName: definition.name,
                toolName: call.name,
                arguments: call.arguments,
                workingDirectory: definition.workingDirectory,
                grantable: grantable
            )
        )
    }

    func canAskPerson(conversationID: UUID, runID: UUID?) async -> Bool {
        guard let automation = await automation(conversationID: conversationID, runID: runID) else { return true }
        return await canReachOwner(of: automation.definition)
    }

    private func canReachOwner(of definition: AutomationDefinition?) async -> Bool {
        guard let definition, let automationApprovalRouter else { return true }
        return await automationApprovalRouter.canDeliverApprovals(for: definition)
    }

    /// Lists a call that was denied because nobody could be asked, so a person can allow it from the ledger.
    func recordUnansweredAutomationCall(
        _ context: AutomationApprovalContext,
        conversationID: UUID,
        call: ToolCallRequest
    ) async {
        await standingGrants.recordDenied(
            definition: context.definition,
            binding: ToolCallApprovalBinding.from(call: call),
            operation: ApprovalOperationSummary.oneLine(toolName: call.name, arguments: call.arguments),
            scopeLine: context.scopeLine,
            grantable: context.grantable,
            conversationID: conversationID,
            toolCallID: call.id,
            placement: await stateStore.placement(
                conversationID: conversationID, runID: nil, binding: ToolCallApprovalBinding.from(call: call), route: .user
            )
        )
    }

    /// Waits until no other approval card of the automation is open. `false` when the wait was cancelled.
    func acquireAutomationApprovalSlot(_ reference: AutomationReference, onQueued: @escaping @Sendable () -> Void) async -> Bool {
        await automationApprovalSlots.acquire(reference, onQueued: onQueued)
    }

    func releaseAutomationApprovalSlot(_ reference: AutomationReference) async {
        await automationApprovalSlots.release(reference)
    }

    /// The automation a run belongs to, from who the run was opened for: the conversation never decides it, so an
    /// interactive turn in a conversation an automation also uses is not the automation's. Without a `runID`, the
    /// conversation's open run is meant. `definition` is `nil` when the automation no longer exists.
    func automation(conversationID: UUID, runID: UUID?) async -> (reference: AutomationReference, definition: AutomationDefinition?)? {
        guard let automationLookup else { return nil }
        let inFlight = if let runID {
            await deps.inputAdmission.inFlightRecord(runID: runID)
        } else {
            await deps.inputAdmission.inFlightRecord(conversationID: conversationID)
        }
        guard let reference = inFlight?.requester?.automation else { return nil }
        return (reference, await automationLookup.definition(for: reference))
    }

    /// Whether the decision that minted a grant still stands: its maker still holds approval authority over the
    /// automation, and the conversation it was made in still exists.
    private func stands(_ decision: StandingGrantMintingDecision, over definition: AutomationDefinition) async -> Bool {
        guard await deps.persistenceDomain.modelConversation(id: decision.conversationID) != nil else { return false }
        return await automationApprovalAuthority.holdsApprovalAuthority(decision.decidedBy.principal, over: definition)
    }

    /// The automation's grants that may authorize a start now, as prior-decision candidates. Grants that fail a check
    /// are expired or invalidated on the way, and their events published.
    func standingGrantCandidates(conversationID: UUID, runID: UUID?) async -> [ToolStandingGrantMatchCandidate] {
        guard let automation = await automation(conversationID: conversationID, runID: runID) else { return [] }
        let (usable, transitions) = await standingGrants.usableGrants(
            for: automation.reference,
            definition: automation.definition,
            decisionStands: { decision, definition in await self.stands(decision, over: definition) }
        )
        for transition in transitions {
            await publishStandingGrantEvent(transition, conversationID: conversationID)
        }
        let workspaceDevice = await workspaceDeviceID(conversationID: conversationID)
        return usable.filter { grant in
            !WorkspaceFilesystemToolProvider.toolNames.contains(grant.binding.toolName) || grant.deviceID == workspaceDevice
        }.map { grant in
            ToolStandingGrantMatchCandidate(
                binding: grant.binding,
                citation: ToolStandingGrantCitation(
                    grantID: grant.id,
                    automationName: grant.automationName,
                    mintedBy: grant.mintingDecision.decidedBy.principal.displayName,
                    mintedAt: grant.mintedAt,
                    useNumber: grant.useCount + 1
                ),
                riskCeiling: grant.riskCeiling
            )
        }
    }

    /// On an automation's run, a person's *allow always* mints a standing grant for the exact operation.
    func mintStandingGrantIfAutomation(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute,
        arguments: JSON?,
        toolCallID: String?,
        decidedBy: ApprovalDeciderIdentity?,
        expiresAt: Date?
    ) async -> StandingGrantMintOutcome {
        guard let automationLookup else { return .notAutomation }
        let recorded = await stateStore.recordedAutomation(
            conversationID: conversationID, runID: runID, binding: binding, route: route
        )
        let live = await automation(conversationID: conversationID, runID: runID)?.reference
        guard let reference = recorded?.reference ?? live else { return .notAutomation }
        let identity = decidedBy ?? .host
        guard let definition = await automationLookup.definition(for: reference),
              let arguments,
              ToolCallApprovalBinding.from(toolName: binding.toolName, arguments: arguments) == binding,
              StandingGrantEligibility.isGrantable(
                  toolName: binding.toolName, arguments: arguments, isHumanOnly: recorded?.isHumanOnly ?? false
              ),
              await automationApprovalAuthority.holdsApprovalAuthority(identity.principal, over: definition)
        else { return .notGrantable }
        let placement = await stateStore.placement(conversationID: conversationID, runID: runID, binding: binding, route: route)
        guard placement?.risk != .elevated else { return .notGrantable }
        let grant = await standingGrants.mint(
            definition: definition,
            binding: binding,
            operation: ApprovalOperationSummary.oneLine(toolName: binding.toolName, arguments: arguments),
            decision: StandingGrantMintingDecision(
                decidedBy: identity,
                decidedAt: Date(),
                approvalID: stateStore.approvalID(conversationID: conversationID, runID: runID, binding: binding, route: route),
                conversationID: conversationID,
                toolCallID: toolCallID
            ),
            expiresAt: expiresAt,
            deviceID: placement?.deviceId,
            risk: placement?.risk ?? .execute
        )
        await standingGrants.removeDenied(automation: reference, binding: binding)
        await publishStandingGrantEvent(StandingGrantTransition(kind: .minted, grant: grant), conversationID: conversationID)
        return .minted(grant)
    }

    /// A person's *allow always* on an operation the ledger lists as denied with nobody to ask. It mints what
    /// answering the card would have, under the same rules.
    func allowDeniedAutomationOperation(
        id: String,
        decidedBy: ApprovalDeciderIdentity,
        expiresAt: Date? = nil,
        ownerAccountID: UUID? = nil
    ) async throws -> StandingGrant {
        if strictTenancyEnabled, ownerAccountID == nil { throw ToolApprovalOverruleError.ownerRequired }
        guard let row = await listDeniedAutomationOperations(ownerAccountID: ownerAccountID).first(where: { $0.id == id }),
              let definition = await automationLookup?.definition(for: row.automation)
        else { throw DeniedAutomationOperationError.notFound }
        guard row.grantable else { throw DeniedAutomationOperationError.notGrantable }
        guard await automationApprovalAuthority.holdsApprovalAuthority(decidedBy.principal, over: definition) else {
            throw DeniedAutomationOperationError.notAuthorized
        }
        guard await deps.persistenceDomain.modelConversation(id: row.conversationID) != nil else {
            throw DeniedAutomationOperationError.notFound
        }
        if let device = decidedBy.device {
            try await deps.devices.authorizeDecision(by: device, over: row.placement?.risk ?? .execute, approvalID: row.id, approved: true)
        }
        let grant = await standingGrants.mint(
            definition: definition,
            binding: row.binding,
            operation: row.operation,
            decision: StandingGrantMintingDecision(
                decidedBy: decidedBy,
                decidedAt: Date(),
                approvalID: row.id,
                conversationID: row.conversationID,
                toolCallID: row.toolCallID
            ),
            expiresAt: expiresAt,
            deviceID: row.placement?.deviceId,
            risk: row.placement?.risk ?? .execute
        )
        await standingGrants.removeDenied(automation: row.automation, binding: row.binding)
        await publishStandingGrantEvent(StandingGrantTransition(kind: .minted, grant: grant), conversationID: row.conversationID)
        return grant
    }

    /// Operations recently denied because nobody could be asked, latest first. A row whose automation was deleted or
    /// edited since is left out: it no longer says what the automation does.
    func listDeniedAutomationOperations(
        automation: AutomationReference? = nil,
        ownerAccountID: UUID? = nil
    ) async -> [DeniedAutomationOperation] {
        var rows: [DeniedAutomationOperation] = []
        for row in await standingGrants.deniedOperations(automation: automation, ownerAccountID: ownerAccountID) {
            guard let definition = await automationLookup?.definition(for: row.automation),
                  definition.generation == row.generation else { continue }
            rows.append(row)
        }
        return rows
    }

    /// A call started under a standing grant: one use is counted. Returns `nil` when the grant stopped being active
    /// after the call was matched; the start that was already committed still goes ahead.
    @discardableResult
    func recordStandingGrantUse(grantID: String, conversationID: UUID, toolCallID: String?) async -> StandingGrant? {
        guard let grant = await standingGrants.recordUse(grantID) else { return nil }
        await publishStandingGrantEvent(
            StandingGrantTransition(kind: .used, grant: grant),
            conversationID: conversationID,
            toolCallID: toolCallID
        )
        return grant
    }

    /// Revokes a grant from the ledger. Revoking twice is a no-op. Under strict tenancy only the grant's owner may.
    func revokeStandingGrant(id: String, by actor: ApprovalDeciderIdentity? = nil, ownerAccountID: UUID? = nil) async throws -> StandingGrant? {
        if strictTenancyEnabled {
            guard let ownerAccountID, let existing = await standingGrants.grant(id: id) else {
                throw ToolApprovalOverruleError.ownerRequired
            }
            guard existing.ownerAccountID == ownerAccountID else { return nil }
        }
        guard let (grant, changed) = await standingGrants.revoke(id, by: actor) else { return nil }
        if changed {
            await publishStandingGrantEvent(
                StandingGrantTransition(kind: .revoked, grant: grant),
                conversationID: grant.mintingDecision.conversationID
            )
        }
        return grant
    }

    func listStandingGrants(automation: AutomationReference? = nil, ownerAccountID: UUID? = nil) async -> [StandingGrant] {
        await standingGrants.list(automation: automation, ownerAccountID: ownerAccountID)
    }

    func publishStandingGrantEvent(
        _ transition: StandingGrantTransition,
        conversationID: UUID,
        toolCallID: String? = nil
    ) async {
        let grant = transition.grant
        let name: RuntimeLifecycleEventName
        switch transition.kind {
        case .minted: name = .approvalGrantMinted
        case .used: name = .approvalGrantUsed
        case .revoked: name = .approvalGrantRevoked
        case .invalidated, .expired: name = .approvalGrantInvalidated
        }
        var detail = ApprovalDecisionDetail()
        detail.provenanceSource = ToolPriorDecisionSource.standingGrant.rawValue
        detail.grantID = grant.id
        detail.automationID = grant.automation.id
        detail.ruleScope = grant.scope
        detail.useCount = grant.useCount
        switch transition.kind {
        case .invalidated: detail.stateReason = grant.invalidation?.rawValue
        case .expired: detail.stateReason = StandingGrantState.expired.rawValue
        case .revoked: detail.stateReason = grant.revokedBy?.principal.kind.rawValue
        case .minted, .used: break
        }
        await publication.publishRuntimeLifecycleWithFanout(RuntimeLifecycleEventPayload(
            name: name,
            conversationID: conversationID,
            toolName: grant.binding.toolName,
            toolCallID: toolCallID,
            source: "runtime.standingGrant",
            approval: detail
        ))
    }
}
