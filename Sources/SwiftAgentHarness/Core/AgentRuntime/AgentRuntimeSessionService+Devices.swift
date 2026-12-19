import Foundation

/// What a device started that isn't finished: what revoking it would stop.
struct DeviceOpenWork: Codable, Sendable, Equatable {
    struct Run: Codable, Sendable, Equatable {
        var conversationId: UUID
        var topic: String?
        var runId: UUID
        /// Waiting for something, such as an approval, instead of running.
        var parked: Bool
    }

    struct QueuedInput: Codable, Sendable, Equatable {
        var conversationId: UUID
        var topic: String?
        var inputId: UUID
    }

    var runs: [Run] = []
    var queuedInputs: [QueuedInput] = []
}

extension AgentRuntimeSessionService {
    /// Open and parked runs a device's sessions asked for, and their messages still in a queue.
    func openWork(deviceID: String) async throws -> DeviceOpenWork {
        let sessions = Set(try await deps.devices.sessions(deviceID: deviceID).map(\.sessionId))
        var work = DeviceOpenWork()
        guard !sessions.isEmpty else { return work }
        for conversation in await deps.persistenceDomain.listConversationInfo() {
            let id = conversation.id
            if let run = await deps.inputAdmission.inFlightRecord(conversationID: id),
               let session = run.requester?.authSource.deviceSessionID, sessions.contains(session) {
                let parked = await deps.inputAdmission.parks(conversationID: id).contains { $0.runId == run.runId }
                work.runs.append(.init(conversationId: id, topic: conversation.topic, runId: run.runId, parked: parked))
            }
            for input in await deps.inputAdmission.pendingInputs(conversationID: id) {
                guard let session = input.submitter.authSource?.deviceSessionID, sessions.contains(session) else { continue }
                work.queuedInputs.append(.init(conversationId: id, topic: conversation.topic, inputId: input.inputId))
            }
        }
        return work
    }

    func withdrawInputs(after revocation: DeviceService.Revocation) async {
        let revoked: Set<String>
        switch revocation {
        case .session(let id, _): revoked = [id]
        case .device(let id):
            guard let sessions = try? await deps.devices.sessions(deviceID: id) else { return }
            revoked = Set(sessions.map(\.sessionId))
        }
        for conversation in await deps.persistenceDomain.listConversationInfo() {
            await deps.inputAdmission.withdrawRevoked(conversationID: conversation.id) { source in
                source.deviceSessionID.map(revoked.contains) ?? false
            }
        }
    }
}
