import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("ToolPolicyArgumentExtractor")
struct ToolPolicyArgumentExtractorTests {
    @Test("bash command segments split on &&")
    func bashChain() {
        let args: JSON = .object(["command": .string("npm run test && rm -rf /")])
        let segments = ToolPolicyArgumentExtractor.extractedValues(toolName: "bash", arguments: args)
        #expect(segments.count == 2)
        #expect(segments[0] == "npm run test")
        #expect(segments[1] == "rm -rf /")
    }

    @Test("read_file path canonicalization")
    func pathCanonicalization() {
        let args: JSON = .object(["path": .string("/tmp/../etc/passwd")])
        let values = ToolPolicyArgumentExtractor.extractedValues(toolName: "read_file", arguments: args)
        #expect(values.count == 1)
        #expect(values[0].contains("passwd"))
    }
}

@Suite("ToolPolicyCallMatcher")
struct ToolPolicyCallMatcherTests {
    private func bashEntry() -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: ToolDefinition(name: "bash", description: "", parameters: [], type: .function),
            source: .local
        )
    }

    @Test("bash npm run * matches npm run test")
    func bashPattern() {
        let rule = ToolPolicyRule.argumentMatcher(toolName: "bash", pattern: "npm run *")
        let entry = bashEntry()
        let args: JSON = .object(["command": .string("npm run test")])
        #expect(ToolPolicyCallMatcher.matches(rule: rule, entry: entry, arguments: args, groupIndex: .empty))
    }

    @Test("chain requires all segments to match")
    func chainAllMustPass() {
        let rule = ToolPolicyRule.argumentMatcher(toolName: "bash", pattern: "npm run *")
        let entry = bashEntry()
        let args: JSON = .object(["command": .string("npm run test && rm -rf /")])
        #expect(ToolPolicyCallMatcher.matches(rule: rule, entry: entry, arguments: args, groupIndex: .empty) == false)
    }

    private func matches(_ pattern: String, _ command: String, _ purpose: ToolPolicyCallMatcher.Purpose) -> Bool {
        ToolPolicyCallMatcher.matches(
            rule: .argumentMatcher(toolName: "bash", pattern: pattern), entry: bashEntry(),
            arguments: .object(["command": .string(command)]), groupIndex: .empty, purpose: purpose
        )
    }

    /// Commands that run `rm x` in a place that isn't a segment of its own, or looks like it isn't.
    static let hiding = [
        "echo $(rm x)", "echo \"$(rm x)\"", "echo `rm x`", "echo a & rm x", "echo <(rm x)", "echo a >(rm x)", "echo $((rm x); (echo))",
        #"echo $'\'' ; rm x #'"#, "echo # it's\nrm x #'", "echo <<E\n'\nE\nrm x #'", "echo a \\\r\nrm x", "echo 'a'\u{301} ; rm x; echo 'b'",
    ]

    @Test("An allow rule doesn't cover a command that hides another, and a deny rule still finds it", arguments: hiding)
    func hiddenCommand(command: String) {
        #expect(!matches("echo *", command, .allowing))
        #expect(!matches("echo", command, .allowing))
        #expect(matches("rm *", command, .refusing))
    }

    @Test("Separators count outside quotes, and an escaped quote is none", arguments: [
        #"echo \"; rm x; echo \""#, "echo a\r\nrm x", "echo a; rm x", "echo a || rm x", "echo a && rm x", "echo a | rm x",
    ])
    func separators(command: String) {
        #expect(!matches("echo *", command, .allowing))
        #expect(matches("rm *", command, .refusing))
        #expect(!matches("git *", command, .refusing))
    }

    @Test("An allow rule still covers ordinary quoting", arguments: [
        "echo 'a; rm x'", #"echo "say \"hi\" & go""#, #"echo a\ b\;"#, "echo '$(rm x)'", "echo $((1 + 2))", "echo a && echo b", "echo a # b",
        "echo $HOME",
    ])
    func ordinaryQuoting(command: String) {
        #expect(matches("echo", command, .allowing))
        #expect(!matches("rm *", command, .refusing))
    }

    @Test("A rule for any command covers any, and a deny rule looks behind wrappers")
    func wildcardAndWrappers() {
        #expect(matches("*", "echo $(rm x)", .allowing) && matches("*", "echo $(rm x)", .refusing))
        for command in ["sudo -x rm x", "bash -c 'ls; rm x'", "env A=1 rm x", "xargs -r --foo rm x", "(rm x)", "echo a; { rm x; }", "if true; then rm x; fi", "! rm x"] {
            #expect(!matches("echo *", command, .allowing), "\(command)")
            #expect(matches("rm *", command, .refusing), "\(command)")
        }
    }

    @Test("A deny rule's star reaches past a slash, and an allow rule's doesn't")
    func starAndSlash() {
        #expect(matches("rm *", "rm -rf /tmp/x", .refusing) && matches("rm *", "ls && rm -rf a/b", .refusing))
        #expect(!matches("rm *", "rm -rf /tmp/x", .allowing))
        #expect(!matches("git push *", "git status a/b", .refusing))
    }

    @Test("Allow always covers the command that was approved, however it is built, and not the whole tool", arguments: [
        "ls && pwd", "echo $(date)", "ls ..; pwd", "cat <<E\nhi\nE", #"find . -exec ls {} \;"#,
    ])
    func allowAlwaysCoversTheCommand(command: String) throws {
        func arguments(_ command: String) -> JSON { .object(["command": .string(command)]) }
        let rule = ToolPolicyDurableRuleFactory.ruleFromApprovedCall(toolName: "bash", arguments: arguments(command))
        #expect(!rule.isNameLevelRule)
        #expect(try JSONDecoder().decode(ToolPolicyRule.self, from: JSONEncoder().encode(rule)) == rule)
        for (other, expected) in [(command, true), (command + "; rm x", false), ("rm x", false), ("$(rm x)", false)] {
            #expect(ToolPolicyCallMatcher.matches(rule: rule, entry: bashEntry(), arguments: arguments(other), groupIndex: .empty) == expected, "\(other)")
        }
    }
}

