import EasyJSON
import Foundation
import SwiftAgentKit

/// Canonical Tool System metadata row used by the gateway to classify and filter tools.
struct ToolRegistryEntry: Sendable {
    enum TransportKind: String, Sendable {
        case local
        case mcp
        case a2a
        case acp
        /// Runs on one of the owner's devices, over its session.
        case device
        case unknown
    }

    enum EffectClass: String, Sendable {
        case readOnly
        case mutating
        case unknown
    }

    enum ParallelHint: String, Sendable {
        case parallelizable
        case serialOnly
        case unknown
    }

    enum PolicyTag: String, Sendable, Hashable {
        case sensitive
        case requiresApproval
        case elevated
        /// Only the owner can consent: the approval reviewer never decides it and no standing grant covers it.
        case humanOnly = "human-only"
        case exactContentObservation = "exact-content-observation"
        case compactionProtected = "compaction-protected"
        /// Images whose coordinates are mapped back through recorded geometry; resizing them misplaces every click.
        case geometryBoundImages = "geometry-bound-images"
        /// A failure stops the rest of the model's batch, as vendor computer-use toolsets require.
        case haltsBatchOnFailure = "halts-batch-on-failure"
        /// Enforces its own wall-clock budget, such as a sub-agent's run timeout, so the per-call tool timeout
        /// doesn't cut it short.
        case boundsOwnRunTime = "bounds-own-run-time"
        /// Listed first, always with its signature, in its namespace's code-mode declarations.
        case codeModePrimary = "code-mode:primary"
    }

    enum ExecutionEnvironmentKind: String, Sendable, Codable, Equatable {
        case local
        case docker
        case ssh
        case mcp
        case a2a
        case device
        case unknown
    }

    enum ExecutionIsolationLevel: String, Sendable, Codable, Equatable {
        case inProcess = "in-process"
        case remoteManaged = "remote-managed"
        case remoteExternal = "remote-external"
        case unknown
    }

    struct ExecutionEnvironmentDescriptor: Sendable, Equatable {
        let kind: ExecutionEnvironmentKind
        let adapterID: String
        let isolationLevel: ExecutionIsolationLevel
    }

    let definition: ToolDefinition
    let source: ToolListingSource
    let transportKind: TransportKind
    let effectClass: EffectClass
    let parallelHint: ParallelHint
    let policyTags: Set<PolicyTag>
    /// Custom `group:*` tags from descriptor policy tags for registry-backed group aliases.
    let groupPolicyTags: Set<String>
    let haltsLoop: Bool
    let executionEnvironment: ExecutionEnvironmentDescriptor
    let normalizedSchemaFingerprint: String?
    let normalizedSchemaVersion: String?
    let normalizedTopLevelType: String?
    let normalizedRequiredCount: Int?
    let normalizedPropertyCount: Int?
    /// Canonical registration-time parameters schema (provider-agnostic).
    let canonicalParametersSchema: JSON?
    /// The provider's own parameters schema, before normalization.
    let originalParametersSchema: JSON?
    /// Legacy names that resolve to this entry's canonical `name` (normalized at init).
    let aliases: [String]
    /// Bytes past which runtime delivery spills to disk instead of lossy truncation; `nil` uses global default.
    let maxResultSizeBeforeSpill: Int?
    /// When true, oversized results are not spilled (self-bounding read tools).
    let spillExempt: Bool
    /// The machine the tool runs on.
    let host: ToolHost
    /// How much a call can change, when the tool says.
    let risk: RiskClass?
    /// Keywords `tool_search` matches besides the name and description.
    let searchHint: String?
    /// What the tool's source is for, in the operator's words.
    let sourceSummary: String?
    /// Who may invoke the tool: the model, other tools (including code-mode programs), or both.
    let callers: Set<ToolCaller>
    /// The `loading` the provider declared; nil takes the source default.
    let declaredLoading: ToolLoading?
    /// JSON Schema for the structured output this tool returns to programs and other tools, when it declares one.
    let outputSchema: JSON?

    /// Whether the schema is offered up front or held back until a search loads it.
    var loading: ToolLoading {
        declaredLoading ?? DeferredToolLoading.defaultLoading(transportKind: transportKind, source: source)
    }

    var name: String { definition.name }
    var description: String { definition.description }

