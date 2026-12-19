import EasyJSON
import Foundation

/// The listing of deferred tools in the cache-stable part of the system prompt, so the model knows what it can
/// search for.
///
/// Built only from the policy-filtered candidates, sorted by source then name, so the bytes change only when that
/// catalog does. Tiered by budget: every tool with a short description; sources that don't fit degrade to names
/// only, largest first; when names alone don't fit, one line per source with its tool count. A cut listing always
/// ends in a count, so it never reads as complete. Every count is of tools still to be loaded.
enum DeferredToolDirectory {
    static let metadataKey = "deferredToolDirectory"
    static let defaultBudgetTokens = 1_000...4_000
    static let charactersPerToken = 4
    static let descriptionLimit = 100

    enum Tier: Int, Sendable, Equatable {
        case descriptions = 1
        case sourceCounts = 2
    }

    struct Rendered: Sendable, Equatable {
        let text: String
        let tier: Tier
    }

    /// The listing's size in characters: the operator's setting, or 2% of the context window within
    /// ``defaultBudgetTokens``.
    static func budgetCharacters(contextWindowTokens: Int, operatorTokens: Int? = nil) -> Int {
        let range = defaultBudgetTokens
        let tokens = operatorTokens ?? min(range.upperBound, max(range.lowerBound, contextWindowTokens / 50))
        return tokens * charactersPerToken
    }

    static func render(_ candidates: [DeferredToolCandidate], budget: Int) -> Rendered? {
        guard !candidates.isEmpty else { return nil }
        let groups = Dictionary(grouping: candidates, by: \.source)
            .mapValues { $0.sorted { $0.name < $1.name } }
        let sources = groups.keys.sorted()
        let header = """
            ## Tools you can load
            These tools exist but are not loaded yet. Call \(DeferredToolLoading.searchToolName) with what you need, \
            or a tool name, to load them; they become callable on your next step.
            """

        var namesOnly: Set<String> = []
        let bySizeDescending = sources.sorted {
            let lhs = groups[$0]!.count, rhs = groups[$1]!.count
            return lhs != rhs ? lhs > rhs : $0 < $1
        }
        for degraded in [nil] + bySizeDescending.map(Optional.some) {
            if let degraded { namesOnly.insert(degraded) }
            let body = sources.map { source in
                tierOneGroup(source: source, tools: groups[source]!, namesOnly: namesOnly.contains(source))
            }.joined(separator: "\n")
            let text = header + "\n" + body
            if text.count <= budget { return Rendered(text: text, tier: .descriptions) }
        }

        let intro = "\nFind these by searching:"
        var lines: [String] = []
        var used = header.count + intro.count
        func more(from index: Int) -> String {
            let rest = sources[index...]
            return moreSources(rest.count, tools: rest.reduce(0) { $0 + groups[$1]!.count })
        }
        for (index, source) in sources.enumerated() {
            let tools = groups[source]!
            let summary = sourceSummary(of: tools).map { "\($0) " } ?? ""
            let line = "- \(source): " + (summary.isEmpty ? toolCount(tools.count) : "\(summary)(\(toolCount(tools.count)))")
            let reserve = index + 1 < sources.count ? more(from: index + 1).count + 1 : 0
            if used + line.count + 1 + reserve > budget {
                lines.append(more(from: index))
                break
            }
            lines.append(line)
            used += line.count + 1
        }
        return Rendered(text: header + intro + "\n" + lines.joined(separator: "\n"), tier: .sourceCounts)
    }

    private static func moreSources(_ count: Int, tools: Int) -> String {
        "- +\(count) more \(count == 1 ? "source" : "sources"), \(toolCount(tools)) (search)"
    }

    static func toolCount(_ count: Int) -> String {
        "\(count) \(count == 1 ? "tool" : "tools")"
    }

    /// What the operator says the source of these tools is for, on one sanitized line.
    static func sourceSummary(of tools: [DeferredToolCandidate]) -> String? {
        tools.lazy.compactMap(\.sourceSummary).map(sanitizedSummary).first { !$0.isEmpty }
    }

    private static func tierOneGroup(source: String, tools: [DeferredToolCandidate], namesOnly: Bool) -> String {
        if namesOnly {
            return "### \(source)\n" + tools.map(\.name).joined(separator: ", ")
        }
        return "### \(source)\n" + tools.map { tool in
            let summary = sanitizedSummary(tool.description)
            return summary.isEmpty ? "- \(tool.name)" : "- \(tool.name): \(summary)"
        }.joined(separator: "\n")
    }

    /// A short single line. Third-party descriptions land in the cached prefix, so markup and line structure that
    /// could carry instructions are stripped.
    static func sanitizedSummary(_ description: String) -> String {
        let first = ToolSearchToolProvider.firstSentence(description)
        let flattened = first.unicodeScalars.map { scalar -> Character in
            if CharacterSet.controlCharacters.contains(scalar) || "<>`#*|".unicodeScalars.contains(scalar) { return " " }
            return Character(scalar)
        }
        let collapsed = String(flattened).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > descriptionLimit else { return collapsed }
        return String(collapsed.prefix(descriptionLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func text(from metadata: JSON?) -> String? {
        guard case .object(let object)? = metadata, case .string(let text)? = object[metadataKey], !text.isEmpty else { return nil }
        return text
    }

    static func replacingText(_ text: String?, in metadata: JSON?) -> JSON? {
        var root: [String: JSON] = [:]
        if case .object(let object)? = metadata { root = object }
        root[metadataKey] = text.map(JSON.string)
        return root.isEmpty && metadata == nil ? nil : .object(root)
    }
}
