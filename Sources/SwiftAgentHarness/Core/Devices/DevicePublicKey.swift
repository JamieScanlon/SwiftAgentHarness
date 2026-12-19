import CryptoKit
import Foundation

/// A device's public signing key, written as `ed25519:<base64url>` or `p256:<base64url of the X9.63 form>`.
///
/// P-256 is there for keys kept in a Secure Enclave, which holds no other kind.
public struct DevicePublicKey: Codable, Sendable, Equatable, Hashable {
    public enum Algorithm: String, Sendable {
        case ed25519, p256
    }

    public let algorithm: Algorithm
    public let bytes: Data

    public init?(_ text: String) {
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let algorithm = Algorithm(rawValue: parts[0]), let bytes = Data(base64URL: parts[1]) else { return nil }
        self.init(algorithm: algorithm, bytes: bytes)
    }

    public init?(algorithm: Algorithm, bytes: Data) {
        let valid = switch algorithm {
        case .ed25519: (try? Curve25519.Signing.PublicKey(rawRepresentation: bytes)) != nil
        case .p256: (try? P256.Signing.PublicKey(x963Representation: bytes)) != nil
        }
        guard valid else { return nil }
        self.algorithm = algorithm
        self.bytes = bytes
    }

    public init(_ key: Curve25519.Signing.PublicKey) {
        algorithm = .ed25519
        bytes = key.rawRepresentation
    }

    public init(_ key: P256.Signing.PublicKey) {
        algorithm = .p256
        bytes = key.x963Representation
    }

    public var text: String { "\(algorithm.rawValue):\(bytes.base64URLEncodedString())" }

    /// A short form two people, or one person with two screens, can compare.
    public var fingerprint: String {
        let hex = SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4)
            .map { String(hex.dropFirst($0).prefix(4)) }
            .joined(separator: "-")
    }

    func verifies(_ signature: Data, of message: DeviceSignedMessage) -> Bool {
        switch algorithm {
        case .ed25519:
            guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes) else { return false }
            return key.isValidSignature(signature, for: message.bytes)
        case .p256:
            guard let key = try? P256.Signing.PublicKey(x963Representation: bytes),
                  let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature)
            else { return false }
            return key.isValidSignature(parsed, for: message.bytes)
        }
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let key = DevicePublicKey(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a device public key"))
        }
        self = key
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

/// What a device signs to prove it holds its key. Each purpose has its own first line, so a signature made for one
/// can't be replayed as another.
public enum DeviceSignedMessage: Sendable, Equatable {
    case pairing(code: String, publicKey: DevicePublicKey)
    case signIn(deviceID: String, challenge: String)
    /// The person verified themselves on the device, with a passcode or biometrics, for this answer. The nonce came
    /// with the approval and works once. `signedAt` is in seconds since 1970, and the signature is good for five minutes.
    case approval(approvalID: String, approved: Bool, nonce: String, signedAt: Int)

    public var bytes: Data {
        let lines = switch self {
        case .pairing(let code, let publicKey): ["sah-device-pairing-v1", code, publicKey.text]
        case .signIn(let deviceID, let challenge): ["sah-device-sign-in-v1", deviceID, challenge]
        case .approval(let id, let approved, let nonce, let signedAt):
            ["sah-device-approval-v1", id, approved ? "approve" : "deny", nonce, String(signedAt)]
        }
        return Data(lines.joined(separator: "\n").utf8)
    }
}

extension Data {
    init?(base64URL text: String) {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
