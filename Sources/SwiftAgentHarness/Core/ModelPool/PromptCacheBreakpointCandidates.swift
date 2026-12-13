import Foundation
import SwiftAgentKit

enum PromptCacheBreakpointCandidates {
    static let defaultRollingWindowTokens = 4096

    static func build(input: PromptCachePlanningInput) -> [PromptCacheBreakpointCandidate] {
        let messages = input.messages
        guard !messages.isEmpty else { return [] }

        var candidates: [PromptCacheBreakpointCandidate] = []
        let injectedPrefixTokens = harnessInjectedPrefixTokenEstimate(messages: messages)
        let canonicalIndex = SystemPromptDispatchCodec.canonicalSystemMessageIndex(in: messages)

        if let canonicalIndex {
            let systemText = messages[canonicalIndex].content
            let stableText = SystemPromptStablePrefixAnalyzer.stablePrefixText(in: systemText)
            let stableTokens = tokenEstimate(for: stableText)
            let prefixThroughCanonical = nonInjectedInclusiveMessageIndex(
                messages: messages,
                through: canonicalIndex
            )
            candidates.append(
                PromptCacheBreakpointCandidate(
                    kind: .stableSystemPrefixEnd,
                    estimatedPrefixTokens: stableTokens + injectedPrefixTokens,
                    inclusiveMessageIndex: prefixThroughCanonical,
                    stableSystemPrefixCharacters: stableText.count
                )
            )
        }

        let stableSystemTokens = candidates.first(where: { $0.kind == .stableSystemPrefixEnd })?.estimatedPrefixTokens ?? injectedPrefixTokens
        let toolTokens = toolSchemaTokenEstimate(config: input.config)
        if toolTokens > 0 {
            candidates.append(
                PromptCacheBreakpointCandidate(
                    kind: .toolSchemasEnd,
                    estimatedPrefixTokens: stableSystemTokens + toolTokens,
                    inclusiveMessageIndex: candidates.first(where: { $0.kind == .stableSystemPrefixEnd })?.inclusiveMessageIndex,
                    stableSystemPrefixCharacters: nil
                )
            )
        }

        candidates.append(contentsOf: conversationCandidates(
            messages: messages,
            stableSystemTokens: stableSystemTokens,
            toolTokens: toolTokens,
            stablePrefixIndex: candidates.first(where: { $0.kind == .stableSystemPrefixEnd })?.inclusiveMessageIndex
        ))

        return candidates
    }

    static let rollingConversationMinimumBodyTokens = 2048

    /// The rolling breakpoint at the tail, so each iteration re-reads the body and writes only the delta, and the
    /// previous request's tail (the last message before the latest assistant reply), kept reachable.
    private static func conversationCandidates(
        messages: [Message],
        stableSystemTokens: Int,
        toolTokens: Int,
        stablePrefixIndex: Int?
    ) -> [PromptCacheBreakpointCandidate] {
        let baseTokens = stableSystemTokens + toolTokens
        let conversational = messages.indices.filter { index in
            let message = messages[index]
            guard !HarnessInjectedMessageMetadata.isHarnessInjected(message) else { return false }
            return message.role == .assistant || message.role == .user || message.role == .tool
        }
        guard conversational.count > 1, let tail = conversational.last else { return [] }
        var bodyTokensThrough: [Int: Int] = [:]
        var running = 0
        for index in conversational {
            running += tokenEstimate(for: messages[index].content)
            bodyTokensThrough[index] = running
        }
        let tailBody = bodyTokensThrough[tail] ?? 0
        guard tailBody >= rollingConversationMinimumBodyTokens else { return [] }
        var result = [
            PromptCacheBreakpointCandidate(
                kind: .rollingConversation,
                estimatedPrefixTokens: baseTokens + tailBody,
                inclusiveMessageIndex: tail,
                messageID: messages[tail].id
            ),
        ]
        if let latestReply = conversational.last(where: { messages[$0].role == .assistant }),
           let previous = conversational.last(where: { $0 < latestReply }),
           previous > (stablePrefixIndex ?? -1),
           let previousBody = bodyTokensThrough[previous],
           previousBody >= rollingConversationMinimumBodyTokens {
            result.append(
                PromptCacheBreakpointCandidate(
                    kind: .previousConversation,
                    estimatedPrefixTokens: baseTokens + previousBody,
                    inclusiveMessageIndex: previous,
                    messageID: messages[previous].id
                )
            )
        }
        return result
    }

    private static func harnessInjectedPrefixTokenEstimate(messages: [Message]) -> Int {
        messages
            .filter { HarnessInjectedMessageMetadata.isHarnessInjected($0) }
            .reduce(0) { $0 + tokenEstimate(for: $1.content) }
    }

    private static func nonInjectedInclusiveMessageIndex(messages: [Message], through index: Int) -> Int {
        for offset in (0...min(index, messages.count - 1)).reversed() {
            if !HarnessInjectedMessageMetadata.isHarnessInjected(messages[offset]) {
                return offset
            }
        }
        return min(index, messages.count - 1)
    }

