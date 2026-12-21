import CryptoKit
import Foundation
import Logging
import Synchronization

/// Where device records live.
protocol DeviceStoring: DeviceCallRecording {
    func devices() async throws -> [DeviceRecord]
    func saveDevice(_ device: DeviceRecord) async throws
    func deviceSessions() async throws -> [DeviceSessionRecord]
    func saveDeviceSession(_ session: DeviceSessionRecord) async throws
    func deviceCapabilities() async throws -> [DeviceCapabilitiesRecord]
    func saveDeviceCapabilities(_ capabilities: DeviceCapabilitiesRecord) async throws
    func deviceInstructions(key: String) async throws -> DeviceInstructionRecord?
    func saveDeviceInstructions(_ record: DeviceInstructionRecord) async throws
}

/// The owner's devices: how they enroll, sign in, and are cut off.
///
/// The first device is enrolled by the process that runs the Gateway, or with a code that only someone at its machine
/// can read, because before it there is nothing else to trust. That way in closes behind it. Every other enrollment is
/// started and confirmed on a device that is already trusted, or on the Gateway's own surface.
public actor DeviceService {
    public struct Configuration: Sendable {
        public var tokenLifetime: TimeInterval = 15 * 60
        public var pairingLifetime: TimeInterval = 5 * 60
        public var enrollmentCodeLifetime: TimeInterval = 10 * 60
        public var challengeLifetime: TimeInterval = 60
        /// Wrong codes accepted per minute, from all callers together.
        public var pairingAttemptsPerMinute = 10
        public init() {}
    }

    /// Who is asking: the Gateway's own process, or a signed-in device.
    public enum Authority: Sendable, Equatable {
        case host(principal: String)
        case device(DeviceSessionIdentity)

        var principal: String {
            switch self {
            case .host(let principal): principal
            case .device(let identity): identity.principal
            }
        }
    }

    public struct Pairing: Sendable, Equatable {
        public var pairingId: String
        public var code: String
        public var expiresAt: Date
    }

    /// Enrolls the first device, for whoever can read it on the Gateway's machine.
    public struct EnrollmentCode: Sendable, Equatable {
        public var code: String
        public var expiresAt: Date
    }

    /// A device that has presented a pairing code and waits to be confirmed.
    public struct PairingClaim: Codable, Sendable, Equatable {
        public var deviceId: String
        public var name: String
        public var deviceClass: DeviceClass
        public var fingerprint: String

        enum CodingKeys: String, CodingKey { case deviceId, name, deviceClass = "class", fingerprint }
    }

    public struct Challenge: Codable, Sendable, Equatable {
        public var challenge: String
        public var expiresAt: Date
    }

    public struct SignIn: Codable, Sendable, Equatable {
        public var sessionId: String
        public var token: String
        public var expiresAt: Date
        public var device: DeviceRecord
    }

    public enum Revocation: Sendable, Equatable {
        case session(String, deviceID: String)
        case device(String)

        public var deviceID: String {
            switch self {
            case .session(_, let deviceID), .device(let deviceID): deviceID
            }
        }
    }

    enum SessionStanding: Sendable, Equatable {
        case active(DeviceSessionIdentity)
        case revoked(reason: String)
    }

    private struct PendingPairing {
        var pairing: Pairing
        var startedBy: Authority
        var claim: (claim: PairingClaim, publicKey: DevicePublicKey)?
    }

    private struct ApprovalNonceKey: Hashable {
        var approvalID: String
        var deviceID: String
    }

    private struct IssuedToken {
        var sessionID: String
        var expiresAt: Date
    }

    static let tokenPrefix = "sahd_"

    private let store: any DeviceStoring
    private let configuration: Configuration
    private let now: @Sendable () -> Date
    private let logger: Logger?

    private var loaded = false
    private var devicesByID: [String: DeviceRecord] = [:]
    private var sessionsByID: [String: DeviceSessionRecord] = [:]
    private var capabilitiesByID: [String: DeviceCapabilitiesRecord] = [:]
    /// Keyed by the token's hash. Not stored: after a restart a device signs in again with its key.
    private var tokens: [String: IssuedToken] = [:]
    private var pairings: [String: PendingPairing] = [:]
    private var challenges: [String: (deviceID: String, expiresAt: Date)] = [:]
    private var failedClaims: [Date] = []
    private var enrollmentCode: EnrollmentCode?
    private var isEnrollmentReopened = false
    /// What a device signs to show that the person verified themselves for one answer. Gone once used.
    private var approvalNonces: [ApprovalNonceKey: (nonce: String, issuedAt: Date)] = [:]
    private let revocationObservers = Mutex<[@Sendable (Revocation) async -> Void]>([])
    private let changeObservers = Mutex<[@Sendable (_ principal: String) async -> Void]>([])

    init(
        store: any DeviceStoring,
        configuration: Configuration = Configuration(),
        logger: Logger? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.configuration = configuration
        self.logger = logger
        self.now = now
    }

    // MARK: - Records

    public func devices(principal: String? = nil) async throws -> [DeviceRecord] {
        try await load()
        return devicesByID.values
            .filter { principal == nil || $0.principal == principal }
            .sorted { ($0.enrolledAt, $0.deviceId) < ($1.enrolledAt, $1.deviceId) }
    }

    public func device(_ id: String) async throws -> DeviceRecord? {
        try await load()
        return devicesByID[id]
    }

    func sessions(deviceID: String) async throws -> [DeviceSessionRecord] {
        try await load()
        return sessionsByID.values.filter { $0.deviceId == deviceID }.sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: - Enrollment

    /// Whether a device can be enrolled without one that is trusted already: until the first one is, and once more
    /// after each ``reopenEnrollment()``.
    public func isEnrollmentOpen() async throws -> Bool {
        try await load()
        return isEnrollmentReopened || devicesByID.isEmpty
    }

    /// Lets one more device in the way the first one came. For an owner who lost every device: call it only on an
    /// action taken at the Gateway's own machine.
    public func reopenEnrollment() {
        logger?.warning("[Devices] enrollment without a trusted device was reopened")
        isEnrollmentReopened = true
    }

    /// Makes a code that enrolls the first device, in place of any earlier one. Show it only on the Gateway's machine.
    public func startEnrollment() async throws -> EnrollmentCode {
        guard try await isEnrollmentOpen() else { throw DeviceError.enrollmentClosed }
        let code = EnrollmentCode(code: Self.mintCode(), expiresAt: now().addingTimeInterval(configuration.enrollmentCodeLifetime))
        enrollmentCode = code
        return code
    }

    /// Enrolls the device that presents the code from ``startEnrollment()`` and proves it holds its key.
    func enroll(
        code: String,
        name: String,
        deviceClass: DeviceClass,
        publicKey: DevicePublicKey,
        signature: Data,
        principal: String = InputSubmitter.localPrincipal
    ) async throws -> DeviceRecord {
        guard try await isEnrollmentOpen() else { throw DeviceError.enrollmentClosed }
        try checkClaimRate()
        let code = Self.normalizedCode(code)
        guard let current = enrollmentCode, current.code == code, current.expiresAt > now() else {
            failedClaims.append(now())
            throw DeviceError.pairingNotFound
        }
        guard publicKey.verifies(signature, of: .pairing(code: code, publicKey: publicKey)) else { throw DeviceError.proofRejected }
        enrollmentCode = nil
        return try await enroll(name: name, deviceClass: deviceClass, publicKey: publicKey, principal: principal)
    }

    /// Enrolls the first device from the Gateway's own process, such as the desktop the Gateway runs on.
    public func enroll(
        name: String,
        deviceClass: DeviceClass,
        publicKey: DevicePublicKey,
        grants: DeviceGrants? = nil,
        principal: String = InputSubmitter.localPrincipal
    ) async throws -> DeviceRecord {
        let name = try Self.checkedName(name)
        guard try await isEnrollmentOpen() else { throw DeviceError.enrollmentClosed }
        guard !devicesByID.values.contains(where: { $0.publicKey == publicKey }) else { throw DeviceError.alreadyEnrolled }
        return try await add(
            id: Self.mintDeviceID(),
            name: name,
            deviceClass: deviceClass,
            publicKey: publicKey,
            grants: grants ?? .standard(for: deviceClass),
            principal: principal
        )
    }

    /// Makes a short-lived code for a new device to present.
    public func startPairing(by authority: Authority) async throws -> Pairing {
        try await load()
        try checkMayEnroll(authority)
        purgeExpired()
        let pairing = Pairing(
            pairingId: "pair_" + Self.randomText(bytes: 12),
            code: Self.mintCode(),
            expiresAt: now().addingTimeInterval(configuration.pairingLifetime)
        )
        pairings[pairing.pairingId] = PendingPairing(pairing: pairing, startedBy: authority)
        return pairing
    }

    /// The new device presents the code with its key, and proves it holds the private half.
    public func claimPairing(
        code: String,
        name: String,
        deviceClass: DeviceClass,
        publicKey: DevicePublicKey,
        signature: Data
    ) async throws -> PairingClaim {
        try await load()
        purgeExpired()
        try checkClaimRate()
        let code = Self.normalizedCode(code)
        // A claimed code is spent: a second device can't take the place of the one being confirmed.
        guard var pending = pairings.values.first(where: { $0.pairing.code == code && $0.claim == nil }) else {
            failedClaims.append(now())
            throw DeviceError.pairingNotFound
        }
        guard publicKey.verifies(signature, of: .pairing(code: code, publicKey: publicKey)) else { throw DeviceError.proofRejected }
        guard !devicesByID.values.contains(where: { $0.publicKey == publicKey }) else { throw DeviceError.alreadyEnrolled }
        let claim = PairingClaim(
            deviceId: Self.mintDeviceID(),
            name: try Self.checkedName(name),
            deviceClass: deviceClass,
            fingerprint: publicKey.fingerprint
        )
        pending.claim = (claim, publicKey)
        pairings[pending.pairing.pairingId] = pending
        return claim
    }

    /// The device waiting behind a pairing, for the person confirming to look at; `nil` until one claims it.
    public func pairingClaim(_ pairingID: String, by authority: Authority) throws -> PairingClaim? {
        try pairing(pairingID, by: authority).claim?.claim
    }

    /// Enrolls the device that claimed the pairing. Only whoever started the pairing can confirm it.
    public func confirmPairing(_ pairingID: String, by authority: Authority, grants: DeviceGrants? = nil) async throws -> DeviceRecord {
        try await load()
        try checkMayEnroll(authority)
        guard let claimed = try pairing(pairingID, by: authority).claim else { throw DeviceError.pairingNotClaimed }
        var granted = grants ?? .standard(for: claimed.claim.deviceClass)
        if case .device(let identity) = authority {
            let own = devicesByID[identity.deviceId]?.grants ?? identity.grants
            if grants == nil { granted = granted.limited(to: own) }
            guard granted.fits(within: own) else { throw DeviceError.grantsTooBroad }
        }
        pairings[pairingID] = nil
        guard !devicesByID.values.contains(where: { $0.publicKey == claimed.publicKey }) else { throw DeviceError.alreadyEnrolled }
        return try await add(
            id: claimed.claim.deviceId,
            name: claimed.claim.name,
            deviceClass: claimed.claim.deviceClass,
            publicKey: claimed.publicKey,
            grants: granted,
            principal: authority.principal
        )
    }

    public func cancelPairing(_ pairingID: String, by authority: Authority) throws {
        _ = try pairing(pairingID, by: authority)
        pairings[pairingID] = nil
    }

    // MARK: - Sign-in

    /// Something for the device to sign. Answered for unknown devices too, so it doesn't say which ids exist.
    public func signInChallenge(deviceID: String) -> Challenge {
        purgeExpired()
        let challenge = Challenge(
            challenge: Self.randomText(bytes: 32),
            expiresAt: now().addingTimeInterval(configuration.challengeLifetime)
        )
        // Anyone can ask for a challenge, so the oldest go first once there are many.
        if challenges.count >= 1000, let oldest = challenges.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
            challenges[oldest.key] = nil
        }
        challenges[challenge.challenge] = (deviceID, challenge.expiresAt)
        return challenge
    }

    /// Opens a session, or issues a fresh token for `sessionID`, for a device that signed its challenge.
    public func signIn(deviceID: String, challenge: String, signature: Data, sessionID: String? = nil) async throws -> SignIn {
        try await load()
        purgeExpired()
        guard let issued = challenges.removeValue(forKey: challenge), issued.deviceID == deviceID,
              var device = devicesByID[deviceID],
              device.publicKey.verifies(signature, of: .signIn(deviceID: deviceID, challenge: challenge))
        else { throw DeviceError.proofRejected }
        guard !device.isRevoked else { throw DeviceError.revoked }

        var session: DeviceSessionRecord
        if let sessionID {
            guard let existing = sessionsByID[sessionID], existing.deviceId == deviceID else { throw DeviceError.unknownSession }
            guard existing.revokedAt == nil else { throw DeviceError.revoked }
            session = existing
        } else {
            session = DeviceSessionRecord(
                sessionId: DeviceSessionRecord.idPrefix + Self.randomText(bytes: 12),
                principal: device.principal,
                deviceId: deviceID,
                createdAt: now()
            )
        }
        session.lastSeenAt = now()
        device.lastSeenAt = now()
        // In memory first, so a revocation that arrives while the store is busy finds the session.
        sessionsByID[session.sessionId] = session
        devicesByID[deviceID] = device
        try await write { try await self.store.saveDeviceSession(session) }
        try await write { try await self.store.saveDevice(device) }
        guard devicesByID[deviceID]?.isRevoked == false, sessionsByID[session.sessionId]?.revokedAt == nil else {
            throw DeviceError.revoked
        }

        let token = Self.tokenPrefix + Self.randomText(bytes: 32)
        let expiresAt = now().addingTimeInterval(configuration.tokenLifetime)
        tokens[Self.hash(token)] = IssuedToken(sessionID: session.sessionId, expiresAt: expiresAt)
        return SignIn(sessionId: session.sessionId, token: token, expiresAt: expiresAt, device: device)
    }

    /// What the device has to sign along with its answer to this approval. The same until it is used.
    func approvalNonce(_ approvalID: String, deviceID: String) -> String {
        let key = ApprovalNonceKey(approvalID: approvalID, deviceID: deviceID)
        if let known = approvalNonces[key] { return known.nonce }
        if approvalNonces.count >= 1000, let oldest = approvalNonces.min(by: { $0.value.issuedAt < $1.value.issuedAt }) {
            approvalNonces[oldest.key] = nil
        }
        let nonce = Self.randomText(bytes: 16)
        approvalNonces[key] = (nonce, now())
        return nonce
    }

    /// Uses up a nonce. `false` when it isn't the one this device was given for this approval.
    func spendApprovalNonce(_ nonce: String, approvalID: String, deviceID: String) -> Bool {
        let key = ApprovalNonceKey(approvalID: approvalID, deviceID: deviceID)
        guard approvalNonces[key]?.nonce == nonce else { return false }
        approvalNonces[key] = nil
        return true
    }

    func forgetApprovalNonces(_ approvalID: String) {
        approvalNonces = approvalNonces.filter { $0.key.approvalID != approvalID }
    }

    /// The device behind a bearer token.
    public func authenticate(token: String) async throws -> DeviceSessionIdentity {
        try await load()
        let key = Self.hash(token)
        guard let issued = tokens[key] else { throw DeviceError.tokenExpired }
        guard issued.expiresAt > now() else {
            tokens[key] = nil
            throw DeviceError.tokenExpired
        }
        guard case .active(let identity) = standing(ofSession: issued.sessionID) else { throw DeviceError.revoked }
        await noteSeen(deviceID: identity.deviceId)
        return identity
    }

    static func isDeviceToken(_ token: String) -> Bool { token.hasPrefix(tokenPrefix) }

    /// Whether a session may still act. One whose token ran out may; only a revoked one may not.
    func sessionStanding(_ sessionID: String) async throws -> SessionStanding {
        try await load()
        return standing(ofSession: sessionID)
    }

    // MARK: - Changes

    public func updateDevice(_ id: String, name: String? = nil, grants: DeviceGrants? = nil, by authority: Authority) async throws -> DeviceRecord {
        try await load()
        try checkMayEnroll(authority)
        guard var device = devicesByID[id], device.principal == authority.principal else { throw DeviceError.unknownDevice }
        guard !device.isRevoked else { throw DeviceError.revoked }
        if let name { device.name = try Self.checkedName(name) }
        if let grants {
            // Taking grants away is always allowed; giving them needs to hold them.
            if case .device(let identity) = authority, !grants.fits(within: device.grants) {
                let own = devicesByID[identity.deviceId]?.grants ?? identity.grants
                guard identity.deviceId != id, grants.fits(within: own) else { throw DeviceError.grantsTooBroad }
            }
            device.grants = grants
        }
        devicesByID[id] = device
        let changed = device
        try await write { try await self.store.saveDevice(changed) }
        await announceChange(principal: device.principal)
        return device
    }

    /// Ends one sign-in of a device.
    public func revokeSession(_ id: String, principal: String) async throws {
        try await load()
        guard var session = sessionsByID[id], session.principal == principal else { throw DeviceError.unknownSession }
        guard session.revokedAt == nil else { return }
        session.revokedAt = now()
        sessionsByID[id] = session
        tokens = tokens.filter { $0.value.sessionID != id }
        let ended = session
        await announce(.session(id, deviceID: session.deviceId))
        try await write { try await self.store.saveDeviceSession(ended) }
    }

    /// Cuts a device off at once: its sessions end, and nothing it asked for continues.
    public func revokeDevice(_ id: String, principal: String) async throws {
        try await load()
        guard var device = devicesByID[id], device.principal == principal else { throw DeviceError.unknownDevice }
        guard !device.isRevoked else { return }
        device.revokedAt = now()
        devicesByID[id] = device
        tokens = tokens.filter { sessionsByID[$0.value.sessionID]?.deviceId != id }
        challenges = challenges.filter { $0.value.deviceID != id }
        pairings = pairings.filter { $0.value.startedBy.deviceID != id }
        let revoked = device
        // Cut off in this process before the write, so a failing disk doesn't keep a lost device signed in.
        await announce(.device(id))
        await announceChange(principal: principal)
        try await write { try await self.store.saveDevice(revoked) }
    }

    nonisolated func observeRevocations(_ observer: @escaping @Sendable (Revocation) async -> Void) {
        revocationObservers.withLock { $0.append(observer) }
    }

    /// Told when the set of an owner's devices changes, or a device's name or grants.
    nonisolated func observeChanges(_ observer: @escaping @Sendable (_ principal: String) async -> Void) {
        changeObservers.withLock { $0.append(observer) }
    }

    /// A device connected or went away.
    func recordSeen(_ deviceID: String) async {
        guard var device = devicesByID[deviceID] else { return }
        device.lastSeenAt = now()
        devicesByID[deviceID] = device
        let seen = device
        try? await write { try await self.store.saveDevice(seen) }
    }

    // MARK: - Capabilities

    /// Replaces what a device offers. Only the device itself may, and only while its grants let it host.
    func publish(_ capabilities: DeviceCapabilities, by identity: DeviceSessionIdentity) async throws {
        try await load()
        guard let device = devicesByID[identity.deviceId], !device.isRevoked else { throw DeviceError.revoked }
        guard device.grants.mayHost else { throw DeviceError.mayNotHost }
        if let problem = capabilities.problem() { throw DeviceError.invalidRequest(problem) }
        let previous = capabilitiesByID[device.deviceId]
        guard previous?.capabilities != capabilities else { return }
        let taken = Set(capabilitiesByID.values.filter { $0.deviceId != device.deviceId }.map(\.toolNamespace))
        let record = DeviceCapabilitiesRecord(
            deviceId: device.deviceId,
            toolNamespace: previous?.toolNamespace ?? DeviceToolNaming.namespace(deviceName: device.name, taken: taken),
            capabilities: capabilities,
            updatedAt: now()
        )
        capabilitiesByID[device.deviceId] = record
        try await write { try await self.store.saveDeviceCapabilities(record) }
        await announceChange(principal: device.principal)
    }

    /// What a device last offered; `nil` when it never did.
    public func capabilities(of deviceID: String) async -> DeviceCapabilities? {
        try? await load()
        return capabilitiesByID[deviceID]?.capabilities
    }

    /// The tools of an owner's devices, whether or not the devices are connected, in a stable order.
    func hostedTools(principal: String) async -> [DeviceHostedTool] {
        await offered(by: principal) { device, record in
            record.capabilities.tools.sorted { $0.name < $1.name }.map {
                DeviceHostedTool(
                    registryName: DeviceToolNaming.registryName(namespace: record.toolNamespace, tool: $0.name), device: device, offering: $0
                )
            }
        }
    }

    func hostedAgents(principal: String) async -> [DeviceHostedAgent] {
        await offered(by: principal) { device, record in
            record.capabilities.agents.sorted { $0.name < $1.name }.map {
                DeviceHostedAgent(
                    registryName: DeviceToolNaming.registryName(namespace: record.toolNamespace, tool: $0.name), device: device, offering: $0
                )
            }
        }
    }

    /// The device behind a declared tool or agent.
    func deviceID(hosting name: String, principal: String) async -> String? {
        if let tool = await hostedTools(principal: principal).first(where: { $0.registryName == name }) { return tool.device.deviceId }
        return await hostedAgents(principal: principal).first { $0.registryName == name }?.device.deviceId
    }

    func hostedDisplays(principal: String) async -> [DeviceHostedDisplay] {
        await offered(by: principal) { device, record in
            record.capabilities.displays.sorted { $0.id < $1.id }.map {
                DeviceHostedDisplay(
                    targetID: DeviceToolNaming.registryName(namespace: record.toolNamespace, tool: $0.id), device: device, offering: $0
                )
            }
        }
    }

    func hostedModels(principal: String) async -> [DeviceHostedModel] {
        await offered(by: principal) { device, record in
            record.capabilities.models.sorted { $0.id < $1.id }.map {
                DeviceHostedModel(slug: "\(record.toolNamespace)/\($0.id)", device: device, offering: $0)
            }
        }
    }

    /// What the owner's devices offer, connected or not, leaving out those that may not host.
    private func offered<Item>(by principal: String, _ items: (DeviceRecord, DeviceCapabilitiesRecord) -> [Item]) async -> [Item] {
        do { try await load() } catch { return [] }
        return capabilitiesByID.values.sorted { $0.toolNamespace < $1.toolNamespace }.flatMap { record -> [Item] in
            guard let device = devicesByID[record.deviceId], device.principal == principal, !device.isRevoked, device.grants.mayHost
            else { return [] }
            return items(device, record)
        }
    }

    // MARK: - Private

    private func load() async throws {
        guard !loaded else { return }
        do {
            let (devices, sessions) = (try await store.devices(), try await store.deviceSessions())
            let capabilities = try await store.deviceCapabilities()
            guard !loaded else { return }
            devicesByID = Dictionary(devices.map { ($0.deviceId, $0) }, uniquingKeysWith: { $1 })
            sessionsByID = Dictionary(sessions.map { ($0.sessionId, $0) }, uniquingKeysWith: { $1 })
            capabilitiesByID = Dictionary(capabilities.map { ($0.deviceId, $0) }, uniquingKeysWith: { $1 })
            loaded = true
        } catch {
            logger?.error("[Devices] could not read device records: \(error)")
            throw DeviceError.unavailable
        }
    }

    private func write(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch {
            logger?.error("[Devices] could not store a device record: \(error)")
            throw DeviceError.unavailable
        }
    }

    private func add(
        id: String,
        name: String,
        deviceClass: DeviceClass,
        publicKey: DevicePublicKey,
        grants: DeviceGrants,
        principal: String
    ) async throws -> DeviceRecord {
        let device = DeviceRecord(
            deviceId: id,
            name: name,
            deviceClass: deviceClass,
            principal: principal,
            publicKey: publicKey,
            enrolledAt: now(),
            grants: grants
        )
        let (wasReopened, openCode) = (isEnrollmentReopened, enrollmentCode)
        devicesByID[id] = device
        (isEnrollmentReopened, enrollmentCode) = (false, nil)
        do {
            try await write { try await self.store.saveDevice(device) }
        } catch {
            devicesByID[id] = nil
            if wasReopened { isEnrollmentReopened = true }
            enrollmentCode = enrollmentCode ?? openCode
            throw error
        }
        await announceChange(principal: principal)
        return device
    }

    private func pairing(_ id: String, by authority: Authority) throws -> PendingPairing {
        purgeExpired()
        guard let pending = pairings[id], pending.startedBy.isSameParty(as: authority) else { throw DeviceError.pairingNotFound }
        return pending
    }

    private func checkClaimRate() throws {
        let cutoff = now().addingTimeInterval(-60)
        failedClaims.removeAll { $0 < cutoff }
        guard failedClaims.count < configuration.pairingAttemptsPerMinute else { throw DeviceError.tooManyAttempts }
    }

    private func checkMayEnroll(_ authority: Authority) throws {
        guard case .device(let identity) = authority else { return }
        guard let device = devicesByID[identity.deviceId], !device.isRevoked else { throw DeviceError.revoked }
        guard !device.grants.surfaceOnly else { throw DeviceError.notPermitted }
    }

    private func standing(ofSession id: String) -> SessionStanding {
        guard let session = sessionsByID[id], let device = devicesByID[session.deviceId] else {
            return .revoked(reason: "unknown_session")
        }
        if device.isRevoked { return .revoked(reason: "device_revoked") }
        if session.revokedAt != nil { return .revoked(reason: "session_revoked") }
        return .active(DeviceSessionIdentity(
            sessionId: id,
            deviceId: device.deviceId,
            deviceClass: device.deviceClass,
            principal: session.principal,
            grants: device.grants
        ))
    }

    /// Writes `lastSeenAt` at most once a minute, so an active device doesn't write on every request.
    private func noteSeen(deviceID: String) async {
        guard let device = devicesByID[deviceID], now().timeIntervalSince(device.lastSeenAt ?? .distantPast) >= 60 else { return }
        await recordSeen(deviceID)
    }

    private func announce(_ revocation: Revocation) async {
        for observer in revocationObservers.withLock({ $0 }) { await observer(revocation) }
    }

    private func announceChange(principal: String) async {
        for observer in changeObservers.withLock({ $0 }) { await observer(principal) }
    }

    private func purgeExpired() {
        let now = now()
        pairings = pairings.filter { $0.value.pairing.expiresAt > now }
        challenges = challenges.filter { $0.value.expiresAt > now }
        tokens = tokens.filter { $0.value.expiresAt > now }
    }

    private static func checkedName(_ name: String) throws -> String {
        // The name reaches the model and other people's screens, so it stays one short line.
        let cleaned = name.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned.count <= 64 else {
            throw DeviceError.invalidRequest("A device needs a name of at most 64 characters")
        }
        return cleaned
    }

    private static func hash(_ token: String) -> String {
        Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
    }

    private static func randomText(bytes: Int) -> String {
        SymmetricKey(size: .init(bitCount: bytes * 8)).withUnsafeBytes { Data($0) }.base64URLEncodedString()
    }

    private static func mintDeviceID() -> String { "dev_" + randomText(bytes: 12) }

    /// Letters and digits that can't be misread for one another.
    private static let codeAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    private static func mintCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<8).map { _ in codeAlphabet.randomElement(using: &generator)! })
    }

    static func normalizedCode(_ code: String) -> String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }
}

extension DeviceService.Authority {
    var deviceID: String? {
        if case .device(let identity) = self { identity.deviceId } else { nil }
    }

    fileprivate func isSameParty(as other: Self) -> Bool {
        principal == other.principal && deviceID == other.deviceID
    }
}

extension ConversationPersistenceDomain: DeviceStoring {}