    init(
        definition: ToolDefinition,
        source: ToolListingSource,
        transportKind: TransportKind,
        effectClass: EffectClass = .unknown,
        parallelHint: ParallelHint = .unknown,
        policyTags: Set<PolicyTag> = [],
        groupPolicyTags: Set<String> = [],
        haltsLoop: Bool? = nil,
        executionEnvironment: ExecutionEnvironmentDescriptor? = nil,
        normalizedSchemaFingerprint: String? = nil,
        normalizedSchemaVersion: String? = nil,
        normalizedTopLevelType: String? = nil,
        normalizedRequiredCount: Int? = nil,
        normalizedPropertyCount: Int? = nil,
        canonicalParametersSchema: JSON? = nil,
        originalParametersSchema: JSON? = nil,
        aliases: [String]? = nil,
        maxResultSizeBeforeSpill: Int? = nil,
        spillExempt: Bool? = nil,
        searchHint: String? = nil,
        sourceSummary: String? = nil,
        callers: Set<ToolCaller>? = nil,
        loading: ToolLoading? = nil,
        outputSchema: JSON? = nil,
        host: ToolHost = .gateway,
        risk: RiskClass? = nil
    ) {
        self.definition = definition
        self.host = host
        self.risk = risk
        self.outputSchema = outputSchema
        self.searchHint = searchHint
        self.sourceSummary = sourceSummary
        self.declaredLoading = loading
        self.callers = callers.flatMap { $0.isEmpty ? nil : $0 }
            ?? ToolCallers.defaultCallers(definition: definition, transportKind: transportKind, source: source)
        self.source = source
        self.transportKind = transportKind
        self.effectClass = effectClass
        self.parallelHint = parallelHint
        self.groupPolicyTags = groupPolicyTags
        self.haltsLoop = haltsLoop ?? Self.defaultHaltsLoop(for: definition.name)
        self.executionEnvironment = executionEnvironment
            ?? Self.defaultExecutionEnvironmentDescriptor(transportKind: transportKind)
        self.normalizedSchemaFingerprint = normalizedSchemaFingerprint
        self.normalizedSchemaVersion = normalizedSchemaVersion
        self.normalizedTopLevelType = normalizedTopLevelType
        self.normalizedRequiredCount = normalizedRequiredCount
        self.normalizedPropertyCount = normalizedPropertyCount
        self.canonicalParametersSchema = canonicalParametersSchema
        self.originalParametersSchema = originalParametersSchema
        self.aliases = Self.normalizedAliases(aliases ?? ToolBuiltinAliases.aliases(forCanonicalName: definition.name))
        self.maxResultSizeBeforeSpill = maxResultSizeBeforeSpill
        self.spillExempt = spillExempt ?? ToolRegistrySpillPolicy.isSpillExempt(toolName: definition.name)
        self.policyTags = Self.augmentedPolicyTags(
            policyTags,
            definition: definition,
            transportKind: transportKind,
            source: source
        )
    }

    init(
        definition: ToolDefinition,
        source: ToolListingSource,
        effectClass: EffectClass = .unknown,
        parallelHint: ParallelHint = .unknown,
        policyTags: Set<PolicyTag> = [],
        groupPolicyTags: Set<String> = [],
        haltsLoop: Bool? = nil,
        executionEnvironment: ExecutionEnvironmentDescriptor? = nil,
        normalizedSchemaFingerprint: String? = nil,
        normalizedSchemaVersion: String? = nil,
        normalizedTopLevelType: String? = nil,
        normalizedRequiredCount: Int? = nil,
        normalizedPropertyCount: Int? = nil,
        canonicalParametersSchema: JSON? = nil,
        originalParametersSchema: JSON? = nil,
        aliases: [String]? = nil,
        callers: Set<ToolCaller>? = nil,
        loading: ToolLoading? = nil,
        outputSchema: JSON? = nil
    ) {
        let transportKind: TransportKind
        switch source {
        case .local:
            transportKind = .local
        case .mcp:
            transportKind = .mcp
        case .a2a:
            transportKind = .a2a
        case .device:
            transportKind = .device
        case .unknown:
            transportKind = .unknown
        }
        self.init(
            definition: definition,
            source: source,
            transportKind: transportKind,
            effectClass: effectClass,
            parallelHint: parallelHint,
            policyTags: policyTags,
            groupPolicyTags: groupPolicyTags,
            haltsLoop: haltsLoop,
            executionEnvironment: executionEnvironment,
            normalizedSchemaFingerprint: normalizedSchemaFingerprint,
            normalizedSchemaVersion: normalizedSchemaVersion,
            normalizedTopLevelType: normalizedTopLevelType,
            normalizedRequiredCount: normalizedRequiredCount,
            normalizedPropertyCount: normalizedPropertyCount,
            canonicalParametersSchema: canonicalParametersSchema,
            originalParametersSchema: originalParametersSchema,
            aliases: aliases,
            callers: callers,
            loading: loading,
            outputSchema: outputSchema
        )
    }

