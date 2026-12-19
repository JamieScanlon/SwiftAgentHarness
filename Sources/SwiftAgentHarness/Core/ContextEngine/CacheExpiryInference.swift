import Foundation

enum CacheExpiryInference: Sendable {
    /// Default idle threshold before inferring the provider prompt cache is dead (2.5 hours).
    static let defaultThresholdSeconds: Double = 9000

    static func isCacheExpired(
        lastModelRequestAt: Date?,
        referenceInstant: Date,
        providerEligibility: ProviderCacheTTLEligibility,
        thresholdSeconds: Double
    ) -> Bool {
        guard providerEligibility != .none else { return false }
        guard let lastModelRequestAt else { return false }
        guard thresholdSeconds > 0 else { return false }
        return referenceInstant.timeIntervalSince(lastModelRequestAt) >= thresholdSeconds
    }

    /// A threshold is margin past the TTL; a reported lifetime longer than the threshold (a long tier) raises it so
    /// a live long-tier entry is never inferred dead.
    static func effectiveThresholdSeconds(_ threshold: Double, reportedTTLSeconds: Double?) -> Double {
        guard let ttl = reportedTTLSeconds, ttl > 0 else { return threshold }
        return max(threshold, ttl + defaultGraceSeconds)
    }

    /// Server-side grace allowed past a reported lifetime before inferring expiry.
    static let defaultGraceSeconds: Double = 300

    static func resolvedThresholdSeconds(
        config: ContextCompactionConfiguration,
        providerEligibility: ProviderCacheTTLEligibility
    ) -> Double? {
        guard providerEligibility != .none else { return nil }
        if let configured = config.cacheExpiryInferenceThresholdSeconds, configured > 0 {
            return configured
        }
        return defaultThresholdSeconds
    }
}
