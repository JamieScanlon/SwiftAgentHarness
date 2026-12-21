import EasyJSON
import Foundation

/// Asks the person what an MCP server wants to know: one form field at a time, or a link to open. Esc declines.
///
/// The harness's heading names the server; everything under "The server says" is the server's own text.
public final class ElicitationDialogComponent: TUIComponent, Focusable {
    public let card: ElicitationCard
    public var isFocused: Bool = true
    public private(set) var entry = ""
    private var fieldIndex = 0
    private var content: [String: JSON] = [:]
    private var complaint: String?
    private var pendingAnswer: ElicitationAnswer?

    public static let maximumWidth = 72

    public init(card: ElicitationCard) {
        self.card = card
    }

    public func takeAnswer() -> ElicitationAnswer? {
        defer { pendingAnswer = nil }
        return pendingAnswer
    }

    private var field: ElicitationCard.Field? {
        card.fields.indices.contains(fieldIndex) ? card.fields[fieldIndex] : nil
    }

    public func render(width: Int) -> [String] {
        guard width >= 4 else {
            return [ANSITruncate.fit(ANSIStyle.dim("server question"), toWidth: max(0, width), ellipsis: "")]
        }
        let boxWidth = min(width, Self.maximumWidth)
        let innerWidth = boxWidth - 2
        var lines = [ANSIStyle.finishLine(DialogChrome.top(title: "MCP server question", width: boxWidth))]
        func add(_ text: String) {
            for wrapped in ANSIWrap.wrap(text, width: innerWidth) {
                lines.append(ANSIStyle.finishLine(DialogChrome.content(wrapped, width: boxWidth)))
            }
        }

        add(TUITextSanitizer.sanitizeSingleLine(card.heading))
        if let notice = card.notice { add(TUITextSanitizer.sanitizeSingleLine(notice)) }
        add(ANSIStyle.dim("The server says:"))
        add(TUITextSanitizer.sanitizeMultiline(card.untrustedMessage))
        if let url = card.url {
            add(TUITextSanitizer.sanitizeSingleLine(url))
            add(ANSIStyle.dim("Open the link, then Enter when you're done · Esc to decline"))
        } else if let field {
            let position = card.fields.count > 1 ? " (\(fieldIndex + 1) of \(card.fields.count))" : ""
            add(TUITextSanitizer.sanitizeSingleLine(field.label) + position + (field.required ? "" : ", optional"))
            if let description = field.description { add(ANSIStyle.dim(TUITextSanitizer.sanitizeMultiline(description))) }
            if let options = field.options {
                for (index, option) in options.enumerated() {
                    add("  \(index + 1). " + TUITextSanitizer.sanitizeSingleLine(option.label))
                }
            }
            if let complaint { add(complaint) }
            let prompt = "> " + entry
            var line = DialogChrome.content(ANSITruncate.truncate(prompt, toWidth: innerWidth), width: boxWidth)
            if isFocused {
                let column = min(ANSIWidth.visibleWidth(of: prompt), innerWidth - 1)
                line = embedCursorMarker(in: line, visibleColumn: DialogChrome.contentColumnOffset + column)
            }
            lines.append(ANSIStyle.finishLine(line))
            add(ANSIStyle.dim("\(hint(for: field)) · Enter to \(fieldIndex + 1 == card.fields.count ? "send" : "go on") · Esc to decline"))
        } else {
            add(ANSIStyle.dim("Enter to agree · Esc to decline"))
        }
        lines.append(ANSIStyle.finishLine(DialogChrome.bottom(width: boxWidth)))
        return lines
    }

    public func handleInput(_ data: String) {
        switch data {
        case "\r", "\n":
            submitEntry()
        case "\u{7F}", "\u{08}":
            if !entry.isEmpty { entry.removeLast() }
        default:
            // Arrow keys and other sequences carry no text.
            guard field != nil, card.url == nil, !data.hasPrefix("\u{1B}") else { return }
            entry += data.filter { character in
                character.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
            }
        }
    }

    public func invalidate() {}

    private func submitEntry() {
        guard card.url == nil, let field else {
            pendingAnswer = ElicitationAnswer(action: .accept, content: card.url == nil ? .object([:]) : nil)
            return
        }
        let typed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty {
            if let value = field.defaultValue?.easyJSON {
                content[field.name] = value
            } else if field.required {
                complaint = "This one is required."
                return
            }
        } else if let value = Self.value(of: typed, for: field) {
            content[field.name] = value
        } else {
            complaint = "That doesn't fit. \(hint(for: field))."
            return
        }
        complaint = nil
        entry = ""
        fieldIndex += 1
        if self.field == nil {
            pendingAnswer = ElicitationAnswer(action: .accept, content: .object(content))
        }
    }

    private func hint(for field: ElicitationCard.Field) -> String {
        let kind = switch field.type {
        case .boolean: "Type yes or no"
        case .integer: "Type a whole number"
        case .number: "Type a number"
        case .multiselect: "Type the numbers you want, separated by commas"
        case .string: field.options == nil ? "Type your answer" : "Type the number you want"
        }
        guard let value = field.defaultValue?.easyJSON else { return kind }
        return kind + " (empty: \(TUITextSanitizer.sanitizeSingleLine(Self.text(value))))"
    }

    private static func text(_ value: JSON) -> String {
        switch value {
        case .string(let text): return text
        case .integer(let number): return String(number)
        case .double(let number): return String(number)
        case .boolean(let flag): return flag ? "yes" : "no"
        case .array(let items): return items.map(text).joined(separator: ", ")
        case .object: return "{…}"
        }
    }

    static func value(of typed: String, for field: ElicitationCard.Field) -> JSON? {
        switch field.type {
        case .boolean:
            switch typed.lowercased() {
            case "y", "yes", "true": return .boolean(true)
            case "n", "no", "false": return .boolean(false)
            default: return nil
            }
        case .integer:
            return Int(typed).map(JSON.integer)
        case .number:
            return Int(typed).map(JSON.integer) ?? Double(typed).flatMap { $0.isFinite ? .double($0) : nil }
        case .string:
            guard let options = field.options else { return .string(typed) }
            return option(typed, in: options).map(JSON.string)
        case .multiselect:
            let picked = typed.split(separator: ",").map { option($0.trimmingCharacters(in: .whitespaces), in: field.options ?? []) }
            guard !picked.contains(nil) else { return nil }
            return .array(picked.compactMap { $0 }.map(JSON.string))
        }
    }

    /// An option by its number in the list, its value or its label.
    private static func option(_ typed: String, in options: [ElicitationCard.Option]) -> String? {
        if let exact = options.first(where: { $0.value == typed || $0.label.caseInsensitiveCompare(typed) == .orderedSame }) {
            return exact.value
        }
        guard let number = Int(typed), options.indices.contains(number - 1) else { return nil }
        return options[number - 1].value
    }
}
