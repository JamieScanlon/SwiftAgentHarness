import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Anthropic per-model request rules")
struct AnthropicModelTraitsTests {

    // MARK: - Output limit

    @Test("Without a limit on the request, max_tokens is the model's own output limit")
    func outputLimitDefaultsToModel() async throws {
        let body = try await body(model: "claude-opus-5-5", maxOutputTokens: 128_000)
        #expect(body["max_tokens"] as? Int == 128_000)
    }

    @Test("The orchestrator passes the context length as maxTokens, which never raises the output limit")
    func contextLengthDoesNotRaiseLimit() async throws {
        let body = try await body(model: "claude-opus-5-5", maxOutputTokens: 128_000, config: LLMRequestConfig(maxTokens: 1_000_000))
        #expect(body["max_tokens"] as? Int == 128_000)
    }

    @Test("A request's smaller limit wins", arguments: [1, 20_000])
    func smallerRequestLimitWins(limit: Int) async throws {
        let body = try await body(model: "claude-opus-5-5", maxOutputTokens: 128_000, config: LLMRequestConfig(maxTokens: limit))
        #expect(body["max_tokens"] as? Int == limit)
    }

    @Test("maxCompletionTokens wins over maxTokens and is held to the model's limit", arguments: [(8_000, 8_000), (500_000, 64_000)])
    func completionTokens(requested: Int, sent: Int) async throws {
        let config = LLMRequestConfig(maxTokens: 200_000, additionalParameters: .object(["maxCompletionTokens": .integer(requested)]))
        let body = try await body(model: "claude-haiku-4-5", maxOutputTokens: 64_000, config: config)
        #expect(body["max_tokens"] as? Int == sent)
    }

    @Test("A model with no catalog limit uses its version's published one", arguments: [
        ("claude-opus-5-5", 128_000), ("claude-sonnet-4-6", 128_000), ("claude-haiku-4-5-20251001", 64_000),
        ("claude-3-haiku-20240307", 4_096), ("some-other-model", 4_096),
    ])
    func fallbackLimit(model: String, limit: Int) async throws {
        let body = try await body(model: model, config: LLMRequestConfig(maxTokens: 200_000))
        #expect(body["max_tokens"] as? Int == limit)
    }

    // MARK: - Thinking on

    @Test("Models from 4.6 on get adaptive thinking and an effort level, never a token budget", arguments: [
        "claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5",
        "claude-opus-5", "claude-sonnet-5", "claude-opus-4-8", "claude-opus-4-7", "claude-sonnet-4-6",
        "anthropic.claude-opus-5-5", "claude-opus-4.6", "claude-opus-6",
    ])
    func adaptiveThinking(model: String) async throws {
        let body = try await body(model: model, thinking: .level(.high, budgetTokens: 8_000))
        let thinking = try #require(body["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "adaptive")
        #expect(thinking["display"] as? String == "summarized")
        #expect(thinking["budget_tokens"] == nil)
        #expect(effort(body) == "high")
    }

    @Test("Levels map to effort", arguments: [
        (ThinkingLevel.minimal, "low"), (.low, "low"), (.medium, "medium"), (.high, "high"), (.xhigh, "xhigh"),
    ])
    func effortLevels(level: ThinkingLevel, expected: String) async throws {
        #expect(effort(try await body(model: "claude-opus-5-5", thinking: .level(level, budgetTokens: nil))) == expected)
    }

    @Test("4.6 models don't take xhigh, so it is sent as high", arguments: ["claude-opus-4-6", "claude-sonnet-4-6"])
    func xhighOnOlderModels(model: String) async throws {
        #expect(effort(try await body(model: model, thinking: .level(.xhigh, budgetTokens: nil))) == "high")
    }

    @Test("Adaptive leaves the effort at the model's default")
    func adaptiveLeavesEffort() async throws {
        let body = try await body(model: "claude-opus-5-5", thinking: .adaptive)
        #expect((body["thinking"] as? [String: Any])?["type"] as? String == "adaptive")
        #expect(body["output_config"] == nil)
    }

    // MARK: - Thinking off

    @Test("Off is sent the way each model accepts it", arguments: [
        ("claude-opus-4-6", nil, nil), ("claude-opus-4-8", nil, nil),
        ("claude-sonnet-5", "disabled", nil), ("claude-opus-5", "disabled", nil), ("claude-haiku-5-5", "disabled", nil),
        ("claude-sonnet-5-5", "between_tools", nil),
        ("claude-opus-5-5", nil, "low"), ("claude-fable-5-2", nil, "low"), ("claude-mythos-preview", nil, "low"),
        ("claude-haiku-4-5", nil, nil),
    ] as [(String, String?, String?)])
    func thinkingOff(model: String, type: String?, expectedEffort: String?) async throws {
        for config in [ThinkingConfig.disabled, .level(.off, budgetTokens: nil)] {
            let body = try await body(model: model, thinking: config)
            let thinking = body["thinking"] as? [String: Any]
            #expect(thinking?["type"] as? String == type)
            // `disabled` and `between_tools` take no other field.
            #expect((thinking?.count ?? 0) == (type == nil ? 0 : 1))
            #expect(effort(body) == expectedEffort)
        }
    }

