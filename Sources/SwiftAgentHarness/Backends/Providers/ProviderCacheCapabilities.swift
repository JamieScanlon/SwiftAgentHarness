import CryptoKit
import EasyJSON
import Foundation
import SwiftAgentKit
import OpenAI

/// How long a provider keeps a cache entry, in seconds, and whether a read restarts the clock.
public struct ProviderCacheLifetimes: Sendable, Equatable, Hashable, Codable {
    public var short: Int?
    public var long: Int?
    public var slidingOnRead: Bool

    public init(short: Int? = nil, long: Int? = nil, slidingOnRead: Bool = true) {
        self.short = short
        self.long = long
        self.slidingOnRead = slidingOnRead
    }

    /// The lifetime for a write tier the provider reported, falling back to the short tier.
    public func seconds(forTier tier: ProviderCacheWriteTier?) -> Int? {
        switch tier {
        case .long?: return long ?? short
        case .short?, nil: return short ?? long
        }
    }
}

/// The cache-write tier a response's usage reported.
public enum ProviderCacheWriteTier: String, Sendable, Equatable, Hashable, Codable {
    case short
    case long
}

/// How a binding sends a mid-series prompt change: a native later system message, a note in the conversation, or a
/// collapse into the leading prompt (cache-breaking, batched to the next rebuild point).
public enum ProviderPromptUpdateEncoding: String, Sendable, Equatable, Hashable, Codable {
    case native
    case note
    case collapse
}

/// How a binding sends a mid-series tool change.
public enum ProviderToolUpdateEncoding: String, Sendable, Equatable, Hashable, Codable {
    /// Later tools defined by value in the message where they become available.
    case inline
    /// Later definitions appended as input items; removals announced as text.
    case additional
    /// Search-loaded deferral: one tool-state rewrite per removal or redeclaration.
    case search
    /// The full tool set for the whole series; calls are refused, not tools removed.
    case pin
}

/// How a binding sends a mid-series effort change.
public enum ProviderEffortUpdateEncoding: String, Sendable, Equatable, Hashable, Codable {
    case marker
    case configItem = "config-item"
    case breaksCache = "break"
}

public struct ProviderInHistoryUpdates: Sendable, Equatable, Hashable, Codable {
    public var prompt: ProviderPromptUpdateEncoding
    public var tools: ProviderToolUpdateEncoding
    public var effort: ProviderEffortUpdateEncoding

    public init(prompt: ProviderPromptUpdateEncoding = .note, tools: ProviderToolUpdateEncoding = .pin, effort: ProviderEffortUpdateEncoding = .breaksCache) {
        self.prompt = prompt
        self.tools = tools
        self.effort = effort
    }

    /// What a model is assumed to support until measured cache reads on its endpoint show the change kept the prefix.
    public static let conservative = ProviderInHistoryUpdates()
}

/// Where the provider session identity goes on the wire: a body field such as OpenAI's `prompt_cache_key`, or a
/// routing header.
public struct ProviderSessionAffinity: Sendable, Equatable, Hashable, Codable {
    public enum Kind: String, Sendable, Equatable, Hashable, Codable {
        case cacheKey = "cache-key"
        case header
    }

    public var kind: Kind
    public var name: String
    public var maxLength: Int?

    public init(kind: Kind, name: String, maxLength: Int? = nil) {
        self.kind = kind
        self.name = name
        self.maxLength = maxLength
    }

    public static let openAIPromptCacheKey = ProviderSessionAffinity(kind: .cacheKey, name: "prompt_cache_key", maxLength: 64)
}

/// Server-side conversation state a binding can continue instead of re-sending the whole request.
public enum ProviderContinuationKind: String, Sendable, Equatable, Hashable, Codable {
    case thread
    case responseChain = "response-chain"
    case socket
}

/// What the runtime asks a binding about caching, in one place.
public struct ProviderCacheCapabilities: Sendable, Equatable {
    public var ttlEligibility: ProviderCacheTTLEligibility
    public var lifetimes: ProviderCacheLifetimes?
    public var inHistoryUpdates: ProviderInHistoryUpdates
    public var sessionAffinity: ProviderSessionAffinity?
    public var continuation: ProviderContinuationKind?
    /// Whether changing `tool_choice` invalidates the cached messages. Assumed so until measured.
    public var toolChoiceInCacheKey: Bool

    public init(
        ttlEligibility: ProviderCacheTTLEligibility,
        lifetimes: ProviderCacheLifetimes? = nil,
        inHistoryUpdates: ProviderInHistoryUpdates = .conservative,
        sessionAffinity: ProviderSessionAffinity? = nil,
        continuation: ProviderContinuationKind? = nil,
        toolChoiceInCacheKey: Bool = true
    ) {
        self.ttlEligibility = ttlEligibility
        self.lifetimes = lifetimes
        self.inHistoryUpdates = inHistoryUpdates
        self.sessionAffinity = sessionAffinity
        self.continuation = continuation
        self.toolChoiceInCacheKey = toolChoiceInCacheKey
    }

    public static let none = ProviderCacheCapabilities(ttlEligibility: .none)