    init(descriptor: RegisteredToolDescriptor) {
        var source: ToolListingSource
        var transportKind: TransportKind
        let host = ToolHost(policyTags: descriptor.policyTags) ?? .gateway
        switch descriptor.source {
        case .local:
            source = .local
            transportKind = .local
        case .mcp:
            source = .mcp
            transportKind = .mcp
        case .a2a:
            source = .a2a
            transportKind = .a2a
        case .acp:
            source = .unknown
            transportKind = .acp
        case .unknown:
            source = .unknown
            transportKind = .unknown
        }
        if case .device = host { (source, transportKind) = (.device, .device) }
        let effectClass: EffectClass
        switch descriptor.effectClass {
        case .readOnly:
            effectClass = .readOnly
        case .mutating:
            effectClass = .mutating
        case .unknown:
            effectClass = .unknown
        }
        let parallelHint: ParallelHint
        switch descriptor.parallelHint {
        case .parallelizable:
            parallelHint = .parallelizable
        case .serialOnly:
            parallelHint = .serialOnly
        case .unknown:
            parallelHint = .unknown
        }
        var policyTags = Set(descriptor.policyTags.compactMap { tag in
            PolicyTag(rawValue: tag.rawValue)
        })
        policyTags = Self.augmentedPolicyTags(
            policyTags,
            definition: descriptor.definition,
            transportKind: transportKind,
            source: source
        )
        let groupPolicyTags = Set(
            descriptor.policyTags
                .map(\.rawValue)
                .filter { $0.lowercased().hasPrefix("group:") }
        )
        let executionEnvironment = Self.executionEnvironmentDescriptor(
            from: descriptor,
            transportKind: transportKind
        )
        let aliases: [String]
        switch source {
        case .local:
            aliases = ToolBuiltinAliases.aliases(forCanonicalName: descriptor.definition.name)
        default:
            aliases = []
        }
        self.init(
            definition: descriptor.definition,
            source: source,
            transportKind: transportKind,
            effectClass: effectClass,
            parallelHint: parallelHint,
            policyTags: policyTags,
            groupPolicyTags: groupPolicyTags,
            haltsLoop: Self.defaultHaltsLoop(for: descriptor.definition.name) || descriptor.policyTags.contains(Self.haltsLoopPolicyTag),
            executionEnvironment: executionEnvironment,
            normalizedSchemaFingerprint: descriptor.normalizedSchemaFingerprint,
            normalizedSchemaVersion: descriptor.normalizedSchemaVersion,
            normalizedTopLevelType: descriptor.schemaSummary.topLevelType,
            normalizedRequiredCount: descriptor.schemaSummary.requiredCount,
            normalizedPropertyCount: descriptor.schemaSummary.propertyCount,
            canonicalParametersSchema: descriptor.normalizedSchema.schema,
            originalParametersSchema: descriptor.normalizedSchema.originalSchema,
            aliases: aliases,
            maxResultSizeBeforeSpill: nil,
            spillExempt: ToolRegistrySpillPolicy.isSpillExempt(toolName: descriptor.definition.name),
            searchHint: DeferredToolLoading.searchHint(fromPolicyTags: descriptor.policyTags),
            sourceSummary: DeferredToolLoading.sourceSummary(fromPolicyTags: descriptor.policyTags),
            callers: ToolCallers.declared(fromPolicyTags: descriptor.policyTags),
            loading: DeferredToolLoading.loading(fromPolicyTags: descriptor.policyTags),
            outputSchema: ToolResultChannels.outputSchema(fromPolicyTags: descriptor.policyTags),
            host: host,
            risk: RiskClass(policyTags: descriptor.policyTags)
        )
    }

    /// The entry stands for an agent on one of the owner's devices, not for a tool there.
    var isDeviceAgent: Bool { SubAgentTransportKind(rawOrAlias: executionEnvironment.adapterID) == .device }

    func withExecutionEnvironment(
        _ executionEnvironment: ExecutionEnvironmentDescriptor
    ) -> ToolRegistryEntry {
        copy(executionEnvironment: executionEnvironment)
    }