    @Test("A model that doesn't declare thinking gets no thinking fields")
    func undeclaredThinking() async throws {
        for config in [ThinkingConfig.disabled, .level(.high, budgetTokens: nil)] {
            let body = try await body(model: "claude-opus-5-5", capabilities: [.completion], thinking: config)
            #expect(body["thinking"] == nil)
            #expect(body["output_config"] == nil)
        }
    }

    // MARK: - Token budgets (4.5 and earlier)

    @Test("4.5 models always get a budget, since the API requires one", arguments: [
        ThinkingConfig.adaptive, .level(.minimal, budgetTokens: nil), .level(.xhigh, budgetTokens: nil),
    ])
    func budgetIsAlwaysSent(config: ThinkingConfig) async throws {
        let body = try await body(model: "claude-haiku-4-5", maxOutputTokens: 64_000, thinking: config)
        let thinking = try #require(body["thinking"] as? [String: Any])
        #expect(thinking["type"] as? String == "enabled")
        let budget = try #require(thinking["budget_tokens"] as? Int)
        #expect(budget >= 1_024 && budget < 64_000)
        #expect(body["output_config"] == nil)
    }

    @Test("A budget is at least the API minimum and leaves room for the reply", arguments: [
        (100, 8_000, 1_024), (50_000, 8_000, 6_976),
    ])
    func budgetIsClamped(requested: Int, limit: Int, sent: Int) async throws {
        let body = try await body(
            model: "claude-haiku-4-5", maxOutputTokens: 64_000,
            config: LLMRequestConfig(maxTokens: limit), thinking: .level(.high, budgetTokens: requested)
        )
        #expect((body["thinking"] as? [String: Any])?["budget_tokens"] as? Int == sent)
    }

    @Test("No thinking when the output limit can't hold the smallest budget")
    func tooSmallForBudget() async throws {
        let body = try await body(model: "claude-haiku-4-5", config: LLMRequestConfig(maxTokens: 1), thinking: .adaptive)
        #expect(body["max_tokens"] as? Int == 1)
        #expect(body["thinking"] == nil)
    }

    @Test("A forced tool call drops a token budget, which the API rejects with it, but keeps adaptive thinking")
    func forcedToolChoice() async throws {
        let config = LLMRequestConfig(
            availableTools: [ToolDefinition(name: "finish", description: "", parameters: [], type: .function)],
            toolInvocationPolicy: .required
        )
        let budgeted = try await body(model: "claude-haiku-4-5", capabilities: [.completion, .tools, .thinking], config: config, thinking: .adaptive)
        #expect((budgeted["tool_choice"] as? [String: Any])?["type"] as? String == "any")
        #expect(budgeted["thinking"] == nil)
        let adaptive = try await body(model: "claude-opus-4-6", capabilities: [.completion, .tools, .thinking], config: config, thinking: .adaptive)
        #expect((adaptive["thinking"] as? [String: Any])?["type"] as? String == "adaptive")
    }

    // MARK: - Sampling

    @Test("Sampling is left out where the API rejects it", arguments: [
        ("claude-opus-5-5", ThinkingConfig?.none, false), ("claude-opus-4-7", ThinkingConfig?.none, false),
        ("claude-opus-4-6", ThinkingConfig?.none, true), ("claude-opus-4-6", .disabled, true), ("claude-opus-4-6", .adaptive, false),
        ("claude-haiku-4-5", .adaptive, false), ("some-other-model", ThinkingConfig?.none, true),
    ])
    func sampling(model: String, thinking: ThinkingConfig?, sent: Bool) async throws {
        let body = try await body(model: model, config: LLMRequestConfig(temperature: 0), thinking: thinking)
        #expect((body["temperature"] != nil) == sent)
    }

    // MARK: - Helpers

    private func effort(_ body: [String: Any]) -> String? {
        (body["output_config"] as? [String: Any])?["effort"] as? String
    }

    private func body(
        model: String,
        maxOutputTokens: Int? = nil,
        capabilities: [LLMCapability] = [.completion, .thinking],
        config: LLMRequestConfig = LLMRequestConfig(),
        thinking: ThinkingConfig? = nil
    ) async throws -> [String: Any] {
        var parameters: [String: JSON] = [:]
        if case .object(let existing)? = config.additionalParameters { parameters = existing }
        if let thinking {
            parameters["thinkingConfig"] = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(thinking))
        }
        let llm = AnthropicLLM(
            apiURL: URL(string: "https://api.anthropic.com")!,
            apiKey: "dummy",
            model: model,
            capabilities: capabilities,
            requestFeatures: ModelManager.requestFeaturesBaseline(for: .anthropic),
            maxOutputTokens: maxOutputTokens,
            systemPrompt: try await SystemPrompt(
                includeCurrentDateTime: false, includeAgentSkills: false, skillLoader: nil, skipConfigLoad: true
            )
        )
        let data = try await llm.testEncodedRequestBody(
            from: [Message(id: UUID(), role: .user, content: "hi")],
            config: LLMRequestConfig(
                maxTokens: config.maxTokens,
                temperature: config.temperature,
                availableTools: config.availableTools,
                additionalParameters: parameters.isEmpty ? nil : .object(parameters),
                toolInvocationPolicy: config.toolInvocationPolicy
            )
        )
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
