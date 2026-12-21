import Foundation

/// Operator setting for cache warming. Warming spends money nobody explicitly asked for, so it is set by the
/// operator, not per conversation, and is off unless turned on.
public enum CacheWarmingMode: String, Sendable, Equatable, Hashable, Codable {
    case off
    /// Only while a run is active and the model is not being called (a long build or test run).
    case inRun = "in-run"
    /// In-run, and between runs when the economics allow.
    case idle
}

/// The two windows a refresh can fall in.
public enum CacheWarmWindow: String, Sendable, Equatable, Hashable, Codable {
    case inRun = "in-run"
    case idle
}

public struct CacheWarmingSettings: Sendable, Equatable {
    public var mode: CacheWarmingMode
    /// Expected saving a refresh must clear, in USD.
    public var thresholdUSD: Double
    /// Chance a person comes back before an idle entry expires. One large deployment measured about 15%, and found
    /// per-session estimates did no better than the constant.
    public var idleArrivalProbability: Double
    /// Smallest prompt worth warming, in tokens.
    public var minimumPromptTokens: Int
    /// Fraction of the lifetime at which a refresh is scheduled.
    public var refreshFraction: Double
    /// Least time left before expiry when a refresh is scheduled.
    public var minimumMarginSeconds: Double
    /// Longest lifetime warming applies to; longer, fixed lifetimes gain nothing.
    public var maximumLifetimeSeconds: Double
    /// Oldest a series may get, counted from the real request that started it.
    public var inRunMaximumAgeSeconds: Double
    public var idleMaximumAgeSeconds: Double
    /// Back-off after a failed refresh before the series may try again.
    public var errorBackoffSeconds: Double
    /// Send compaction's summary request shortly before an idle conversation's cache expires and hold the result,
    /// to commit as a compaction if the cache has expired when the person comes back. Spends money; off by default.
    public var precomputeCompactionSummary: Bool

    public init(
        mode: CacheWarmingMode = .off,
        thresholdUSD: Double = 0.02,
        idleArrivalProbability: Double = 0.15,
        minimumPromptTokens: Int = 20_000,
        refreshFraction: Double = 0.9,
        minimumMarginSeconds: Double = 10,
        maximumLifetimeSeconds: Double = 3600,
        inRunMaximumAgeSeconds: Double = 3600,
        idleMaximumAgeSeconds: Double = 1800,
        errorBackoffSeconds: Double = 60,
        precomputeCompactionSummary: Bool = false
    ) {
        self.precomputeCompactionSummary = precomputeCompactionSummary
        self.mode = mode
        self.thresholdUSD = thresholdUSD
        self.idleArrivalProbability = idleArrivalProbability
        self.minimumPromptTokens = minimumPromptTokens
        self.refreshFraction = refreshFraction
        self.minimumMarginSeconds = minimumMarginSeconds
        self.maximumLifetimeSeconds = maximumLifetimeSeconds
        self.inRunMaximumAgeSeconds = inRunMaximumAgeSeconds
        self.idleMaximumAgeSeconds = idleMaximumAgeSeconds
        self.errorBackoffSeconds = errorBackoffSeconds
    }

    public static let off = CacheWarmingSettings()

    func allows(_ window: CacheWarmWindow) -> Bool {
        switch (mode, window) {
        case (.off, _): return false
        case (.inRun, .inRun), (.idle, _): return true
        case (.inRun, .idle): return false
        }
    }

    func maximumAge(for window: CacheWarmWindow) -> Double {
        window == .inRun ? inRunMaximumAgeSeconds : idleMaximumAgeSeconds
    }
}

/// Per-million-token prices a refresh is judged by.
public struct CacheWarmPrices: Sendable, Equatable {
    public var cacheReadPer1M: Double
    public var cacheWritePer1M: Double
    public var outputPer1M: Double

    public init(cacheReadPer1M: Double, cacheWritePer1M: Double, outputPer1M: Double) {
        self.cacheReadPer1M = cacheReadPer1M
        self.cacheWritePer1M = cacheWritePer1M
        self.outputPer1M = outputPer1M
    }

    /// Prices from a catalog entry. A missing write price falls back to the input price, which understates the miss
    /// and so errs toward not warming; a missing read or input price gives no prices, and nothing is warmed.
    public init?(cost: ModelCostBudget?) {
        guard let cost, let input = cost.inputPer1MUSD, let read = cost.cachedInputPer1MUSD else { return nil }
        self.init(cacheReadPer1M: read, cacheWritePer1M: cost.cacheWritePer1MUSD ?? input, outputPer1M: cost.outputPer1MUSD ?? input)
    }
}

enum CacheWarmingEconomics {
    /// What a miss costs over a read: the prompt's cache write less its cache read.
    static func missCostUSD(promptTokens: Int, prices: CacheWarmPrices) -> Double {
        Double(promptTokens) * (prices.cacheWritePer1M - prices.cacheReadPer1M) / 1_000_000
    }

