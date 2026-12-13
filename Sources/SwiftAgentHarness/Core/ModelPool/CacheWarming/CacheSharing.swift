import Foundation
import Logging
import SwiftAgentKit

/// Each conversation's last real request, kept so the harness's own calls on it can go as its next request and read
/// the prefix it already paid for.
actor CacheSharingRequestBook {
    static let shared = CacheSharingRequestBook()

    struct Entry: Sendable {
        var request: CacheWarmCapturedRequest
        var touch: CacheTouch
        var promptTokens: Int
    }

    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private let capacity: Int

    init(capacity: Int = 256) {
        self.capacity = capacity
    }

    func record(conversationID: UUID, request: CacheWarmCapturedRequest, touch: CacheTouch, promptTokens: Int) {
        if entries[conversationID] == nil { order.append(conversationID) }
        entries[conversationID] = Entry(request: request, touch: touch, promptTokens: promptTokens)
        while order.count > capacity { entries[order.removeFirst()] = nil }
    }

    /// The request to share, while its cache entry is still alive.
    func warmRequest(conversationID: UUID, now: Date = Date()) -> Entry? {
        guard let entry = entries[conversationID], let expiry = entry.touch.expiresAt, now < expiry else { return nil }
        return entry
    }

    func forget(conversationID: UUID) {
        entries[conversationID] = nil
        order.removeAll { $0 == conversationID }
    }
}

/// The compaction summary sent as the conversation's next normal request plus one appended instruction, when its
/// cache is warm; the aux summarizer otherwise. The instruction carries no cache marker and is never replayed.
struct CacheSharingCompactionSummarizer: ContextCompactionSummarizing {
    let fallback: any ContextCompactionSummarizing
    let book: CacheSharingRequestBook
    var precomputed: PrecomputedSummaryStore? = nil
    let logger: Logger?
    var now: @Sendable () -> Date = { Date() }

    func summarizeMiddle(messages: [Message], maxMessages: Int, debugOutputPath: String?) async throws -> [Message] {
        try await fallback.summarizeMiddle(messages: messages, maxMessages: maxMessages, debugOutputPath: debugOutputPath)
    }

    func summarizeMiddle(
        messages: [Message],
        maxMessages: Int,
        debugOutputPath: String?,
        customInstructionsOverride: String?,
        identifierPreservationPolicy: ContextCompactionIdentifierPreservationPolicy?,
        previousSummaryText: String?,
        providerPreCompressNotes: String?,
        summaryBudgetTokens: Int,
        maxOutputTokens: Int,
        ownerAccountID: UUID?,
        conversationID: UUID?
    ) async throws -> [Message] {
        func aux() async throws -> [Message] {
            try await fallback.summarizeMiddle(
                messages: messages,
                maxMessages: maxMessages,
                debugOutputPath: debugOutputPath,
                customInstructionsOverride: customInstructionsOverride,
                identifierPreservationPolicy: identifierPreservationPolicy,
                previousSummaryText: previousSummaryText,
                providerPreCompressNotes: providerPreCompressNotes,
                summaryBudgetTokens: summaryBudgetTokens,
                maxOutputTokens: maxOutputTokens,
                ownerAccountID: ownerAccountID,
                conversationID: conversationID
            )
        }
        guard let conversationID else { return try await aux() }
        if let precomputed, let held = await precomputed.take(conversationID: conversationID, middleIDs: messages.map(\.id)) {
            logger?.info("[CacheSharing] committed the compaction summary computed while warm conversation=\(conversationID)")
            return held
        }
        guard let entry = await book.warmRequest(conversationID: conversationID, now: now()),
              let summary = await sharedSummary(
                  of: messages,
                  entry: entry,
                  budgetTokens: summaryBudgetTokens,
                  maxOutputTokens: maxOutputTokens,
                  customInstructions: customInstructionsOverride,
                  previousSummary: previousSummaryText,
                  preCompressNotes: providerPreCompressNotes,
                  conversationID: conversationID
              ) else {
            return try await aux()
        }
        return summary
    }

