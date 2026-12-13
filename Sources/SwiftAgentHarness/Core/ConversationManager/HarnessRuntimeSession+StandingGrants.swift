import Foundation

extension HarnessRuntimeSession {
    /// Lets the runtime recognize an automation's runs, so a person's *allow always* on one of them mints a standing
    /// grant and later runs can use it. The triggers surface provides the lookup
    /// (``TriggersRuntimeBundle/automationDefinitions``).
    public func installAutomationDefinitionLookup(_ lookup: any AutomationDefinitionLookup) async {
        await services.toolApprovalRuntimeService.installAutomationDefinitionLookup(lookup)
    }

    /// The standing-grant ledger, newest first, optionally for one automation or one owner.
    public func standingGrants(automation: AutomationReference? = nil, ownerAccountID: UUID? = nil) async -> [StandingGrant] {
        await services.toolApprovalRuntimeService.listStandingGrants(automation: automation, ownerAccountID: ownerAccountID)
    }

    /// Revokes a standing grant; it stops authorizing at the next start. Revoking twice is a no-op. `nil` when no
    /// such grant exists (or, under strict tenancy, it isn't `ownerAccountID`'s).
    @discardableResult
    public func revokeStandingGrant(id: String, by actor: String? = nil, ownerAccountID: UUID? = nil) async throws -> StandingGrant? {
        try await services.toolApprovalRuntimeService.revokeStandingGrant(id: id, by: actor, ownerAccountID: ownerAccountID)
    }
}