    /// Defaults from the TTL eligibility, overridden by whatever the model's compat settings record.
    public static func resolve(eligibility: ProviderCacheTTLEligibility, compat: ProviderModelCompat?) -> ProviderCacheCapabilities {
        let defaultLifetimes: ProviderCacheLifetimes? = switch eligibility {
        case .none: nil
        case .short: ProviderCacheLifetimes(short: 300, slidingOnRead: true)
        case .long: ProviderCacheLifetimes(short: 300, long: 3600, slidingOnRead: true)
        }
        return ProviderCacheCapabilities(
            ttlEligibility: eligibility,
            lifetimes: eligibility == .none ? nil : (compat?.cacheLifetimes ?? defaultLifetimes),
            inHistoryUpdates: compat?.inHistoryUpdates ?? .conservative,
            sessionAffinity: eligibility == .none ? nil : compat?.sessionAffinity,
            continuation: compat?.continuation,
            toolChoiceInCacheKey: compat?.toolChoiceInCacheKey ?? true
        )
    }

    /// Whether a request can be replayed at a one-token output cap without changing its cache key.
    public func warmable(_ request: ProviderWarmRequestFacts) -> Bool {
        guard let lifetimes, lifetimes.slidingOnRead else { return false }
        guard let ttl = lifetimes.seconds(forTier: request.writeTier), ttl <= 3600 else { return false }
        return !request.thinkingBudgetDerivedFromOutputLimit
            && !request.forcedToolChoice
            && !request.structuredOutput
            && !request.autoServiceTier
    }
}

/// The facts about a sent request that decide whether a one-token replay keeps its cache key.
public struct ProviderWarmRequestFacts: Sendable, Equatable {
    public var writeTier: ProviderCacheWriteTier?
    public var thinkingBudgetDerivedFromOutputLimit: Bool
    public var forcedToolChoice: Bool
    public var structuredOutput: Bool
    public var autoServiceTier: Bool

    public init(
        writeTier: ProviderCacheWriteTier? = nil,
        thinkingBudgetDerivedFromOutputLimit: Bool = false,
        forcedToolChoice: Bool = false,
        structuredOutput: Bool = false,
        autoServiceTier: Bool = false
    ) {
        self.writeTier = writeTier
        self.thinkingBudgetDerivedFromOutputLimit = thinkingBudgetDerivedFromOutputLimit
        self.forcedToolChoice = forcedToolChoice
        self.structuredOutput = structuredOutput
        self.autoServiceTier = autoServiceTier
    }
}

/// The provider session identity in its wire form, carried to the adapter in the request's additional parameters.
public struct ProviderSessionAffinityWire: Sendable, Equatable {
    public var kind: ProviderSessionAffinity.Kind
    public var name: String
    public var value: String

    static let parameterKey = "providerSessionAffinity"
    static let sessionIDKey = "providerSessionID"

    /// The wire form, or nil when caching is off or the binding takes no affinity.
    public static func make(sessionID: UUID, affinity: ProviderSessionAffinity?, cachingEnabled: Bool) -> ProviderSessionAffinityWire? {
        guard cachingEnabled, let affinity else { return nil }
        return ProviderSessionAffinityWire(kind: affinity.kind, name: affinity.name, value: clamp(sessionID.uuidString.lowercased(), maxLength: affinity.maxLength))
    }

    /// The identity as is when it fits, otherwise a hex digest of it cut to the limit.
    static func clamp(_ value: String, maxLength: Int?) -> String {
        guard let maxLength, maxLength > 0, value.count > maxLength else { return value }
        let digest = SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        return String(digest.prefix(maxLength))
    }

    var json: JSON {
        .object(["kind": .string(kind.rawValue), "name": .string(name), "value": .string(value)])
    }

    static func extract(from additionalParameters: JSON?) -> ProviderSessionAffinityWire? {
        guard case .object(let root)? = additionalParameters,
              case .object(let fields)? = root[parameterKey],
              case .string(let rawKind)? = fields["kind"], let kind = ProviderSessionAffinity.Kind(rawValue: rawKind),
              case .string(let name)? = fields["name"], !name.isEmpty,
              case .string(let value)? = fields["value"], !value.isEmpty
        else { return nil }
        return ProviderSessionAffinityWire(kind: kind, name: name, value: value)
    }

    static func sessionID(from additionalParameters: JSON?) -> UUID? {
        guard case .object(let root)? = additionalParameters, case .string(let raw)? = root[sessionIDKey] else { return nil }
        return UUID(uuidString: raw)
    }

    /// The request with the affinity applied: a header, or a top-level field merged into the JSON body.
    func applied(to request: URLRequest) -> URLRequest {
        var request = request
        switch kind {
        case .header:
            request.setValue(value, forHTTPHeaderField: name)
        case .cacheKey:
            // JSONValue keeps the body's nulls, which EasyJSON can't represent.
            guard let body = request.httpBody,
                  case .object(var object) = try? JSONDecoder().decode(JSONValue.self, from: body),
                  object[name] == nil
            else { return request }
            object[name] = .string(value)
            if let encoded = try? JSONEncoder().encode(JSONValue.object(object)) {
                request.httpBody = encoded
            }
        }
        return request
    }
}

/// Applies the provider session affinity of the request being built. The OpenAI client calls middleware
/// synchronously while it builds each request, inside the task that set ``current``.
struct ProviderSessionAffinityMiddleware: OpenAIMiddleware {
    @TaskLocal static var current: ProviderSessionAffinityWire?

    func intercept(request: URLRequest) -> URLRequest {
        Self.current?.applied(to: request) ?? request
    }
}
