import Foundation

/// Where an input came from. Set by the server when the input enters, and the only trust value that is stored.
///
/// Whether an input counts as the owner's, and how it ranks against another, are derived from this.
public enum TrustLevel: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    /// The harness itself.
    case system
    /// The owner, typing or speaking now.
    case userDirect = "user-direct"
    /// Something the owner set up earlier, such as a schedule.
    case userDeferred = "user-deferred"
    /// Someone the owner has approved.
    case knownParty = "known-party"
    /// Anyone or anything else.
    case unknownParty = "unknown-party"

    /// Names that were stored before there was one vocabulary.
    static let retiredNames: [String: TrustLevel] = [
        "user": .userDirect,
        "direct_user_entry": .userDirect,
        "automation": .userDeferred,
        "scripted": .userDeferred,
        "trigger": .userDeferred,
        "channel-trusted": .knownParty,
        "channel-untrusted": .unknownParty,
    ]

    /// Reads a stored or wire value, including the names used before there was one vocabulary.
    ///
    /// Returns `nil` when nothing is stored. A value that isn't recognized is ``unknownParty``.
    public static func decoding(stored raw: String?) -> TrustLevel? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty else {
            return nil
        }
        return TrustLevel(rawValue: value) ?? retiredNames[value] ?? .unknownParty
    }

    /// How execution and context policy treat this source.
    public var policyClass: TrustPolicyClass {
        switch self {
        case .system, .userDirect, .knownParty: .trusted
        case .userDeferred, .unknownParty: .lowTrust
        }
    }

    /// Higher means more caution.
    var risk: Int {
        switch self {
        case .system: 0
        case .userDirect: 1
        case .knownParty: 2
        case .userDeferred: 3
        case .unknownParty: 4
        }
    }
}
