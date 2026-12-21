import Foundation
import SwiftAgentKit

/// Per-message effort markers: history replays byte-identically, and only the tail changes when the level moves.
///
/// Each reply's effort is the level in force when it was generated: the series' pinned effort, as later updates
/// changed it. A marker precedes each historical reply with that level, and the request ends with one for the
/// current level.
enum EffortMarkers {
    static let openingTag = "<effort-marker"

    static func label(for config: ThinkingConfig) -> String {
        switch config {
        case .disabled: return ThinkingLevel.off.rawValue
        case .adaptive: return "adaptive"
        case .level(let level, _): return level.rawValue
        }
    }

    static func isMarker(_ message: Message) -> Bool {
        message.role == .system && message.content.hasPrefix(openingTag)
    }

    /// A marker's id derives from the reply it precedes, so replay renders the same bytes.
    static func marker(level: String, before replyID: UUID?, at date: Date) -> Message {
        let id = replyID.map { derivedID(from: $0) } ?? UUID()
        return HarnessInjectedMessageMetadata.systemMessage(id: id, content: "\(openingTag) level=\"\(level)\"/>", timestamp: date)
    }

    /// Inserts markers into a projected history that still holds its pins and updates.
    static func apply(to messages: [Message], current: String, now: Date = Date()) -> [Message] {
        var level: String?
        var result: [Message] = []
        result.reserveCapacity(messages.count * 2)
        for message in messages {
            if let pin = PromptSeriesPinMessage.parse(message) {
                level = pin.effort ?? level
            } else if ContextUpdateMessage.isUpdate(message), let update = ContextUpdateMessage.parse(message.content), let effort = update.effort {
                level = effort
            }
            if message.role == .assistant, let level {
                result.append(marker(level: level, before: message.id, at: message.timestamp))
            }
            result.append(message)
        }
        result.append(marker(level: current, before: nil, at: now))
        return result
    }

    private static func derivedID(from replyID: UUID) -> UUID {
        var bytes = replyID.uuid
        bytes.0 ^= 0x5A
        bytes.15 ^= 0xA5
        return UUID(uuid: bytes)
    }
}