    /// The summary of `middle` sent as `entry`'s request plus one instruction, or nil when that can't share the
    /// prefix or gives no usable text.
    func sharedSummary(
        of middle: [Message],
        entry: CacheSharingRequestBook.Entry,
        budgetTokens: Int,
        maxOutputTokens: Int,
        customInstructions: String?,
        previousSummary: String?,
        preCompressNotes: String?,
        conversationID: UUID
    ) async -> [Message]? {
        guard let range = CacheSharedSummaryRequest.range(of: middle, in: entry.request.messages),
              !CacheSharedSummaryRequest.wouldOverflow(entry: entry, maxOutputTokens: maxOutputTokens) else {
            return nil
        }
        let instruction = CacheSharedSummaryRequest.instruction(
            from: entry.request.messages[range.lowerBound],
            through: entry.request.messages[range.upperBound],
            budgetTokens: budgetTokens,
            customInstructions: customInstructions,
            previousSummary: previousSummary,
            preCompressNotes: preCompressNotes
        )
        do {
            let response = try await ModelInvocationTaskContext.$isCacheSharedSideRequest.withValue(true) {
                try await entry.request.llm.send(entry.request.messages + [instruction], config: entry.request.config)
            }
            let summary = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard response.toolCalls.isEmpty, !summary.isEmpty else {
                logger?.info("[CacheSharing] summary request returned no usable text; using the aux summarizer conversation=\(conversationID)")
                return nil
            }
            logger?.info("[CacheSharing] compaction summary read the conversation's cached prefix conversation=\(conversationID)")
            return [Message(id: UUID(), role: .assistant, content: summary, timestamp: now(), toolCalls: [])]
        } catch {
            logger?.warning("[CacheSharing] summary request failed; using the aux summarizer conversation=\(conversationID): \(error)")
            return nil
        }
    }
}

