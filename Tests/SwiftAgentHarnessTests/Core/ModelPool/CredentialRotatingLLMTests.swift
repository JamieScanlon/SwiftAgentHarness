import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private actor CredentialAttemptCollector {
    var rows: [ModelCallAttemptObservation] = []
    func append(_ row: ModelCallAttemptObservation) { rows.append(row) }
}

private actor CredentialScriptedLLM: LLMProtocol {
    private var sendQueue: [Result<LLMResponse, Error>]
    private(set) var sendCalls: Int = 0
    let credentialID: String

    init(credentialID: String, sendQueue: [Result<LLMResponse, Error>]) {
        self.credentialID = credentialID
        self.sendQueue = sendQueue
    }

    nonisolated var currentState: LLMRuntimeState { .idle(.ready) }
    nonisolated var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    nonisolated func getModelName() -> String { credentialID }
    nonisolated func getCapabilities() -> [LLMCapability] { [.completion] }
    nonisolated func getRequestFeatures() -> ModelRequestFeatures { .unknown }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        let _ = (messages, config)
        sendCalls += 1
        guard !sendQueue.isEmpty else {
            return LLMResponse(content: "ok", toolCalls: [])
        }
        switch sendQueue.removeFirst() {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        let _ = config
        return ImageGenerationResponse(images: [])
    }

    nonisolated func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        let _ = (messages, config)
        return AsyncThrowingStream { $0.finish() }
    }
}

@Suite("CredentialRotatingLLM")
struct CredentialRotatingLLMTests {
    @Test("Rotates credentials on rate limit and succeeds")
    func rotatesOnRateLimit() async throws {
        let pool = [
            AuthProfile(id: "key-a", providerID: "openai", authType: .apiKey, apiKey: "a", priority: 0),
            AuthProfile(id: "key-b", providerID: "openai", authType: .apiKey, apiKey: "b", priority: 1),
        ]
        let binding = ProviderBinding(
            providerId: "openai",
            modelProtocol: .openAIAPI,
            endpointModelId: "gpt-test",
            serverURL: URL(string: "https://api.openai.com/v1")!,
            priority: 0
        )
        let registry = AuthProfileCooldownRegistry()
        let collector = CredentialAttemptCollector()
        let modelID = UUID()
        let llm = CredentialRotatingLLM(
            binding: binding,
            credentialPool: pool,
            cooldownRegistry: registry,
            makeCredentialLLM: { credential in
                if credential.id == "key-a" {
                    return CredentialScriptedLLM(
                        credentialID: credential.id,
                        sendQueue: [.failure(LLMError.rateLimitExceeded)]
                    )
                }
                return CredentialScriptedLLM(
                    credentialID: credential.id,
                    sendQueue: [.success(LLMResponse(content: "ok", toolCalls: []))]
                )
            },
            modelID: modelID,
            attemptObserver: { await collector.append($0) }
        )
        let response = try await llm.send([Message(id: UUID(), role: .user, content: "hi")], config: LLMRequestConfig())
        #expect(response.content == "ok")
        let cooled = await registry.isAvailable(key: "key-a", at: Date())
        #expect(cooled == false)
        let attempts = await collector.rows
        #expect(attempts.contains { $0.kind == .credentialRotation && $0.authProfileCredentialID == "key-a" })
    }

