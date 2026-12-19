import Foundation
import Logging
import SwiftAgentKit
import Synchronization

/// The last-line guard for history written before results were projected where they entered the harness: when a
/// request is built, tool results a provider would reject (an empty result, an image without bytes or with bytes
/// that aren't an image) become the same markers the projection produces. Stored history is left as it is.
enum ToolResultRequestGuard {
    struct Repair: Sendable, Equatable {
        var emptyResults = 0
        var malformedImages = 0

        var isEmpty: Bool { emptyResults == 0 && malformedImages == 0 }
    }

    static func guarding(_ messages: [Message]) -> (messages: [Message], repair: Repair) {
        var repair = Repair()
        let guarded = messages.map { message -> Message in
            guard message.role == .tool else { return message }
            var markers: [String] = []
            let images = message.images.filter { image in
                guard let marker = marker(for: image) else { return true }
                markers.append(marker)
                repair.malformedImages += 1
                return false
            }
            var content = message.content
            if !markers.isEmpty {
                content = ([content].filter { !$0.isEmpty } + markers).joined(separator: "\n")
            }
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, images.isEmpty {
                content = MCPResultProjector.completedEmptyText
                repair.emptyResults += 1
            }
            guard content != message.content || images.count != message.images.count else { return message }
            return Message(
                id: message.id,
                role: message.role,
                content: content,
                timestamp: message.timestamp,
                images: images,
                toolCalls: message.toolCalls,
                toolCallId: message.toolCallId,
                responseFormat: message.responseFormat,
                inputTrustRaw: message.inputTrustRaw
            )
        }
        return (guarded, repair)
    }

    private static func marker(for image: Message.Image) -> String? {
        if let data = image.imageData {
            return ToolResultInlineImageSanitizer.inferMime(from: data) == nil ? "[image omitted: data is not an image]" : nil
        }
        // An image kept by path is loaded by the adapter; only one with neither bytes nor a path is malformed.
        return image.path == nil ? "[image omitted: malformed block]" : nil
    }
}

/// Remembers which conversations already logged a guard repair, so each logs it once.
final class ToolResultRequestGuardLog: Sendable {
    static let shared = ToolResultRequestGuardLog()

    private let logged = Mutex<Set<UUID>>([])

    func shouldLog(conversationID: UUID) -> Bool {
        logged.withLock { $0.insert(conversationID).inserted }
    }

    func log(_ repair: ToolResultRequestGuard.Repair, conversationID: UUID?, logger: Logger?) {
        guard !repair.isEmpty, let logger else { return }
        if let conversationID, !shouldLog(conversationID: conversationID) { return }
        logger.warning(
            "[ToolResultRequestGuard] repaired stored tool results for this request: empty=\(repair.emptyResults) malformedImages=\(repair.malformedImages)"
        )
    }
}
