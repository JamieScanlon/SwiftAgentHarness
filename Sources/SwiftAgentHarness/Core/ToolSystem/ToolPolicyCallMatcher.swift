import EasyJSON
import Foundation

enum ToolPolicyCallMatcher {
    enum Purpose {
        /// The rule lets a call through, so it has to cover every part of it.
        case allowing
        /// The rule stops a call, so one part is enough.
        case refusing
    }

    static func matches(
        rule: ToolPolicyRule,
        entry: ToolRegistryEntry,
        arguments: JSON,
        groupIndex: ToolPolicyGroupIndex,
        nameIndex: ToolRegistryNameIndex = .builtIn,
        purpose: Purpose = .allowing
    ) -> Bool {
        switch rule {
        case .wildcard:
            return true
        case .bareName(let name):
            return nameIndex.registryName(entry) == name
        case .nameGlob(let pattern):
            return ToolPolicyNameMatcher.listMatches(
                rules: [.nameGlob(pattern)],
                toolName: entry.name,
                groupIndex: groupIndex,
                nameIndex: nameIndex
            )
        case .groupAlias(let groupID):
            return groupIndex.contains(
                groupID: groupID,
                toolName: nameIndex.registryName(entry),
                nameIndex: nameIndex
            )
        case .argumentMatcher(let toolName, let pattern):
            guard nameIndex.registryName(entry) == toolName else {
                return false
            }
            if nameIndex.canonical(toolName) == "bash" {
                return matchesCommand(pattern: pattern, arguments: arguments, purpose: purpose)
            }
            if ToolPolicyArgumentExtractor.patternContainsTraversal(pattern) {
                return false
            }
            let values = ToolPolicyArgumentExtractor.extractedValues(
                toolName: entry.name,
                arguments: arguments
            )
            guard !values.isEmpty else { return false }
            return values.allSatisfy { value in
                matchesArgumentPattern(pattern: pattern, toolName: toolName, value: value, nameIndex: nameIndex)
            }
        }
    }

    static func listMatches(
        rules: [ToolPolicyRule],
        entry: ToolRegistryEntry,
        arguments: JSON,
        groupIndex: ToolPolicyGroupIndex,
        nameIndex: ToolRegistryNameIndex = .builtIn,
        purpose: Purpose = .allowing
    ) -> Bool {
        guard !rules.isEmpty else { return false }
        if rules.contains(.wildcard) { return true }
        return rules.contains {
            matches(rule: $0, entry: entry, arguments: arguments, groupIndex: groupIndex, nameIndex: nameIndex, purpose: purpose)
        }
    }

    private static func matchesArgumentPattern(pattern: String, toolName: String, value: String, nameIndex: ToolRegistryNameIndex = .builtIn) -> Bool {
        let canonical = nameIndex.canonical(toolName)
        switch canonical {
        case "read_file", "write_file", "edit":
            return WorkspaceGlobMatcher.matches(relativePath: value, pattern: pattern)
        case "web_fetch":
            return WorkspaceGlobMatcher.matches(relativePath: value, pattern: pattern)
        default:
            return WorkspaceGlobMatcher.matches(relativePath: value, pattern: pattern)
        }
    }

    private static func matchesCommand(pattern: String, arguments: JSON, purpose: Purpose) -> Bool {
        guard let command = ToolPolicyArgumentExtractor.stringValue(arguments, keys: ["command"]) else { return false }
        // The very command the rule was made for, or a rule for any command.
        if command == pattern || pattern == "*" || pattern == "**" { return true }
        if ToolPolicyArgumentExtractor.patternContainsTraversal(pattern) { return false }
        switch purpose {
        case .allowing:
            let chain = ShellCommandChain(command)
            guard !chain.segments.isEmpty, !chain.hidesCommand else { return false }
            return chain.segments.allSatisfy { matchesShellPattern(pattern: pattern, command: $0) }
        case .refusing:
            // `*` stops at a slash, as in a path. `rm *` is there to stop `rm /a/b` too.
            let wide = pattern.replacingOccurrences(of: "**", with: "*").replacingOccurrences(of: "*", with: "**")
            return ShellCommandChain.commandsToRefuse(in: command).contains {
                matchesShellPattern(pattern: pattern, command: $0) || matchesShellPattern(pattern: wide, command: $0)
            }
        }
    }

    private static func matchesShellPattern(pattern: String, command: String) -> Bool {
        if pattern.contains("/") {
            return WorkspaceGlobMatcher.matches(relativePath: command, pattern: pattern)
        }
        if let grantName = ExecApprovalGrantCommandName.durableGrantCommandName(from: command) {
            if WorkspaceGlobMatcher.matches(relativePath: grantName, pattern: pattern) {
                return true
            }
            return WorkspaceGlobMatcher.matches(relativePath: command, pattern: pattern)
        }
        return WorkspaceGlobMatcher.matches(relativePath: command, pattern: pattern)
    }
}
