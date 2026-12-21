import Foundation
import SwiftAgentKit

/// Coarse trust class used by policy gates. Derived from ``TrustLevel``, never stored.
public enum TrustPolicyClass: String, Sendable, CaseIterable, Codable {
    case trusted
    case lowTrust = "low_trust"
}

/// Reads the trust string a message, attachment or input carries (SwiftAgentKit `Message.inputTrustRaw`).
public enum MessageInputTrustCodec {
    /// The value in today's vocabulary, or `nil` if there is none.
    public static func sanitizedInputTrustRaw(_ raw: String?) -> String? {
        TrustLevel.decoding(stored: raw)?.rawValue
    }

    /// The policy class of a stored value. `unknownFallback` applies only when there is no value.
    public static func safePolicyClass(
        raw: String?,
        unknownFallback: TrustPolicyClass = .lowTrust
    ) -> TrustPolicyClass {
        TrustLevel.decoding(stored: raw)?.policyClass ?? unknownFallback
    }
}

extension TrustLevel {
    /// Reads an attachment's stored trust.
    ///
    /// `automation` and `scripted` attachments were fenced as outside content, so ones already stored stay fenced.
    public static func decoding(storedAttachment raw: String?) -> TrustLevel? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "automation", "scripted": .unknownParty
        default: decoding(stored: raw)
        }
    }
}
