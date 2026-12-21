import CryptoKit
import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// The part of a request whose change explains a cache write where a read was predicted.
public enum CacheRegressionComponent: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case systemPrompt
    case tools
    case settings
    case historyRewrite
    /// Nothing the harness sends changed: eviction, routing or a provider-side change.
    case unattributed
}

/// Hashes of what a provider keys its cache on, plus the debug facts a regression warning carries.
public struct CacheRequestFingerprint: Sendable, Equatable {
    public var systemHash: String
    public var toolsHash: String
    public var settingsHash: String
    /// One hash per non-system message, in order, so a rewrite shows as a broken prefix.
    public var messageHashes: [String]
    /// A hash of the first few KiB of the request, to tell two requests apart when debugging.
    public var requestHeadHash: String
    public var keySent: Bool
    public var keyHash: String?
    public var continuationUsed: Bool
    public var modelHash: String
    public var routeHash: String

    static let requestHeadBytes = 4096

    public static func make(messages: [Message], config: LLMRequestConfig, binding: ProviderBinding) -> CacheRequestFingerprint {
        let system = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n")
        let tools = config.availableTools
            .map { "\($0.name)\u{1F}\($0.description)\u{1F}\(canonical(config.toolParameterSchemasByName[$0.name]))" }
            .joined(separator: "\u{1E}")
        let messageHashes = messages.filter { $0.role != .system }.map { message in
            hash([
                message.role.rawValue,
                message.content,
                message.toolCallId ?? "",
                message.toolCalls.map { "\($0.id ?? "")\u{1F}\($0.name)\u{1F}\(canonical($0.arguments))" }.joined(separator: "\u{1E}"),
                message.images.map(\.name).joined(separator: ","),
            ].joined(separator: "\u{1D}"))
        }
        let head = String(([system, tools] + messages.filter { $0.role != .system }.map(\.content)).joined(separator: "\n").utf8.prefix(requestHeadBytes)) ?? ""
        let affinity = ProviderSessionAffinityWire.extract(from: config.additionalParameters)
        return CacheRequestFingerprint(
            systemHash: hash(system),
            toolsHash: hash(tools),
            settingsHash: hash(settingsDescription(config)),
            messageHashes: messageHashes,
            requestHeadHash: hash(head),
            keySent: affinity != nil,
            keyHash: affinity.map { hash($0.value) },
            continuationUsed: continuationUsed(in: config.additionalParameters),
            modelHash: hash(binding.endpointModelId),
            routeHash: hash("\(binding.providerId)|\(binding.serverURL.absoluteString)")
        )
    }

    /// Settings a provider keys its cache on: sampling, effort, thinking, tool choice and output format.
    private static func settingsDescription(_ config: LLMRequestConfig) -> String {
        var parts = [
            "t=\(config.temperature.map { String($0) } ?? "")",
            "p=\(config.topP.map { String($0) } ?? "")",
            "effort=\(config.reasoningEffort.map { String(describing: $0) } ?? "")",
            "choice=\(String(describing: config.toolInvocationPolicy))",
            "parallel=\(config.parallelToolCalls.map { String($0) } ?? "")",
            "format=\(config.responseFormat.map { String(describing: $0) } ?? "")",
        ]
        if case .object(let root)? = config.additionalParameters {
            for key in ["thinkingConfig", "reasoningEffort", "reasoning_effort", "serviceTier", "service_tier"] {
                if let value = root[key] { parts.append("\(key)=\(canonical(value))") }
            }
        }
        return parts.joined(separator: "|")
    }

    static let continuationParameterKey = "providerContinuationUsed"

    private static func continuationUsed(in parameters: JSON?) -> Bool {
        guard case .object(let root)? = parameters, case .boolean(let used)? = root[continuationParameterKey] else { return false }
        return used
    }

