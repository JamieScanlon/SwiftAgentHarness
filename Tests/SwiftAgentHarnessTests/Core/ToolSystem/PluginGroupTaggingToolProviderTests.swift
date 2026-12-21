import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Host-supplied tools keep what they say about themselves")
struct PluginGroupTaggingToolProviderTests {
    private struct HostTool: ToolProvider, ToolDescriptorHinting {
        static let definition = ToolDefinition(name: "host_tool", description: "a host tool", parameters: [], type: .function)
        var name: String { "host" }
        var descriptorHintsByToolName: [String: ToolDescriptorHints] {
            ["host_tool": ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable)]
        }
        func availableTools() async -> [ToolDefinition] { [Self.definition] }
        func rawSchema(for definition: ToolDefinition) async -> JSON? { .object(["type": .string("object")]) }
        func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
            ToolResult(success: true, content: "ok", toolCallId: toolCall.id)
        }
    }

    @Test("the group tag is added; effect, parallelism and schema pass through")
    func forwards() async {
        let wrapped = PluginGroupTaggingToolProvider.wrapHostProviders([HostTool()], pluginGroupID: nil)[0]
        let definition = HostTool.definition
        #expect(await wrapped.policyTags(for: definition).contains(ToolPolicyTag(rawValue: "group:plugins")))
        #expect(await wrapped.effectClass(for: definition) == .readOnly)
        #expect(await wrapped.executionParallelHint(for: definition) == .parallelizable)
        #expect(await wrapped.parallelSafety(for: ToolCall(name: "host_tool", arguments: .object([:]), id: "c")) == .parallelSafe)
        #expect(await wrapped.rawSchema(for: definition) != nil)
    }
}