    /// A refresh reads the prompt and generates one token.
    static func warmCostUSD(promptTokens: Int, prices: CacheWarmPrices) -> Double {
        (Double(promptTokens) * prices.cacheReadPer1M + prices.outputPer1M) / 1_000_000
    }

    static func rewriteCostUSD(promptTokens: Int, prices: CacheWarmPrices) -> Double {
        Double(promptTokens) * prices.cacheWritePer1M / 1_000_000
    }

    /// `p × missCost − warmCost ≥ threshold`, with `p` = 1 in-run.
    static func worthWarming(window: CacheWarmWindow, promptTokens: Int, prices: CacheWarmPrices, settings: CacheWarmingSettings) -> Bool {
        let p = window == .inRun ? 1.0 : settings.idleArrivalProbability
        return p * missCostUSD(promptTokens: promptTokens, prices: prices)
            - warmCostUSD(promptTokens: promptTokens, prices: prices) >= settings.thresholdUSD
    }

    /// An idle series keeps its total spend below half of one rewrite, so the worst case (nobody returns) costs at
    /// most half of what a single miss would have.
    static func idleBudgetUSD(promptTokens: Int, prices: CacheWarmPrices) -> Double {
        rewriteCostUSD(promptTokens: promptTokens, prices: prices) / 2
    }
}

enum CacheWarmingSchedule {
    /// About 90% of the lifetime, keeping at least the minimum margin, anchored at the touch's request start.
    static func fireDate(for touch: CacheTouch, settings: CacheWarmingSettings) -> Date? {
        guard let ttl = touch.ttlSeconds, ttl > settings.minimumMarginSeconds else { return nil }
        let offset = min(ttl * settings.refreshFraction, ttl - settings.minimumMarginSeconds)
        return touch.startedAt.addingTimeInterval(max(0, offset))
    }

    /// A timer that fired after using more than half its margin would write at full price, not warm.
    static func isLate(firedAt: Date, scheduled: Date, touch: CacheTouch) -> Bool {
        guard let expiresAt = touch.expiresAt else { return true }
        let margin = expiresAt.timeIntervalSince(scheduled)
        return firedAt.timeIntervalSince(scheduled) > margin / 2
    }
}

/// Why a conversation can't be warmed.
public enum CacheWarmIneligibility: String, Sendable, Equatable {
    case disabled
    case lifetimeUnknown
    case lifetimeNotSliding
    case lifetimeTooLong
    case promptTooSmall
    case nearCompaction
    case notReplayable
    case notInteractive
    case noPrices
    case notWorthIt
}

/// The facts eligibility is judged on, gathered when a real request completes.
struct CacheWarmCandidate: Sendable {
    var conversationID: UUID
    var window: CacheWarmWindow
    var touch: CacheTouch
    var capabilities: ProviderCacheCapabilities
    var replay: ProviderWarmRequestFacts
    var promptTokens: Int
    var compactionThresholdTokens: Int?
    var prices: CacheWarmPrices?
    /// A person started the run, and the conversation isn't an automation, sub-agent or headless session.
    var interactive: Bool
}

enum CacheWarmEligibility {
    static func evaluate(_ candidate: CacheWarmCandidate, settings: CacheWarmingSettings) -> CacheWarmIneligibility? {
        guard settings.allows(candidate.window) else { return .disabled }
        guard let lifetimes = candidate.capabilities.lifetimes, let ttl = candidate.touch.ttlSeconds else { return .lifetimeUnknown }
        guard lifetimes.slidingOnRead else { return .lifetimeNotSliding }
        guard ttl <= settings.maximumLifetimeSeconds else { return .lifetimeTooLong }
        guard candidate.promptTokens >= settings.minimumPromptTokens else { return .promptTooSmall }
        if let threshold = candidate.compactionThresholdTokens, candidate.promptTokens >= threshold { return .nearCompaction }
        guard candidate.capabilities.warmable(candidate.replay) else { return .notReplayable }
        guard candidate.interactive else { return .notInteractive }
        guard let prices = candidate.prices else { return .noPrices }
        guard CacheWarmingEconomics.worthWarming(window: candidate.window, promptTokens: candidate.promptTokens, prices: prices, settings: settings) else {
            return .notWorthIt
        }
        return nil
    }
}

/// Why a warm series ended.
public enum CacheWarmStopReason: String, Sendable, Equatable {
    case realRequest
    case projectionChanged
    case missed
    case error
    case budgetSpent
    case maximumAge
    case late
    case ineligible
    case declinedByExtension
}

enum CacheWarmOutcome {
    /// A refresh missed when it read less than half the prompt or wrote more than it read.
    static func missed(promptTokens: Int, readTokens: Int?, writeTokens: Int?) -> Bool {
        let read = readTokens ?? 0
        let write = writeTokens ?? 0
        return read * 2 < promptTokens || write > read
    }
}
