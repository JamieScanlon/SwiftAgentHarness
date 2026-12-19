import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// Whether a tool's schema is offered up front or held back until a search loads it.
public enum ToolLoading: String, Sendable, Codable, Equatable {
    case eager
    case deferred
}

/// A deferred tool `tool_search` can load: one the conversation's policy would offer the model, held back until the
/// model asks for it.
struct DeferredToolCandidate: Sendable, Equatable {
    var name: String
    var description: String
    var searchHint: String?
    /// Parameter names and descriptions, flattened for ranking.
    var parameterText: String
    /// The source the tool comes from, for the directory and for no-match replies: an MCP server, or `core`.
    var source: String
    /// What that source is for, in the operator's words.
    var sourceSummary: String?

    init(
        name: String,
        description: String,
        searchHint: String?,
        parameterText: String = "",
        source: String = "core",
        sourceSummary: String? = nil
    ) {
        self.name = name
        self.description = description
        self.searchHint = searchHint
        self.parameterText = parameterText
        self.source = source
        self.sourceSummary = sourceSummary
    }

    init(entry: ToolRegistryEntry) {
        self.init(
            name: entry.name,
            description: entry.description,
            searchHint: entry.searchHint,
            parameterText: DeferredToolLoading.parameterText(for: entry),
            source: DeferredToolLoading.sourceGroup(for: entry),
            sourceSummary: entry.sourceSummary
        )
    }
}

/// Deferred tool loading. A deferred tool stays out of the model's tool list, keeping its schema out of the prompt,
/// until `tool_search` (or a direct call) loads it for the conversation. Then it is offered like any other tool.
/// Policy still decides first: only a tool the conversation would otherwise be offered can be found or loaded.
enum DeferredToolLoading {
    static let searchToolName = "tool_search"
    static let metadataKey = "loadedDeferredToolNames"
    static let loadingTagPrefix = "loading:"
    static let searchHintTagPrefix = "search-hint:"
    static let sourceSummaryTagPrefix = "source-summary:"
    /// The most tools one search loads, across all its queries.
    static let maxLoadsPerSearch = 16

    /// Declares a tool's `loading`. Without the tag the source decides: core tools eager, MCP tools deferred.
    static func loadingTag(_ loading: ToolLoading) -> ToolPolicyTag {
        ToolPolicyTag(rawValue: loadingTagPrefix + loading.rawValue)
    }

    static func loading(fromPolicyTags tags: [ToolPolicyTag]) -> ToolLoading? {
        tags.lazy.compactMap { tag -> ToolLoading? in
            let raw = tag.rawValue.trimmingCharacters(in: .whitespaces).lowercased()
            guard raw.hasPrefix(loadingTagPrefix) else { return nil }
            return ToolLoading(rawValue: String(raw.dropFirst(loadingTagPrefix.count)))
        }.first
    }

    /// The source default: core tools load eagerly; MCP and device tools are deferred.
    static func defaultLoading(transportKind: ToolRegistryEntry.TransportKind, source: ToolListingSource) -> ToolLoading {
        transportKind == .mcp || source == .mcp || transportKind == .device ? .deferred : .eager
    }

    /// Keywords `tool_search` matches besides the name and description.
    static func searchHintTag(_ phrase: String) -> ToolPolicyTag {
        ToolPolicyTag(rawValue: searchHintTagPrefix + phrase)
    }

    static func searchHint(fromPolicyTags tags: [ToolPolicyTag]) -> String? {
        let hints = tags.map(\.rawValue).filter { $0.hasPrefix(searchHintTagPrefix) }.map { String($0.dropFirst(searchHintTagPrefix.count)) }
        return hints.isEmpty ? nil : hints.joined(separator: " ")
    }

    /// What the tool's source is for, shown beside the source's name where its tools aren't listed.
    static func sourceSummaryTag(_ summary: String) -> ToolPolicyTag {
        ToolPolicyTag(rawValue: sourceSummaryTagPrefix + summary)
    }

    static func sourceSummary(fromPolicyTags tags: [ToolPolicyTag]) -> String? {
        tags.lazy.map(\.rawValue).first { $0.hasPrefix(sourceSummaryTagPrefix) }
            .map { String($0.dropFirst(sourceSummaryTagPrefix.count)) }
    }

    // MARK: - The loaded set