    /// The same entry with a different model-facing description, such as one computed for this turn.
    func replacingDescription(_ description: String) -> ToolRegistryEntry {
        copy(definition: ToolDefinition(
            name: definition.name,
            description: description,
            parameters: definition.parameters,
            type: definition.type
        ))
    }

    private func copy(
        definition: ToolDefinition? = nil,
        executionEnvironment: ExecutionEnvironmentDescriptor? = nil
    ) -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: definition ?? self.definition,
            source: source,
            transportKind: transportKind,
            effectClass: effectClass,
            parallelHint: parallelHint,
            policyTags: policyTags,
            groupPolicyTags: groupPolicyTags,
            haltsLoop: haltsLoop,
            executionEnvironment: executionEnvironment ?? self.executionEnvironment,
            normalizedSchemaFingerprint: normalizedSchemaFingerprint,
            normalizedSchemaVersion: normalizedSchemaVersion,
            normalizedTopLevelType: normalizedTopLevelType,
            normalizedRequiredCount: normalizedRequiredCount,
            normalizedPropertyCount: normalizedPropertyCount,
            canonicalParametersSchema: canonicalParametersSchema,
            originalParametersSchema: originalParametersSchema,
            aliases: aliases,
            maxResultSizeBeforeSpill: maxResultSizeBeforeSpill,
            spillExempt: spillExempt,
            searchHint: searchHint,
            sourceSummary: sourceSummary,
            callers: callers,
            loading: declaredLoading,
            outputSchema: outputSchema,
            host: host,
            risk: risk
        )
    }

    /// How much a call with these arguments can change, leaving elevation aside. A tool that doesn't say may do
    /// anything inside the sandbox.
    func riskClass(for arguments: JSON) -> RiskClass {
        if ToolRegistryResultFormattingPolicy.isDelegateTool(entry: self) {
            let declared = risk ?? .execute
            return switch SubAgentTransportKind.resolve(for: self) {
            case .inProcess, .device: declared
            case .a2a, .acpStdio, .customEndpoint, .unknown: max(declared, .execute)
            }
        }
        if let risk { return risk }
        return ToolCallCapabilityClassifier.callIsReadOnly(entry: self, arguments: arguments) ? .read : .execute
    }

    /// Whether every call counts as read-only when the mode asks about side effects. A polymorphic tool's calls are
    /// judged one by one instead.
    var isReadOnlyForTurnApproval: Bool {
        ToolCallCapabilityClassifier.isPolymorphic(name) || effectClass == .readOnly || risk == .read
    }

    private static func normalizedAliases(_ aliases: [String]) -> [String] {
        var seen: Set<String> = []
        return aliases.compactMap { alias in
            let normalized = ToolRegistryNameIndex.normalizeToken(alias)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { return nil }
            return normalized
        }
    }

    private static func augmentedPolicyTags(
        _ policyTags: Set<PolicyTag>,
        definition: ToolDefinition,
        transportKind: TransportKind,
        source: ToolListingSource
    ) -> Set<PolicyTag> {
        var resolved = policyTags
        if transportKind == .a2a || source == .a2a || definition.type == .a2aAgent {
            resolved.insert(.exactContentObservation)
            resolved.insert(.compactionProtected)
        } else if transportKind == .acp || definition.type == .acpAgent {
            resolved.insert(.exactContentObservation)
            resolved.insert(.compactionProtected)
        } else if ToolRegistryResultFormattingPolicy.isDelegateToolName(definition.name) {
            resolved.insert(.exactContentObservation)
            resolved.insert(.compactionProtected)
        }
        return resolved
    }

    var availableToolInfo: AvailableToolInfo {
        AvailableToolInfo(
            name: name,
            description: description,
            source: source,
            normalizedSchemaFingerprint: normalizedSchemaFingerprint,
            normalizedSchemaVersion: normalizedSchemaVersion,
            normalizedTopLevelType: normalizedTopLevelType,
            normalizedRequiredCount: normalizedRequiredCount,
            normalizedPropertyCount: normalizedPropertyCount
        )
    }

    private static func defaultExecutionEnvironmentDescriptor(
        transportKind: TransportKind
    ) -> ExecutionEnvironmentDescriptor {
        switch transportKind {
        case .local:
            return ExecutionEnvironmentDescriptor(
                kind: .local,
                adapterID: "tool-env.local.default",
                isolationLevel: .inProcess
            )
        case .mcp:
            return ExecutionEnvironmentDescriptor(
                kind: .mcp,
                adapterID: "tool-env.mcp.default",
                isolationLevel: .remoteManaged
            )
        case .a2a:
            return ExecutionEnvironmentDescriptor(
                kind: .a2a,
                adapterID: "tool-env.a2a.default",
                isolationLevel: .remoteExternal
            )
        case .acp:
            return ExecutionEnvironmentDescriptor(
                kind: .mcp,
                adapterID: SubAgentTransportKind.acpStdio.rawValue,
                isolationLevel: .remoteManaged
            )
        case .device:
            return ExecutionEnvironmentDescriptor(
                kind: .device,
                adapterID: "tool-env.device.default",
                isolationLevel: .remoteManaged
            )
        case .unknown:
            return ExecutionEnvironmentDescriptor(
                kind: .unknown,
                adapterID: "tool-env.unknown.default",
                isolationLevel: .unknown
            )
        }
    }

    /// Declares a provider's tool a halt signal: calling it ends a `terminal-tool` loop.
    static let haltsLoopPolicyTag = ToolPolicyTag(rawValue: "halts-loop")

    private static func defaultHaltsLoop(for toolName: String) -> Bool {
        let normalized = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Self.haltSignalToolNames.contains(normalized)
    }

    private static let haltSignalToolNames: Set<String> = [
        "finish",
        "ask_user",
        "declare_agent_build_complete",
        "exit_plan_mode",
    ]

    private static func executionEnvironmentDescriptor(
        from descriptor: RegisteredToolDescriptor,
        transportKind: TransportKind
    ) -> ExecutionEnvironmentDescriptor {
        let fallback = defaultExecutionEnvironmentDescriptor(transportKind: transportKind)
        let tags = descriptor.policyTags.map(\.rawValue)
        let kind = tags
            .lazy
            .compactMap(parseExecutionEnvironmentKind(from:))
            .first ?? fallback.kind
        let adapterID = tags
            .lazy
            .compactMap(parseExecutionEnvironmentAdapterID(from:))
            .first ?? fallback.adapterID
        let isolationLevel = tags
            .lazy
            .compactMap(parseExecutionIsolationLevel(from:))
            .first ?? fallback.isolationLevel
        return ExecutionEnvironmentDescriptor(
            kind: kind,
            adapterID: adapterID,
            isolationLevel: isolationLevel
        )
    }

    private static func parseExecutionEnvironmentKind(
        from rawTag: String
    ) -> ExecutionEnvironmentKind? {
        guard let value = ExecutionEnvironmentTagParser.extractTaggedValue(
            raw: rawTag,
            prefixes: [ExecutionEnvironmentTagParser.kindPrefix, ExecutionEnvironmentTagParser.kindLegacyPrefix]
        ) else { return nil }
        return ExecutionEnvironmentKind(rawValue: value.lowercased())
    }

    private static func parseExecutionEnvironmentAdapterID(
        from rawTag: String
    ) -> String? {
        ExecutionEnvironmentTagParser.extractTaggedValue(
            raw: rawTag,
            prefixes: [ExecutionEnvironmentTagParser.adapterPrefix, ExecutionEnvironmentTagParser.adapterLegacyPrefix]
        )
    }

    private static func parseExecutionIsolationLevel(
        from rawTag: String
    ) -> ExecutionIsolationLevel? {
        guard let value = ExecutionEnvironmentTagParser.extractTaggedValue(
            raw: rawTag,
            prefixes: [ExecutionEnvironmentTagParser.isolationPrefix, ExecutionEnvironmentTagParser.isolationLegacyPrefix]
        ) else { return nil }
        let normalized = value.lowercased()
        switch normalized {
        case ExecutionIsolationLevel.inProcess.rawValue, "inprocess", "local":
            return .inProcess
        case ExecutionIsolationLevel.remoteManaged.rawValue, "remotemanaged":
            return .remoteManaged
        case ExecutionIsolationLevel.remoteExternal.rawValue, "remoteexternal":
            return .remoteExternal
        case ExecutionIsolationLevel.unknown.rawValue:
            return .unknown
        default:
            return nil
        }
    }
}

protocol ToolExecutionEnvironmentAdapting: Sendable {
    var id: String { get }
    func descriptor(for entry: ToolRegistryEntry) -> ToolRegistryEntry.ExecutionEnvironmentDescriptor
}

struct DefaultToolExecutionEnvironmentAdapter: ToolExecutionEnvironmentAdapting {
    let id = "tool-execution-environment.default"

    func descriptor(for entry: ToolRegistryEntry) -> ToolRegistryEntry.ExecutionEnvironmentDescriptor {
        entry.executionEnvironment
    }
}
