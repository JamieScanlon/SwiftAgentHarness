import Foundation
import SwiftAgentKit

/// A change to the pinned prompt, tools or effort, appended to the history as rendered.
enum ContextUpdateMessage {
    static let openingTag = "<context-update>"
    static let closingTag = "</context-update>"

    static func isUpdate(_ message: Message) -> Bool {
        message.role == .system && message.content.hasPrefix(openingTag)
    }
}
