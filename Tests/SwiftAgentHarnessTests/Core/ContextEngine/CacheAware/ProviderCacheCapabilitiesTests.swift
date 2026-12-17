import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentHarnessProviders
import Testing
@testable import SwiftAgentHarness

@Suite("Provider cache capabilities and session affinity")
struct ProviderCacheCapabilitiesTests {
    @Test("Defaults follow the TTL eligibility; no caching means no lifetimes and no affinity")
    func defaults() {
        let none = ProviderCacheCapabilities.resolve(eligibility: .none, compat: ProviderModelCompat(sessionAffinity: .openAIPromptCacheKey))
        #expect(none.lifetimes == nil)
        #expect(none.sessionAffinity == nil)
        let short = ProviderCacheCapabilities.resolve(eligibility: .short, compat: nil)
        #expect(short.lifetimes == ProviderCacheLifetimes(short: 300, slidingOnRead: true))
        #expect(short.inHistoryUpdates == .conservative)
        #expect(short.inHistoryUpdates == ProviderInHistoryUpdates(prompt: .note, tools: .pin, effort: .breaksCache))
        #expect(short.toolChoiceInCacheKey)
        let long = ProviderCacheCapabilities.resolve(eligibility: .long, compat: nil)
        #expect(long.lifetimes?.seconds(forTier: .long) == 3600)
        #expect(long.lifetimes?.seconds(forTier: nil) == 300)
    }

    @Test("A model's compat settings override the defaults")
    func compatOverrides() {
        let compat = ProviderModelCompat(
            cacheLifetimes: ProviderCacheLifetimes(short: 600, slidingOnRead: false),
            inHistoryUpdates: ProviderInHistoryUpdates(prompt: .native, tools: .inline, effort: .marker),
            sessionAffinity: ProviderSessionAffinity(kind: .header, name: "x-session-affinity"),
            continuation: .thread,
            toolChoiceInCacheKey: false
        )
        let capabilities = ProviderCacheCapabilities.resolve(eligibility: .short, compat: compat)
        #expect(capabilities.lifetimes?.short == 600)
        #expect(capabilities.inHistoryUpdates.tools == .inline)
        #expect(capabilities.sessionAffinity?.kind == .header)
        #expect(capabilities.continuation == .thread)
        #expect(!capabilities.toolChoiceInCacheKey)
    }

    @Test("Compat cache fields round-trip through catalog JSON")
    func compatCodable() throws {
        let json = #"{"sessionAffinity":{"kind":"cache-key","name":"prompt_cache_key","maxLength":64},"inHistoryUpdates":{"prompt":"note","tools":"search","effort":"config-item"},"continuation":"response-chain","toolChoiceInCacheKey":false}"#
        let compat = try JSONDecoder().decode(ProviderModelCompat.self, from: Data(json.utf8))
        #expect(compat.sessionAffinity == .openAIPromptCacheKey)
        #expect(compat.inHistoryUpdates?.effort == .configItem)
        #expect(compat.continuation == .responseChain)
        #expect(compat.toolChoiceInCacheKey == false)
    }

    @Test("Every bundled model starts with the conservative encodings and a tool choice inside the cache key")
    func catalogRowsAreConservative() {
        ProviderTestManifestSupport.prepareRegistry()
        for (provider, model) in [("anthropic", "claude-sonnet-4-6"), ("openAIAPI", "gpt-4o")] {
            let isAnthropic = provider == "anthropic"
            let binding = ProviderBinding(
                providerId: provider, modelProtocol: isAnthropic ? .anthropic : .openAIAPI, endpointModelId: model,
                serverURL: URL(string: isAnthropic ? "https://api.anthropic.com" : "https://api.openai.com/v1")!
            )
            let capabilities = ProviderRuntimeHooks.cacheCapabilities(binding: binding)
            #expect(capabilities.inHistoryUpdates == .conservative, "\(model)")
            #expect(capabilities.toolChoiceInCacheKey, "\(model)")
        }
    }

    @Test("Only a short, sliding lifetime and a replayable request can be warmed")
    func warmable() {
        let sliding = ProviderCacheCapabilities(ttlEligibility: .short, lifetimes: ProviderCacheLifetimes(short: 300, slidingOnRead: true))
        #expect(sliding.warmable(ProviderWarmRequestFacts()))
        #expect(!sliding.warmable(ProviderWarmRequestFacts(forcedToolChoice: true)))
        #expect(!sliding.warmable(ProviderWarmRequestFacts(structuredOutput: true)))
        #expect(!sliding.warmable(ProviderWarmRequestFacts(thinkingBudgetDerivedFromOutputLimit: true)))
        #expect(!sliding.warmable(ProviderWarmRequestFacts(autoServiceTier: true)))
        let fixed = ProviderCacheCapabilities(ttlEligibility: .long, lifetimes: ProviderCacheLifetimes(long: 3600, slidingOnRead: false))
        #expect(!fixed.warmable(ProviderWarmRequestFacts(writeTier: .long)))
        let tooLong = ProviderCacheCapabilities(ttlEligibility: .long, lifetimes: ProviderCacheLifetimes(long: 86_400, slidingOnRead: true))
        #expect(!tooLong.warmable(ProviderWarmRequestFacts(writeTier: .long)))
        #expect(!ProviderCacheCapabilities.none.warmable(ProviderWarmRequestFacts()))
    }

