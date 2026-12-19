import EasyJSON
import Foundation

extension HarnessRuntimeSession {
    /// The host's restart recovery defaults. Conversation metadata key `restartRecovery` overrides them per
    /// conversation; the resume scope is the host's alone.
    public func setRestartRecoveryPolicy(_ policy: RestartRecoveryPolicy) {
        runtimeDependencies.restartRecovery.setBasePolicy(policy)
    }

    /// The host's bounds on parked runs. Conversation metadata key `parkPolicy` overrides them per conversation.
    public func setParkPolicy(_ policy: ParkPolicy) {
        runtimeDependencies.restartRecovery.setBaseParkPolicy(policy)
    }

    /// Where the key that encrypts sealed parks (an MCP server's question and its saved state) lives. Defaults to the
    /// login keychain, or a `0600` file under `~/.swiftAgentHarness` where there is none.
    public func setParkKeyProvider(_ provider: any SecretStoreKeyProviding) {
        runtimeDependencies.restartRecovery.parkSealer.setKeyProvider(provider)
    }

    /// The questions waiting for a person in this conversation, its sub-agents' included, oldest first. They outlive a
    /// restart, so a surface that connects late still finds them.
    public func pendingElicitations(conversationID: UUID) async -> [ElicitationCard] {
        await agentRuntimeSessionService.pendingElicitations(conversationID: conversationID)
    }

    /// Registers the `cancel` hook of a tool that parks. It runs when one of the tool's parked calls is cancelled,
    /// superseded, or refused its wake, so the tool can stop its external work.
    public func setToolParkCancelHook(toolName: String, _ hook: ToolParkCancelHook?) {
        runtimeDependencies.restartRecovery.setParkCancelHook(toolName: toolName, hook)
    }

    /// Asks the run to park at its next steering boundary: the in-process equivalent of
    /// `POST /conversations/{id}/pause`. With `until`, the run resumes by itself then. A second pause changes nothing;
    /// the answer carries the `until` in force. Throws ``RunControlError``.
    public func pauseRun(
        conversationID: UUID,
        runID: UUID,
        until: Date? = nil,
        requester: InputSubmitter,
        requestId: String? = nil
    ) async throws -> RunControlResponse {
        try await agentRuntimeSessionService.pauseRun(
            conversationID: conversationID,
            runID: runID,
            until: until,
            requester: requester,
            requestId: requestId
        )
    }

    /// Resumes a paused run, or clears a pause it hasn't reached: the in-process equivalent of
    /// `POST /conversations/{id}/resume`. Throws ``RunControlError``.
    public func resumeRun(
        conversationID: UUID,
        runID: UUID,
        requester: InputSubmitter,
        requestId: String? = nil
    ) async throws -> RunControlState {
        try await agentRuntimeSessionService.resumeRun(
            conversationID: conversationID,
            runID: runID,
            requester: requester,
            requestId: requestId
        )
    }

    /// Delivers a signal to a parked call: the in-process equivalent of
    /// `POST /conversations/{id}/runs/{runId}/signals/{key}`. Webhook ingest calls this with ``SignalSender/webhook(route:)``
    /// once the route's own verification passed.
    public func signalRun(
        conversationID: UUID,
        runID: UUID,
        key: String,
        value: JSON,
        sender: SignalSender,
        requestId: String? = nil
    ) async -> SignalDeliveryResult {
        await agentRuntimeSessionService.signalRun(
            conversationID: conversationID,
            runID: runID,
            key: key,
            value: value,
            sender: sender,
            requestId: requestId
        )
    }

    /// The owner's devices. The process running the Gateway enrolls the first one here.
    public nonisolated var devices: DeviceService { runtimeDependencies.devices }

    /// The devices connected now. The app around an embedded Gateway connects its own device here.
    public nonisolated var deviceConnections: DeviceConnections { runtimeDependencies.deviceConnections }

    /// Takes notifications while none of the owner's devices is connected. A host that can push to them does so here;
    /// without one such a notification is dropped, and the conversation still shows what happened.
    public nonisolated func setDevicePush(_ push: @escaping @Sendable (DeviceNotification, _ principal: String) async -> Void) {
        runtimeDependencies.deviceConnections.onUnreachable.install(push)
    }

    /// Plugs in the check a captured requester's authority goes through before the harness acts for them with nobody
    /// present: a restart continuation, a delayed followup, a wake.
    public func setRequesterAuthorityChecker(_ checker: any RequesterAuthorityChecking) {
        runtimeDependencies.restartRecovery.setAuthorityChecker(checker)
    }
}
