import Foundation

extension HarnessRuntimeSession {
    /// The host's restart recovery defaults. Conversation metadata key `restartRecovery` overrides them per
    /// conversation; the resume scope is the host's alone.
    public func setRestartRecoveryPolicy(_ policy: RestartRecoveryPolicy) {
        runtimeDependencies.restartRecovery.setBasePolicy(policy)
    }

    /// Plugs in the check a captured requester's authority goes through before the harness acts for them with nobody
    /// present: a restart continuation, a delayed followup, a wake.
    public func setRequesterAuthorityChecker(_ checker: any RequesterAuthorityChecking) {
        runtimeDependencies.restartRecovery.setAuthorityChecker(checker)
    }
}
