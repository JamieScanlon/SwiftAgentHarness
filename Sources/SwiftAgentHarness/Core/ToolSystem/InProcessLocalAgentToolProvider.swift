import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// Publishes operator-declared local agents as `delegate_*` function tools.
///
/// The provider is a *registration* surface only. Delegate calls are intercepted upstream by
/// ``SubAgentDelegateInvocationService/dispatchModelTurnIfDelegate(call:conversationID:runID:orchestrator:snapshot:spawnService:)``
/// and routed to the Sub-Agent Pool, so ``executeTool(_:)`` is unreachable on the dispatch path and
/// fails loudly rather than silently returning an empty result if that routing ever regresses.
public struct InProcessLocalAgentToolProvider: ToolProvider, ToolDescriptorHinting {
    /// Full task brief handed to the child. Read back by `SubAgentSpawnService.delegateInstructions(from:)`.
    public static let instructionsParameterName = "instructions"
    /// Short label used for the child's topic and for lifecycle/UI rows.
    public static let descriptionParameterName = "description"
    /// Per-call override of the agent's configured delivery mode.
    public static let runInBackgroundParameterName = "run_in_background"

    private let definitions: [LocalAgentDefinition]
    /// The agents whose every tool only reads, so handing them work can't change anything either.
    private let readOnlyAgents: Set<String>
    private let logger: Logger?

    public var name: String { "InProcessLocalAgents" }

    public var descriptorHintsByToolName: [String: ToolDescriptorHints] {
        var hints: [String: ToolDescriptorHints] = [:]
        for definition in definitions {
            hints[definition.toolName] = ToolDescriptorHints(
                effectClass: .mutating,
                parallelHint: .parallelizable,
                policyTags: policyTags(of: definition)
            )
        }
        return hints
    }

    public init(definitions: [LocalAgentDefinition], logger: Logger? = nil) {
        self.init(definitions: definitions, readOnlyAgents: [], logger: logger)
    }

    /// - Parameter readOnlyAgents: Names of delegate tools from ``hasOnlyReadingTools(_:profile:)``.
    init(definitions: [LocalAgentDefinition], readOnlyAgents: Set<String>, logger: Logger? = nil) {
        self.readOnlyAgents = readOnlyAgents
        self.definitions = definitions.sorted { $0.toolName < $1.toolName }
        self.logger = logger ?? SwiftAgentKitLogging.logger(
            for: .custom(subsystem: "SwiftAgentHarness", component: "InProcessLocalAgentToolProvider")
        )
    }

    public func availableTools() async -> [ToolDefinition] {
        definitions.map { definition in
            ToolDefinition(
                name: definition.toolName,
                description: Self.toolDescription(for: definition),
                parameters: [
                    .init(
                        name: Self.instructionsParameterName,
                        description: """
The complete task brief for the delegate. It starts from a fresh conversation and has zero \
knowledge of this conversation, prior tool calls, or anything discussed before now — include every \
file path, constraint, and success criterion it needs.
""",
                        type: "string",
                        required: true
                    ),
                    .init(
                        name: Self.descriptionParameterName,
                        description: "Short 3-5 word label for this delegation, used for progress display.",
                        type: "string",
                        required: false
                    ),
                    .init(
                        name: Self.runInBackgroundParameterName,
                        description: definition.longRunning
                            ? "Set false to wait for the delegate instead of receiving its result later. Defaults to true for this agent."
                            : "Set true to receive the result as a later message instead of waiting. Defaults to false for this agent.",
                        type: "boolean",
                        required: false
                    ),
                ],
                type: .function
            )
        }
    }

    public func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        guard let local = definitions.first(where: { $0.toolName == definition.name }) else { return [] }
        return policyTags(of: local)
    }

    private func policyTags(of definition: LocalAgentDefinition) -> [ToolPolicyTag] {
        Self.policyTags(for: definition) + (readOnlyAgents.contains(definition.toolName) ? [RiskClass.read.policyTag] : [])
    }

    private static let readingTools: Set<String> = Set(
        WorkspaceFilesystemToolProvider.descriptorHints
            .filter { $0.value.effectClass == .readOnly && !ToolCallCapabilityClassifier.isPolymorphic($0.key) }
            .map { ToolNamePolicyNormalization.canonical($0.key) } + ["read_attachment"]
    )

    /// Whether the agent runs with nothing but tools that read. A group, a wildcard or a name this doesn't know counts
    /// as more than reading.
    static func hasOnlyReadingTools(_ definition: LocalAgentDefinition, profile: ModeProfileToolsSlice) -> Bool {
        guard let allowed = definition.toolsAllow ?? profile.allow, !allowed.isEmpty else { return false }
        return allowed.allSatisfy { readingTools.contains(ToolNamePolicyNormalization.canonical($0)) }
    }

    public func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        logger?.error(
            "[InProcessLocalAgentToolProvider] delegate '\(toolCall.name)' reached provider execution; Sub-Agent Pool routing did not intercept it"
        )
        throw Error.delegateDispatchNotIntercepted(toolCall.name)
    }

    /// Declares the execution environment so `resolvedTransportKind` resolves these tools to
    /// ``SubAgentTransportKind/inProcess``, and carries the exact-content/compaction protection that
    /// delegate results require.
    static func policyTags(for _: LocalAgentDefinition) -> [ToolPolicyTag] {
        [
            ToolPolicyTag(
                rawValue: ExecutionEnvironmentTagParser.kindPrefix
                    + ToolRegistryEntry.ExecutionEnvironmentKind.local.rawValue
            ),
            ToolPolicyTag(
                rawValue: ExecutionEnvironmentTagParser.adapterPrefix + SubAgentTransportKind.inProcess.rawValue
            ),
            ToolPolicyTag(
                rawValue: ExecutionEnvironmentTagParser.isolationPrefix
                    + ToolRegistryEntry.ExecutionIsolationLevel.inProcess.rawValue
            ),
            ToolRegistryResultFormattingPolicy.exactContentObservationPolicyTag(),
            ToolRegistryResultFormattingPolicy.compactionProtectedPolicyTag(),
            // The child run is bounded by the agent's runTimeoutSeconds.
            ToolPolicyTag(rawValue: ToolRegistryEntry.PolicyTag.boundsOwnRunTime.rawValue),
        ]
    }

    static func toolDescription(for definition: LocalAgentDefinition) -> String {
        let delivery = definition.longRunning
            ? """
            This delegate runs in the background: the call returns a handle immediately and the \
            result arrives as a separate message later. Do not poll or check on its progress, and \
            never guess at its result — continue with other work until the result arrives.
            """
            : """
            This delegate runs to completion before the call returns, so its final report is this \
            tool's result.
            """
        return """
        \(definition.description)

        Delegates to the "\(definition.displayName)" agent, which runs in its own isolated \
        conversation. Put the full brief in `instructions` — the delegate cannot see this \
        conversation. \(delivery)
        """
    }

    enum Error: Swift.Error, Equatable {
        case delegateDispatchNotIntercepted(String)
    }
}
