import Foundation
import SwiftAgentKit

/// Wraps an ``LLMProtocol`` to observe completed ``LLMResponse``s (context token UI, cache touches), with the instant
/// each request started.
struct ContextTrackingLLM: LLMProtocol {
    private let baseLLM: any LLMProtocol
    private let onCompleteResponse: @Sendable (LLMResponse, LLMRequestConfig, Date) async -> Void
    private let cacheWarmObserver: CacheWarmRequestObserver?

    init(
        baseLLM: any LLMProtocol,
        cacheWarmObserver: CacheWarmRequestObserver? = nil,
        onCompleteResponse: @escaping @Sendable (LLMResponse, LLMRequestConfig, Date) async -> Void
    ) {
        self.baseLLM = baseLLM
        self.cacheWarmObserver = cacheWarmObserver
        self.onCompleteResponse = onCompleteResponse
    }

    var currentState: LLMRuntimeState { baseLLM.currentState }

    var stateUpdates: AsyncStream<LLMRuntimeState> { baseLLM.stateUpdates }

    func getModelName() -> String {
        baseLLM.getModelName()
    }

    func getCapabilities() -> [LLMCapability] {
        baseLLM.getCapabilities()
    }

    func getRequestFeatures() -> ModelRequestFeatures {
        baseLLM.getRequestFeatures()
    }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        let startedAt = Date()
        await cacheWarmObserver?.started()
        let response = try await baseLLM.send(messages, config: config)
        await onCompleteResponse(response, config, startedAt)
        await cacheWarmObserver?.completed(baseLLM, messages, config, response, startedAt)
        return response
    }

    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        let startedAt = Date()
        let upstream = baseLLM.stream(messages, config: config)
        return AsyncThrowingStream { continuation in
            Task { [baseLLM, cacheWarmObserver] in
                await cacheWarmObserver?.started()
                do {
                    for try await result in upstream {
                        if case .complete(let final) = result {
                            await onCompleteResponse(final, config, startedAt)
                            await cacheWarmObserver?.completed(baseLLM, messages, config, final, startedAt)
                        }
                        continuation.yield(result)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        try await baseLLM.generateImage(config)
    }
}
