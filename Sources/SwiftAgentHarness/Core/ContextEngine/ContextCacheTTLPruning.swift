import Foundation
import SwiftAgentKit

/// Tool results a TTL pruning pass cleared, to be persisted as a `ToolResultTrim` checkpoint so later requests keep
/// the same prefix.
struct ContextCacheTTLPruningTrim: Sendable, Equatable {
    var coveredMessageIDs: [UUID]
    var trimmedToolCallIDs: [String]
}

struct ContextCacheTTLPruningOutcome: Sendable {
    var messages: [Message]
    var transformationKind: CacheProjectionTransformationKind
    /// Trims made by this pass; nil when it only replayed earlier ones.
    var newTrim: ContextCacheTTLPruningTrim?
}

enum ContextCacheTTLPruning: Sendable {
    /// Marks `ToolResultTrim` checkpoints written by TTL pruning, apart from tool-result middleware trims.
    static let checkpointConfigFingerprint = "context_pruning_cache_ttl_v1"

    static func deterministicReferenceInstant(from messages: [Message]) -> Date {
        messages.map(\.timestamp).max() ?? .distantPast
    }

    /// Tool call ids every earlier TTL pruning pass cleared, from checkpoints at or below the frontier.
    static func persistedTrimmedToolCallIDs(
        events: [CachedConversationEvent],
        frontierEventID: Int?
    ) -> Set<String> {
        let kind = ConversationEventKind.toolResultTrimCheckpoint.rawValue
        let frontier = frontierEventID ?? (events.map(\.eventID).max() ?? 0)
        let floor = DerivedArtifactContractMatrix.invalidationFloor(events: events, forPersistedKind: kind)
        var trimmed: Set<String> = []
        for event in events where event.kind == kind && event.eventID > floor {
            guard let wire = ConversationEventCodec.decode(ToolResultTrimCheckpointWire.self, from: event.payloadJSON),
                  wire.schemaVersion == ToolResultTrimCheckpointWire.currentSchemaVersion,
                  wire.configFingerprint == checkpointConfigFingerprint,
                  wire.basedOnEventID <= frontier
            else { continue }
            trimmed.formUnion(wire.trimmedToolCallIds)
        }
        return trimmed
    }

    /// Replays earlier trims, then, when the cache is past its TTL, clears more stale results.
    ///
    /// Earlier trims are part of the cached prefix from the request after they were made, so they are replayed
    /// whatever the gap; recomputing them from the gap alone would restore the results once the cache was warm again
    /// and rewrite the prefix a second time.
    static func apply(
        messages: [Message],
        policy: ContextPruningPolicy,
        lastLLMDate: Date?,
        reportedTTLSeconds: Double?,
        referenceInstant: Date,
        toolCallResolutionContext: [Message],
        persistedTrimmedToolCallIDs: Set<String>
    ) -> ContextCacheTTLPruningOutcome {
        guard policy.mode == .cacheTTL else {
            return ContextCacheTTLPruningOutcome(messages: messages, transformationKind: .cacheNeutral, newTrim: nil)
        }
        let replayed = replaying(persistedTrimmedToolCallIDs, in: messages)
        let fresh = applyIfNeeded(
            messages: replayed,
            policy: policy,
            lastLLMDate: lastLLMDate,
            ttlSeconds: reportedTTLSeconds,
            referenceInstant: referenceInstant,
            toolCallResolutionContext: toolCallResolutionContext
        )
        guard fresh.transformationKind == .cacheEditing else {
            return ContextCacheTTLPruningOutcome(messages: replayed, transformationKind: .cacheNeutral, newTrim: nil)
        }
        let placeholder = ContextCompactionToolResultPruning.clearedToolResultContentPlaceholder
        var covered: [UUID] = []
        var toolCallIDs: [String] = []
        for (before, after) in zip(replayed, fresh.messages)
        where before.content != placeholder && after.content == placeholder {
            covered.append(after.id)
            if let id = after.toolCallId { toolCallIDs.append(id) }
        }
        let trim = toolCallIDs.isEmpty ? nil : ContextCacheTTLPruningTrim(coveredMessageIDs: covered, trimmedToolCallIDs: toolCallIDs)
        return ContextCacheTTLPruningOutcome(messages: fresh.messages, transformationKind: .cacheEditing, newTrim: trim)
    }

    private static func replaying(_ trimmed: Set<String>, in messages: [Message]) -> [Message] {
        guard !trimmed.isEmpty else { return messages }
        let placeholder = ContextCompactionToolResultPruning.clearedToolResultContentPlaceholder
        return messages.map { message in
            guard message.role == .tool,
                  let id = message.toolCallId, trimmed.contains(id),
                  message.content != placeholder
            else { return message }
            return cleared(message, placeholder: placeholder)
        }
    }

    private static func cleared(_ message: Message, placeholder: String) -> Message {
        Message(
            id: message.id,
            role: message.role,
            content: placeholder,
            timestamp: message.timestamp,
            images: message.images,
            toolCalls: message.toolCalls,
            toolCallId: message.toolCallId,
            responseFormat: message.responseFormat
        )
    }

    static func applyIfNeeded(
        messages: [Message],
        policy: ContextPruningPolicy,
        lastLLMDate: Date?,
        ttlSeconds reportedTTL: Double? = nil,
        referenceInstant: Date,
        toolCallResolutionContext: [Message]
    ) -> (messages: [Message], transformationKind: CacheProjectionTransformationKind) {
        guard policy.mode == .cacheTTL,
              let ttl = reportedTTL ?? policy.ttlSeconds, ttl > 0,
              let lastLLMDate
        else {
            return (messages, .cacheNeutral)
        }
        guard referenceInstant.timeIntervalSince(lastLLMDate) >= ttl else {
            return (messages, .cacheNeutral)
        }

        let toolCallIdToCall = ContextCompactionToolResultPruning.toolCallIdToCallMap(
            resolutionContext: toolCallResolutionContext,
            messages: messages
        )
        let placeholder = ContextCompactionToolResultPruning.clearedToolResultContentPlaceholder
        let ageCutoff = referenceInstant.addingTimeInterval(-ttl)
        let keepRecent = max(0, policy.keepRecentToolResults)

        var toolIndices: [Int] = []
        for (index, message) in messages.enumerated() where message.role == .tool {
            guard message.content != placeholder,
                  let toolCallID = message.toolCallId, !toolCallID.isEmpty,
                  let toolCall = toolCallIdToCall[toolCallID]
            else { continue }
            if let targetTools = policy.targetTools, !targetTools.contains(toolCall.name) {
                continue
            }
            toolIndices.append(index)
        }
        let protectedIndices = Set(toolIndices.suffix(keepRecent))

        var indicesToClear: Set<Int> = []
        for index in toolIndices where !protectedIndices.contains(index) {
            if messages[index].timestamp <= ageCutoff {
                indicesToClear.insert(index)
            }
        }
        guard !indicesToClear.isEmpty else {
            return (messages, .cacheNeutral)
        }

        var output = Array(messages)
        for index in indicesToClear {
            output[index] = cleared(output[index], placeholder: placeholder)
        }
        return (output, .cacheEditing)
    }
}
