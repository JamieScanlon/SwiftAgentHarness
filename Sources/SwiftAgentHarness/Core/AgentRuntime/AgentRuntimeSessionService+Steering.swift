import Foundation
import SwiftAgentKit

/// The agent loop's view of input admission for the run in flight.
struct InputAdmissionSteeringPort: RuntimeSteeringPort {
    let runtime: AgentRuntimeSessionService

    func deliverPendingSteers(conversationID: UUID, runID: UUID, closeIfEmpty: Bool) async throws -> Int {
        try await runtime.deliverPendingSteers(conversationID: conversationID, runID: runID, closeIfEmpty: closeIfEmpty)
    }

    func closeSteering(conversationID: UUID, runID: UUID) async {
        await runtime.deps.inputAdmission.closeSteering(conversationID: conversationID, runID: runID)
    }

    func hasPendingSteer(conversationID: UUID, runID: UUID) async -> Bool {
        await runtime.deps.inputAdmission.hasPendingSteer(conversationID: conversationID, runID: runID)
    }

    func pinPendingSteers(conversationID: UUID, runID: UUID) async -> UUID? {
        await runtime.deps.inputAdmission.pinPendingSteers(conversationID: conversationID, runID: runID)
    }

    func parkIfPauseRequested(conversationID: UUID, runID: UUID) async throws -> PauseBoundaryOutcome {
        try await runtime.parkForPauseIfRequested(conversationID: conversationID, runID: runID)
    }
}

extension AgentRuntimeSessionService {
    /// Writes one agent-loop message to the run's transcript and republishes the projection.
    func appendAgentLoopMessage(
        _ message: Message,
        conversationID: UUID,
        runID: UUID?,
        metadata: TranscriptEntryMetadata?
    ) async throws {
        // A call whose park is still stored gets its result only from its wake. A shutdown leaves the park in place
        // for the next process, so a result written now (a cancelled wait) would contradict it.
        if let runID, message.role == .tool, let callID = message.toolCallId,
           await deps.inputAdmission.parks(conversationID: conversationID).contains(where: {
               $0.runId == runID && $0.toolCallIds.contains(callID)
           }) {
            throw CancellationError()
        }
        // TurnLoop is the sole transcript writer during a run; optimistic tail checks are intentionally skipped.
        _ = try await messaging.saveMessageToCache(
            message,
            for: conversationID,
            expectedPreviousTailHarnessMessageID: nil,
            transcriptRunID: runID,
            transcriptMetadata: metadata
        )
        if message.role == .tool, let callID = message.toolCallId {
            await deps.deviceCalls.committed(conversationID: conversationID, toolCallID: callID)
        }
        await messaging.refreshProjectedConversationMessages(
            conversationID: conversationID,
            baseMessagesOverride: nil
        )
        await messaging.syncProjectionFromRegistry(conversationID: conversationID)
    }

    /// Takes the run's pending steers off the queue and appends each as an input message of the run, in acceptance
    /// order. A steer whose write fails goes back on the queue, with every steer after it, so none is lost.
    func deliverPendingSteers(conversationID: UUID, runID: UUID, closeIfEmpty: Bool) async throws -> Int {
        if !closeIfEmpty {
            await deps.deviceCalls.deliverLateOutcomes(conversationID: conversationID, runID: runID)
            await deps.backgroundTasks.announce(conversationID: conversationID, .betweenCalls(of: runID))
        }
        let admission = deps.inputAdmission
        let policy = await currentInputQueuePolicy(conversationID: conversationID)
        let steers = await admission.drainSteering(
            conversationID: conversationID,
            runID: runID,
            closeIfEmpty: closeIfEmpty,
            drain: policy.steerDrain
        )
        for (index, steer) in steers.enumerated() {
            let message = Message(
                id: UUID(),
                role: .user,
                content: steer.content.text,
                images: pendingInputImages(for: steer),
                inputTrustRaw: MessageInputTrustCodec.sanitizedInputTrustRaw(steer.submitter.inputTrustRaw)
            )
            do {
                try await appendAgentLoopMessage(
                    message,
                    conversationID: conversationID,
                    runID: runID,
                    metadata: .input(.steer, inputId: steer.inputId)
                )
            } catch {
                await admission.restoreUndeliveredSteers(conversationID: conversationID, Array(steers[index...]))
                throw error
            }
            await admission.confirmDelivered(conversationID: conversationID, inputIDs: [steer.inputId])
            forgetPendingInputImages(inputID: steer.inputId)
            await admission.noteDelivered(steer, admission: .steer, runID: runID)
        }
        if !steers.isEmpty {
            await refreshPendingInputsOnConversationStateTopic(conversationID: conversationID)
        }
        return steers.count
    }
}
