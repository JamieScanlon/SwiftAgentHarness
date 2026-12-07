import Foundation
import SwiftAgentKit

/// Who may invoke a tool: the model, as a tool call it emits, or other tools (composite tools and code-mode
/// programs) through nested dispatch.
public enum ToolCaller: String, Sendable, Hashable, CaseIterable, Codable {
    case model
    case tools
}

/// How a nested call reached dispatch, so policy and hooks can treat programmatic calls more strictly.
public enum NestedToolCallerKind: String, Sendable, Codable, Equatable {
    /// A tool that calls other tools as part of its own work.
    case tool
    /// A code-mode program.
    case program
}

/// The model-emitted call that a nested call runs under. Nested calls inherit its sender, sandbox and session.
public struct ToolCallParent: Sendable, Equatable, Codable {
    public let toolCallID: String
    public let toolName: String
    public let callerKind: NestedToolCallerKind

    public init(toolCallID: String, toolName: String, callerKind: NestedToolCallerKind) {
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.callerKind = callerKind
    }
}

/// Declares and resolves the registry entry's `callers` field.
///
/// Providers declare callers through a `callers:` policy tag (`callers:model`, `callers:tools`,
/// `callers:model,tools`). Without one, the builder derives them from the tool's class: control-plane, interactive,
/// delegation, code-mode and tool-search tools are model-only; everything else accepts both.
enum ToolCallers {
    static let tagPrefix = "callers:"
    static let both: Set<ToolCaller> = [.model, .tools]

    static func tag(_ callers: Set<ToolCaller>) -> ToolPolicyTag {
        ToolPolicyTag(rawValue: tagPrefix + callers.map(\.rawValue).sorted().joined(separator: ","))
    }

    /// The callers a `callers:` tag declares, or nil when no valid tag is present.
    static func declared(fromPolicyTags tags: [ToolPolicyTag]) -> Set<ToolCaller>? {
        for tag in tags {
            let raw = tag.rawValue.trimmingCharacters(in: .whitespaces).lowercased()
            guard raw.hasPrefix(tagPrefix) else { continue }
            let values = raw.dropFirst(tagPrefix.count)
                .split(whereSeparator: { $0 == "," || $0 == "+" || $0 == " " })
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let callers = Set(values.compactMap(ToolCaller.init(rawValue:)))
            guard !callers.isEmpty, callers.count == values.count else { continue }
            return callers
        }
        return nil
    }

    static func defaultCallers(
        definition: ToolDefinition,
        transportKind: ToolRegistryEntry.TransportKind,
        source: ToolListingSource
    ) -> Set<ToolCaller> {
        isModelOnlyByClass(definition: definition, transportKind: transportKind, source: source) ? [.model] : both
    }

    /// Tool names that need a turn of their own or change what the model is offered. Delegation and control-plane
    /// tools are matched by class instead.
    static let modelOnlyToolNames: Set<String> = [
        DeferredToolLoading.searchToolName,
        "code",
        "ask_user",
        "finish",
        "declare_agent_build_complete",
        "enter_plan_mode",
        "exit_plan_mode",
        "compact_conversation",
        "switch_conversation",
        "computer_ask_user",
        "computer_handoff",
        "computer_finish",
    ]

    private static func isModelOnlyByClass(
        definition: ToolDefinition,
        transportKind: ToolRegistryEntry.TransportKind,
        source: ToolListingSource
    ) -> Bool {
        let name = definition.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if modelOnlyToolNames.contains(name) { return true }
        if ToolControlPlaneClassification.controlPlaneClass(for: name) != nil { return true }
        if transportKind == .a2a || transportKind == .acp || source == .a2a { return true }
        if definition.type == .a2aAgent || definition.type == .acpAgent { return true }
        return ToolRegistryResultFormattingPolicy.isDelegateToolName(name)
    }
}

/// Splits a turn's availability decisions into what the model is offered and what nested calls may reach. Both are
/// subsets of what the availability plane allowed; neither can add a tool it removed.
enum ToolOfferResolution {
    typealias Decisions = [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)]

    /// The model-facing view: `callers` must include the model, then deferral holds back tools not yet loaded.
    static func offered(_ decisions: Decisions, conversation: ModelConversation) -> Decisions {
        let modelCallable = decisions.map { pair -> (entry: ToolRegistryEntry, decision: ToolAvailabilityDecision) in
            guard pair.decision.isAdvertisedToModel, !pair.entry.callers.contains(.model) else { return pair }
            return (pair.entry, pair.decision.withheldFromModel(.modelNotACaller))
        }
        return DeferredToolLoading.resolve(modelCallable, conversation: conversation)
    }

    /// What nested calls resolve among: every tool availability allows whose `callers` include tools, loaded or
    /// not. Approval is still decided per call.
    static func callable(_ decisions: Decisions) -> Decisions {
        decisions.filter { $0.decision.isAdvertisedToModel && $0.entry.callers.contains(.tools) }
    }
}
