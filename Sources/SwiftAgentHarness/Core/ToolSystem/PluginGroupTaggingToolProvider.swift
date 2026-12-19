import EasyJSON
import Foundation
import SwiftAgentKit

/// Tags tools from host-injected providers with `group:*` policy tags for registry-backed matching. Everything else
/// the host's provider says about its tools passes through.
struct PluginGroupTaggingToolProvider: ToolProvider {
    let inner: any ToolProvider
    let groupID: String

    init(inner: any ToolProvider, groupID: String) {
        self.inner = inner
        self.groupID = groupID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var name: String { inner.name }

    func availableTools() async -> [ToolDefinition] {
        await inner.availableTools()
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        try await inner.executeTool(toolCall)
    }

    func executeToolOutcome(_ toolCall: ToolCall) async throws -> ToolExecutionOutcome {
        try await inner.executeToolOutcome(toolCall)
    }

    func cancelPending(handleID: String, toolCallID: String) async -> Bool {
        await inner.cancelPending(handleID: handleID, toolCallID: toolCallID)
    }

    func parallelSafety(for toolCall: ToolCall) async -> ToolParallelSafety {
        await inner.parallelSafety(for: toolCall)
    }

    func registrationSource(for definition: ToolDefinition) async -> ToolRegistrationSource {
        await inner.registrationSource(for: definition)
    }

    func effectClass(for definition: ToolDefinition) async -> ToolEffectClass {
        await inner.effectClass(for: definition)
    }

    func executionParallelHint(for definition: ToolDefinition) async -> ToolExecutionParallelHint {
        await inner.executionParallelHint(for: definition)
    }

    func rawSchema(for definition: ToolDefinition) async -> JSON? {
        await inner.rawSchema(for: definition)
    }

    func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        var tags = await inner.policyTags(for: definition)
        guard !groupID.isEmpty else { return tags }
        let groupTag = ToolPolicyTag(rawValue: "group:\(groupID)")
        if !tags.contains(where: { $0.rawValue == groupTag.rawValue }) {
            tags.append(groupTag)
        }
        if groupID != "plugins" {
            let pluginsTag = ToolPolicyTag(rawValue: "group:plugins")
            if !tags.contains(where: { $0.rawValue == pluginsTag.rawValue }) {
                tags.append(pluginsTag)
            }
        }
        return tags
    }
}

extension PluginGroupTaggingToolProvider {
    /// Wraps host factory output with plugin group tags (default `plugins`).
    static func wrapHostProviders(
        _ providers: [any ToolProvider],
        pluginGroupID: String?
    ) -> [any ToolProvider] {
        let groupID = pluginGroupID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? "plugins"
        return providers.map { PluginGroupTaggingToolProvider(inner: $0, groupID: groupID) }
    }
}
