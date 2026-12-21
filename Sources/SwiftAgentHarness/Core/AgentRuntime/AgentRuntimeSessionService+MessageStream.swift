import Combine
import Foundation
import SwiftAgentKit

extension AgentRuntimeSessionService {
    func buildRuntimeMessageStream(for conversationID: UUID?) async throws -> AsyncStream<[Message]> {
        sessionState.messageStreamContinuation?.finish()
        sessionState.messageStreamContinuation = nil

        let conv: ModelConversation
        if let conversationID, let selected = await deps.persistenceDomain.modelConversation(id: conversationID) {
            conv = selected
        } else if let selected = await selection.currentConversation() {
            conv = selected
        } else {
            throw ConversationServiceError.conversationNotFound
        }

        let initial = await selection.projectedMessages(for: conv)
        // Wired before it is returned, so a stream that replaces another is always the later one.
        let (stream, continuation) = AsyncStream<[Message]>.makeStream()
        sessionState.messageStreamContinuation?.finish()
        sessionState.messageStreamContinuation = continuation
        await wireMessageStream(continuation: continuation, initial: initial)
        return stream
    }

    func cancelRuntimeMessageStream() async {
        sessionState.messageStreamContinuation?.finish()
        sessionState.messageStreamContinuation = nil
        await cancelMessageStreamBridge()
    }

    func wireMessageStream(
        continuation: AsyncStream<[Message]>.Continuation,
        initial: [Message]
    ) async {
        await selection.wireMessageStream(continuation: continuation, initial: initial)
    }

    func cancelMessageStreamBridge() async {
        await selection.cancelMessageStreamBridge()
    }
}
