import Foundation

/// The variables one proxied exec receives: proxy settings with its grant's credentials, CA bundle variables, a
/// placeholder under each protected entry's standard name and aliases, and a git credential helper for git hosts.
enum EgressChildEnvironment {
    static let proxyKeys = ["HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"]
    static let noProxyKeys = ["NO_PROXY", "no_proxy"]
    static let replacingBundleKeys = ["SSL_CERT_FILE", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE", "GIT_SSL_CAINFO"]
    static let fixedKeys: Set<String> = Set(proxyKeys + noProxyKeys + replacingBundleKeys + ["NODE_USE_ENV_PROXY", "NODE_EXTRA_CA_CERTS"])
    static let loopback = "127.0.0.1,localhost,::1"

    struct GitCredential: Sendable, Equatable {
        var host: String
        var variable: String
    }

    static func build(
        placeholders: [String: String],
        gitCredentials: [GitCredential],
        proxyURL: String,
        caCertificatePath: String,
        combinedBundlePath: String
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in proxyKeys { env[key] = proxyURL }
        for key in noProxyKeys { env[key] = loopback }
        env["NODE_USE_ENV_PROXY"] = "1"
        for key in replacingBundleKeys { env[key] = combinedBundlePath }
        env["NODE_EXTRA_CA_CERTS"] = caCertificatePath
        for (name, token) in placeholders { env[name] = token }
        var configEntries: [(String, String)] = []
        for credential in gitCredentials.sorted(by: { ($0.host, $0.variable) < ($1.host, $1.variable) }) {
            let key = "credential.https://\(credential.host).helper"
            configEntries.append((key, ""))
            configEntries.append((key, "!f() { test \"$1\" = get && echo username=x-access-token && echo \"password=$\(credential.variable)\"; }; f"))
        }
        if !configEntries.isEmpty {
            env["GIT_CONFIG_COUNT"] = String(configEntries.count)
            for (index, entry) in configEntries.enumerated() {
                env["GIT_CONFIG_KEY_\(index)"] = entry.0
                env["GIT_CONFIG_VALUE_\(index)"] = entry.1
            }
        }
        return env
    }

    /// Operator or project variables that would override what the proxy depends on, sorted for the refusal message.
    static func collisions(overlayKeys: Set<String>, placeholderNames: Set<String>) -> [String] {
        overlayKeys.filter { key in
            fixedKeys.contains(key) || placeholderNames.contains(key) || key.hasPrefix("GIT_CONFIG_") || key == "GIT_CONFIG_COUNT"
        }.sorted()
    }
}

/// Why a proxied exec was refused before it started.
public struct EgressLaunchRefusal: Error, Equatable, CustomStringConvertible {
    public var collidingKeys: [String]

    public var description: String {
        "Refusing to start: configuration sets \(collidingKeys.joined(separator: ", ")), which the egress proxy manages for commands that hold credentials. Remove them from the operator or project environment."
    }
}

/// Operator settings for the egress proxy.
public struct EgressSettings: Sendable, Equatable {
    /// Hosts reachable without a binding. nil is unrestricted; empty is lockdown (bound hosts only).
    public var allowlist: [String]?
    /// Exact hosts that get a blind tunnel, for certificate-pinned clients.
    public var bypass: [String]

    public init(allowlist: [String]? = [], bypass: [String] = []) {
        self.allowlist = allowlist
        self.bypass = bypass
    }

    var traffic: EgressTrafficPolicy {
        EgressTrafficPolicy(allowlist: allowlist, bypass: bypass)
    }
}
