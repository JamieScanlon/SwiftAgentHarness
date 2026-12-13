import CryptoKit
import Foundation

/// The opaque identity a conversation presents to providers: minted with the conversation, persisted, and unchanged
/// across reopen, retries, compaction, model changes and restarts. Branches, copies and sub-agents get their own.
/// Bindings turn it into cache keys, affinity headers and keys for per-session transport state.
public enum ProviderSessionIdentity {
    /// A UUIDv7: 48 bits of Unix milliseconds, then random bits, with the version and variant set.
    public static func mint(now: Date = Date()) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        let millis = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        for index in 0..<6 {
            bytes[index] = UInt8(truncatingIfNeeded: millis >> (8 * (5 - index)))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x70
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return uuid(bytes)
    }

    /// A stable identity for an automation that starts a fresh conversation per run, so successive runs route to the
    /// same cached prefix. Derived from the job, agent and account; carries none of them recoverably.
    public static func derived(jobID: String, agentID: String, accountID: String?) -> UUID {
        let material = ["automation", jobID, agentID, accountID ?? ""].map { "\($0.utf8.count):\($0)" }.joined()
        var bytes = Array(SHA256.hash(data: Data(material.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return uuid(bytes)
    }

    public static func version(of id: UUID) -> Int {
        Int(id.uuid.6 >> 4)
    }

    private static func uuid(_ b: [UInt8]) -> UUID {
        UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
