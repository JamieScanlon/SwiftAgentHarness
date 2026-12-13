import CryptoKit
import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// What a binding remembers after a clean reply, to continue the thread on the next request.
struct ContinuationState: Sendable, Equatable {
    var replyID: String
    /// Messages in the full request plus the converted reply.
    var messageCount: Int
    var prefixHash: String
}

/// Per-session continuation state, scoped by credential, consumed at most once, bounded, in memory.
actor ContinuationStateStore {
    static let shared = ContinuationStateStore()

    private var states: [String: ContinuationState] = [:]
    private var order: [String] = []
    private var disabled: Set<String> = []
    private let capacity: Int

    init(capacity: Int = 256) {
        self.capacity = capacity
    }

    static func key(sessionID: UUID, credentialKey: String?) -> String {
        "\(sessionID.uuidString)|\(credentialKey ?? "-")"
    }

    /// Takes the recorded state, so a concurrent request can't fork the thread.
    func take(_ key: String) -> ContinuationState? {
        guard let state = states.removeValue(forKey: key) else { return nil }
        order.removeAll { $0 == key }
        return state
    }

    func record(_ state: ContinuationState, for key: String) {
        guard !disabled.contains(key) else { return }
        if states[key] == nil { order.append(key) }
        states[key] = state
        while order.count > capacity {
            states[order.removeFirst()] = nil
        }
    }

    /// The endpoint can't use threads: continuation stays off for the session.
    func disable(_ key: String) {
        disabled.insert(key)
        states[key] = nil
        order.removeAll { $0 == key }
    }

    func isDisabled(_ key: String) -> Bool { disabled.contains(key) }

    /// Frees every credential's state for a session when its conversation ends or is archived.
    func release(sessionID: UUID) {
        let prefix = sessionID.uuidString + "|"
        for key in states.keys where key.hasPrefix(prefix) { states[key] = nil }
        order.removeAll { $0.hasPrefix(prefix) }
        disabled = disabled.filter { !$0.hasPrefix(prefix) }
    }

    func stateCount() -> Int { states.count }
}

enum ContinuationPlan: Equatable {
    case full
    /// Send only the tail after the recorded reply, naming it.
    case continuing(previousReplyID: String, tailStart: Int)
}

enum ContinuationPlanner {
    /// Additional parameters that move without changing meaning (breakpoints move every request) or that the
    /// continuation never omits.
    static let unhashedParameterPrefixes = ["promptCache", "cacheBreakpoint", "anthropicCache", "providerContinuation", ProviderSessionAffinityWire.sessionIDKey]