enum CacheSharedSummaryRequest {
    /// Where the slice to summarize sits in the shared request, when all of it is in the cached prefix.
    static func range(of middle: [Message], in shared: [Message]) -> ClosedRange<Int>? {
        let index = Dictionary(shared.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let positions = middle.compactMap { index[$0.id] }
        guard !middle.isEmpty, positions.count == middle.count, let first = positions.min(), let last = positions.max() else { return nil }
        return first...last
    }

    /// Overflow recovery can't share the cache: the prefix is the problem.
    static func wouldOverflow(entry: CacheSharingRequestBook.Entry, maxOutputTokens: Int) -> Bool {
        guard let limit = entry.request.model.maxContextLength, entry.promptTokens > 0 else { return false }
        return entry.promptTokens + maxOutputTokens + 1024 > limit
    }

    static func instruction(
        from first: Message,
        through last: Message,
        budgetTokens: Int,
        customInstructions: String?,
        previousSummary: String?,
        preCompressNotes: String?
    ) -> Message {
        var lines = [
            "<compaction-request>",
            "Write a summary of the conversation above, from the message that begins \(quote(first)) through the message that begins \(quote(last)). It replaces those messages, so keep every decision, open question, file path, identifier and outstanding task they hold. Messages after that range are kept as they are; don't summarize them.",
            "Answer with the summary only, in about \(budgetTokens) tokens or fewer. Don't call any tools.",
        ]
        if let previousSummary, !previousSummary.isEmpty {
            lines.append("Fold this earlier summary into yours:\n\(previousSummary)")
        }
        if let preCompressNotes, !preCompressNotes.isEmpty {
            lines.append(preCompressNotes)
        }
        if let customInstructions, !customInstructions.isEmpty {
            lines.append(customInstructions)
        }
        lines.append("</compaction-request>")
        return Message(id: UUID(), role: .user, content: lines.joined(separator: "\n"), timestamp: Date(), toolCalls: [])
    }

    private static func quote(_ message: Message) -> String {
        let flat = message.content.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let head = flat.isEmpty ? "(\(message.role.rawValue) message with no text)" : String(flat.prefix(80))
        return "“\(head)”"
    }
}

/// Summaries computed while a conversation's cache was warm, held in memory until its next request.
///
/// On that request the held summary is committed as a compaction if the cache has expired by then, and discarded if
/// it is still warm. Any newer real request discards it too: the conversation has moved since it was generated.
actor PrecomputedSummaryStore {
    static let shared = PrecomputedSummaryStore()

    struct Held: Sendable {
        var middleIDs: [UUID]
        var summary: [Message]
        var heldAt: Date
    }

    private var held: [UUID: Held] = [:]

    func hold(conversationID: UUID, middleIDs: [UUID], summary: [Message], at date: Date = Date()) {
        held[conversationID] = Held(middleIDs: middleIDs, summary: summary, heldAt: date)
    }

    func hasHeld(conversationID: UUID) -> Bool { held[conversationID] != nil }

    /// Takes the held summary when it covers exactly this slice; a different slice means the projection moved.
    func take(conversationID: UUID, middleIDs: [UUID]) -> [Message]? {
        guard let entry = held.removeValue(forKey: conversationID), entry.middleIDs == middleIDs else { return nil }
        return entry.summary
    }

    func discard(conversationID: UUID) {
        held[conversationID] = nil
    }
}

/// When an interactive conversation goes idle with a large context, sends compaction's summary request shortly
/// before its cache entry expires, while it still reads the cached prefix, and holds the result.
actor CompactionPrecomputer {
    struct Candidate: Sendable {
        var conversationID: UUID
        var entry: CacheSharingRequestBook.Entry
        var compaction: ContextCompactionConfiguration
        var interactive: Bool
    }

    private let summarizer: CacheSharingCompactionSummarizer
    private let store: PrecomputedSummaryStore
    private let sleep: @Sendable (Double) async throws -> Void
    private let now: @Sendable () -> Date
    private let logger: Logger?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generation: [UUID: Int] = [:]
    var enabled = false
    /// Smallest prompt worth summarizing ahead of time, in tokens.
    var minimumPromptTokens = 20_000
    /// Time left before expiry at which the summary is sent.
    var leadSeconds: Double = 30

    init(
        summarizer: CacheSharingCompactionSummarizer,
        store: PrecomputedSummaryStore,
        logger: Logger? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.summarizer = summarizer
        self.store = store
        self.logger = logger
        self.now = now
        self.sleep = sleep
    }

    func configure(enabled: Bool, minimumPromptTokens: Int = 20_000, leadSeconds: Double = 30) {
        self.enabled = enabled
        self.minimumPromptTokens = minimumPromptTokens
        self.leadSeconds = leadSeconds
        if !enabled { for id in Array(tasks.keys) { cancel(conversationID: id) } }
    }

    /// A real request started: whatever was scheduled or held no longer matches the conversation.
    func noteRealRequestStarted(conversationID: UUID) async {
        cancel(conversationID: conversationID)
    }

    func noteIdleStarted(_ candidate: Candidate) {
        cancel(conversationID: candidate.conversationID)
        guard enabled, candidate.interactive, candidate.compaction.enabled,
              candidate.entry.promptTokens >= minimumPromptTokens,
              let expiry = candidate.entry.touch.expiresAt else { return }
        let fireAt = expiry.addingTimeInterval(-leadSeconds)
        let token = (generation[candidate.conversationID] ?? 0) + 1
        generation[candidate.conversationID] = token
        tasks[candidate.conversationID] = Task { [weak self] in
            await self?.run(candidate, fireAt: fireAt, token: token)
        }
    }

    func isScheduled(conversationID: UUID) -> Bool { tasks[conversationID] != nil }

    private func cancel(conversationID: UUID) {
        generation[conversationID] = (generation[conversationID] ?? 0) + 1
        tasks.removeValue(forKey: conversationID)?.cancel()
    }

    private func run(_ candidate: Candidate, fireAt: Date, token: Int) async {
        let delay = fireAt.timeIntervalSince(now())
        if delay > 0 {
            do { try await sleep(delay) } catch { return }
        }
        guard generation[candidate.conversationID] == token, !Task.isCancelled else { return }
        let id = candidate.conversationID
        let messages = candidate.entry.request.messages
        let (_, transcript) = ContextCompactionCheckpointSupport.partitionForCompaction(messages)
        let limit = candidate.entry.request.model.maxContextLength ?? candidate.compaction.fallbackContextLimitTokens
        let middle = ContextCompactionCheckpointSupport.rawMiddle(from: transcript, config: candidate.compaction, modelContextLimitTokens: limit)
        guard !middle.isEmpty else { return }
        let summary = await summarizer.sharedSummary(
            of: middle,
            entry: candidate.entry,
            budgetTokens: ContextCompactionPolicy.resolvedSummaryBudgetTokens(
                tokensCompressed: ContextCompactionPolicy.estimatedTotalPromptTokens(messages: middle, charactersPerToken: candidate.compaction.charactersPerToken),
                config: candidate.compaction
            ),
            maxOutputTokens: candidate.compaction.resolvedSummarizerMaxOutputTokens,
            customInstructions: nil,
            previousSummary: nil,
            preCompressNotes: nil,
            conversationID: id
        )
        guard generation[id] == token, let summary else { return }
        await store.hold(conversationID: id, middleIDs: middle.map(\.id), summary: summary, at: now())
        tasks[id] = nil
        logger?.info("[CacheSharing] held a compaction summary computed while warm conversation=\(id) middle=\(middle.count)")
    }
}
