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

extension ToolApprovalRuntimeService {
    func installAutomationDefinitionLookup(_ lookup: any AutomationDefinitionLookup) {
        automationLookup = lookup
    }

    func installAutomationApprovalRouter(_ router: any AutomationApprovalRouting) {
        automationApprovalRouter = router
    }

    /// What an approval for `call` needs when the conversation is an automation's run; `nil` otherwise, or when the
    /// automation no longer exists (the ordinary path then applies).
    func automationApprovalContext(
        conversationID: UUID,
        call: ToolCallRequest,
        isHumanOnly: Bool
    ) async -> AutomationApprovalContext? {
        guard let definition = await automation(forConversation: conversationID)?.definition else { return nil }
        let canAskPerson = await automationApprovalRouter?.canDeliverApprovals(for: definition) ?? true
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

    /// Waits until no other approval card of the automation is open. `false` when the wait was cancelled.
    func acquireAutomationApprovalSlot(_ reference: AutomationReference) async -> Bool {
        await automationApprovalSlots.acquire(reference)
    }

    func releaseAutomationApprovalSlot(_ reference: AutomationReference) async {
        await automationApprovalSlots.release(reference)
    }

    /// The automation a conversation's runs belong to: its root must be a trigger host conversation the harness
    /// created (root lineage, system origin, harness-owned metadata). `definition` is `nil` when the automation no
    /// longer exists.
    func automation(forConversation conversationID: UUID) async -> (reference: AutomationReference, definition: AutomationDefinition?)? {
        guard let automationLookup else { return nil }
        let root = await rootConversationID(for: conversationID)
        guard let conversation = await deps.persistenceDomain.modelConversation(id: root),
              TriggerHostConversationMetadata.isFullyConfiguredTriggerHost(
                  metadata: conversation.metadata,
                  lineageKind: conversation.lineageKind,
                  origin: conversation.origin
              ),
              case .object(let metadata)? = conversation.metadata,
              case .string(let sessionKey)? = metadata[TriggerHostConversationMetadata.sessionKeyKey],
              let reference = AutomationReference.from(sessionKey: sessionKey)
        else { return nil }
        return (reference, await automationLookup.definition(for: reference))
    }

    /// The automation's grants that may authorize a start now, as prior-decision candidates. Grants that fail a check
    /// are expired or invalidated on the way, and their events published.
    func standingGrantCandidates(forConversation conversationID: UUID) async -> [ToolStandingGrantMatchCandidate] {
        guard let automation = await automation(forConversation: conversationID) else { return [] }
        let persistence = deps.persistenceDomain
        let (usable, transitions) = await standingGrants.usableGrants(
            for: automation.reference,
            definition: automation.definition,
            recordExists: { record in await persistence.modelConversation(id: record.conversationID) != nil }
        )
        for transition in transitions {
            await publishStandingGrantEvent(transition, conversationID: conversationID)
        }
        return usable.map { grant in
            ToolStandingGrantMatchCandidate(
                binding: grant.binding,
                citation: ToolStandingGrantCitation(
                    grantID: grant.id,
                    automationName: grant.automationName,
                    mintedBy: grant.mintedBy ?? "the owner",
                    mintedAt: grant.mintedAt,
                    useNumber: grant.useCount + 1
                )
            )
        }
    }

    /// On an automation's run, a person's *allow always* mints a standing grant for the exact operation.
    func mintStandingGrantIfAutomation(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        arguments: JSON?,
        toolCallID: String?,
        decidedBy: String?,
        expiresAt: Date?
    ) async -> StandingGrantMintOutcome {
        guard let automation = await automation(forConversation: conversationID) else { return .notAutomation }
        guard let definition = automation.definition,
              let arguments,
              ToolCallApprovalBinding.from(toolName: binding.toolName, arguments: arguments) == binding,
              StandingGrantEligibility.isGrantable(toolName: binding.toolName, arguments: arguments)
        else { return .notGrantable }
        let grant = await standingGrants.mint(
            definition: definition,
            binding: binding,
            operation: ApprovalOperationSummary.oneLine(toolName: binding.toolName, arguments: arguments),
            mintingRecord: StandingGrantMintingRecord(
                conversationID: await rootConversationID(for: conversationID),
                toolCallID: toolCallID,
                decidedAt: Date()
            ),
            mintedBy: decidedBy,
            expiresAt: expiresAt
        )
        await publishStandingGrantEvent(StandingGrantTransition(kind: .minted, grant: grant), conversationID: conversationID)
        return .minted(grant)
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
    func revokeStandingGrant(id: String, by actor: String? = nil, ownerAccountID: UUID? = nil) async throws -> StandingGrant? {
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
                conversationID: grant.mintingRecord.conversationID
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
        case .revoked: detail.stateReason = grant.revokedBy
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
