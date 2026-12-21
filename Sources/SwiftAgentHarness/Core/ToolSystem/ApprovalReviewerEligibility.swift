import EasyJSON
import Foundation

/// Classes whose consent only the owner can give: the reviewer never decides them and no standing grant covers
/// them. A tool joins by carrying ``ToolRegistryEntry/PolicyTag/humanOnly``; the built-in classes are listed here.
public enum ApprovalHumanOnlyClasses {
    /// Built-in tools that change approval or permission settings, request or delete credentials, or fill cards.
    public static let builtInToolNames: Set<String> = [
        ModeTransitionToolProvider.exitPlanModeToolName,
        "secrets_request",
        "request_secret",
        "secrets_delete",
        "delete_secret",
        "fill_card",
        "card_fill",
        "set_permission_mode",
        "set_approval_policy",
        "permission_rules",
        "update_permission_rules",
    ].reduce(into: Set<String>()) { $0.insert(ToolNamePolicyNormalization.canonical($1)) }

    /// Programs that script other applications and can act on their unsaved work.
    static let osScriptingPrograms: Set<String> = ["osascript", "automator", "shortcuts", "xdotool", "wmctrl"]

    /// Interpreter flags that evaluate inline code: `python -c`, `node -e`, `ruby -e`, `perl -e`.
    static let inlineEvalFlags: [String: Set<String>] = [
        "python": ["-c"], "python3": ["-c"], "python2": ["-c"],
        "node": ["-e", "--eval", "-p", "--print"], "deno": ["eval"], "bun": ["-e", "--eval"],
        "ruby": ["-e"], "perl": ["-e", "-E"], "php": ["-r"], "lua": ["-e"],
        "osascript": ["-e"], "pwsh": ["-c", "-command"], "powershell": ["-c", "-command"],
    ]

    public static func contains(toolName: String, arguments: JSON, strictInlineEval: Bool = true) -> Bool {
        let canonical = ToolNamePolicyNormalization.canonical(toolName)
        if builtInToolNames.contains(canonical) { return true }
        if ToolControlPlaneClassification.isControlPlane(canonical) { return true }
        guard let command = ApprovalOperationSummary.shellCommand(arguments) else { return false }
        let words = ApprovalCommandWords.split(command)
        guard let program = words.first.map(ApprovalCommandWords.basename) else { return false }
        if osScriptingPrograms.contains(program) { return true }
        if strictInlineEval, isInlineEval(words) { return true }
        return false
    }

    static func isInlineEval(_ words: [String]) -> Bool {
        guard let program = words.first.map(ApprovalCommandWords.basename) else { return false }
        let family = program.replacingOccurrences(of: #"[0-9.]+$"#, with: "", options: .regularExpression)
        guard let flags = inlineEvalFlags[program] ?? inlineEvalFlags[family] else { return false }
        return words.dropFirst().contains { flags.contains($0.lowercased()) }
    }
}

/// Whether a shell command's approval binding identifies exactly one concrete action.
public enum ApprovalBindingCompleteness {
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "csh", "tcsh", "ash"]
    /// Binaries that dispatch to applets named in their arguments.
    static let multiplexers: Set<String> = ["busybox", "toybox", "toolbox"]

    /// `false` for shell `-c` wrappers, `env` with assignments, login or interactive shells and multiplexers.
    /// Calls without a shell command are complete.
    public static func isComplete(toolName: String, arguments: JSON) -> Bool {
        guard let command = ApprovalOperationSummary.shellCommand(arguments) else { return true }
        return isComplete(command: command)
    }

    public static func isComplete(command: String) -> Bool {
        let words = ApprovalCommandWords.split(command)
        guard let first = words.first else { return true }
        let program = ApprovalCommandWords.basename(first)
        if multiplexers.contains(program) { return false }
        if program == "env" {
            return !words.dropFirst().contains { ApprovalCommandWords.isAssignment($0) || $0 == "-S" || $0 == "-i" }
        }
        if ApprovalCommandWords.isAssignment(first) { return false }
        if shells.contains(program) {
            let flags = words.dropFirst().prefix { $0.hasPrefix("-") || $0.hasPrefix("+") }
            if flags.isEmpty, words.count == 1 { return false }
            for flag in flags {
                if flag == "--login" || flag == "--interactive" { return false }
                guard flag.hasPrefix("-"), !flag.hasPrefix("--") else { continue }
                let letters = flag.dropFirst()
                if letters.contains("c") || letters.contains("l") || letters.contains("i") || letters.contains("s") {
                    return false
                }
            }
        }
        return true
    }
}

/// A plain word splitter for eligibility checks: whitespace-separated, honouring quotes. It never runs anything
/// and doesn't need to be exact, because an uncertain parse only sends the call to a person.
enum ApprovalCommandWords {
    static func split(_ command: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var hasWord = false
        for character in command {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                hasWord = true
            } else if character.isWhitespace {
                if hasWord { words.append(current) }
                current = ""
                hasWord = false
            } else {
                current.append(character)
                hasWord = true
            }
        }
        if hasWord { words.append(current) }
        return words
    }

    static func basename(_ word: String) -> String {
        (word as NSString).lastPathComponent.lowercased()
    }

    static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        let name = word[..<equals]
        guard let head = name.first, head == "_" || head.isLetter else { return false }
        return name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }
}