    @Test("The OpenAI catalog records prompt_cache_key, and the runtime finds it for a protocol-named binding")
    func openAICatalog() {
        ProviderTestManifestSupport.prepareRegistry()
        let binding = ProviderBinding(providerId: ModelProtocol.openAIAPI.rawValue, modelProtocol: .openAIAPI, endpointModelId: "gpt-4o", serverURL: URL(string: "https://api.openai.com/v1")!)
        let capabilities = ProviderRuntimeHooks.cacheCapabilities(binding: binding)
        #expect(capabilities.ttlEligibility == .long)
        #expect(capabilities.sessionAffinity == .openAIPromptCacheKey)
        let catalog = try? ProviderCatalogLoader.decodeBundledCatalog(for: "openai")
        #expect(catalog?.allSatisfy { $0.compat?.sessionAffinity == .openAIPromptCacheKey } == true)
    }

    @Test("The wire value is the identity when it fits, a digest cut to the limit otherwise, and absent when caching is off")
    func wireForm() throws {
        let id = UUID(uuidString: "01890A5D-AC96-774B-BCCE-B302099A8057")!
        let fits = try #require(ProviderSessionAffinityWire.make(sessionID: id, affinity: .openAIPromptCacheKey, cachingEnabled: true))
        #expect(fits.value == "01890a5d-ac96-774b-bcce-b302099a8057")
        let short = try #require(ProviderSessionAffinityWire.make(sessionID: id, affinity: ProviderSessionAffinity(kind: .cacheKey, name: "k", maxLength: 16), cachingEnabled: true))
        #expect(short.value.count == 16)
        #expect(short.value == ProviderSessionAffinityWire.make(sessionID: id, affinity: ProviderSessionAffinity(kind: .cacheKey, name: "k", maxLength: 16), cachingEnabled: true)?.value)
        #expect(ProviderSessionAffinityWire.make(sessionID: id, affinity: .openAIPromptCacheKey, cachingEnabled: false) == nil)
        #expect(ProviderSessionAffinityWire.make(sessionID: id, affinity: nil, cachingEnabled: true) == nil)
        let parameters = JSON.object([ProviderSessionAffinityWire.parameterKey: fits.json])
        #expect(ProviderSessionAffinityWire.extract(from: parameters) == fits)
        #expect(ProviderSessionAffinityWire.extract(from: .object([:])) == nil)
    }

    @Test("A cache-key affinity is merged into the JSON body, nulls kept; a header affinity sets the header")
    func applied() throws {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
        request.httpBody = Data(#"{"model":"gpt-4o","messages":[{"role":"assistant","content":null}]}"#.utf8)
        let body = ProviderSessionAffinityWire(kind: .cacheKey, name: "prompt_cache_key", value: "abc").applied(to: request)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: try #require(body.httpBody))
        #expect(decoded["prompt_cache_key"] == .string("abc"))
        #expect(decoded["messages"] == .array([.object(["role": .string("assistant"), "content": .null])]))
        let header = ProviderSessionAffinityWire(kind: .header, name: "x-affinity", value: "abc").applied(to: request)
        #expect(header.value(forHTTPHeaderField: "x-affinity") == "abc")
        #expect(header.httpBody == request.httpBody)
    }

    @Test("The OpenAI middleware applies the affinity of the task that builds the request, and nothing otherwise")
    func middleware() {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
        request.httpBody = Data(#"{"model":"gpt-4o"}"#.utf8)
        let middleware = ProviderSessionAffinityMiddleware()
        #expect(middleware.intercept(request: request).httpBody == request.httpBody)
        let wire = ProviderSessionAffinityWire(kind: .cacheKey, name: "prompt_cache_key", value: "s1")
        let intercepted = ProviderSessionAffinityMiddleware.$current.withValue(wire) {
            middleware.intercept(request: request)
        }
        let decoded = try? JSONDecoder().decode(JSONValue.self, from: intercepted.httpBody ?? Data())
        #expect(decoded?["prompt_cache_key"] == .string("s1"))
    }

    @Test("The Anthropic adapter sends a header affinity and ignores a body-field one")
    func anthropicHeaders() {
        let header = ProviderSessionAffinityWire(kind: .header, name: "x-session-affinity", value: "s1")
        let config = LLMRequestConfig(additionalParameters: .object([ProviderSessionAffinityWire.parameterKey: header.json]))
        #expect(AnthropicLLM.extraHeaders(for: config)["x-session-affinity"] == "s1")
        let key = ProviderSessionAffinityWire(kind: .cacheKey, name: "prompt_cache_key", value: "s1")
        let keyConfig = LLMRequestConfig(additionalParameters: .object([ProviderSessionAffinityWire.parameterKey: key.json]))
        #expect(AnthropicLLM.extraHeaders(for: keyConfig).isEmpty)
    }

    @Test("A protocol-named binding resolves to one provider deterministically: endpoint host, then model prefix, then default")
    func deterministicProviderResolution() {
        ProviderTestManifestSupport.prepareRegistry()
        func provider(_ url: String, _ model: String) -> String? {
            ProviderRegistry.textInferenceProvider(forBinding: ProviderBinding(
                providerId: ModelProtocol.openAIAPI.rawValue, modelProtocol: .openAIAPI, endpointModelId: model, serverURL: URL(string: url)!
            ))?.manifest.id
        }
        #expect(provider("https://api.openai.com/v1", "anything") == "openai")
        #expect(provider("https://openrouter.ai/api/v1", "gpt-4o") == "openrouter")
        #expect(provider("http://localhost:1234", "gpt-4o") == "openai")
        for _ in 0..<5 {
            #expect(provider("http://localhost:1234", "local-model") == provider("http://localhost:1234", "local-model"))
        }
    }
}
