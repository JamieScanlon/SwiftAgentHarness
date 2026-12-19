import CryptoKit
import Foundation
import Synchronization
@testable import SwiftAgentHarness

/// A device that holds a real key, as a client would.
struct TestDevice: Sendable {
    let key = Curve25519.Signing.PrivateKey()

    var publicKey: DevicePublicKey { DevicePublicKey(key.publicKey) }

    func sign(_ message: DeviceSignedMessage) -> Data {
        // swiftlint:disable:next force_try
        try! key.signature(for: message.bytes)
    }
}

final class DeviceTestClock: Sendable {
    private let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { date.withLock { $0 } }
    func advance(by seconds: TimeInterval) { date.withLock { $0 += seconds } }
}

actor TestDeviceStore: DeviceStoring {
    struct Failure: Error {}
    private let persistence = InMemoryHarnessSessionPersistence()
    private var failing = false

    func setFailing(_ failing: Bool) { self.failing = failing }
    private func check() throws { if failing { throw Failure() } }

    func devices() throws -> [DeviceRecord] { try check(); return try persistence.devices() }
    func saveDevice(_ device: DeviceRecord) throws { try check(); try persistence.saveDevice(device) }
    func deviceSessions() throws -> [DeviceSessionRecord] { try check(); return try persistence.deviceSessions() }
    func saveDeviceSession(_ session: DeviceSessionRecord) throws { try check(); try persistence.saveDeviceSession(session) }
    func deviceCapabilities() throws -> [DeviceCapabilitiesRecord] { try check(); return try persistence.deviceCapabilities() }
    func saveDeviceCapabilities(_ capabilities: DeviceCapabilitiesRecord) throws { try check(); try persistence.saveDeviceCapabilities(capabilities) }
    func deviceCallRecords() throws -> [DeviceCallRecord] { try check(); return try persistence.deviceCallRecords() }
    func saveDeviceCallRecord(_ record: DeviceCallRecord) throws { try check(); try persistence.saveDeviceCallRecord(record) }
    func deleteDeviceCallRecord(_ callId: String) throws { try check(); try persistence.deleteDeviceCallRecord(callId) }
    func deviceInstructions(key: String) throws -> DeviceInstructionRecord? { try check(); return try persistence.deviceInstructions(key: key) }
    func saveDeviceInstructions(_ record: DeviceInstructionRecord) throws { try check(); try persistence.saveDeviceInstructions(record) }
}

extension DeviceService {
    static let host = Authority.host(principal: InputSubmitter.localPrincipal)

    /// Signs a device in and returns the sign-in with the identity its token stands for.
    func signedIn(_ device: TestDevice, id: String, sessionID: String? = nil) async throws -> (signIn: SignIn, identity: DeviceSessionIdentity) {
        let challenge = signInChallenge(deviceID: id).challenge
        let signIn = try await signIn(
            deviceID: id,
            challenge: challenge,
            signature: device.sign(.signIn(deviceID: id, challenge: challenge)),
            sessionID: sessionID
        )
        return (signIn, try await authenticate(token: signIn.token))
    }

    /// Enrolls a device from the host and signs it in.
    func enrolled(
        _ device: TestDevice = TestDevice(),
        name: String = "Studio Mac",
        deviceClass: DeviceClass = .desktop,
        grants: DeviceGrants? = nil
    ) async throws -> (device: TestDevice, identity: DeviceSessionIdentity, token: String) {
        reopenEnrollment()
        let record = try await enroll(name: name, deviceClass: deviceClass, publicKey: device.publicKey, grants: grants)
        let (signIn, identity) = try await signedIn(device, id: record.deviceId)
        return (device, identity, signIn.token)
    }
}