    static func loadedToolNames(from metadata: JSON?) -> Set<String> {
        guard case .object(let object)? = metadata, case .array(let values)? = object[metadataKey] else { return [] }
        return Set(values.compactMap { value in
            if case .string(let name) = value { return name }
            return nil
        })
    }

    /// Adds `names` to the loaded set (sorted for stable persistence).
    static func mergingLoadedToolNames(_ names: Set<String>, into metadata: JSON?) -> JSON? {
        replacingLoadedToolNames(loadedToolNames(from: metadata).union(names), in: metadata)
    }

    /// The metadata with the loaded set replaced by `names`.
    static func replacingLoadedToolNames(_ names: Set<String>, in metadata: JSON?) -> JSON? {
        var root: [String: JSON] = [:]
        if case .object(let object)? = metadata { root = object }
        if names.isEmpty {
            root[metadataKey] = nil
        } else {
            root[metadataKey] = .array(names.sorted().map { .string($0) })
        }
        return root.isEmpty && metadata == nil ? nil : .object(root)
    }

    // MARK: - Resolution

    /// Applies deferral to one turn's model-facing decisions. A deferred tool the conversation would be offered
    /// becomes `deferredUntilLoaded` unless loaded. `tool_search` is offered only while such a tool exists. If
    /// policy blocks `tool_search` itself, nothing is deferred, because those tools would otherwise be unreachable.
    static func resolve(
        _ decisions: [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)],
        conversation: ModelConversation
    ) -> [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)] {
        let loaded = loadedToolNames(from: conversation.metadata)
        let searchAdvertised = decisions.contains { $0.entry.name == searchToolName && $0.decision.isAdvertisedToModel }
        let deferredNames = DeferredToolPlacement.place(decisions.filter { $0.decision.isAdvertisedToModel }.map(\.entry)).deferred
        var deferredAny = false
        var resolved = decisions.map { pair -> (entry: ToolRegistryEntry, decision: ToolAvailabilityDecision) in
            guard searchAdvertised,
                  pair.entry.name != searchToolName,
                  deferredNames.contains(pair.entry.name),
                  pair.decision.isAdvertisedToModel,
                  !loaded.contains(pair.entry.name)
            else { return pair }
            deferredAny = true
            return (pair.entry, pair.decision.deferredUntilLoaded())
        }
        if !deferredAny {
            resolved = resolved.map { pair in
                guard pair.entry.name == searchToolName, pair.decision.isAdvertisedToModel else { return pair }
                return (pair.entry, pair.decision.deferredUntilLoaded())
            }
        }
        return resolved
    }

    static func candidates(_ decisions: [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)]) -> [DeferredToolCandidate] {
        decisions
            .filter { $0.decision.blockReason == .deferredUntilLoaded && $0.entry.name != searchToolName }
            .map { DeferredToolCandidate(entry: $0.entry) }
            .sorted { $0.name < $1.name }
    }

    /// Where a tool comes from, for grouping: its MCP server when the name says so, `mcp` otherwise, `agents` for
    /// remote agents, and `core` for everything built in.
    static func sourceGroup(for entry: ToolRegistryEntry) -> String {
        switch entry.transportKind {
        case .mcp:
            return ToolDispatchWatchdog.mcpServerName(fromToolName: entry.name) ?? "mcp"
        case .device:
            return DeviceToolNaming.namespace(ofRegistryName: entry.name) ?? "devices"
        case .a2a, .acp:
            return "agents"
        case .local, .unknown:
            return entry.source == .mcp ? "mcp" : "core"
        }
    }

    /// Parameter names and descriptions from the canonical schema (following local `$ref`s), or from the
    /// definition's flat parameter list when there is no schema.
    static func parameterText(for entry: ToolRegistryEntry) -> String {
        var parts: [String] = []
        if let schema = entry.canonicalParametersSchema {
            collectParameterText(schema, root: schema, depth: 0, into: &parts)
        }
        if parts.isEmpty {
            for parameter in entry.definition.parameters {
                parts.append(parameter.name)
                parts.append(parameter.description)
            }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func collectParameterText(_ schema: JSON, root: JSON, depth: Int, into parts: inout [String]) {
        guard depth < 6, case .object(let fields) = schema else { return }
        if case .string(let ref)? = fields["$ref"], let target = resolveLocalRef(ref, in: root) {
            collectParameterText(target, root: root, depth: depth + 1, into: &parts)
        }
        if case .object(let properties)? = fields["properties"] {
            for name in properties.keys.sorted() {
                parts.append(name)
                guard let property = properties[name] else { continue }
                if case .object(let propertyFields) = property, case .string(let description)? = propertyFields["description"] {
                    parts.append(description)
                }
                collectParameterText(property, root: root, depth: depth + 1, into: &parts)
            }
        }
        if let items = fields["items"] {
            collectParameterText(items, root: root, depth: depth + 1, into: &parts)
        }
        for key in ["anyOf", "oneOf", "allOf"] {
            if case .array(let variants)? = fields[key] {
                for variant in variants { collectParameterText(variant, root: root, depth: depth + 1, into: &parts) }
            }
        }
    }

    private static func resolveLocalRef(_ ref: String, in root: JSON) -> JSON? {
        guard ref.hasPrefix("#/") else { return nil }
        var node = root
        for component in ref.dropFirst(2).split(separator: "/") {
            let key = component.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            guard case .object(let fields) = node, let next = fields[key] else { return nil }
            node = next
        }
        return node
    }

    // MARK: - Ranking

    /// Candidates matching `query`, best first. An exact name wins outright; otherwise candidates are ranked with
    /// BM25 over the name, search hint, description and parameters, weighted in that order.
    static func rank(_ candidates: [DeferredToolCandidate], query: String, limit: Int) -> [DeferredToolCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = candidates.first(where: { $0.name.lowercased() == trimmed }) { return [exact] }
        let terms = Set(SearchText.terms(trimmed))
        guard !terms.isEmpty else { return [] }
        let index = SearchIndex(candidates)
        return candidates.indices
            .compactMap { position -> (Int, Double)? in
                let score = index.score(position, terms: terms)
                return score > 0 ? (position, score) : nil
            }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : candidates[$0.0].name < candidates[$1.0].name }
            .prefix(max(1, limit))
            .map { candidates[$0.0] }
    }

    /// Ranks each query independently and merges the matches in query order, without repeats, up to
    /// ``maxLoadsPerSearch``.
    static func rank(_ candidates: [DeferredToolCandidate], queries: [String], limit: Int) -> [DeferredToolCandidate] {
        var seen: Set<String> = []
        var merged: [DeferredToolCandidate] = []
        for query in queries {
            for match in rank(candidates, query: query, limit: limit) where seen.insert(match.name).inserted {
                merged.append(match)
            }
        }
        return Array(merged.prefix(maxLoadsPerSearch))
    }
}

