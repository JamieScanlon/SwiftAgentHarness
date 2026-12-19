import Foundation

enum AttachmentProvenancePolicy {
    static func requiresExternalEnvelope(trustRaw: String?) -> Bool {
        TrustLevel.decoding(storedAttachment: trustRaw).map(TriggerTrustCodec.requiresExternalEnvelope) ?? false
    }

    static func includeSecurityPreamble(
        trustRaw: String?,
        metadata: [String: String] = [:]
    ) -> Bool {
        guard let trust = TrustLevel.decoding(storedAttachment: trustRaw) else { return true }
        return TriggerTrustCodec.includeSecurityPreamble(
            for: trust,
            knownPartyOverride: TriggerTrustCodec.parseKnownPartyPreambleOverride(from: metadata)
        )
    }

    static func externalContentSource(
        descriptor: ConversationAttachmentDescriptor,
        metadata: [String: String] = [:]
    ) -> ExternalContentSourceLabel {
        if metadata["channelOrigin"] != nil {
            return .channelMetadata
        }
        if descriptor.addedBy == .agent {
            return .webFetch
        }
        return .unknown
    }

    static func envelopeOptions(
        descriptor: ConversationAttachmentDescriptor,
        metadata: [String: String] = [:]
    ) -> ExternalContentEnvelopeOptions {
        ExternalContentEnvelopeOptions(
            source: externalContentSource(descriptor: descriptor, metadata: metadata),
            from: sanitizedAttachmentName(descriptor.name),
            subject: metadata["subject"],
            includeSecurityPreamble: includeSecurityPreamble(trustRaw: descriptor.trustRaw, metadata: metadata)
        )
    }

    static func wrapIfRequired(
        descriptor: ConversationAttachmentDescriptor,
        content: String,
        metadata: [String: String] = [:]
    ) -> String {
        guard !ExternalContentEnvelope.isAlreadyWrapped(content) else { return content }
        guard requiresExternalEnvelope(trustRaw: descriptor.trustRaw) else { return content }
        return ExternalContentEnvelope.wrap(
            content,
            options: envelopeOptions(descriptor: descriptor, metadata: metadata)
        )
    }

    static func sanitizedAttachmentName(_ name: String) -> String {
        name
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    static func defaultTrustRaw(for addedBy: ConversationAttachmentAddedBy) -> String {
        switch addedBy {
        case .user:
            return CommEnvelopeOriginTrust.userDirect.rawValue
        case .agent:
            return CommEnvelopeOriginTrust.unknownParty.rawValue
        }
    }
}
