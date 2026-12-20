import Foundation

extension AgentRuntimeSessionService {
    /// Adds a notice about a background command that ended.
    /// - Returns: Whether the matter is closed. `false` while a run is in flight that isn't between two model calls.
    func announceBackgroundTask(
        _ record: BackgroundTaskRecord,
        outcome: BackgroundTaskOutcome,
        at moment: BackgroundTaskAnnouncementMoment
    ) async -> Bool {
        let conversationID = record.conversationID
        guard let conversation = await modelConversation(id: conversationID) else { return true }
        if moment == .whenIdle, await inFlightRunID(conversationID: conversationID) != nil { return false }
        let id = BackgroundTaskNotice.messageID(taskID: record.taskID)
        guard !conversation.messages.contains(where: { $0.id == id }) else { return true }
        let runID: UUID? = if case .betweenCalls(let run) = moment { run } else { nil }
        do {
            try await appendAgentLoopMessage(
                HarnessInjectedMessageMetadata.systemMessage(id: id, content: BackgroundTaskNotice.text(outcome, for: record)),
                conversationID: conversationID,
                runID: runID,
                metadata: nil
            )
            return true
        } catch {
            deps.logger?.warning("[Exec] a background task notice could not be written conversationID=\(conversationID.uuidString): \(error)")
            return false
        }
    }

    /// Reports background commands that didn't survive the last process, whatever became of the runs that started
    /// them. Runs after the conversations are recovered and before anything continues. A parked or deferred run still
    /// has unanswered calls, so its conversation hears between its next two model calls instead.
    func reportLostBackgroundTasks() async {
        for conversationID in await deps.backgroundTasks.takeOverLeftovers() {
            if let inFlight = await deps.inputAdmission.inFlightRecord(conversationID: conversationID) {
                guard inFlight.deferral == nil, await deps.inputAdmission.parks(conversationID: conversationID).isEmpty else { continue }
            }
            await deps.backgroundTasks.announce(conversationID: conversationID, .beforeRunsStart)
        }
    }
}
