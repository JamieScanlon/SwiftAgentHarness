import CryptoKit
import Foundation
import Logging
import NIOCore
import Vapor

/// How a caller on the Gateway's own machine may come in without a device session or an account token.
///
/// Anything but ``signInRequired`` needs a listener that only this machine can reach: ``APILayer/start()`` refuses the
/// combination with any other address. A reverse proxy on this machine makes its callers look local, so don't put one
/// in front of such a listener.
public enum LocalCallerAccess: Sendable, Equatable {
    /// Local callers sign in like everyone else.
    case signInRequired
    /// The Gateway writes a fresh token to this file at each start, readable only by the OS user it runs as. A caller
    /// that presents it as its bearer token counts as the owner at the Gateway's own machine.
    case tokenFile(URL)
    /// Local callers need nothing at all, so any program on this machine can act as the owner. Meant for moving older
    /// clients over; every use is logged.
    case unauthenticated
}

/// Where the Gateway puts the one-time code that enrolls its first device.
public enum FirstDeviceEnrollment: Sendable, Equatable {
    /// On standard error, not in the log, which may be sent elsewhere.
    case console
    /// In a file readable only by the OS user the Gateway runs as.
    case file(URL)
    /// Nowhere: the host enrolls the first device itself, with ``DeviceService/enroll(name:deviceClass:publicKey:grants:principal:)``.
    case off
}

/// Decides about callers that show neither a device session nor an account token.
struct LocalCallerGate: Sendable {
    enum Standing: Sendable, Equatable {
        /// The owner, at the Gateway's machine.
        case gatewayHost
        case unauthenticated
    }

    static let tokenPrefix = "sahl_"

    private let access: Access
    private let logger: Logger

    private enum Access: Sendable {
        case none
        case token(SHA256.Digest)
        case unauthenticated
    }

    static func refusingAll(logger: Logger) -> LocalCallerGate { LocalCallerGate(access: .none, logger: logger) }
    static func admittingAll(logger: Logger) -> LocalCallerGate { LocalCallerGate(access: .unauthenticated, logger: logger) }
    static func requiring(token: String, logger: Logger) -> LocalCallerGate {
        LocalCallerGate(access: .token(SHA256.hash(data: Data(token.utf8))), logger: logger)
    }

    /// `nil` turns the caller away.
    func standing(headers: HTTPHeaders, path: String) -> Standing? {
        let token = APISessionAuthenticatedOwnerResolver.parseBearerToken(from: headers)
        switch access {
        case .none:
            return nil
        case .token(let expected):
            return token.map { SHA256.hash(data: Data($0.utf8)) == expected } == true ? .gatewayHost : nil
        case .unauthenticated:
            // One that shows a local token means to be known by it.
            if token?.hasPrefix(Self.tokenPrefix) == true { return nil }
            logger.warning("[APILayer] answered a local caller without credentials path=\(path)")
            return .unauthenticated
        }
    }

    static func mintToken() -> String {
        tokenPrefix + SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64URLEncodedString()
    }
}

enum APIListenAddress {
    /// Whether only this machine can reach a listener bound here.
    static func isLoopback(_ host: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if host == "localhost" { return true }
        guard let address = try? SocketAddress(ipAddress: host, port: 0) else { return false }
        return isLoopback(address)
    }

    static func isLoopback(_ address: SocketAddress) -> Bool {
        switch address {
        case .v4: return address.ipAddress?.hasPrefix("127.") == true
        case .v6:
            let text = address.ipAddress?.lowercased() ?? ""
            return text == "::1" || text.hasPrefix("::ffff:127.")
        case .unixDomainSocket: return false
        }
    }
}

private struct GatewayHostCallerKey: StorageKey {
    typealias Value = Bool
}

extension Request {
    /// The owner at the Gateway's own machine: this process, or a caller that could read the local token file.
    var isGatewayHost: Bool {
        get { isInProcess || storage[GatewayHostCallerKey.self] == true }
        set { storage[GatewayHostCallerKey.self] = newValue }
    }

    /// Whether the other end of the connection is on this machine. A proxy that says whom it speaks for is not.
    var comesFromThisMachine: Bool {
        if isInProcess { return true }
        let forwarded = ["Forwarded", "X-Forwarded-For", "X-Real-IP", "Via"].contains { headers.contains(name: $0) }
        return !forwarded && remoteAddress.map(APIListenAddress.isLoopback) == true
    }
}

/// A file only the OS user that runs the Gateway can read, gone once its content is of no more use.
enum OwnerOnlyFile {
    static func write(_ text: String, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Made private before anything is in it, and moved into place whole.
        let temporary = folder.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: Data(text.utf8))
            try file.close()
            guard rename(temporary.path, url.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
