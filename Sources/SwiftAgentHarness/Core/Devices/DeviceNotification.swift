import Foundation

/// Something that happened while the person was elsewhere, for a device to show.
public struct DeviceNotification: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Work nobody was waiting in front of is done: a trigger's run, or what was handed to another agent.
        case finished
        /// The same, but it ended in a failure or at a limit.
        case failed
        /// A run that was waiting for something carries on.
        case woken
    }

    public var id: String
    public var kind: Kind
    public var conversationId: UUID
    public var runId: UUID?
    /// The conversation's title.
    public var title: String
    public var createdAt: Date
    /// The device is in a focus mode: show it, but don't make a sound.
    public var quiet: Bool

    init(_ kind: Kind, conversationId: UUID, runId: UUID?, title: String, createdAt: Date = Date(), quiet: Bool = false) {
        id = UUID().uuidString.lowercased()
        self.kind = kind
        self.conversationId = conversationId
        self.runId = runId
        self.title = title
        self.createdAt = createdAt
        self.quiet = quiet
    }

    /// What the end of a run is worth telling. Nothing when someone started the run and is watching it, or stopped it.
    static func kind(forRunFrom origin: RunLaneOriginKind, ending reason: ConversationRunTerminalReason?) -> Kind? {
        switch origin {
        case .interactive, .subagentSpawn, .planExitDenialResume: return nil
        case .trigger, .pendingCompletionResume: break
        }
        return switch reason?.category ?? .naturalStop {
        case .naturalStop: .finished
        case .boundedStop, .failure: .failed
        case .externalCancellation: nil
        }
    }
}

extension ParkRecord {
    /// Shorter waits are part of a run the person is still following.
    private static let briefWait: TimeInterval = 60

    /// Whether the owner should hear that this wait is over. Not when it was the owner it waited for.
    /// - Parameter endedByOwner: Whether the person who ended the wait is the owner; `nil` when no person is known to have.
    func isNewsWhenWoken(_ reason: ParkWakeReason, endedByOwner: Bool?, at now: Date) -> Bool {
        guard reason != .cancelled, now.timeIntervalSince(parkedAt) >= Self.briefWait else { return false }
        if let endedByOwner { return !endedByOwner }
        switch (kind, reason) {
        // A question nobody answered in time was the owner's to answer.
        case (.approval, _), (_, .superseded), (.pause, .signal): return false
        default: return elicitationJSON == nil
        }
    }
}

extension DeviceConnections {
    /// Shows something on the device the person is using. When none is in use, or that one just went away, every
    /// connected device shows it. With none connected it goes to ``onUnreachable``.
    func notify(_ notification: DeviceNotification, principal: String) async {
        if let attended = await attendedDevice(principal: principal), await show(notification, on: attended.deviceId) { return }
        var isShown = false
        for deviceID in connectedDevices(principal: principal) {
            if await show(notification, on: deviceID) { isShown = true }
        }
        if !isShown { await onUnreachable.value?(notification, principal) }
    }

    private func show(_ notification: DeviceNotification, on deviceID: String) async -> Bool {
        var notification = notification
        notification.quiet = isQuiet(deviceID)
        return await send(.notification(notification), to: deviceID)
    }
}

extension AgentRuntimeSessionService {
    func isNews(_ event: ParkWakeEvent, ending park: ParkRecord, conversationID: UUID) async -> Bool {
        var waker = event.wokenBy
        if waker == nil, event.reason == .signal {
            for key in park.wake.signals where waker == nil {
                waker = await deps.inputAdmission.storedSignal(conversationID: conversationID, runID: park.runId, key: key)?.sentBy
            }
        }
        var endedByOwner: Bool?
        if let waker, let conversation = await modelConversation(id: conversationID) {
            let opener = await deps.inputAdmission.inFlightRecord(conversationID: conversationID)?.requester
            endedByOwner = waker.isOwner(accountID: conversation.ownerAccountID, opener: opener)
        }
        return park.isNewsWhenWoken(event.reason, endedByOwner: endedByOwner, at: deps.restartRecovery.now)
    }

    func notifyOwner(_ kind: DeviceNotification.Kind, conversationID: UUID, runID: UUID?) async {
        // What a sub-agent's own conversation does is its parent's to report.
        guard let conversation = await modelConversation(id: conversationID), conversation.parentConversationID == nil else { return }
        await deps.deviceConnections.notify(
            DeviceNotification(kind, conversationId: conversationID, runId: runID, title: conversation.displayTitle),
            principal: InputSubmitter.ownerPrincipal(accountID: conversation.ownerAccountID)
        )
    }
}
