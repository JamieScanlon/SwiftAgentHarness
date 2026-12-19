import Foundation

public enum DeviceClass: String, Codable, Sendable, CaseIterable {
    case desktop, laptop, phone, tablet, watch, server
}

/// How much a tool call can change, from least to most.
public enum RiskClass: String, Codable, Sendable, CaseIterable, Comparable {
    /// Looks at things and changes nothing outside the harness's own state.
    case read
    /// Changes files or state that the call itself names, so the effect can be listed before it runs.
    case write
    /// Runs code or commands, or hands work to an agent that can act. The effect can't be listed beforehand.
    case execute
    /// Runs outside the sandbox.
    case elevated

    public static func < (a: RiskClass, b: RiskClass) -> Bool { a.level < b.level }

    private var level: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// What an enrolled device may do besides reading and talking to the agent.
public struct DeviceGrants: Codable, Sendable, Equatable {
    /// Whether the device may offer tools, models and displays.
    public var hostCapabilities: Bool
    /// The highest risk class the device may approve. Without one it doesn't answer approvals at all.
    public var approvalCeiling: RiskClass?
    /// Above this, an approval also needs the person to verify themselves on the device.
    public var stepUpAbove: RiskClass?
    /// Renders and notifies, and never approves or hosts.
    public var surfaceOnly: Bool

    public init(
        hostCapabilities: Bool,
        approvalCeiling: RiskClass? = nil,
        stepUpAbove: RiskClass? = nil,
        surfaceOnly: Bool = false
    ) {
        self.hostCapabilities = hostCapabilities
        self.approvalCeiling = approvalCeiling
        self.stepUpAbove = stepUpAbove
        self.surfaceOnly = surfaceOnly
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostCapabilities = try c.decode(Bool.self, forKey: .hostCapabilities)
        approvalCeiling = try c.decodeIfPresent(RiskClass.self, forKey: .approvalCeiling)
        stepUpAbove = try c.decodeIfPresent(RiskClass.self, forKey: .stepUpAbove)
        surfaceOnly = try c.decodeIfPresent(Bool.self, forKey: .surfaceOnly) ?? false
    }

    public static let unrestricted = DeviceGrants(hostCapabilities: true, approvalCeiling: .elevated)

    /// What a device of this class gets when the person confirming it doesn't say. The owner may choose otherwise.
    public static func standard(for deviceClass: DeviceClass) -> DeviceGrants {
        switch deviceClass {
        // A tap on a wrist is too easily made by accident.
        case .watch: DeviceGrants(hostCapabilities: false, surfaceOnly: true)
        // Easy to answer on, and easy to lose.
        case .phone, .tablet: DeviceGrants(hostCapabilities: true, approvalCeiling: .execute, stepUpAbove: .write)
        case .desktop, .laptop: DeviceGrants(hostCapabilities: true, approvalCeiling: .elevated, stepUpAbove: .execute)
        // Nobody sits at it.
        case .server: DeviceGrants(hostCapabilities: true)
        }
    }

    public var mayHost: Bool { hostCapabilities && !surfaceOnly }
    public var mayAnswerApprovals: Bool { approvalCeiling != nil && !surfaceOnly }

    public enum ApprovalAuthority: Sendable, Equatable {
        case allowed
        case needsVerification
        case denied
    }

    public func approvalAuthority(over risk: RiskClass) -> ApprovalAuthority {
        guard !surfaceOnly, let approvalCeiling, risk <= approvalCeiling else { return .denied }
        if let stepUpAbove, risk > stepUpAbove { return .needsVerification }
        return .allowed
    }

    /// Whether these grants stay within `other`, so a device that holds `other` may hand them out.
    public func fits(within other: DeviceGrants) -> Bool {
        if mayHost, !other.mayHost { return false }
        return RiskClass.allCases.allSatisfy { risk in
            switch (approvalAuthority(over: risk), other.approvalAuthority(over: risk)) {
            case (.denied, _), (_, .allowed), (.needsVerification, .needsVerification): true
            default: false
            }
        }
    }

    /// The part of these grants that stays within `other`.
    public func limited(to other: DeviceGrants) -> DeviceGrants {
        DeviceGrants(
            hostCapabilities: hostCapabilities && other.mayHost,
            approvalCeiling: approvalCeiling.flatMap { own in other.approvalCeiling.map { min(own, $0) } },
            stepUpAbove: [stepUpAbove, other.stepUpAbove].compactMap(\.self).min(),
            surfaceOnly: surfaceOnly || other.surfaceOnly
        )
    }
}

/// An enrolled device. Its private key never leaves it; nothing else is a device credential.
public struct DeviceRecord: Codable, Sendable, Equatable, Identifiable {
    public var deviceId: String
    public var name: String
    public var deviceClass: DeviceClass
    /// The account this device signs in as, or ``InputSubmitter/localPrincipal`` on a Gateway without accounts.
    public var principal: String
    public var publicKey: DevicePublicKey
    public var enrolledAt: Date
    public var lastSeenAt: Date?
    public var revokedAt: Date?
    public var grants: DeviceGrants

