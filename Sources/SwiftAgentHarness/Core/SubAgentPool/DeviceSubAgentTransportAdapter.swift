import Foundation
import SwiftAgentKit

/// Hands work to agents on the owner's devices. An answer that never comes ends the delegation with what is known: the
/// task never ran, or it may have.
struct DeviceSubAgentTransportAdapter: SubAgentTransportAdapting {
    let id = "device-default"
    let transportKind: SubAgentTransportKind = .device
    let capabilities = SubAgentTransportCapabilities(
        transportKind: .device,
        supportsStreaming: false,
        supportsLongRunning: true,
        maxRecursionDepth: 4,
        useClasses: ["remote", "device", "delegate"]
    )

    let delegates: LateBound<DeviceDelegates>
    let sessionStore: SubAgentRemoteTransportSessionStore

    func invoke(_ request: SubAgentTransportInvocationRequest) async throws -> SubAgentTransportInvocationResult {
        guard let delegates = delegates.value else { throw SubAgentTransportAdapterError.transportUnavailable }
        let lifecycleID = request.launchPlan.asyncHandleID
            ?? "device-\(request.parentConversationID.uuidString.lowercased())-\(request.registryEntry.agentID)"
        // The session handle names the call on the device, which is what cancelling needs.
        let callID = DeviceDelegates.callID(lifecycleID: lifecycleID)
        let correlation = SubAgentTransportInvocationCorrelation(
            lifecycleID: lifecycleID,
            transportKind: transportKind,
            sessionHandleID: callID,
            completionHandleID: request.launchPlan.asyncHandleID
        )
        let phase = SubAgentTransportPermissionGate.initialPhase(for: request)
        let event = Self.event(request, lifecycleID: lifecycleID)
        let events = await sessionStore.register(
            session: RemoteTransportSession(
                correlation: correlation,
                parentConversationID: request.parentConversationID,
                delegateToolName: request.registryEntry.delegateToolName,
                defaultTrustLevel: request.registryEntry.defaultTrustLevel.rawValue,
                permissionPolicy: request.registryEntry.permissionPolicy.rawValue,
                status: phase == .awaitingApproval ? .awaitingApproval : .running
            ),
            initialEvent: event(phase) {
                $0.approvalRoute = SubAgentTransportPermissionGate.initialApprovalRoute(for: request)
            }
        )
        let instructions = SubAgentA2ADelegateStreamMapping.instructions(from: request.launchPlan)
        let store = sessionStore
        await store.setExecution(lifecycleID: lifecycleID) {
            let result = await delegates.run(
                request.registryEntry.delegateToolName,
                instructions: instructions,
                conversationID: request.parentConversationID,
                callID: callID,
                isWanted: { await store.isRunning(lifecycleID: lifecycleID, sessionHandleID: callID) }
            )
            guard await store.isRunning(lifecycleID: lifecycleID, sessionHandleID: callID) else { return }
            await store.emit(
                event(result.success ? .done : .failed) {
                    if result.success { $0.completionSource = result.content } else { $0.error = result.error ?? result.content }
                },
                lifecycleID: lifecycleID
            )
        }
        if phase == .running { await store.startExecution(lifecycleID: lifecycleID) }
        return SubAgentTransportInvocationResult(outcome: .remoteStarted(correlation: correlation), delegateEvents: events)
    }

    func delegateEvents(_ request: SubAgentTransportDelegateEventsRequest) async -> AsyncStream<SubAgentDelegateEvent> {
        await sessionStore.stream(correlation: request.correlation)
    }

    func cancel(_ request: SubAgentTransportCancellationRequest) async throws -> SubAgentTransportCancellationResult {
        let result = await sessionStore.cancel(request)
        await delegates.value?.calls.giveUp(request.sessionHandleID)
        return result
    }

    func resolvePermission(
        _ request: SubAgentTransportPermissionResolutionRequest
    ) async throws -> SubAgentTransportPermissionResolutionResult {
        await sessionStore.resolvePermission(request)
    }

    func recover(_ request: SubAgentTransportRecoveryRequest) async throws -> SubAgentTransportRecoveryResult {
        await sessionStore.recover(request)
    }

    private static func event(
        _ request: SubAgentTransportInvocationRequest,
        lifecycleID: String
    ) -> @Sendable (SubAgentDelegateEventPhase, (inout SubAgentDelegateEvent) -> Void) -> SubAgentDelegateEvent {
        { phase, change in
            var event = SubAgentDelegateEvent(
                lifecycleID: lifecycleID,
                parentConversationID: request.parentConversationID,
                delegateToolName: request.registryEntry.delegateToolName,
                asyncHandleID: request.launchPlan.asyncHandleID,
                phase: phase,
                eventTrustLevel: TrustLevel.knownParty.rawValue,
                defaultTrustLevel: request.registryEntry.defaultTrustLevel.rawValue,
                permissionPolicy: request.registryEntry.permissionPolicy.rawValue,
                updatedAt: Date()
            )
            change(&event)
            return event
        }
    }
}
