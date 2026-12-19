import Foundation

/// Builds account/session conversation catalog payloads for `conversations/registry`.
enum ConversationsRegistrySnapshotBuilder {
    static func snapshot(conversation: APILayerConversationManaging, accountID: String? = nil) async -> ConversationsRegistryPayload {
        let scope = await conversation.apiRegistryOwnerAccountID()
        let metadataRows = await conversation.apiListConversationMetadata(visibility: .catalogVisible)
        let filtered = metadataRows.filter { row in
            guard let scope else { return true }
            return row.ownerAccountID == scope
        }
        var changes: [ConversationRegistryChange] = []
        for row in filtered {
            guard let conversationID = UUID(uuidString: row.id) else { continue }
            let scrubber = await conversation.apiSecretScrubber(ownerAccountID: row.ownerAccountID)
            changes.append(ConversationRegistryChange(kind: .added, conversationID: conversationID, metadata: scrubber.scrub(encoded: row)))
        }
        return ConversationsRegistryPayload(accountID: accountID, changes: changes, updatedAt: Date())
    }

    static func event(
        kind: ConversationRegistryChange.Kind,
        conversationID: UUID,
        conversation: APILayerConversationManaging,
        accountID: String? = nil
    ) async -> ConversationsRegistryPayload {
        let scope = await conversation.apiRegistryOwnerAccountID()
        let rows = await conversation.apiListConversationMetadata(visibility: .catalogVisible)
        var metadata = rows.first { $0.id == conversationID.uuidString }
        if metadata == nil, kind == .added {
            return ConversationsRegistryPayload(accountID: accountID, changes: [], updatedAt: Date())
        }
        if let scope, let meta = metadata, meta.ownerAccountID != scope {
            return ConversationsRegistryPayload(accountID: accountID, changes: [], updatedAt: Date())
        }
        if let row = metadata {
            metadata = await conversation.apiSecretScrubber(ownerAccountID: row.ownerAccountID).scrub(encoded: row)
        }
        return ConversationsRegistryPayload(
            accountID: accountID,
            changes: [ConversationRegistryChange(kind: kind, conversationID: conversationID, metadata: metadata)],
            updatedAt: Date()
        )
    }
}