    public var id: String { deviceId }
    public var isRevoked: Bool { revokedAt != nil }

    enum CodingKeys: String, CodingKey {
        case deviceId, name, deviceClass = "class", principal, publicKey, enrolledAt, lastSeenAt, revokedAt, grants
    }
}

/// One sign-in of a device. It outlives the short-lived tokens issued for it.
public struct DeviceSessionRecord: Codable, Sendable, Equatable {
    public var sessionId: String
    public var principal: String
    public var deviceId: String
    public var createdAt: Date
    public var lastSeenAt: Date?
    public var revokedAt: Date?

    static let idPrefix = "ds_"
}

/// Who is on the other end of an authenticated device connection or request.
public struct DeviceSessionIdentity: Codable, Sendable, Equatable {
    public var sessionId: String
    public var deviceId: String
    public var deviceClass: DeviceClass
    public var principal: String
    public var grants: DeviceGrants

    /// The owner account the device signs in as; `nil` on a Gateway without accounts.
    public var accountID: UUID? {
        guard principal.hasPrefix("account:") else { return nil }
        return UUID(uuidString: String(principal.dropFirst("account:".count)))
    }

    /// Whether the person behind this device owns a conversation.
    func owns(conversationOwnedBy ownerAccountID: UUID?) -> Bool {
        accountID == ownerAccountID
    }
}

extension InputAuthSource {
    static func deviceSession(_ id: String) -> InputAuthSource { InputAuthSource(kind: .session, ref: id) }

    /// The device session behind this input; `nil` for an account's own token, which names the account instead.
    var deviceSessionID: String? {
        kind == .session && ref.hasPrefix(DeviceSessionRecord.idPrefix) ? ref : nil
    }
}

public enum DeviceError: Error, Sendable, Equatable {
    case invalidRequest(String)
    /// The signature doesn't match, the challenge is spent, or no such device exists. Callers can't tell which.
    case proofRejected
    case tokenExpired
    case revoked
    case unknownDevice
    case unknownSession
    case pairingNotFound
    case pairingNotClaimed
    case tooManyAttempts
    case alreadyEnrolled
    /// The Gateway has its first device, so others pair from one that is trusted.
    case enrollmentClosed
    /// The grants go beyond those of the device handing them out.
    case grantsTooBroad
    case notPermitted
    /// The grants allow this only after the person has verified themselves on the device, for this very answer. The
    /// nonce goes into what the device then signs.
    case verificationRequired(nonce: String)
    /// The device's grants don't let it offer anything.
    case mayNotHost
    /// Device records couldn't be read or written, so nothing can be said about the device.
    case unavailable

    public var code: String {
        switch self {
        case .invalidRequest: "InvalidRequest"
        case .proofRejected: "DeviceProofRejected"
        case .tokenExpired: "DeviceTokenExpired"
        case .revoked: "DeviceRevoked"
        case .unknownDevice: "UnknownDevice"
        case .unknownSession: "UnknownDeviceSession"
        case .pairingNotFound: "PairingNotFound"
        case .pairingNotClaimed: "PairingNotClaimed"
        case .tooManyAttempts: "TooManyPairingAttempts"
        case .alreadyEnrolled: "DeviceAlreadyEnrolled"
        case .enrollmentClosed: "DeviceEnrollmentClosed"
        case .grantsTooBroad: "DeviceGrantsTooBroad"
        case .notPermitted: "DeviceNotPermitted"
        case .verificationRequired: "DeviceVerificationRequired"
        case .mayNotHost: "DeviceMayNotHost"
        case .unavailable: "DeviceRecordsUnavailable"
        }
    }

    public var message: String {
        switch self {
        case .invalidRequest(let reason): reason
        case .proofRejected: "The device could not be verified"
        case .tokenExpired: "The device token has expired; sign in again with the device key"
        case .revoked: "This device or session has been revoked"
        case .unknownDevice: "No such device"
        case .unknownSession: "No such device session"
        case .pairingNotFound: "The code is wrong or has expired"
        case .pairingNotClaimed: "No device has presented this pairing code yet"
        case .tooManyAttempts: "Too many wrong codes; wait a minute and try again"
        case .enrollmentClosed: "The first device is enrolled already; pair this one from a trusted device"
        case .alreadyEnrolled: "This key was enrolled before; the device must create a new one"
        case .grantsTooBroad: "A device can only hand out grants it holds itself"
        case .notPermitted: "This needs a trusted device"
        case .verificationRequired: "Verify yourself on this device to approve this"
        case .mayNotHost: "This device isn't allowed to offer tools"
        case .unavailable: "Device records could not be read or written"
        }
    }
}
