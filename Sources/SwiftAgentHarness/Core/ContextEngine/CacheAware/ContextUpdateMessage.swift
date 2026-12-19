import EasyJSON
import Foundation
import SwiftAgentKit

/// A tool definition as it was advertised, kept by value in a pin or an update.
struct PinnedToolDefinition: Codable, Sendable, Equatable, Hashable {
    var name: String
    var description: String
    /// The parameters schema as sent to the provider.
    var parametersJSON: String
    /// The whole definition as registered.
    var definitionJSON: String?
    var strict: Bool?
}

/// A change to the pinned prompt, tools or effort, from one point in the history on.
struct ContextUpdate: Sendable, Equatable {
    /// Changed sections in prompt order; nil text removes the section.
    var sections: [(name: String, text: String?)] = []
    var toolsAdded: [PinnedToolDefinition] = []
    var toolsRemoved: [String] = []
    var effort: String?

    var isEmpty: Bool { sections.isEmpty && toolsAdded.isEmpty && toolsRemoved.isEmpty && effort == nil }

    static func == (lhs: ContextUpdate, rhs: ContextUpdate) -> Bool {
        lhs.sections.map(\.name) == rhs.sections.map(\.name)
            && lhs.sections.map(\.text) == rhs.sections.map(\.text)
            && lhs.toolsAdded == rhs.toolsAdded
            && lhs.toolsRemoved == rhs.toolsRemoved
            && lhs.effort == rhs.effort
    }
}

/// A change appended to the history as rendered. Replay never re-renders it from current configuration.
enum ContextUpdateMessage {
    static let openingTag = "<context-update>"
    static let closingTag = "</context-update>"
    static let lead = "The system prompt changed from here on. Each section below replaces the section of the same name; a removed section no longer applies."

    static func isUpdate(_ message: Message) -> Bool {
        message.role == .system && message.content.hasPrefix(openingTag)
    }

    static func render(_ update: ContextUpdate) -> String {
        var lines = [openingTag, lead]
        for section in update.sections {
            if let text = section.text {
                lines.append("<section name=\"\(section.name)\">")
                lines.append(text)
                lines.append("</section>")
            } else {
                lines.append("<section name=\"\(section.name)\" removed=\"true\"></section>")
            }
        }
        if !update.toolsAdded.isEmpty, let data = try? JSONEncoder.sortedKeys.encode(update.toolsAdded), let json = String(data: data, encoding: .utf8) {
            lines.append("<tools-added>")
            lines.append(json)
            lines.append("</tools-added>")
        }
        if !update.toolsRemoved.isEmpty {
            lines.append("<tools-removed>\(update.toolsRemoved.joined(separator: ", "))</tools-removed>")
        }
        if let effort = update.effort {
            lines.append("<effort>\(effort)</effort>")
        }
        lines.append(closingTag)
        return lines.joined(separator: "\n")
    }

    static func message(_ update: ContextUpdate, id: UUID = UUID(), at date: Date = Date()) -> Message {
        HarnessInjectedMessageMetadata.systemMessage(id: id, content: render(update), timestamp: date)
    }

    /// Reads an update back from its rendered form.
    static func parse(_ content: String) -> ContextUpdate? {
        guard content.hasPrefix(openingTag), content.hasSuffix(closingTag) else { return nil }
        var update = ContextUpdate()
        var lines = content.components(separatedBy: "\n").dropFirst().dropLast()
        if lines.first == lead { lines = lines.dropFirst() }
        var iterator = lines.makeIterator()
        while let line = iterator.next() {
            if line.hasPrefix("<section name=\""), let name = attribute("name", in: line) {
                if line.contains("removed=\"true\"") {
                    update.sections.append((name, nil))
                    continue
                }
                var body: [String] = []
                while let next = iterator.next(), next != "</section>" { body.append(next) }
                update.sections.append((name, body.joined(separator: "\n")))
            } else if line == "<tools-added>" {
                var body: [String] = []
                while let next = iterator.next(), next != "</tools-added>" { body.append(next) }
                update.toolsAdded = (try? JSONDecoder().decode([PinnedToolDefinition].self, from: Data(body.joined(separator: "\n").utf8))) ?? []
            } else if line.hasPrefix("<tools-removed>") {
                let inner = line.dropFirst("<tools-removed>".count).dropLast("</tools-removed>".count)
                update.toolsRemoved = inner.components(separatedBy: ", ").filter { !$0.isEmpty }
            } else if line.hasPrefix("<effort>") {
                update.effort = String(line.dropFirst("<effort>".count).dropLast("</effort>".count))
            }
        }
        return update
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let start = line.range(of: "\(name)=\"") else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

extension JSONEncoder {
    static var sortedKeys: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