    private static func canonical(_ json: JSON?) -> String {
        guard let json else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(json)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Components that differ from the previous request in the same session.
    func changedComponents(since previous: CacheRequestFingerprint) -> [CacheRegressionComponent] {
        var changed: [CacheRegressionComponent] = []
        if systemHash != previous.systemHash { changed.append(.systemPrompt) }
        if toolsHash != previous.toolsHash { changed.append(.tools) }
        if settingsHash != previous.settingsHash { changed.append(.settings) }
        let extendsPrevious = messageHashes.count >= previous.messageHashes.count
            && Array(messageHashes.prefix(previous.messageHashes.count)) == previous.messageHashes
        if !extendsPrevious { changed.append(.historyRewrite) }
        return changed
    }
}

/// A cache regression reported once for its session and component.
public struct CacheRegressionWarning: Sendable, Equatable {
    public var sessionKey: String
    public var component: CacheRegressionComponent
    public var fingerprint: CacheRequestFingerprint
}

/// Watches each provider session's requests for cache writes where the stability contract predicted reads.
///
/// Keyed by the provider session identity the request carries, so it needs no conversation plumbing. Warns once per
/// session and component; tracks whether the last request sent a cache key and how often continuation fell back.
public actor CacheStabilityMonitor {
    public static let shared = CacheStabilityMonitor()

    private struct SessionState {
        var last: CacheRequestFingerprint?
        var warned: Set<CacheRegressionComponent> = []
        var warnings: [CacheRegressionWarning] = []
        var continuationFallbacks = 0
        var continuationFallbackReasons: [String: Int] = [:]
    }

    private var sessions: [String: SessionState] = [:]
    private let maxSessions: Int
    private var order: [String] = []
    private let logger: Logger?

    public init(maxSessions: Int = 512, logger: Logger? = nil) {
        self.maxSessions = max(1, maxSessions)
        self.logger = logger
    }

    /// Records a completed request; returns warnings raised for the first time by this one.
    @discardableResult
    public func record(
        sessionKey: String,
        fingerprint: CacheRequestFingerprint,
        unexpectedWrite: Bool
    ) -> [CacheRegressionWarning] {
        var state = sessions[sessionKey] ?? SessionState()
        touch(sessionKey)
        defer {
            state.last = fingerprint
            sessions[sessionKey] = state
        }
        guard unexpectedWrite else { return [] }
        let components: [CacheRegressionComponent] = {
            guard let previous = state.last else { return [.unattributed] }
            let changed = fingerprint.changedComponents(since: previous)
            return changed.isEmpty ? [.unattributed] : changed
        }()
        var raised: [CacheRegressionWarning] = []
        for component in components where !state.warned.contains(component) {
            state.warned.insert(component)
            let warning = CacheRegressionWarning(sessionKey: sessionKey, component: component, fingerprint: fingerprint)
            state.warnings.append(warning)
            raised.append(warning)
            logger?.warning(
                "[CacheStability] unexpected cache write component=\(component.rawValue) keySent=\(fingerprint.keySent) keyHash=\(fingerprint.keyHash ?? "nil") continuation=\(fingerprint.continuationUsed) head=\(fingerprint.requestHeadHash) model=\(fingerprint.modelHash) route=\(fingerprint.routeHash)"
            )
        }
        return raised
    }

    public func recordContinuationFallback(sessionKey: String, reason: String) {
        var state = sessions[sessionKey] ?? SessionState()
        touch(sessionKey)
        state.continuationFallbacks += 1
        state.continuationFallbackReasons[reason, default: 0] += 1
        sessions[sessionKey] = state
    }

    /// Whether the session's last request carried the cache key or affinity header; nil before any request.
    public func keySent(sessionKey: String) -> Bool? {
        sessions[sessionKey]?.last?.keySent
    }

    public func warnings(sessionKey: String) -> [CacheRegressionWarning] {
        sessions[sessionKey]?.warnings ?? []
    }

    public func continuationFallbacks(sessionKey: String) -> (total: Int, byReason: [String: Int]) {
        guard let state = sessions[sessionKey] else { return (0, [:]) }
        return (state.continuationFallbacks, state.continuationFallbackReasons)
    }

    private func touch(_ sessionKey: String) {
        if let index = order.firstIndex(of: sessionKey) { order.remove(at: index) }
        order.append(sessionKey)
        while order.count > maxSessions {
            sessions.removeValue(forKey: order.removeFirst())
        }
    }

    /// The key a request is tracked under: its provider session identity. Requests without one (internal calls
    /// outside a conversation) are not tracked, since unrelated requests would read as history rewrites.
    static func sessionKey(config: LLMRequestConfig) -> String? {
        ProviderSessionAffinityWire.sessionID(from: config.additionalParameters)?.uuidString
    }
}
