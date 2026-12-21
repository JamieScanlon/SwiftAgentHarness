import EasyJSON
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("ToolCallCapabilityClassifier")
struct ToolCallCapabilityClassifierTests {
    @Test("bash ls is read-only and parallel-safe")
    func bashLsReadOnly() {
        let args = JSON.object(["command": .string("ls -la")])
        let capability = ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args)
        #expect(capability.isReadOnly)
        #expect(capability.isConcurrencySafe)
        #expect(ToolCallCapabilityClassifier.parallelSafety(for: "bash", arguments: args) == .parallelSafe)
    }

    @Test("bash rm is mutating")
    func bashRmMutating() {
        let args = JSON.object(["command": .string("rm -rf /tmp/x")])
        let capability = ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args)
        #expect(!capability.isReadOnly)
        #expect(!capability.isConcurrencySafe)
        #expect(ToolCallCapabilityClassifier.parallelSafety(for: "bash", arguments: args) == .mutating)
    }

    @Test("bash mixed chain with mutating segment fails closed")
    func bashMixedChainMutating() {
        let args = JSON.object(["command": .string("echo ok && rm x")])
        let capability = ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args)
        #expect(!capability.isReadOnly)
    }

    @Test("bash read-only chain stays parallel-safe")
    func bashReadOnlyChain() {
        let args = JSON.object(["command": .string("ls; pwd; cat README.md")])
        let capability = ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args)
        #expect(capability.isReadOnly)
        #expect(capability.isConcurrencySafe)
    }

    @Test("bash redirect fails closed")
    func bashRedirectMutating() {
        let args = JSON.object(["command": .string("echo hi > out.txt")])
        #expect(!ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args).isReadOnly)
    }

    @Test("A command that reads by name but runs or changes something doesn't count as reading", arguments: [
        "echo $(rm x)", "echo `rm x`", "cat <(rm x)", "ls & rm x", "env rm x", "env FOO=1 sh run.sh", "find . -delete",
        "find . -exec rm {} +", "rg --pre ./run x", "date -s 2030-01-01", "git diff --output=x", "git log --ext-diff",
        "find . \"-delete\"", "find . -del'ete'", "find . -{delete,print}", "find . $ARGS", "git diff '--output=x'", "file -C -m x",
        "rg --hostname-bin=./run x", "date -us 2030-01-01",
        #"echo \"; rm x; echo \""#, #"echo "\"; rm x; echo ""#, #"echo $'\'' ; rm x #'"#, "ls # it's\nrm x #'",
        "cat <<E\n'\nE\nrm x #'", "echo 'unfinished", "echo a\r\nrm x", "ls # a\r\nrm x", "echo 'a'\u{301} ; rm x; echo 'b'",
    ])
    func hiddenCommands(command: String) {
        #expect(!ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: .object(["command": .string(command)])).isReadOnly)
    }

    @Test("Ordinary reading still counts as reading", arguments: [
        "env", "find . -name '*.swift'", "rg --pretty x", "date -u +%F", "git diff HEAD", "ls && pwd",
        #"grep -n 'a\.b & c' x"#, "ls -la # all files\npwd", "grep '#' x", "ls *.{swift,md}", "echo \"it's\"", "find . -name '*.{a,b}'",
        "echo a | grep b#c", "grep cafe\u{301} x", "ls\r\npwd",
    ])
    func plainReading(command: String) {
        #expect(ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: .object(["command": .string(command)])).isReadOnly)
    }

    @Test("bash empty command fails closed")
    func bashEmptyMutating() {
        let args = JSON.object(["command": .string("   ")])
        #expect(!ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args).isReadOnly)
    }

    @Test("bash git status is read-only")
    func bashGitStatusReadOnly() {
        let args = JSON.object(["command": .string("git status")])
        #expect(ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args).isReadOnly)
    }

    @Test("bash git commit is mutating")
    func bashGitCommitMutating() {
        let args = JSON.object(["command": .string("git commit -m test")])
        #expect(!ToolCallCapabilityClassifier.classify(toolName: "bash", arguments: args).isReadOnly)
    }

    @Test("process poll is read-only and parallel-safe")
    func processPollReadOnly() {
        let args = JSON.object(["task_id": .string("t1"), "action": .string("poll")])
        let capability = ToolCallCapabilityClassifier.classify(toolName: "process", arguments: args)
        #expect(capability.isReadOnly)
        #expect(capability.isConcurrencySafe)
    }

    @Test("process default action is poll")
    func processDefaultPoll() {
        let args = JSON.object(["task_id": .string("t1")])
        #expect(ToolCallCapabilityClassifier.classify(toolName: "process", arguments: args).isReadOnly)
    }

    @Test("process kill and send_keys are mutating")
    func processMutatingActions() {
        let killArgs = JSON.object(["task_id": .string("t1"), "action": .string("kill")])
        let keysArgs = JSON.object(["task_id": .string("t1"), "action": .string("send_keys")])
        #expect(!ToolCallCapabilityClassifier.classify(toolName: "process", arguments: killArgs).isReadOnly)
        #expect(!ToolCallCapabilityClassifier.classify(toolName: "process", arguments: keysArgs).isReadOnly)
    }

    @Test("callIsReadOnly uses static metadata for monomorphic tools")
    func callIsReadOnlyMonomorphic() {
        let readEntry = ToolRegistryEntry(
            definition: ToolDefinition(name: "read_file", description: "", parameters: [], type: .function),
            source: .local,
            effectClass: .readOnly,
            parallelHint: .parallelizable
        )
        let writeEntry = ToolRegistryEntry(
            definition: ToolDefinition(name: "write_file", description: "", parameters: [], type: .function),
            source: .local,
            effectClass: .mutating,
            parallelHint: .serialOnly
        )
        let args = JSON.object([:])
        #expect(ToolCallCapabilityClassifier.callIsReadOnly(entry: readEntry, arguments: args))
        #expect(!ToolCallCapabilityClassifier.callIsReadOnly(entry: writeEntry, arguments: args))
    }

    @Test("callIsReadOnly classifies polymorphic bash per input")
    func callIsReadOnlyPolymorphicBash() {
        let entry = ToolRegistryEntry(
            definition: ToolDefinition(name: "bash", description: "", parameters: [], type: .function),
            source: .local,
            effectClass: .mutating,
            parallelHint: .serialOnly
        )
        let lsArgs = JSON.object(["command": .string("ls")])
        let rmArgs = JSON.object(["command": .string("rm x")])
        #expect(ToolCallCapabilityClassifier.callIsReadOnly(entry: entry, arguments: lsArgs))
        #expect(!ToolCallCapabilityClassifier.callIsReadOnly(entry: entry, arguments: rmArgs))
    }
}
