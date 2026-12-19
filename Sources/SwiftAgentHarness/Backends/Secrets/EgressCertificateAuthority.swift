import Crypto
import Foundation
import NIOSSL
import Synchronization
import SwiftASN1
import X509

/// The proxy's certificate authority, made fresh at every start and never installed in a system trust store. Leaves
/// are short-lived and reissued on demand under the same issuer, so running children keep trusting it.
final class EgressCertificateAuthority: Sendable {
    struct Paths: Sendable, Equatable {
        /// The proxy CA alone, for `NODE_EXTRA_CA_CERTS`.
        var caCertificate: String
        /// Public roots plus the proxy CA, for variables that replace the trust store.
        var combinedBundle: String
        var directory: String
    }

    enum Failure: Error, Equatable {
        case directory(String)
        case keyFile(String)
        case issuance(String)
    }

    let paths: Paths
    let caCertificate: Certificate
    let expiresAt: Date
    private let caKey: P256.Signing.PrivateKey
    private let caKeyIdentifier: ArraySlice<UInt8>
    private let leafLifetime: TimeInterval
    private let now: @Sendable () -> Date
    private let leaves = Mutex<[String: (context: NIOSSLContext, notAfter: Date)]>([:])

    /// - Parameters:
    ///   - directory: Created `0700`; the key is written `0600` from its first byte and never through a symlink.
    ///   - publicRootsPath: The system's PEM roots, prepended to the combined bundle.
    init(
        directory: URL,
        publicRootsPath: String? = "/etc/ssl/cert.pem",
        caLifetime: TimeInterval = 30 * 24 * 3600,
        leafLifetime: TimeInterval = 24 * 3600,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws {
        self.now = now
        self.leafLifetime = leafLifetime
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            let attributes = try? fm.attributesOfItem(atPath: directory.path)
            guard isDirectory.boolValue, attributes?[.type] as? FileAttributeType != .typeSymbolicLink else {
                throw Failure.directory("\(directory.path) exists and isn't a plain directory")
            }
        } else {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                throw Failure.directory("couldn't create \(directory.path)")
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        // Sandboxes match real paths (`/private/var/…`, which `resolvingSymlinksInPath` would strip back to `/var`).
        let directory = Self.realPath(directory)

        let key = P256.Signing.PrivateKey()
        let publicKey = Certificate.PublicKey(key.publicKey)
        let identifier = SubjectKeyIdentifier(hash: publicKey)
        let start = now()
        let name = try DistinguishedName {
            OrganizationName("SwiftAgentHarness egress proxy")
            CommonName("SwiftAgentHarness egress proxy CA \(UUID().uuidString.prefix(8))")
        }
        do {
            caCertificate = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(),
                publicKey: publicKey,
                notValidBefore: start.addingTimeInterval(-300),
                notValidAfter: start.addingTimeInterval(caLifetime),
                issuer: name,
                subject: name,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                    Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                    identifier
                },
                issuerPrivateKey: Certificate.PrivateKey(key)
            )
        } catch {
            throw Failure.issuance("CA: \(error)")
        }
        caKey = key
        caKeyIdentifier = identifier.keyIdentifier
        expiresAt = start.addingTimeInterval(caLifetime)

        try Self.writeExclusive(Array(key.pemRepresentation.utf8), to: directory.appendingPathComponent("ca-key.pem"))
        let caPEM = try caCertificate.serializeAsPEM().pemString + "\n"
        let caPath = directory.appendingPathComponent("ca.pem")
        let bundlePath = directory.appendingPathComponent("bundle.pem")
        try Self.writeExclusive(Array(caPEM.utf8), to: caPath, mode: 0o644)
        let roots = publicRootsPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        let separator = roots.isEmpty || roots.hasSuffix("\n") ? "" : "\n"
        try Self.writeExclusive(Array((roots + separator + caPEM).utf8), to: bundlePath, mode: 0o644)
        paths = Paths(caCertificate: caPath.path, combinedBundle: bundlePath.path, directory: directory.path)
    }

    /// The TLS context presenting a leaf for `host`, reissued when the cached one is within an hour of expiry.
    func serverContext(for host: String) throws -> NIOSSLContext {
        let current = now()
        if let cached = leaves.withLock({ $0[host] }), cached.notAfter.timeIntervalSince(current) > 3600 {
            return cached.context
        }
        let leafKey = P256.Signing.PrivateKey()
        let leafPublic = Certificate.PublicKey(leafKey.publicKey)
        let notAfter = min(current.addingTimeInterval(leafLifetime), expiresAt)
        let altName: GeneralName = if let ip = Self.ipBytes(host) { .ipAddress(ASN1OctetString(contentBytes: ip[...])) } else { .dnsName(host) }
        let leaf: Certificate
        do {
            leaf = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(),
                publicKey: leafPublic,
                notValidBefore: current.addingTimeInterval(-300),
                notValidAfter: notAfter,
                issuer: caCertificate.subject,
                subject: try DistinguishedName { CommonName(host) },
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth])
                    SubjectAlternativeNames([altName])
                    SubjectKeyIdentifier(hash: leafPublic)
                    AuthorityKeyIdentifier(keyIdentifier: caKeyIdentifier)
                },
                issuerPrivateKey: Certificate.PrivateKey(caKey)
            )
        } catch {
            throw Failure.issuance("leaf for \(host): \(error)")
        }
        var serializer = DER.Serializer()
        try serializer.serialize(leaf)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try NIOSSLCertificate(bytes: serializer.serializedBytes, format: .der))],
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(leafKey.derRepresentation), format: .der))
        )
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        leaves.withLock { $0[host] = (context, notAfter) }
        return context
    }

    /// Removes the key, certificate and bundle. Called at shutdown.
    func remove() {
        try? FileManager.default.removeItem(atPath: paths.directory)
    }

    static func writeExclusive(_ bytes: [UInt8], to url: URL, mode: mode_t = 0o600) throws {
        unlink(url.path)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw Failure.keyFile("couldn't create \(url.lastPathComponent)") }
        defer { close(fd) }
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == bytes.count else { throw Failure.keyFile("couldn't write \(url.lastPathComponent)") }
    }

    private static func realPath(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func ipBytes(_ host: String) -> [UInt8]? {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        if inet_pton(AF_INET, bare, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, bare, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        return nil
    }
}
