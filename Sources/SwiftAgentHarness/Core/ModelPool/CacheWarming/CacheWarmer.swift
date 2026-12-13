import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// A request as it was sent, kept so a refresh can repeat it byte for byte.
struct CacheWarmCapturedRequest: Sendable {
    var messages: [Message]
    var config: LLMRequestConfig
    var llm: any LLMProtocol
    var model: Model
    /// What the Engine's "still current" predicate compares against.
    var projectionToken: String = ""
}

/// What decides whether a warmed entry still matches what the next request would send.
enum CacheWarmProjectionToken {
    static func make(_ conversation: ModelConversation) -> String {
        [
            String(conversation.messages.count),
            conversation.messages.last?.id.uuidString ?? "",
            conversation.interactionMode.rawValue,
            conversation.modeProfileID ?? "",
            conversation.model.id.uuidString,
            conversation.extraInstructions ?? "",
        ].joined(separator: "|")
    }
}

/// Reports real requests to the warmer from the conversation's LLM stack.
struct CacheWarmRequestObserver: Sendable {
    var started: @Sendable () async -> Void
    /// The LLM is the stack below the observer, so a refresh doesn't report itself.
    var completed: @Sendable (_ llm: any LLMProtocol, _ messages: [Message], _ config: LLMRequestConfig, _ response: LLMResponse, _ startedAt: Date) async -> Void
}

/// What an extension sees when it may override a refresh decision.
public struct CacheWarmDecisionContext: Sendable {
    public var conversationID: UUID
    public var window: CacheWarmWindow
    public var promptTokens: Int
    public var warmsInSeries: Int
    public var seriesSpendUSD: Double
}

/// A refresh's usage, recorded as its own kind so a cache kept alive only by warming shows as such.
public struct CacheWarmUsage: Sendable, Equatable {
    public var conversationID: UUID
    public var window: CacheWarmWindow
    public var startedAt: Date
    public var readTokens: Int?
    public var writeTokens: Int?
    public var costUSD: Double?
    public static let usageKind = "cache_warm"
}

/// Injected facts the warmer can't know on its own.
struct CacheWarmerEnvironment: Sendable {
    /// The Engine's "still current" predicate: the projection hasn't changed since the warmed request.
    var isStillCurrent: @Sendable (UUID, CacheWarmCapturedRequest) async -> Bool
    /// Records a warm's touch so expiry inference counts it.
    var recordTouch: @Sendable (UUID, CacheTouch) async -> Void
    /// Records a warm's usage against the conversation.
    var recordUsage: @Sendable (CacheWarmUsage) async -> Void
    var now: @Sendable () -> Date
    var sleep: @Sendable (Double) async throws -> Void

    static let inert = CacheWarmerEnvironment(
        isStillCurrent: { _, _ in false },
        recordTouch: { _, _ in },
        recordUsage: { _ in },
        now: { Date() },
        sleep: { seconds in try await Task.sleep(for: .seconds(seconds)) }
    )
}