@Suite("ToolPolicyGatingEvaluator")
struct ToolPolicyGatingEvaluatorTests {
    private func bashEntry() -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: ToolDefinition(name: "bash", description: "", parameters: [], type: .function),
            source: .local
        )
    }

    @Test("durable rule auto-allows matching call")
    func durableAutoAllow() {
        let entry = bashEntry()
        let args: JSON = .object(["command": .string("npm run test")])
        let rule = ToolPolicyRule.argumentMatcher(toolName: "bash", pattern: "npm run test")
        let decision = ToolPolicyGatingEvaluator.evaluate(
            entry: entry,
            arguments: args,
            groupIndex: .empty,
            scopes: [ToolPolicyGatingScope(name: "durable", autoAllowRules: [rule])]
        )
        #expect(decision.behavior == .allow)
    }

    @Test("A deny rule stops a chain that has one denied command in it")
    func denyOneOfChain() {
        func behavior(_ command: String, isApproved: Bool = false) -> ToolPolicyDecisionBehavior {
            ToolPolicyGatingEvaluator.evaluate(
                entry: bashEntry(), arguments: .object(["command": .string(command)]), groupIndex: .empty,
                scopes: [ToolPolicyGatingScope(
                    name: "mode", denyRules: [.argumentMatcher(toolName: "bash", pattern: "rm *")],
                    autoAllowRules: [.argumentMatcher(toolName: "bash", pattern: "ls *")]
                )],
                bindingPreApproved: isApproved
            ).behavior
        }
        #expect(behavior("ls -a") == .allow)
        #expect(behavior("ls -a && rm x") == .deny)
        #expect(behavior("ls $(rm x)", isApproved: true) == .deny)
        #expect(behavior("ls $(pwd)") == .ask)
    }

    @Test("deny-wins over durable allow")
    func denyWins() {
        let entry = bashEntry()
        let args: JSON = .object(["command": .string("npm run test")])
        let allow = ToolPolicyRule.argumentMatcher(toolName: "bash", pattern: "npm run test")
        let deny = ToolPolicyRule.bareName("bash")
        let decision = ToolPolicyGatingEvaluator.evaluate(
            entry: entry,
            arguments: args,
            groupIndex: .empty,
            scopes: [
                ToolPolicyGatingScope(name: "deny", denyRules: [deny]),
                ToolPolicyGatingScope(name: "durable", autoAllowRules: [allow]),
            ]
        )
        #expect(decision.behavior == .deny)
    }
}
