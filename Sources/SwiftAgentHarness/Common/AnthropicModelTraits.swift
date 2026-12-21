import Foundation
import SwiftAgentKit

/// What the Messages API accepts from one Claude model, read from the version in its id.
///
/// The accepted fields change between versions, and a wrong one fails the request with a 400. A Claude version
/// this type doesn't know is treated like the newest models. An id with no readable version, such as another
/// vendor's model behind an Anthropic-compatible endpoint, gets the original request shape.
struct AnthropicModelTraits: Sendable, Equatable {
    /// How a model with adaptive thinking takes "no thinking".
    enum ThinkingOff: Sendable, Equatable {
        /// Doesn't think unless asked, so nothing is sent.
        case omitted
        /// `{"type": "disabled"}`.
        case disabled
        /// `{"type": "between_tools"}`: no reasoning before the answer.
        case betweenTools
        /// Always thinks; the lowest effort is the closest setting.
        case lowestEffort
    }

    enum Thinking: Sendable, Equatable {
        /// `{"type": "enabled", "budget_tokens": N}`, off unless sent.
        case budget
        /// `{"type": "adaptive"}`, with its depth set by `output_config.effort`.
        case adaptive(off: ThinkingOff)
    }

    /// The `thinking` and `output_config` values for one request.
    struct ThinkingWire: Equatable {
        var type: String?
        var budgetTokens: Int?
        var effort: String?

        var thinking: [String: Any]? {
            guard let type else { return nil }
            var payload: [String: Any] = ["type": type]
            if let budgetTokens { payload["budget_tokens"] = budgetTokens }
            // Newer models leave the thinking text empty by default. Only `adaptive` takes this field here.
            if type == "adaptive" { payload["display"] = "summarized" }
            return payload
        }
    }

    static let minimumThinkingBudget = 1_024
    /// Kept free for the reply when a budget is cut to fit the output limit.
    private static let replyReserve = 1_024
    private static let unknownModelOutputTokens = 4_096

    let thinking: Thinking
    let supportsXHighEffort: Bool
    /// Whether `temperature` and `top_p` are accepted when the model isn't thinking.
    let acceptsSampling: Bool
    /// The published output limit, or nil when the version isn't known.
    let publishedMaxOutputTokens: Int?

    init(modelID: String) {
        guard let version = Self.version(of: modelID) else {
            thinking = .budget
            supportsXHighEffort = false
            acceptsSampling = true
            publishedMaxOutputTokens = nil
            return
        }
        let (family, major, minor) = version
        guard (major, minor) >= (4, 6) else {
            thinking = .budget
            supportsXHighEffort = false
            acceptsSampling = true
            publishedMaxOutputTokens = (major, minor) == (4, 5) ? 64_000 : nil
            return
        }
        thinking = .adaptive(off: Self.thinkingOff(family: family, major: major, minor: minor))
        supportsXHighEffort = (major, minor) >= (4, 7)
        acceptsSampling = (major, minor) < (4, 7)
        publishedMaxOutputTokens = 128_000
    }

    /// `max_tokens` for a request: the model's limit, or less when the request asks for less.
    ///
    /// `config.maxTokens` can be the model's context length (see the orchestrator's config), so it only ever lowers
    /// the limit.
    func maxOutputTokens(for config: LLMRequestConfig, catalogLimit: Int?) -> Int {
        let limit = [catalogLimit, publishedMaxOutputTokens].lazy.compactMap { $0 }.first { $0 > 0 }
        if let requested = LLMTokenMetadataBuilder.maxCompletionTokens(from: config), requested > 0 {
            return min(requested, limit ?? requested)
        }
        let modelLimit = limit ?? Self.unknownModelOutputTokens
        guard let requested = config.maxTokens, requested > 0 else { return modelLimit }
        return min(requested, modelLimit)
    }

    /// - Parameter forcesToolCall: whether the request's `tool_choice` is `any` or `tool`, which can't go with a budget.
    func thinkingWire(for config: ThinkingConfig, maxOutputTokens: Int, forcesToolCall: Bool) -> ThinkingWire {
        let level: ThinkingLevel?
        var requestedBudget: Int?
        switch config {
        case .disabled, .level(.off, _): return thinkingOffWire
        case .adaptive: level = nil
        case .level(let requested, let budgetTokens):
            level = requested
            requestedBudget = budgetTokens
        }
        switch thinking {
        case .adaptive:
            return ThinkingWire(type: "adaptive", effort: level.map(effort(for:)))
        case .budget:
            let available = maxOutputTokens - Self.replyReserve
            guard !forcesToolCall, available >= Self.minimumThinkingBudget else { return ThinkingWire() }
            let budget = requestedBudget.flatMap { $0 > 0 ? $0 : nil } ?? Self.defaultBudget(for: level)
            return ThinkingWire(type: "enabled", budgetTokens: min(max(budget, Self.minimumThinkingBudget), available))
        }
    }

    private var thinkingOffWire: ThinkingWire {
        switch thinking {
        case .budget, .adaptive(.omitted): ThinkingWire()
        case .adaptive(.disabled): ThinkingWire(type: "disabled")
        case .adaptive(.betweenTools): ThinkingWire(type: "between_tools")
        case .adaptive(.lowestEffort): ThinkingWire(effort: "low")
        }
    }

    private func effort(for level: ThinkingLevel) -> String {
        switch level {
        case .off, .minimal, .low: "low"
        case .medium: "medium"
        case .high: "high"
        case .xhigh: supportsXHighEffort ? "xhigh" : "high"
        }
    }

    /// The API requires a budget, and the settings table may not have one for the level.
    private static func defaultBudget(for level: ThinkingLevel?) -> Int {
        switch level {
        case .off, .minimal: minimumThinkingBudget
        case .low: 2_048
        case nil, .medium: 8_192
        case .high: 16_384
        case .xhigh: 32_000
        }
    }

    private static func thinkingOff(family: String, major: Int, minor: Int) -> ThinkingOff {
        switch (family, major, minor) {
        case ("opus", 4, _), ("sonnet", 4, _): .omitted
        case ("opus", 5, 0), ("sonnet", 5, 0), ("haiku", 5, 5): .disabled
        case ("sonnet", 5, 5): .betweenTools
        default: .lowestEffort
        }
    }

    /// Reads `claude-opus-4-6`, `claude-haiku-4-5-20251001`, `claude-3-5-sonnet-20241022`, and the same ids with a
    /// provider prefix or a dotted version. A date is not a minor version.
    private static func version(of modelID: String) -> (family: String, major: Int, minor: Int)? {
        let id = modelID.lowercased()
        if id.contains("claude-mythos-preview") { return ("mythos", 5, 0) }
        let pattern = #/claude-(?:([a-z]+)-)?(\d{1,2})(?!\d)(?:[-.](\d{1,2})(?!\d))?(?:-([a-z]+))?/#
        guard let match = id.firstMatch(of: pattern), let major = Int(match.output.2) else { return nil }
        let family = match.output.1 ?? match.output.4 ?? ""
        return (String(family), major, match.output.3.flatMap { Int($0) } ?? 0)
    }
}
