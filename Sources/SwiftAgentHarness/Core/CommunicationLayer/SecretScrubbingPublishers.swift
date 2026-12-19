import Foundation

/// Takes the owner's secrets out of every conversation event before anything receives it.
struct SecretScrubbingTopicPublisher: ConversationTopicPublishing {
    let base: any ConversationTopicPublishing
    let scrubber: @Sendable (_ conversationID: UUID) async -> SecretScrubber

    func publishPersistedConversationEvent(
        conversationID: UUID, payload: ConversationTopicEventPayload, transcriptSequence: Int
    ) async {
        await base.publishPersistedConversationEvent(
            conversationID: conversationID, payload: scrubbing(payload, of: conversationID), transcriptSequence: transcriptSequence
        )
    }

    func publishTransientConversationEvent(
        conversationID: UUID, payload: ConversationTopicEventPayload, runID: UUID, modelCallId: UUID?
    ) async {
        await base.publishTransientConversationEvent(
            conversationID: conversationID, payload: scrubbing(payload, of: conversationID), runID: runID, modelCallId: modelCallId
        )
    }

    func publishConversationEvent(conversationID: UUID, payload: ConversationTopicEventPayload) async {
        await base.publishConversationEvent(conversationID: conversationID, payload: scrubbing(payload, of: conversationID))
    }

    private func scrubbing(_ payload: ConversationTopicEventPayload, of conversationID: UUID) async -> ConversationTopicEventPayload {
        guard let json = payload.jsonUTF8 else { return payload }
        var payload = payload
        payload.jsonUTF8 = await scrubber(conversationID).scrubJSONText(json)
        return payload
    }
}

/// The same for what sub-agents report.
struct SecretScrubbingSubAgentPublisher: SubAgentPoolResourceTopicPublishing {
    let base: any SubAgentPoolResourceTopicPublishing
    let scrubber: @Sendable (_ conversationID: UUID) async -> SecretScrubber

    func broadcastSubAgentLifecycleEvent(
        conversationID: UUID, pathSegments: [String], payload: SubAgentLifecycleTopicPayload
    ) async {
        await base.broadcastSubAgentLifecycleEvent(
            conversationID: conversationID, pathSegments: pathSegments, payload: scrubber(conversationID).scrub(encoded: payload)
        )
    }

    func broadcastSubAgentLifecycleState(
        conversationID: UUID, pathSegments: [String], payload: SubAgentLifecycleTopicPayload
    ) async {
        await base.broadcastSubAgentLifecycleState(
            conversationID: conversationID, pathSegments: pathSegments, payload: scrubber(conversationID).scrub(encoded: payload)
        )
    }

    func broadcastSubAgentLifecycleSnapshot(
        conversationID: UUID, pathSegments: [String], payload: SubAgentLifecycleTopicPayload
    ) async {
        await base.broadcastSubAgentLifecycleSnapshot(
            conversationID: conversationID, pathSegments: pathSegments, payload: scrubber(conversationID).scrub(encoded: payload)
        )
    }
}
