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
        guard let conversationID,
              let entry = await book.warmRequest(conversationID: conversationID, now: now()),
              let range = CacheSharedSummaryRequest.range(of: messages, in: entry.request.messages),
              !CacheSharedSummaryRequest.wouldOverflow(entry: entry, maxOutputTokens: maxOutputTokens) else {
            return try await aux()
        }
        let instruction = CacheSharedSummaryRequest.instruction(
            from: entry.request.messages[range.lowerBound],
            through: entry.request.messages[range.upperBound],
            budgetTokens: summaryBudgetTokens,
            customInstructions: customInstructionsOverride,
            previousSummary: previousSummaryText,
            preCompressNotes: providerPreCompressNotes
        )
        do {
            let response = try await ModelInvocationTaskContext.$isCacheSharedSideRequest.withValue(true) {
                try await entry.request.llm.send(entry.request.messages + [instruction], config: entry.request.config)
            }
            let summary = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard response.toolCalls.isEmpty, !summary.isEmpty else {
                logger?.info("[CacheSharing] summary request returned no usable text; using the aux summarizer conversation=\(conversationID)")
                return try await aux()
            }
            logger?.info("[CacheSharing] compaction summary read the conversation's cached prefix conversation=\(conversationID)")
            return [Message(id: UUID(), role: .assistant, content: summary, timestamp: now(), toolCalls: [])]
        } catch {
            logger?.warning("[CacheSharing] summary request failed; using the aux summarizer conversation=\(conversationID): \(error)")
            return try await aux()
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