    /// Hashes everything a continuation omits or the server pins, plus the first `count` messages.
    static func prefixHash(endpoint: URL, model: String, config: LLMRequestConfig, messages: ArraySlice<Message>) -> String {
        var hasher = SHA256()
        func feed(_ string: String) { hasher.update(data: Data(string.utf8)); hasher.update(data: Data([0])) }
        feed(endpoint.absoluteString)
        feed(model)
        let tools = config.availableTools.map { ToolSeriesPinStore.fingerprint($0) }.joined(separator: "\u{1}")
        feed(tools)
        feed(String(describing: config.toolInvocationPolicy))
        feed(String(describing: config.responseFormat))
        feed(config.reasoningEffort.map { String(describing: $0) } ?? "")
        feed(config.maxTokens.map(String.init) ?? "")
        if case .object(let root)? = config.additionalParameters {
            for key in root.keys.sorted() where !unhashedParameterPrefixes.contains(where: { key.hasPrefix($0) }) {
                feed(key)
                feed((try? JSONEncoder.sortedKeys.encode(root[key])).map { String(decoding: $0, as: UTF8.self) } ?? "")
            }
        }
        for message in messages {
            feed(message.role.rawValue)
            feed(message.content)
            feed(message.toolCallId ?? "")
            feed(message.toolCalls.map { "\($0.id ?? "")|\($0.name)|\(ToolCallArgumentFingerprint.make($0.arguments))" }.joined(separator: "\u{1}"))
            feed(message.images.map(\.name).joined(separator: "\u{1}"))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func plan(messages: [Message], hashOfRecordedPrefix: (Int) -> String, state: ContinuationState?) -> ContinuationPlan {
        guard let state, messages.count > state.messageCount, hashOfRecordedPrefix(state.messageCount) == state.prefixHash else {
            return .full
        }
        return .continuing(previousReplyID: state.replyID, tailStart: state.messageCount)
    }
}

enum ToolCallArgumentFingerprint {
    static func make(_ arguments: JSON) -> String {
        (try? JSONEncoder.sortedKeys.encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

/// Why a thread couldn't be continued.
enum ContinuationFailure: Error, Equatable {
    /// Expired, already continued, a continuation in flight, or a fingerprint mismatch: resend in full.
    case threadUnavailable(String)
    /// The endpoint can't use threads at all: resend in full and turn continuation off for the session.
    case unsupported(String)
}

/// An adapter that can send only the tail of a request against a stored reply.
protocol ContinuationEncodingAdapter: LLMProtocol {
    func sendContinuing(_ tail: [Message], previousReplyID: String, config: LLMRequestConfig) async throws -> LLMResponse
    /// The stored reply's id, or nil when the server didn't store it (a server-side fallback model, say).
    func continuationReplyID(of response: LLMResponse) -> String?
}

/// Continuation as an encoding decision inside the binding: the harness still builds the full request every time.
struct ContinuationEncodingLLM: LLMProtocol, AdapterAuthProbing {
    let base: any LLMProtocol
    let endpoint: URL
    let model: String
    let credentialKey: String?
    let store: ContinuationStateStore
    let monitor: CacheStabilityMonitor
    let logger: Logger?

    var currentState: LLMRuntimeState { base.currentState }
    var stateUpdates: AsyncStream<LLMRuntimeState> { base.stateUpdates }
    func getModelName() -> String { base.getModelName() }
    func getCapabilities() -> [LLMCapability] { base.getCapabilities() }
    func getRequestFeatures() -> ModelRequestFeatures { base.getRequestFeatures() }

    func validateAuth() async -> Bool {
        guard let probe = base as? any AdapterAuthProbing else { return true }
        return await probe.validateAuth()
    }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        guard let adapter = base as? any ContinuationEncodingAdapter,
              !ModelInvocationTaskContext.isCacheWarm,
              !ModelInvocationTaskContext.isCacheSharedSideRequest,
              let sessionID = ProviderSessionAffinityWire.sessionID(from: config.additionalParameters) else {
            return try await base.send(messages, config: config)
        }
        let key = ContinuationStateStore.key(sessionID: sessionID, credentialKey: credentialKey)
        guard !(await store.isDisabled(key)) else { return try await base.send(messages, config: config) }
        let state = await store.take(key)
        let plan = ContinuationPlanner.plan(
            messages: messages,
            hashOfRecordedPrefix: { ContinuationPlanner.prefixHash(endpoint: endpoint, model: model, config: config, messages: messages.prefix($0)) },
            state: state
        )
        var response: LLMResponse
        switch plan {
        case .full:
            response = try await adapter.send(messages, config: config)
        case .continuing(let previousReplyID, let tailStart):
            do {
                response = try await adapter.sendContinuing(Array(messages[tailStart...]), previousReplyID: previousReplyID, config: config)
            } catch let failure as ContinuationFailure {
                let reason: String
                switch failure {
                case .threadUnavailable(let detail): reason = detail
                case .unsupported(let detail):
                    reason = detail
                    await store.disable(key)
                }
                await monitor.recordContinuationFallback(sessionKey: sessionID.uuidString, reason: reason)
                logger?.info("[Continuation] resending in full session=\(sessionID): \(reason)")
                response = try await adapter.send(messages, config: config)
            }
        }
        if let replyID = adapter.continuationReplyID(of: response) {
            let withReply = messages + [Message(id: UUID(), role: .assistant, content: response.content, timestamp: Date(), toolCalls: response.toolCalls)]
            await store.record(
                ContinuationState(
                    replyID: replyID,
                    messageCount: withReply.count,
                    prefixHash: ContinuationPlanner.prefixHash(endpoint: endpoint, model: model, config: config, messages: withReply[...])
                ),
                for: key
            )
        }
        return response
    }

    /// Streams go out in full: a stream that has started is never resent, so a mid-stream thread error couldn't
    /// fall back.
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        base.stream(messages, config: config)
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        try await base.generateImage(config)
    }
}

enum ContinuationPolicy {
    /// On only where the binding declares continuation and the request goes to the provider's own endpoint: a
    /// gateway that drops the continuation field would answer with no history and no error.
    static func isEnabled(binding: ProviderBinding, capabilities: ProviderCacheCapabilities) -> Bool {
        guard capabilities.continuation != nil, let host = binding.serverURL.host?.lowercased() else { return false }
        ProviderRegistry.ensureBootstrapped()
        guard let provider = ProviderRegistry.textInferenceProvider(forBinding: binding) else { return false }
        return provider.manifest.providerEndpoints.contains { $0.baseURL.host?.lowercased() == host }
    }
}

/// Frees a conversation's per-session transport state: the harness's continuation state and the provider's own.
enum ProviderSessionRelease {
    static func release(_ conversation: ModelConversation, store: ContinuationStateStore = .shared) async {
        guard let sessionID = conversation.providerSessionID else { return }
        await store.release(sessionID: sessionID)
        ProviderRegistry.ensureBootstrapped()
        if let provider = ProviderRegistry.textInferenceProvider(forBinding: OrchestratorRuntimeService.cacheBinding(for: conversation.model)) {
            await provider.releaseSession(sessionID)
        }
    }
}
