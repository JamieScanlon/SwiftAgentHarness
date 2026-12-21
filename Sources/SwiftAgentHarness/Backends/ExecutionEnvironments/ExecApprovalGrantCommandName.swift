import Foundation

/// Derives durable exec-approval grant keys from shell command strings.
enum ExecApprovalGrantCommandName {
    private static let shellInterpreters: Set<String> = [
        "bash", "sh", "zsh", "dash", "ksh", "fish",
    ]

    /// Commands that run the command after their options, with the options that take the next word. With any other
    /// option it isn't clear which word is the command.
    private static let prefixWrappers: [String: Set<String>] = [
        "xargs": ["-n", "-P", "-L", "-I", "-s", "-d", "-a", "-E"],
        "exec": ["-a"],
        "sudo": ["-u", "-g"],
        "nice": ["-n"],
        "timeout": ["-k", "-s"],
        "stdbuf": ["-i", "-o", "-e"],
        "ionice": ["-c", "-n"],
    ]

    private static let wrapperFlagsWithoutArgument: [String: Set<String>] = [
        "xargs": ["-0", "-r", "-t", "-x"],
        "exec": ["-c", "-l"],
        "sudo": ["-n", "-E", "-H", "-S", "-k"],
    ]

    /// Whether a command's purpose is to run another one.
    static func runsAnotherCommand(_ command: String) -> Bool {
        guard let first = tokenize(command).first else { return false }
        let base = basename(first)
        return shellInterpreters.contains(base) || base == "env" || prefixWrappers[base] != nil
    }

    /// The names of all commands in a chain, or `nil` when one of them can't be named for certain.
    static func durableGrantCommandNames(inChain command: String) -> Set<String>? {
        let chain = ShellCommandChain(command)
        guard !chain.segments.isEmpty, !chain.hidesCommand else { return nil }
        let names = chain.segments.compactMap(durableGrantCommandName(from:))
        return names.count == chain.segments.count ? Set(names) : nil
    }

    /// Returns the command name used for durable grant storage and lookup.
    /// Interpreter/wrapper prefixes are peeled so `bash -lc 'ls'` keys on `ls`, not `bash`.
    /// Returns `nil` when no safe grant key can be derived (fail-closed for bare interpreters).
    static func durableGrantCommandName(from command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return durableGrantCommandName(fromTokenized: tokenize(trimmed))
    }

    /// First whitespace-delimited token without interpreter peeling (legacy helper).
    static func commandName(from command: String) -> String? {
        command.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).first.map(String.init)
    }

    private static func durableGrantCommandName(fromTokenized tokens: [String]) -> String? {
        guard let first = tokens.first else { return nil }
        let base = basename(first)

        if shellInterpreters.contains(base) {
            return peelShell(tokens: tokens)
        }
        if base == "env" {
            return peelEnv(tokens: tokens)
        }
        if prefixWrappers[base] != nil {
            return peelPrefixWrapper(base, tokens: Array(tokens.dropFirst()))
        }
        return base.isEmpty ? nil : first
    }

    private static func peelShell(tokens: [String]) -> String? {
        // An escape in the script is gone once the outer shell has read it.
        guard tokens.count >= 2, !tokens.contains(where: { $0.contains("\\") }) else { return nil }
        var index = 1
        while index < tokens.count {
            let token = tokens[index]
            if token == "--" {
                index += 1
                continue
            }
            if token == "-c" || token == "-lc" {
                index += 1
                guard index < tokens.count else { return nil }
                return firstGrantableToken(inScript: tokens[index])
            }
            if token.hasPrefix("--") { return nil }
            if token.hasPrefix("-") {
                if token.dropFirst().contains("c") {
                    index += 1
                    guard index < tokens.count else { return nil }
                    return firstGrantableToken(inScript: tokens[index])
                }
                index += 1
                continue
            }
            return nil
        }
        return nil
    }

    private static func peelEnv(tokens: [String]) -> String? {
        guard tokens.count >= 2 else { return nil }
        for index in 1..<tokens.count {
            let token = tokens[index]
            if isEnvAssignment(token) { continue }
            return durableGrantCommandName(fromTokenized: Array(tokens[index...]))
        }
        return nil
    }

    private static func peelPrefixWrapper(_ wrapper: String, tokens: [String]) -> String? {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token.hasPrefix("-") {
                let flag = String(token.prefix(2))
                if prefixWrappers[wrapper]?.contains(flag) == true {
                    // `-n 10`, or `-n10` in one word.
                    index += token.count == 2 ? 2 : 1
                } else if wrapperFlagsWithoutArgument[wrapper]?.contains(token) == true {
                    index += 1
                } else {
                    return nil
                }
                continue
            }
            if wrapper == "timeout", token.first?.isNumber == true {
                return durableGrantCommandName(fromTokenized: Array(tokens[(index + 1)...]))
            }
            return durableGrantCommandName(fromTokenized: Array(tokens[index...]))
        }
        return nil
    }

    private static func firstGrantableToken(inScript script: String) -> String? {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        let chain = ShellCommandChain(trimmed)
        guard chain.segments == [trimmed], !chain.hidesCommand else { return nil }
        return durableGrantCommandName(fromTokenized: tokenize(trimmed))
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let equalsIndex = token.firstIndex(of: "="), equalsIndex != token.startIndex else {
            return false
        }
        let key = token[..<equalsIndex]
        return !key.isEmpty && key.allSatisfy(isEnvAssignmentKeyCharacter)
    }

    private static func isEnvAssignmentKeyCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static func basename(_ token: String) -> String {
        let url = URL(fileURLWithPath: token)
        let last = url.lastPathComponent
        return last.isEmpty ? token : last
    }

    private static func tokenize(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var index = command.startIndex

        while index < command.endIndex {
            let character = command[index]
            if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
                index = command.index(after: index)
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                index = command.index(after: index)
                continue
            }
            if character == " " || character == "\t" || character == "\n" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                index = command.index(after: index)
                continue
            }
            current.append(character)
            index = command.index(after: index)
        }

        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}
