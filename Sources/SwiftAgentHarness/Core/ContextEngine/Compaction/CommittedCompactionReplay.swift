import Foundation
import SwiftAgentKit

/// Keeps a committed compaction in force on every later request, not only on the one that ran it.
enum CommittedCompactionReplay {
    /// The history with the latest committed compaction in place of the messages it covers, or `nil` when none
    /// applies. The result matches what the committing request sent, so the prefix it wrote keeps being read.
    static func view(
        of messages: [Message],
        conversation: ModelConversation,
        config: ContextCompactionConfiguration,
        events: [CachedConversationEvent],
        frontierEventID: Int?,
        modelContextLimitTokens: Int
    ) -> [Message]? {
        let transcript = ContextCompactionCheckpointSupport.transcriptForCompactionCoverage(messages)
        let segments = ContextCompactionCheckpointSupport.splitForCompaction(
            transcript, config: config, modelContextLimitTokens: modelContextLimitTokens
        )
        let focusQuery = config.focusedCompactionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let strategy = ContextCompactionPolicy.resolvedStrategy(
            config: config,
            branchParentConversationID: conversation.parentConversationID,
            explicitFocusQuery: focusQuery.isEmpty ? nil : focusQuery
        )
        guard let checkpoint = LatestValidConversationCheckpoint.latestValidCompaction(
            events: events,
            rawMiddle: segments.middle,
            config: config,
            expectedCompactionStrategyRawValue: strategy.rawValue,
            frontierEventID: frontierEventID
        )?.payload,
            !checkpoint.coveredMessageIDs.isEmpty,
            ContextCompactionCheckpointSupport.effectiveMiddle(rawMiddle: segments.middle, checkpoint: checkpoint).isIncremental
        else { return nil }
        let kept = Array(segments.middle.dropFirst(checkpoint.coveredMessageIDs.count)) + segments.tail
        let compacted: [Message]
        switch checkpoint.kind {
        case .summarized:
            guard let summary = checkpoint.syntheticMessages.first?.content else { return nil }
            compacted = withSummary(summary, kept: kept)
        case .pruned:
            compacted = checkpoint.syntheticMessages.map { $0.toMessage() } + kept
        }
        return restoringNotes(from: messages, in: segments.head + compacted)
    }

    private static func withSummary(_ persisted: String, kept: [Message]) -> [Message] {
        let prefix = ContextCompactionSummaryMessageAssembler.referenceOnlyPrefix
        let body = persisted.hasPrefix(prefix) ? String(persisted.dropFirst(prefix.count)) : persisted
        let assembled = ContextCompactionSummaryMessageAssembler.assemble(summaryBody: body, tail: kept)
        return assembled.mergedTail ?? assembled.messages + kept
    }

    /// Notes stored in the history: they keep their place in it, unlike notes injected for one request.
    static func isStoredNote(_ message: Message) -> Bool {
        InHistoryNoteEncoding.isInHistoryNote(message) || PromptSeriesPinMessage.isPin(message)
    }

    /// Puts the history's stored notes back after the messages they followed. Notes up to the end of a compacted
    /// stretch, those of its last message included, belong to the series the compaction ended and stay out.
    static func restoringNotes(from history: [Message], in output: [Message]) -> [Message] {
        guard history.contains(where: isStoredNote) else { return output }
        let present = Set(output.map(\.id))
        var leading: [Message] = []
        var notesByAnchor: [UUID: [Message]] = [:]
        var anchor: UUID?
        var anchorIsCompacted = false
        for message in history {
            if !isStoredNote(message) {
                anchor = message.id
                anchorIsCompacted = !present.contains(message.id)
                if anchorIsCompacted {
                    leading = []
                    notesByAnchor = [:]
                }
            } else if let anchor, !anchorIsCompacted {
                notesByAnchor[anchor, default: []].append(message)
            } else if anchor == nil {
                leading.append(message)
            }
        }
        return leading + output.flatMap { [$0] + (notesByAnchor[$0.id] ?? []) }
    }
}
