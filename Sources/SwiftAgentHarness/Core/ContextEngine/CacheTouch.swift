import Foundation

/// A request that read or wrote a conversation's cached prefix: a real model request or a warming refresh.
///
/// Expiry is anchored at ``startedAt`` because generation time counts toward a provider's TTL.
public struct CacheTouch: Sendable, Equatable, Hashable, Codable {
    public enum Kind: String, Sendable, Equatable, Hashable, Codable {
        case request
        case warm
    }

    public var startedAt: Date
    /// The lifetime of the entry the provider reported writing, when known.
    public var ttlSeconds: Double?
    public var kind: Kind

    public init(startedAt: Date, ttlSeconds: Double? = nil, kind: Kind = .request) {
        self.startedAt = startedAt
        self.ttlSeconds = ttlSeconds
        self.kind = kind
    }

    public var expiresAt: Date? {
        ttlSeconds.map { startedAt.addingTimeInterval($0) }
    }

    /// The later of two touches, by start time; a touch never moves the anchor backwards.
    public static func latest(_ lhs: CacheTouch?, _ rhs: CacheTouch?) -> CacheTouch? {
        switch (lhs, rhs) {
        case let (l?, r?): return r.startedAt >= l.startedAt ? r : l
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    /// Builds the touch for a completed request from the binding's lifetimes and the write tier the response reported.
    public static func forRequest(
        startedAt: Date,
        capabilities: ProviderCacheCapabilities,
        reportedWriteTier: ProviderCacheWriteTier?,
        kind: Kind = .request
    ) -> CacheTouch? {
        guard capabilities.ttlEligibility != .none else { return nil }
        let ttl = capabilities.lifetimes?.seconds(forTier: reportedWriteTier).map(Double.init)
        return CacheTouch(startedAt: startedAt, ttlSeconds: ttl, kind: kind)
    }
}
