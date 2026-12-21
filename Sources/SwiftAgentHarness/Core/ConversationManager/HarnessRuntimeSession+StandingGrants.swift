import Foundation

extension HarnessRuntimeSession {
    /// Lets the runtime recognize an automation's runs, so a person's *allow always* on one of them mints a standing
    /// grant and later runs can use it. The triggers surface provides the lookup
    /// (``TriggersRuntimeBundle/automationDefinitions``).
    public func installAutomationDefinitionLookup(_ lookup: any AutomationDefinitionLookup) async {
        await services.toolApprovalRuntimeService.installAutomationDefinitionLookup(lookup)
    }

    /// Tells the runtime whether an automation's owner has a surface that can show approval cards. Without a
    /// router the owner is assumed reachable; when the router says no, an automation's flagged calls are denied at
    /// once with a message naming the fix.
    public func installAutomationApprovalRouter(_ router: any AutomationApprovalRouting) async {
        await services.toolApprovalRuntimeService.installAutomationApprovalRouter(router)
    }

    /// Replaces the check that the person who minted a grant still holds approval authority over its automation. It
    /// runs at every use; without one, an account holds authority over the automations it owns.
    public func installAutomationApprovalAuthority(_ authority: any AutomationApprovalAuthorityChecking) async {
        await services.toolApprovalRuntimeService.installAutomationApprovalAuthority(authority)
    }

    /// Operations automations' runs were recently denied because nobody could be asked, latest first.
    public func deniedAutomationOperations(
        automation: AutomationReference? = nil,
        ownerAccountID: UUID? = nil
    ) async -> [DeniedAutomationOperation] {
        await services.toolApprovalRuntimeService.listDeniedAutomationOperations(
            automation: automation, ownerAccountID: ownerAccountID
        )
    }

    /// A person's *allow always* on a denied operation: mints the standing grant answering its card would have. Call
    /// it only for a person's action on a trusted surface. Throws ``DeniedAutomationOperationError``.
    @discardableResult
    public func allowDeniedAutomationOperation(
        id: String,
        decidedBy: ApprovalDeciderIdentity = .host,
        expiresAt: Date? = nil,
        ownerAccountID: UUID? = nil
    ) async throws -> StandingGrant {
        try await services.toolApprovalRuntimeService.allowDeniedAutomationOperation(
            id: id, decidedBy: decidedBy, expiresAt: expiresAt, ownerAccountID: ownerAccountID
        )
    }

    /// The standing-grant ledger, newest first, optionally for one automation or one owner.
    public func standingGrants(automation: AutomationReference? = nil, ownerAccountID: UUID? = nil) async -> [StandingGrant] {
        await services.toolApprovalRuntimeService.listStandingGrants(automation: automation, ownerAccountID: ownerAccountID)
    }

    /// Revokes a standing grant; it stops authorizing at the next start. Revoking twice is a no-op. `nil` when no
    /// such grant exists (or, under strict tenancy, it isn't `ownerAccountID`'s).
    @discardableResult
    public func revokeStandingGrant(id: String, by actor: ApprovalDeciderIdentity? = nil, ownerAccountID: UUID? = nil) async throws -> StandingGrant? {
        try await services.toolApprovalRuntimeService.revokeStandingGrant(id: id, by: actor, ownerAccountID: ownerAccountID)
    }
}
