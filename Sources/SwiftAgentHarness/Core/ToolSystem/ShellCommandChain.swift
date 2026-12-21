import Foundation

/// Splits a shell command into its top-level segments, and says when that split can't be trusted to show every command.
struct ShellCommandChain: Equatable {
    /// Separated by `&&`, `|`, `;`, or newlines.
    private(set) var segments: [String] = []
    /// The command may run something that isn't a segment of its own, or is quoted in a way this doesn't follow.
    private(set) var hidesCommand = false
    /// A backslash escapes something outside single quotes.
    private(set) var hasEscapes = false

    init(_ command: String) {
        let characters = Array(command)
        // With a combining mark, a quote or separator is another character here and still itself to the shell.
        hidesCommand = characters.contains { character in
            character.unicodeScalars.count > 1 && character.unicodeScalars.first!.isASCII && !character.isLetter && character != "\r\n"
        }
        func next(_ index: Int) -> Character? { index + 1 < characters.count ? characters[index + 1] : nil }

        var current = ""
        var quote: Character?
        var index = 0
        func flush(_ segments: inout [String]) {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { segments.append(trimmed) }
            current = ""
        }

        while index < characters.count {
            let character = characters[index]
            defer { index += 1 }

            if character == "\\", quote != "'" {
                hasEscapes = true
                current.append(character)
                // The shell sees the carriage return escaped, and the line end after it.
                if next(index) == "\r\n" { hidesCommand = true } else if let escaped = next(index) {
                    current.append(escaped)
                    index += 1
                }
                continue
            }
            if quote != "'" {
                if character == "`" { hidesCommand = true }
                if character == "$", next(index) == "(" {
                    if let end = Self.endOfArithmetic(characters, from: index) {
                        current += String(characters[index...end])
                        index = end
                        continue
                    }
                    hidesCommand = true
                }
            }
            if let open = quote {
                if character == open { quote = nil }
                current.append(character)
                continue
            }

            switch character {
            case "'", "\"": quote = character
            case "\n", "\r\n", ";", "|":
                flush(&segments)
                continue
            case "&" where next(index) == "&":
                flush(&segments)
                index += 1
                continue
            case "&": hidesCommand = true
            // `$'…'` has escapes of its own.
            case "$" where next(index) == "'": hidesCommand = true
            // The body of a here-document is text, and its quotes don't pair up with the command's.
            case "<" where next(index) == "<": hidesCommand = true
            case "<", ">", "=": if next(index) == "(" { hidesCommand = true }
            // So is a comment.
            case "#" where index == 0 || characters[index - 1].isWhitespace || ";|&()".contains(characters[index - 1]):
                if characters[index...].prefix(while: { !$0.isNewline }).contains(where: { "'\"\\".contains($0) }) { hidesCommand = true }
            default: break
            }
            current.append(character)
        }
        flush(&segments)
        if quote != nil { hidesCommand = true }
    }

    /// The last index of a plain `$((…))`. One with parentheses inside may be a command substitution after all.
    private static func endOfArithmetic(_ characters: [Character], from start: Int) -> Int? {
        guard start + 2 < characters.count, characters[start + 2] == "(" else { return nil }
        var index = start + 3
        while index + 1 < characters.count {
            let character = characters[index]
            if character == ")" { return characters[index + 1] == ")" ? index + 1 : nil }
            guard character.isASCII, character.isLetter || character.isNumber || " $_+-*/%<>=!&|^~?:,".contains(character) else { return nil }
            index += 1
        }
        return nil
    }
}

extension ShellCommandChain {
    private static let wordsBeforeACommand: Set<String> = [
        "!", "if", "then", "else", "elif", "while", "until", "do", "time", "coproc", "eval", "command", "builtin", "nohup",
    ]

    private static func mayHoldAnother(_ segment: String) -> Bool {
        if let first = segment.first, "({".contains(first) { return true }
        return segment.split(whereSeparator: \.isWhitespace).first.map { wordsBeforeACommand.contains(String($0)) } == true
            || ExecApprovalGrantCommandName.runsAnotherCommand(segment)
    }

    /// Everything in a command that a rule against a command should look at: the segments, and where one of them may
    /// hold another command, whatever could be it. Text in quotes may then count as a command too.
    static func commandsToRefuse(in command: String) -> [String] {
        let chain = ShellCommandChain(command)
        let whole = command.trimmingCharacters(in: .whitespacesAndNewlines)
        var commands = (whole.isEmpty ? [] : [whole]) + chain.segments
        guard chain.hidesCommand || chain.segments.contains(where: mayHoldAnother) else { return commands }
        for piece in command.split(whereSeparator: { $0.isNewline || ";|&(){}`'\"".contains($0) }) {
            let words = piece.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty else { continue }
            commands.append(words.joined(separator: " "))
            guard mayHoldAnother(words.joined(separator: " ")) else { continue }
            // The options before the command vary too much to tell which word it is.
            for start in 1..<min(words.count, 9) { commands.append(words[start...].joined(separator: " ")) }
        }
        return commands
    }
}