    private static func toolSchemaTokenEstimate(config: LLMRequestConfig) -> Int {
        guard !config.availableTools.isEmpty else { return 0 }
        var total = 0
        for tool in config.availableTools {
            total += tokenEstimate(for: tool.name)
            total += tokenEstimate(for: tool.description)
            if let schema = config.toolParameterSchemasByName[tool.name] {
                total += tokenEstimate(for: String(describing: schema))
            } else {
                for param in tool.parameters {
                    total += tokenEstimate(for: param.name)
                    total += tokenEstimate(for: param.description)
                    total += tokenEstimate(for: param.type)
                }
            }
        }
        return total
    }

    static func tokenEstimate(for text: String) -> Int {
        max(0, Int(ceil(Double(text.count) / 4.0)))
    }

    static func derivedStablePrefixMessageCount(
        messages: [Message],
        breakpoints: [PromptCacheBreakpointCandidate],
        strategy: PromptCacheStrategy
    ) -> Int? {
        if let rollingIndex = breakpoints.first(where: { $0.kind == .rollingConversation })?.inclusiveMessageIndex {
            if let rollingCount = countNonInjectedMessages(
                through: rollingIndex,
                in: messages,
                strategy: strategy
            ) {
                return rollingCount
            }
        }
        return leadingStableMessageCount(messages: messages, strategy: strategy)
    }

    private static func countNonInjectedMessages(
        through index: Int,
        in messages: [Message],
        strategy: PromptCacheStrategy
    ) -> Int? {
        var count = 0
        for (offset, message) in messages.enumerated() {
            if HarnessInjectedMessageMetadata.isHarnessInjected(message) {
                continue
            }
            count += 1
            if offset >= index {
                break
            }
        }
        guard count >= 2 else { return nil }
        let cap = strategy == .conservative ? 4 : 8
        return min(count, cap)
    }

    private static func leadingStableMessageCount(
        messages: [Message],
        strategy: PromptCacheStrategy
    ) -> Int? {
        var count = 0
        for message in messages {
            if HarnessInjectedMessageMetadata.isHarnessInjected(message) {
                continue
            }
            switch message.role {
            case .system, .user:
                count += 1
            case .assistant, .tool:
                return finalizeMessageCount(count, strategy: strategy)
            }
        }
        return finalizeMessageCount(count, strategy: strategy)
    }

    private static func finalizeMessageCount(_ count: Int, strategy: PromptCacheStrategy) -> Int? {
        guard count >= 2 else { return nil }
        let cap = strategy == .conservative ? 4 : 8
        return min(count, cap)
    }

    static func stablePrefixTokenEstimate(from breakpoints: [PromptCacheBreakpointCandidate]) -> Int? {
        guard let maxTokens = breakpoints.map(\.estimatedPrefixTokens).max(), maxTokens > 0 else {
            return nil
        }
        return maxTokens
    }
}

enum SystemPromptStablePrefixAnalyzer {
    static func stablePrefixText(in fullSystemText: String) -> String {
        let marker = ProviderPromptContribution.cacheBoundaryMarker
        var searchStart = fullSystemText.startIndex
        var markerRanges: [Range<String.Index>] = []
        while searchStart < fullSystemText.endIndex,
              let range = fullSystemText.range(of: marker, range: searchStart..<fullSystemText.endIndex) {
            markerRanges.append(range)
            searchStart = range.upperBound
        }
        guard let volatileBoundary = volatileBoundaryMarkerRange(in: fullSystemText, markerRanges: markerRanges) else {
            return fullSystemText
        }
        return String(fullSystemText[..<volatileBoundary.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func volatileSuffixText(in fullSystemText: String) -> String {
        let marker = ProviderPromptContribution.cacheBoundaryMarker
        var searchStart = fullSystemText.startIndex
        var markerRanges: [Range<String.Index>] = []
        while searchStart < fullSystemText.endIndex,
              let range = fullSystemText.range(of: marker, range: searchStart..<fullSystemText.endIndex) {
            markerRanges.append(range)
            searchStart = range.upperBound
        }
        guard let volatileBoundary = volatileBoundaryMarkerRange(in: fullSystemText, markerRanges: markerRanges) else {
            return ""
        }
        return String(fullSystemText[volatileBoundary.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func volatileBoundaryMarkerRange(
        in text: String,
        markerRanges: [Range<String.Index>]
    ) -> Range<String.Index>? {
        guard !markerRanges.isEmpty else { return nil }
        if markerRanges.count >= 2 {
            return markerRanges[markerRanges.count - 1]
        }
        let after = text[markerRanges[0].upperBound...]
        return looksVolatile(after) ? markerRanges[0] : nil
    }

    private static func looksVolatile(_ suffix: Substring) -> Bool {
        let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("Today is ") { return true }
        if trimmed.contains("# Tools") || trimmed.contains("## Tools") { return true }
        if trimmed.contains("# Attachments") || trimmed.contains("## Attachments") { return true }
        if trimmed.contains("# Additional Requirements") { return true }
        if trimmed.contains("# Dynamic Additions") { return true }
        return false
    }
}