/// Tokenizing and stemming shared by the search index and queries.
enum SearchText {
    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "for", "from", "in", "into", "is", "it", "its", "me", "my",
        "of", "on", "or", "the", "this", "that", "to", "use", "with", "you", "your", "i", "can", "do", "need", "want",
    ]

    /// Lowercased, stemmed terms. Splits on punctuation, underscores and camelCase.
    static func terms(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previousWasLower = false
        for character in text {
            if character.isLetter || character.isNumber {
                if character.isUppercase, previousWasLower, !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                current.append(character)
                previousWasLower = character.isLowercase || character.isNumber
            } else {
                if !current.isEmpty { words.append(current) }
                current = ""
                previousWasLower = false
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
            .map { $0.lowercased() }
            .filter { $0.count >= 2 && !stopWords.contains($0) }
            .map(stem)
    }

    /// A light suffix stemmer: enough that "issues" finds `create_issue` and "listing" finds `list_files`.
    static func stem(_ word: String) -> String {
        if word.count > 4, word.hasSuffix("ies") { return String(word.dropLast(3)) + "y" }
        if word.count > 5, word.hasSuffix("ing") { return String(word.dropLast(3)) }
        if word.count > 4, word.hasSuffix("ed"), !word.hasSuffix("eed") { return String(word.dropLast(2)) }
        if word.count > 4, word.hasSuffix("sses") || word.hasSuffix("xes") || word.hasSuffix("ches") || word.hasSuffix("shes") {
            return String(word.dropLast(2))
        }
        if word.count > 3, word.hasSuffix("s"), !word.hasSuffix("ss"), !word.hasSuffix("us") { return String(word.dropLast()) }
        return word
    }
}

/// BM25F over a candidate pool: per-field term frequencies are weighted, summed, and saturated once.
private struct SearchIndex {
    private struct Document {
        var weightedFrequencies: [String: Double]
        var weightedLength: Double
    }

    private static let k1 = 1.2
    private static let b = 0.75
    private static let nameWeight = 3.0
    private static let hintWeight = 2.0
    private static let descriptionWeight = 1.0
    private static let parameterWeight = 0.75

    private let documents: [Document]
    private let documentFrequency: [String: Int]
    private let averageLength: Double

    init(_ candidates: [DeferredToolCandidate]) {
        var frequency: [String: Int] = [:]
        documents = candidates.map { candidate in
            var weighted: [String: Double] = [:]
            var length = 0.0
            let fields: [(String, Double)] = [
                (candidate.name, Self.nameWeight),
                (candidate.searchHint ?? "", Self.hintWeight),
                (candidate.description, Self.descriptionWeight),
                (candidate.parameterText, Self.parameterWeight),
            ]
            for (text, weight) in fields {
                let terms = SearchText.terms(text)
                length += Double(terms.count) * weight
                for term in terms { weighted[term, default: 0] += weight }
            }
            for term in weighted.keys { frequency[term, default: 0] += 1 }
            return Document(weightedFrequencies: weighted, weightedLength: length)
        }
        documentFrequency = frequency
        let total = documents.reduce(0) { $0 + $1.weightedLength }
        averageLength = documents.isEmpty ? 1 : max(1, total / Double(documents.count))
    }

    func score(_ position: Int, terms: Set<String>) -> Double {
        let document = documents[position]
        let count = Double(documents.count)
        return terms.reduce(0) { total, term in
            guard let tf = document.weightedFrequencies[term], tf > 0 else { return total }
            let df = Double(documentFrequency[term] ?? 0)
            let idf = log(1 + (count - df + 0.5) / (df + 0.5))
            let norm = Self.k1 * (1 - Self.b + Self.b * document.weightedLength / averageLength)
            return total + idf * tf * (Self.k1 + 1) / (tf + norm)
        }
    }
}

/// Decides which of a turn's offered tools are deferred: each tool's `loading`, with pins from deferred-by-default
/// sources admitted only within a shared byte budget.
enum DeferredToolPlacement {
    /// Bytes of pinned definitions (name, description, schema) all deferred-by-default sources share.
    static let pinnedBudgetBytes = 8 * 1024

    struct Placement: Sendable, Equatable {
        var deferred: Set<String>
        /// Pinned tools that didn't fit the budget and stay deferred.
        var unfitPins: [String]
    }

    static func place(_ entries: [ToolRegistryEntry], budgetBytes: Int = pinnedBudgetBytes) -> Placement {
        var deferred = Set(entries.filter { $0.loading == .deferred }.map(\.name))
        let pins = entries.filter { $0.isPinnedFromDeferredSource }
        guard !pins.isEmpty else { return Placement(deferred: deferred, unfitPins: []) }
        let bySource = Dictionary(grouping: pins, by: { DeferredToolLoading.sourceGroup(for: $0) })
            .mapValues { $0.sorted { $0.name < $1.name } }
        let demand = bySource.mapValues { $0.reduce(0) { $0 + definitionBytes($1) } }
        // Max-min fair: sources asking for less than an equal share pass the rest on.
        var remaining = budgetBytes
        var sourcesLeft = bySource.count
        var unfit: [String] = []
        for source in bySource.keys.sorted(by: { demand[$0]! != demand[$1]! ? demand[$0]! < demand[$1]! : $0 < $1 }) {
            let share = remaining / max(1, sourcesLeft)
            var used = 0
            for entry in bySource[source] ?? [] {
                let size = definitionBytes(entry)
                if used + size <= share {
                    used += size
                } else {
                    deferred.insert(entry.name)
                    unfit.append(entry.name)
                }
            }
            remaining -= used
            sourcesLeft -= 1
        }
        return Placement(deferred: deferred, unfitPins: unfit.sorted())
    }

    static func definitionBytes(_ entry: ToolRegistryEntry) -> Int {
        let schemaBytes = entry.canonicalParametersSchema.flatMap { try? JSONEncoder().encode($0).count }
            ?? entry.definition.parameters.reduce(0) { $0 + $1.name.utf8.count + $1.description.utf8.count + $1.type.utf8.count }
        return entry.name.utf8.count + entry.description.utf8.count + schemaBytes
    }
}

extension ToolRegistryEntry {
    /// Pinned with `loading: eager` from a source whose tools are deferred by default.
    var isPinnedFromDeferredSource: Bool {
        declaredLoading == .eager && DeferredToolLoading.defaultLoading(transportKind: transportKind, source: source) == .deferred
    }
}

/// Each conversation's deferred-tool candidates from its latest turn snapshot, for `tool_search` to search.
actor DeferredToolCatalog {
    private var candidates: [UUID: [DeferredToolCandidate]] = [:]
    private var directoryTiers: [UUID: DeferredToolDirectory.Tier] = [:]
    /// Loaded since the candidates were taken.
    private var loaded: [UUID: Set<String>] = [:]
    private var reportedUnfitPins: Set<String> = []

    func setCandidates(
        _ candidates: [DeferredToolCandidate],
        directoryTier: DeferredToolDirectory.Tier? = nil,
        for conversationID: UUID
    ) {
        self.candidates[conversationID] = candidates.isEmpty ? nil : candidates
        directoryTiers[conversationID] = directoryTier
        loaded[conversationID] = nil
    }

    func markLoaded(_ names: Set<String>, for conversationID: UUID) {
        guard candidates[conversationID] != nil else { return }
        loaded[conversationID, default: []].formUnion(names)
    }

    /// The candidates nothing has loaded yet, which is what the model is told is left to find.
    func unloadedCandidates(for conversationID: UUID) -> [DeferredToolCandidate] {
        let loaded = loaded[conversationID] ?? []
        return candidates(for: conversationID).filter { !loaded.contains($0.name) }
    }

    func directoryTier(for conversationID: UUID) -> DeferredToolDirectory.Tier? {
        directoryTiers[conversationID]
    }

    func candidates(for conversationID: UUID) -> [DeferredToolCandidate] {
        candidates[conversationID] ?? []
    }

    /// The pins in `names` not reported before, so each unfit pin is logged once per process.
    func newlyUnfitPins(_ names: [String]) -> [String] {
        names.filter { reportedUnfitPins.insert($0).inserted }
    }
}

/// How a deferred tool came to be loaded.
enum DeferredToolLoadTrigger: String, Sendable, Codable {
    case search
    case directCall = "direct-call"
}

/// `tool_search`: finds deferred tools and loads them into the conversation, so their schemas reach the prompt only
/// when the model asks.
struct ToolSearchToolProvider: ToolProvider {
    let resolveConversationID: @Sendable () -> UUID?
    let catalog: DeferredToolCatalog
    /// Records the names as loaded for the conversation, with the queries that found them.
    let load: @Sendable (UUID, [String], [String]) async -> Void
    let logger: Logger?

    init(
        resolveConversationID: @escaping @Sendable () -> UUID?,
        catalog: DeferredToolCatalog,
        logger: Logger? = nil,
        load: @escaping @Sendable (UUID, [String], [String]) async -> Void
    ) {
        self.resolveConversationID = resolveConversationID
        self.catalog = catalog
        self.logger = logger
        self.load = load
    }

    static let defaultLimit = 5

    var name: String { "ToolSearchToolProvider" }

    func availableTools() async -> [ToolDefinition] {
        [Self.definition]
    }

    static let definition = ToolDefinition(
        name: DeferredToolLoading.searchToolName,
        description: """
            Find tools that are not loaded yet and load them. Some tools are kept out of your tool list until you \
            search for them; the system prompt lists what can be found. Search when none of your tools fits the job, \
            and prefer a loaded tool that does the job directly. Every match is loaded at once and becomes callable on \
            your next step, not in this one.
            """,
        parameters: [
            ToolDefinition.Parameter(
                name: "query",
                description: "What you need to do, in a few words, such as \"click through a desktop app\". Pass an array to search for several things at once. An exact tool name loads just that tool.",
                type: "string",
                required: true
            ),
            ToolDefinition.Parameter(
                name: "limit",
                description: "Most tools to load per query. Default 5.",
                type: "integer",
                required: false
            ),
        ],
        type: .function
    )

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        guard toolCall.name == DeferredToolLoading.searchToolName else {
            return ToolResult(success: false, content: "", toolCallId: toolCall.id, error: "Unknown tool \(toolCall.name)")
        }
        let queries = Self.queries(in: toolCall.arguments)
        guard !queries.isEmpty else {
            return ToolResult(success: false, content: "Give a query describing the tool you need.", toolCallId: toolCall.id, error: "empty query")
        }
        guard let conversationID = resolveConversationID() else {
            return ToolResult(success: false, content: "No conversation to load tools into.", toolCallId: toolCall.id, error: "no conversation")
        }
        let limit = Self.int("limit", in: toolCall.arguments) ?? Self.int("max_results", in: toolCall.arguments) ?? Self.defaultLimit
        let candidates = await catalog.candidates(for: conversationID)
        let matches = DeferredToolLoading.rank(candidates, queries: queries, limit: limit)
        guard !matches.isEmpty else {
            logger?.info("[ToolSearch] no match conversation=\(conversationID) queries=\(queries.joined(separator: " | "))")
            let unloaded = await catalog.unloadedCandidates(for: conversationID)
            return ToolResult(success: true, content: Self.noMatchText(queries: queries, unloaded: unloaded), toolCallId: toolCall.id)
        }
        await load(conversationID, matches.map(\.name), queries)
        let lines = matches.map { "- \($0.name): \(Self.firstSentence($0.description))" }
        return ToolResult(
            success: true,
            content: "Loaded \(matches.count == 1 ? "1 tool" : "\(matches.count) tools"). Call them on your next step.\n" + lines.joined(separator: "\n"),
            toolCallId: toolCall.id
        )
    }

    func effectClass(for definition: ToolDefinition) async -> ToolEffectClass { .readOnly }
    func executionParallelHint(for definition: ToolDefinition) async -> ToolExecutionParallelHint { .serialOnly }

    /// `query` takes one string or several; the flat parameter list can't say so.
    func rawSchema(for definition: ToolDefinition) async -> JSON? {
        guard definition.name == DeferredToolLoading.searchToolName else { return nil }
        let queryDescription = Self.definition.parameters.first { $0.name == "query" }?.description ?? ""
        let limitDescription = Self.definition.parameters.first { $0.name == "limit" }?.description ?? ""
        return .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object([
                    "description": .string(queryDescription),
                    "anyOf": .array([
                        .object(["type": .string("string")]),
                        .object(["type": .string("array"), "items": .object(["type": .string("string")]), "minItems": .integer(1)]),
                    ]),
                ]),
                "limit": .object(["type": .string("integer"), "minimum": .integer(1), "description": .string(limitDescription)]),
            ]),
            "required": .array([.string("query")]),
        ])
    }

    /// A miss names the sources that are searchable, so a lexical miss isn't read as "no such capability".
    static func noMatchText(queries: [String], unloaded: [DeferredToolCandidate]) -> String {
        let quoted = queries.map { "\"\($0)\"" }.joined(separator: ", ")
        let groups = Dictionary(grouping: unloaded, by: \.source)
        guard !groups.isEmpty else {
            return "No tools match \(quoted). There are no tools left to load; use the tools you have."
        }
        let sources = groups.sorted { $0.key < $1.key }.map { source, tools in
            "- \(source) (\(DeferredToolDirectory.toolCount(tools.count)))"
                + (DeferredToolDirectory.sourceSummary(of: tools).map { ": \($0)" } ?? "")
        }
        return "No tools match \(quoted). Tools that can still be loaded come from:\n" + sources.joined(separator: "\n")
            + "\nTry other words, or a tool name."
    }

    static func queries(in arguments: JSON) -> [String] {
        guard case .object(let fields) = arguments else { return [] }
        let raw: [String]
        switch fields["query"] {
        case .string(let value)?:
            raw = [value]
        case .array(let values)?:
            raw = values.compactMap { if case .string(let value) = $0 { return value } else { return nil } }
        default:
            raw = []
        }
        return raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func int(_ key: String, in arguments: JSON) -> Int? {
        guard case .object(let fields) = arguments else { return nil }
        switch fields[key] {
        case .integer(let value)?: return value
        case .double(let value)? where value.rounded() == value: return Int(value)
        case .string(let value)?: return Int(value.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func firstSentence(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard let end = flat.range(of: ". ") else { return flat }
        return String(flat[..<end.lowerBound]) + "."
    }
}