/// Model Pool owner of cache warming: one series of refreshes per conversation's cached entry.
///
/// A real request ends any running series and, when the conversation is eligible, starts a new one anchored at that
/// request's start. Each refresh repeats the request as it was sent with the output capped at one token, records a
/// `.warm` touch and its own usage, and never touches the transcript or continuation state.
actor CacheWarmer {
    private struct Series {
        var request: CacheWarmCapturedRequest
        var candidate: CacheWarmCandidate
        var startedAt: Date
        var touch: CacheTouch
        var warms = 0
        var spendUSD: Double = 0
        var task: Task<Void, Never>?
    }

    private(set) var settings: CacheWarmingSettings
    private var environment: CacheWarmerEnvironment
    private var decisionOverride: (@Sendable (CacheWarmDecisionContext) async -> Bool?)?
    private let logger: Logger?
    private var series: [UUID: Series] = [:]
    private var lastStop: [UUID: CacheWarmStopReason] = [:]
    private var backoffUntil: [UUID: Date] = [:]
    private var generation: [UUID: Int] = [:]

    init(
        settings: CacheWarmingSettings = .off,
        environment: CacheWarmerEnvironment = .inert,
        decisionOverride: (@Sendable (CacheWarmDecisionContext) async -> Bool?)? = nil,
        logger: Logger? = nil
    ) {
        self.settings = settings
        self.environment = environment
        self.decisionOverride = decisionOverride
        self.logger = logger
    }

    func configure(
        settings: CacheWarmingSettings,
        decisionOverride: (@Sendable (CacheWarmDecisionContext) async -> Bool?)? = nil
    ) {
        self.settings = settings
        self.decisionOverride = decisionOverride
        if settings.mode == .off {
            for id in Array(series.keys) { stop(id, reason: .ineligible) }
        }
    }

    func install(environment: CacheWarmerEnvironment) {
        self.environment = environment
    }

    /// A real request started: abort any refresh and end the series; the completed request will re-anchor it.
    func noteRealRequestStarted(conversationID: UUID) {
        stop(conversationID, reason: .realRequest)
    }

    /// A real request completed. Starts a new series when the conversation is eligible.
    func noteRealRequestCompleted(
        conversationID: UUID,
        request: CacheWarmCapturedRequest,
        touch: CacheTouch,
        capabilities: ProviderCacheCapabilities,
        promptTokens: Int,
        compactionThresholdTokens: Int?,
        interactive: Bool,
        window: CacheWarmWindow
    ) async {
        stop(conversationID, reason: .realRequest)
        guard settings.mode != .off else { return }
        if let until = backoffUntil[conversationID], environment.now() < until { return }
        let candidate = CacheWarmCandidate(
            conversationID: conversationID,
            window: window,
            touch: touch,
            capabilities: capabilities,
            replay: Self.replayFacts(config: request.config, writeTier: nil),
            promptTokens: promptTokens,
            compactionThresholdTokens: compactionThresholdTokens,
            prices: CacheWarmPrices(cost: request.model.cost),
            interactive: interactive
        )
        if let reason = CacheWarmEligibility.evaluate(candidate, settings: settings) {
            logger?.debug("[CacheWarmer] not warming conversation=\(conversationID) reason=\(reason.rawValue)")
            return
        }
        var next = Series(request: request, candidate: candidate, startedAt: touch.startedAt, touch: touch)
        let token = (generation[conversationID] ?? 0) + 1
        generation[conversationID] = token
        next.task = Task { [weak self] in await self?.run(conversationID: conversationID, token: token) }
        series[conversationID] = next
    }

    func isWarming(conversationID: UUID) -> Bool { series[conversationID] != nil }
    func lastStopReason(conversationID: UUID) -> CacheWarmStopReason? { lastStop[conversationID] }
    func warmCount(conversationID: UUID) -> Int { series[conversationID]?.warms ?? 0 }

    private func run(conversationID: UUID, token: Int) async {
        while !Task.isCancelled {
            guard generation[conversationID] == token, let current = series[conversationID] else { return }
            guard let fireAt = CacheWarmingSchedule.fireDate(for: current.touch, settings: settings) else {
                stop(conversationID, reason: .ineligible, token: token)
                return
            }
            let delay = fireAt.timeIntervalSince(environment.now())
            if delay > 0 {
                do { try await environment.sleep(delay) } catch { return }
            }
            guard generation[conversationID] == token, let current = series[conversationID], !Task.isCancelled else { return }
            if let reason = await stopBeforeRefresh(current, scheduled: fireAt) {
                stop(conversationID, reason: reason, token: token)
                return
            }
            guard await refresh(conversationID: conversationID, token: token) else { return }
        }
    }

    private func stopBeforeRefresh(_ current: Series, scheduled: Date) async -> CacheWarmStopReason? {
        let now = environment.now()
        if CacheWarmingSchedule.isLate(firedAt: now, scheduled: scheduled, touch: current.touch) { return .late }
        if now.timeIntervalSince(current.startedAt) > settings.maximumAge(for: current.candidate.window) { return .maximumAge }
        if current.candidate.window == .idle, let prices = current.candidate.prices {
            let next = CacheWarmingEconomics.warmCostUSD(promptTokens: current.candidate.promptTokens, prices: prices)
            let budget = CacheWarmingEconomics.idleBudgetUSD(promptTokens: current.candidate.promptTokens, prices: prices)
            if current.spendUSD + next > budget { return .budgetSpent }
        }
        if !(await environment.isStillCurrent(current.candidate.conversationID, current.request)) { return .projectionChanged }
        if let decisionOverride {
            let context = CacheWarmDecisionContext(
                conversationID: current.candidate.conversationID,
                window: current.candidate.window,
                promptTokens: current.candidate.promptTokens,
                warmsInSeries: current.warms,
                seriesSpendUSD: current.spendUSD
            )
            if await decisionOverride(context) == false { return .declinedByExtension }
        }
        return nil
    }

    /// Sends one refresh. Returns false when the series ended.
    private func refresh(conversationID: UUID, token: Int) async -> Bool {
        guard let current = series[conversationID] else { return false }
        let startedAt = environment.now()
        let config = Self.capped(current.request.config)
        let response: LLMResponse
        do {
            response = try await ModelInvocationTaskContext.$isCacheWarm.withValue(true) {
                try await current.request.llm.send(current.request.messages, config: config)
            }
        } catch {
            guard generation[conversationID] == token else { return false }
            backoffUntil[conversationID] = environment.now().addingTimeInterval(settings.errorBackoffSeconds)
            logger?.warning("[CacheWarmer] refresh failed conversation=\(conversationID): \(error)")
            stop(conversationID, reason: .error, token: token)
            return false
        }
        guard generation[conversationID] == token, var updated = series[conversationID] else { return false }
        let read = CanonicalUsageExtraction.cacheReadTokens(from: response.metadata)
        let write = CanonicalUsageExtraction.cacheWriteTokens(from: response.metadata)
        let cost = current.candidate.prices.map { prices in
            (Double(read ?? 0) * prices.cacheReadPer1M + Double(write ?? 0) * prices.cacheWritePer1M
                + Double(response.metadata?.completionTokens ?? 1) * prices.outputPer1M) / 1_000_000
        }
        updated.warms += 1
        updated.spendUSD += cost ?? 0
        let ttl = current.candidate.capabilities.lifetimes?
            .seconds(forTier: CanonicalUsageExtraction.cacheWriteTier(from: response.metadata) ?? Self.tier(of: current.touch, capabilities: current.candidate.capabilities))
            .map(Double.init) ?? current.touch.ttlSeconds
        let touch = CacheTouch(startedAt: startedAt, ttlSeconds: ttl, kind: .warm)
        updated.touch = touch
        series[conversationID] = updated
        await environment.recordTouch(conversationID, touch)
        await environment.recordUsage(CacheWarmUsage(
            conversationID: conversationID,
            window: current.candidate.window,
            startedAt: startedAt,
            readTokens: read,
            writeTokens: write,
            costUSD: cost
        ))
        if CacheWarmOutcome.missed(promptTokens: current.candidate.promptTokens, readTokens: read, writeTokens: write) {
            stop(conversationID, reason: .missed, token: token)
            return false
        }
        return generation[conversationID] == token
    }

    private func stop(_ conversationID: UUID, reason: CacheWarmStopReason, token: Int? = nil) {
        if let token, generation[conversationID] != token { return }
        guard let ending = series.removeValue(forKey: conversationID) else { return }
        generation[conversationID] = (generation[conversationID] ?? 0) + 1
        lastStop[conversationID] = reason
        if token == nil { ending.task?.cancel() }
        logger?.debug("[CacheWarmer] series ended conversation=\(conversationID) reason=\(reason.rawValue) warms=\(ending.warms)")
    }

    /// A completed request that asked for tools leaves the run going: the gap until the next call is in-run.
    static func window(after response: LLMResponse) -> CacheWarmWindow {
        response.toolCalls.isEmpty ? .idle : .inRun
    }

    /// Prompt size, whichever way the provider splits cached tokens out of its input count.
    static func promptTokens(from metadata: LLMMetadata?) -> Int {
        let cached = (CanonicalUsageExtraction.cacheReadTokens(from: metadata) ?? 0) + (CanonicalUsageExtraction.cacheWriteTokens(from: metadata) ?? 0)
        return max(metadata?.promptTokens ?? 0, cached)
    }

    private static func tier(of touch: CacheTouch, capabilities: ProviderCacheCapabilities) -> ProviderCacheWriteTier? {
        guard let ttl = touch.ttlSeconds, let long = capabilities.lifetimes?.long, capabilities.lifetimes?.short != long else { return nil }
        return Int(ttl) == long ? .long : .short
    }

    /// The request as it was sent with its output capped at one token.
    static func capped(_ config: LLMRequestConfig) -> LLMRequestConfig {
        LLMRequestConfig(
            maxTokens: 1,
            temperature: config.temperature,
            topP: config.topP,
            stream: false,
            availableTools: config.availableTools,
            toolParameterSchemasByName: config.toolParameterSchemasByName,
            toolSchemaStrictByName: config.toolSchemaStrictByName,
            additionalParameters: config.additionalParameters,
            toolInvocationPolicy: config.toolInvocationPolicy,
            responseFormat: config.responseFormat,
            parallelToolCalls: config.parallelToolCalls,
            reasoningEffort: config.reasoningEffort
        )
    }

    /// Whether a one-token replay keeps the request's cache key.
    static func replayFacts(config: LLMRequestConfig, writeTier: ProviderCacheWriteTier?) -> ProviderWarmRequestFacts {
        let forced: Bool = {
            switch config.toolInvocationPolicy {
            case .required, .specific: return true
            default: return false
            }
        }()
        var thinking = false
        var autoTier = false
        if case .object(let root)? = config.additionalParameters {
            if let raw = root["thinkingConfig"] {
                if case .string(let value) = raw { thinking = value != "disabled" && value != "off" } else { thinking = true }
            }
            for key in ["serviceTier", "service_tier"] {
                if case .string(let value)? = root[key], value == "auto" { autoTier = true }
            }
        }
        return ProviderWarmRequestFacts(
            writeTier: writeTier,
            thinkingBudgetDerivedFromOutputLimit: thinking,
            forcedToolChoice: forced,
            structuredOutput: config.responseFormat != nil,
            autoServiceTier: autoTier
        )
    }
}
