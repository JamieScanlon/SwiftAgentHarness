import Foundation

public enum AuthProfileType: String, Sendable, Codable, Hashable {
    case apiKey = "api-key"
    case oauth
    case iam
    case adc
    case local
}

public enum AuthProfileStatus: String, Sendable, Codable, Hashable {
    case ok
    case exhausted
    case authError = "auth-error"
    case rateLimited = "rate-limited"
}

public enum AuthProfileSource: String, Sendable, Codable, Hashable {
    case env
    case config
    case oauthStore = "oauth-store"
}

/// Named credential record bound to a provider (spec: AuthProfile / PooledCredential).
public struct AuthProfile: Sendable, Equatable, Hashable, Codable {
    public var id: String
    public var providerID: ProviderID
    public var authType: AuthProfileType
    public var apiKey: String?
    /// The stored secret `apiKey` was resolved from, when the profile named one instead of holding a value.
    public var apiKeyRef: SecretRef?
    public var refreshToken: String?
    public var expiresAt: Date?
    public var baseURL: URL?
    public var priority: Int
    public var lastStatus: AuthProfileStatus
    public var lastErrorResetAt: Date?
    public var source: AuthProfileSource

    public init(
        id: String,
        providerID: ProviderID,
        authType: AuthProfileType,
        apiKey: String? = nil,
        apiKeyRef: SecretRef? = nil,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        baseURL: URL? = nil,
        priority: Int = 0,
        lastStatus: AuthProfileStatus = .ok,
        lastErrorResetAt: Date? = nil,
        source: AuthProfileSource = .env
    ) {
        self.id = id
        self.providerID = providerID
        self.authType = authType
        self.apiKey = apiKey
        self.apiKeyRef = apiKeyRef
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.baseURL = baseURL
        self.priority = priority
        self.lastStatus = lastStatus
        self.lastErrorResetAt = lastErrorResetAt
        self.source = source
    }

    public func isAvailable(at now: Date = Date()) -> Bool {
        guard lastStatus == .exhausted || lastStatus == .rateLimited else { return true }
        guard let resetAt = lastErrorResetAt else { return true }
        return now >= resetAt
    }

    public func isAccessTokenExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    public var isDispatchReady: Bool {
        switch authType {
        case .apiKey, .iam, .adc:
            guard let apiKey, !apiKey.isEmpty else { return false }
            return !isAccessTokenExpired()
        case .oauth:
            guard let apiKey, !apiKey.isEmpty else { return false }
            return !isAccessTokenExpired()
        case .local:
            return baseURL != nil
        }
    }

    public var requiresOnboarding: Bool {
        authType == .oauth && refreshToken != nil && !isDispatchReady
    }
}

public enum AuthProfileRotationStrategy: String, Sendable, Codable, Hashable {
    case fillFirst = "fill_first"
    case roundRobin = "round_robin"
    case random
    case leastUsed = "least_used"
}

public struct AuthProfileSelectionContext: Sendable {
    public var providerID: ProviderID
    public var authProfileLabel: String?
    public var now: Date

    public init(providerID: ProviderID, authProfileLabel: String? = nil, now: Date = Date()) {
        self.providerID = providerID
        self.authProfileLabel = authProfileLabel
        self.now = now
    }
}

public struct ResolvedAuthCredential: Sendable, Equatable {
    public var profile: AuthProfile
    public var bearerToken: String

    public init(profile: AuthProfile, bearerToken: String) {
        self.profile = profile
        self.bearerToken = bearerToken
    }

    /// Backward-compatible alias for wire codecs expecting `apiKey`.
    public var apiKey: String { bearerToken }
}
