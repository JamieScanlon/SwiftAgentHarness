import Foundation

/// Who a decision was authenticated as.
public struct ApprovalPrincipal: Sendable, Codable, Hashable {
    public enum Kind: String, Sendable, Codable, Hashable {
        /// A signed-in account; `id` is its account id.
        case account
        /// An API key's holder; `id` is the key id, never the key.
        case apiKey = "api-key"
        /// The person at the embedding host, which authenticates no accounts.
        case host
    }

    public var kind: Kind
    public var id: String?

    public init(kind: Kind, id: String? = nil) {
        self.kind = kind
        self.id = id
    }

    public static let host = ApprovalPrincipal(kind: .host)

    public static func account(_ id: UUID) -> ApprovalPrincipal {
        ApprovalPrincipal(kind: .account, id: id.uuidString.lowercased())
    }

    /// The account this principal is, when it is one.
    public var accountID: UUID? {
        kind == .account ? id.flatMap(UUID.init(uuidString:)) : nil
    }

    /// How a provenance note names the principal.
    public var displayName: String {
        switch kind {
        case .host: "the host's user"
        case .account: "account \((id ?? "unknown").prefix(8))"
        case .apiKey: "the holder of API key \((id ?? "unknown").prefix(12))"
        }
    }
}

/// The device an answer was given on.
public struct ApprovingDevice: Sendable, Codable, Hashable {
    /// Proof that the person verified themselves there for this answer: the device's signature over
    /// ``DeviceSignedMessage/approval(approvalID:approved:nonce:signedAt:)``.
    public struct Verification: Sendable, Codable, Hashable {
        /// Base64url.
        public var signature: String
        /// The one that came with the approval.
        public var nonce: String
        public var signedAt: Int

        public init(signature: String, nonce: String, signedAt: Int) {
            self.signature = signature
            self.nonce = nonce
            self.signedAt = signedAt
        }
    }

    public var deviceId: String
    public var verification: Verification?

    public init(deviceId: String, verification: Verification? = nil) {
        self.deviceId = deviceId
        self.verification = verification
    }
}

/// The person behind an approval decision: the authenticated principal, plus whatever name the client claimed.
public struct ApprovalDeciderIdentity: Sendable, Codable, Hashable {
    public var principal: ApprovalPrincipal
    /// A name the client supplied. Show it as unverified; it establishes no authority.
    public var unverifiedLabel: String?
    /// Where they answered, when they did it on an enrolled device.
    public var device: ApprovingDevice?

    static let labelLimit = 80

    public init(principal: ApprovalPrincipal, unverifiedLabel: String? = nil, device: ApprovingDevice? = nil) {
        self.principal = principal
        self.device = device
        let label = unverifiedLabel?
            .components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.unverifiedLabel = label.flatMap { $0.isEmpty ? nil : String($0.prefix(Self.labelLimit)) }
    }

    public static let host = ApprovalDeciderIdentity(principal: .host)
}

/// Says whether a person still holds approval authority over an automation. A standing grant is checked with it at
/// every use, so it dies with the authority of the person who minted it.
public protocol AutomationApprovalAuthorityChecking: Sendable {
    func holdsApprovalAuthority(_ principal: ApprovalPrincipal, over automation: AutomationDefinition) async -> Bool
}

/// Authority from ownership alone: an account decides for the automations it owns, and for those nobody owns. The
/// embedding host's own user and an API key's holder keep the authority they were admitted with; a host that can
/// withdraw it installs its own checker.
public struct OwnershipAutomationApprovalAuthority: AutomationApprovalAuthorityChecking {
    public init() {}

    public func holdsApprovalAuthority(_ principal: ApprovalPrincipal, over automation: AutomationDefinition) async -> Bool {
        guard principal.kind == .account, let owner = automation.ownerAccountID else { return true }
        return principal.accountID == owner
    }
}