    @Test("Exhausted pool propagates last error")
    func exhaustedPoolPropagates() async {
        let pool = [
            AuthProfile(id: "key-a", providerID: "openai", authType: .apiKey, apiKey: "a", priority: 0),
            AuthProfile(id: "key-b", providerID: "openai", authType: .apiKey, apiKey: "b", priority: 1),
        ]
        let binding = ProviderBinding(
            providerId: "openai",
            modelProtocol: .openAIAPI,
            endpointModelId: "gpt-test",
            serverURL: URL(string: "https://api.openai.com/v1")!,
            priority: 0
        )
        let llm = CredentialRotatingLLM(
            binding: binding,
            credentialPool: pool,
            cooldownRegistry: AuthProfileCooldownRegistry(),
            makeCredentialLLM: { credential in
                CredentialScriptedLLM(
                    credentialID: credential.id,
                    sendQueue: [.failure(LLMError.quotaExceeded)]
                )
            }
        )
        await #expect(throws: LLMError.self) {
            _ = try await llm.send([Message(id: UUID(), role: .user, content: "hi")], config: LLMRequestConfig())
        }
    }

    /// Binding `one` has keys `key-a` and `key-b`, which fail as scripted on every call. Binding `two` always answers.
    private func twoBindings(
        failing errors: [String: LLMError],
        registry: AuthProfileCooldownRegistry = AuthProfileCooldownRegistry()
    ) -> (llm: MultiBindingFailoverLLM, second: CredentialScriptedLLM) {
        func binding(_ name: String, priority: Int) -> ProviderBinding {
            ProviderBinding(
                providerId: "openai", modelProtocol: .openAIAPI, endpointModelId: name,
                serverURL: URL(string: "https://api.example.test/v1")!, priority: priority
            )
        }
        let second = CredentialScriptedLLM(credentialID: "two", sendQueue: [])
        let llm = MultiBindingFailoverLLM(
            bindings: [binding("one", priority: 0), binding("two", priority: 1)],
            makeBindingLLM: { binding in
                guard binding.endpointModelId == "one" else { return second }
                return CredentialRotatingLLM(
                    binding: binding,
                    credentialPool: ["key-a", "key-b"].map {
                        AuthProfile(id: $0, providerID: "openai", authType: .apiKey, apiKey: $0)
                    },
                    cooldownRegistry: registry,
                    makeCredentialLLM: { key in
                        CredentialScriptedLLM(credentialID: key.id, sendQueue: errors[key.id].map { [.failure($0)] } ?? [])
                    }
                )
            }
        )
        return (llm, second)
    }

    private let hello = [Message(id: UUID(), role: .user, content: "hi")]

    @Test("While every key of a binding cools down, calls keep going to the next binding", arguments: [
        LLMError.rateLimitExceeded, LLMError.quotaExceeded,
    ])
    func coolingKeysFailOver(error: LLMError) async throws {
        let (llm, second) = twoBindings(failing: ["key-a": error, "key-b": error])
        for _ in 0..<3 { _ = try await llm.send(hello, config: LLMRequestConfig()) }
        #expect(await second.sendCalls == 3)
    }

    @Test("A streamed call also goes to the next binding while every key cools down")
    func coolingKeysFailOverWhenStreaming() async throws {
        let registry = AuthProfileCooldownRegistry()
        for key in ["key-a", "key-b"] { await registry.mark(key: key, classification: .rateLimited) }
        let (llm, _) = twoBindings(failing: [:], registry: registry)
        for try await _ in llm.stream(hello, config: LLMRequestConfig()) {}
    }

    @Test("One refused key and one cooling down make the binding unavailable, in either order", arguments: [
        ["key-a": LLMError.authenticationFailed, "key-b": LLMError.rateLimitExceeded],
        ["key-a": LLMError.rateLimitExceeded, "key-b": LLMError.authenticationFailed],
    ])
    func mixedFailuresFailOver(errors: [String: LLMError]) async throws {
        let (llm, second) = twoBindings(failing: errors)
        for _ in 0..<2 { _ = try await llm.send(hello, config: LLMRequestConfig()) }
        #expect(await second.sendCalls == 2)
    }

    @Test("When every key is refused, the call fails and no other binding is tried")
    func refusedKeysNeverFailOver() async {
        let (llm, second) = twoBindings(failing: ["key-a": .authenticationFailed, "key-b": .authenticationFailed])
        for _ in 0..<2 {
            let error = await #expect(throws: LLMError.self) { _ = try await llm.send(hello, config: LLMRequestConfig()) }
            #expect(error.map(DefaultProviderFailoverClassifier.classify) == .authError)
        }
        #expect(await second.sendCalls == 0)
    }
}
