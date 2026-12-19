import Foundation
import Logging

// MARK: - Tool policy (PromptConfig.json)

/// Tool-system policy from `PromptConfig` (approval/escalation/dispatch/env/sub-agent hosting).
///
/// Configure the `toolPolicy` object in **PromptConfig.json** (bundled with the server target). Examples,
/// key reference, and interaction with conversation routing policy (`routingPrefs.explicitToolPolicy`)
/// follow in the comments below.
///
/// **Quick reference**
/// - Omit `toolPolicy` entirely → no restriction (all registered tools eligible, before user overrides).
/// - Runtime context path (`ModePolicyContext`) now uses ``ResolvedModeProfile.tools`` as canonical mode allow/deny ownership.
///
/// Reload the server after editing ``PromptConfig`` so changes take effect.
public struct ToolPolicyConfiguration: Sendable {
    public enum DispatchPlannerMode: String, Sendable, Codable, Equatable {
        case serial
        /// Parsed for backward-compatible config reads only. Harness production paths remap to ``mixedDeterministic``.
        case allParallel
        case mixedDeterministic
    }

    public enum DescriptorValidationMode: String, Sendable, Codable, Equatable {
        case warning
        case strict
    }

    public enum ApprovalTimeoutBehavior: String, Sendable, Codable, Equatable {
        case autoDeny
        case autoApprove
    }

    public enum ElevatedExecutionPolicy: String, Sendable, Codable, Equatable {
        case privilegedDispatch
    }

    /// Policy when a tool dispatch hits the execution wall-clock timeout.
    public enum OnToolTimeoutPolicy: String, Sendable, Codable, Equatable {
        /// Append an error tool result and continue the agent loop (default).
        case `continue` = "continue"
        /// Fail the run after publishing the failed tool lifecycle event.
        case failRun
    }

    public enum ExecutionEnvironmentKind: String, Sendable, Codable, Equatable, CaseIterable {
        case local
        case docker
        case ssh
        case mcp
        case a2a
        case unknown
    }

    public struct ExecutionEnvironmentPolicy: Sendable, Equatable {
        public var disallowed: Set<ExecutionEnvironmentKind>
        public var approvalRequired: Set<ExecutionEnvironmentKind>
        public var escalationRequired: Set<ExecutionEnvironmentKind>
        public var disallowedAdapterIDs: Set<String>
        public var approvalRequiredAdapterIDs: Set<String>
        public var escalationRequiredAdapterIDs: Set<String>

        public static let unrestricted = ExecutionEnvironmentPolicy(
            disallowed: [],
            approvalRequired: [],
            escalationRequired: [],
            disallowedAdapterIDs: [],
            approvalRequiredAdapterIDs: [],
            escalationRequiredAdapterIDs: []
        )

        public init(
            disallowed: Set<ExecutionEnvironmentKind> = [],
            approvalRequired: Set<ExecutionEnvironmentKind> = [],
            escalationRequired: Set<ExecutionEnvironmentKind> = [],
            disallowedAdapterIDs: Set<String> = [],
            approvalRequiredAdapterIDs: Set<String> = [],
            escalationRequiredAdapterIDs: Set<String> = []
        ) {
            self.disallowed = disallowed
            self.approvalRequired = approvalRequired
            self.escalationRequired = escalationRequired
            self.disallowedAdapterIDs = Set(
                disallowedAdapterIDs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
            self.approvalRequiredAdapterIDs = Set(
                approvalRequiredAdapterIDs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
            self.escalationRequiredAdapterIDs = Set(
                escalationRequiredAdapterIDs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        }
    }

    private let sensitiveToolNames: Set<String>
    private let escalationRequiredToolNames: Set<String>
    private let approvalRequiredToolNames: Set<String>
    private let elevatedToolNames: Set<String>
    private let perCallElevatedToolNames: Set<String>
    private let sensitiveToolRules: [ToolPolicyRule]
    private let escalationRequiredToolRules: [ToolPolicyRule]
    private let approvalRequiredToolRules: [ToolPolicyRule]
    private let elevatedToolRules: [ToolPolicyRule]
    private let perCallElevatedToolRules: [ToolPolicyRule]
    public let elevatedAllowFrom: ElevatedAllowlist
    /// Where a command runs that is let out of the sandbox for one call.
    public let elevatedPath: ElevatedExecPath
    private let subAgentHostingPolicyConfiguration: SubAgentHostingPolicyConfiguration
    public let descriptorValidationMode: DescriptorValidationMode
    /// Approval wait timeout in milliseconds. `nil` disables the timeout so the
    /// harness waits indefinitely for a user response (`autoDeny`/`autoApprove`
    /// only apply when a finite timeout is set).
    public let approvalTimeoutMilliseconds: Int?
    public let approvalTimeoutBehavior: ApprovalTimeoutBehavior
    /// Who besides the owner may answer approvals, from `approvals.approvers`.
    public let approvalApprovers: [ApprovalApprover]
    public let approvalSeverityDefault: String
    public let approvalElevatedSeverityDefault: String
    public let elevatedExecutionPolicy: ElevatedExecutionPolicy
    public let executionEnvironmentPolicy: ExecutionEnvironmentPolicy
    public let parallelDispatchEnabled: Bool
    public let dispatchPlannerMode: DispatchPlannerMode?
    public let pendingToolTimeoutSeconds: TimeInterval?
    /// Wall-clock bound for each tool dispatch (seconds). Default 300.
    public let toolCallTimeoutSeconds: TimeInterval
    /// Heartbeat interval for in-flight tool watchdog logs (seconds). Default 20.
    public let toolCallWatchdogIntervalSeconds: TimeInterval
    /// Recovery policy after a tool execution timeout.
    public let onToolTimeout: OnToolTimeoutPolicy
    /// When true, attempt a single MCP client reconnect after tool timeout via Kit `MCPManager.reconnectClient(named:)`.
    public let mcpReconnectOnToolTimeout: Bool

    /// Mode-transition tools that are ask-classified by default (`planning.md`).
    public static let modeTransitionApprovalRequiredToolNames: Set<String> = [
        ModeTransitionToolProvider.enterPlanModeToolName,
        ModeTransitionToolProvider.exitPlanModeToolName,
    ]

    init(
        sensitiveToolNames: Set<String> = [],
        escalationRequiredToolNames: Set<String> = [],
        approvalRequiredToolNames: Set<String> = modeTransitionApprovalRequiredToolNames,
        elevatedToolNames: Set<String> = [],
        perCallElevatedToolNames: Set<String> = [],
        elevatedAllowFrom: ElevatedAllowlist = .cliDefault,
        elevatedPath: ElevatedExecPath = .gateway,
        subAgentHostingPolicyConfiguration: SubAgentHostingPolicyConfiguration = .empty,
        descriptorValidationMode: DescriptorValidationMode = .warning,
        approvalTimeoutMilliseconds: Int? = 120_000,
        approvalTimeoutBehavior: ApprovalTimeoutBehavior = .autoDeny,
        approvalApprovers: [ApprovalApprover] = [],
        approvalSeverityDefault: String = "medium",
        approvalElevatedSeverityDefault: String = "high",
        elevatedExecutionPolicy: ElevatedExecutionPolicy = .privilegedDispatch,
        executionEnvironmentPolicy: ExecutionEnvironmentPolicy = .unrestricted,
        parallelDispatchEnabled: Bool = false,
        dispatchPlannerMode: DispatchPlannerMode? = nil,
        pendingToolTimeoutSeconds: TimeInterval? = nil,
        toolCallTimeoutSeconds: TimeInterval = 300,
        toolCallWatchdogIntervalSeconds: TimeInterval = 20,
        onToolTimeout: OnToolTimeoutPolicy = .continue,
        mcpReconnectOnToolTimeout: Bool = false
    ) {
        self.sensitiveToolNames = sensitiveToolNames
        self.escalationRequiredToolNames = escalationRequiredToolNames
        self.approvalRequiredToolNames = approvalRequiredToolNames
        self.elevatedToolNames = elevatedToolNames
        self.perCallElevatedToolNames = perCallElevatedToolNames
        self.sensitiveToolRules = ToolPolicyRulesCache.parseList(Array(sensitiveToolNames).sorted())
        self.escalationRequiredToolRules = ToolPolicyRulesCache.parseList(Array(escalationRequiredToolNames).sorted())
        self.approvalRequiredToolRules = ToolPolicyRulesCache.parseList(Array(approvalRequiredToolNames).sorted())
        self.elevatedToolRules = ToolPolicyRulesCache.parseList(Array(elevatedToolNames).sorted())
        self.perCallElevatedToolRules = ToolPolicyRulesCache.parseList(Array(perCallElevatedToolNames).sorted())
        self.elevatedAllowFrom = elevatedAllowFrom
        self.elevatedPath = elevatedPath
        self.subAgentHostingPolicyConfiguration = subAgentHostingPolicyConfiguration
        self.descriptorValidationMode = descriptorValidationMode
        self.approvalTimeoutMilliseconds = approvalTimeoutMilliseconds.map { max(1_000, $0) }
        self.approvalTimeoutBehavior = approvalTimeoutBehavior
        self.approvalApprovers = approvalApprovers
        self.approvalSeverityDefault = approvalSeverityDefault.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "medium"
            : approvalSeverityDefault
        self.approvalElevatedSeverityDefault = approvalElevatedSeverityDefault.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "high"
            : approvalElevatedSeverityDefault
        self.elevatedExecutionPolicy = elevatedExecutionPolicy
        self.executionEnvironmentPolicy = executionEnvironmentPolicy
        self.parallelDispatchEnabled = parallelDispatchEnabled
        self.dispatchPlannerMode = dispatchPlannerMode
        self.pendingToolTimeoutSeconds = pendingToolTimeoutSeconds
        self.toolCallTimeoutSeconds = toolCallTimeoutSeconds > 0 ? toolCallTimeoutSeconds : 300
        self.toolCallWatchdogIntervalSeconds = toolCallWatchdogIntervalSeconds > 0 ? toolCallWatchdogIntervalSeconds : 20
        self.onToolTimeout = onToolTimeout
        self.mcpReconnectOnToolTimeout = mcpReconnectOnToolTimeout
    }

    /// Unrestricted policy (used when `toolPolicy` is missing from JSON).
    public static let unrestricted = unrestricted(approvers: [])

    private static func unrestricted(approvers: [ApprovalApprover]) -> ToolPolicyConfiguration {
        ToolPolicyConfiguration(
            sensitiveToolNames: [],
            escalationRequiredToolNames: [],
            approvalRequiredToolNames: [],
            elevatedToolNames: [],
            perCallElevatedToolNames: [],
            elevatedAllowFrom: .cliDefault,
            subAgentHostingPolicyConfiguration: .empty,
            descriptorValidationMode: .warning,
            approvalTimeoutMilliseconds: 120_000,
            approvalTimeoutBehavior: .autoDeny,
            approvalApprovers: approvers,
            approvalSeverityDefault: "medium",
            approvalElevatedSeverityDefault: "high",
            elevatedExecutionPolicy: .privilegedDispatch,
            executionEnvironmentPolicy: .unrestricted,
            parallelDispatchEnabled: false,
            dispatchPlannerMode: nil,
            pendingToolTimeoutSeconds: nil,
            toolCallTimeoutSeconds: 300,
            toolCallWatchdogIntervalSeconds: 20,
            onToolTimeout: .continue,
            mcpReconnectOnToolTimeout: false
        )
    }

    /// Stable digest for system-prompt assembly fingerprinting (allowlist shape only).
    public func stableAllowlistSignature() -> String {
        Self.hostPolicySignature(
            sensitiveToolNames: sensitiveToolNames,
            escalationRequiredToolNames: escalationRequiredToolNames,
            approvalRequiredToolNames: approvalRequiredToolNames,
            elevatedToolNames: elevatedToolNames,
            perCallElevatedToolNames: perCallElevatedToolNames,
            elevatedAllowFrom: elevatedAllowFrom,
            elevatedPath: elevatedPath,
            subAgentHostingPolicyConfiguration: subAgentHostingPolicyConfiguration,
            descriptorValidationMode: descriptorValidationMode,
            approvalTimeoutMilliseconds: approvalTimeoutMilliseconds,
            approvalTimeoutBehavior: approvalTimeoutBehavior,
            approvalSeverityDefault: approvalSeverityDefault,
            approvalElevatedSeverityDefault: approvalElevatedSeverityDefault,
            elevatedExecutionPolicy: elevatedExecutionPolicy,
            executionEnvironmentPolicy: executionEnvironmentPolicy,
            parallelDispatchEnabled: parallelDispatchEnabled,
            dispatchPlannerMode: dispatchPlannerMode,
            pendingToolTimeoutSeconds: pendingToolTimeoutSeconds,
            toolCallTimeoutSeconds: toolCallTimeoutSeconds,
            toolCallWatchdogIntervalSeconds: toolCallWatchdogIntervalSeconds,
            onToolTimeout: onToolTimeout,
            mcpReconnectOnToolTimeout: mcpReconnectOnToolTimeout
        )
    }

    private static func hostPolicySignature(
        sensitiveToolNames: Set<String>,
        escalationRequiredToolNames: Set<String>,
        approvalRequiredToolNames: Set<String>,
        elevatedToolNames: Set<String>,
        perCallElevatedToolNames: Set<String>,
        elevatedAllowFrom: ElevatedAllowlist,
        elevatedPath: ElevatedExecPath,
        subAgentHostingPolicyConfiguration: SubAgentHostingPolicyConfiguration,
        descriptorValidationMode: DescriptorValidationMode,
        approvalTimeoutMilliseconds: Int?,
        approvalTimeoutBehavior: ApprovalTimeoutBehavior,
        approvalSeverityDefault: String,
        approvalElevatedSeverityDefault: String,
        elevatedExecutionPolicy: ElevatedExecutionPolicy,
        executionEnvironmentPolicy: ExecutionEnvironmentPolicy,
        parallelDispatchEnabled: Bool,
        dispatchPlannerMode: DispatchPlannerMode?,
        pendingToolTimeoutSeconds: TimeInterval?,
        toolCallTimeoutSeconds: TimeInterval,
        toolCallWatchdogIntervalSeconds: TimeInterval,
        onToolTimeout: OnToolTimeoutPolicy,
        mcpReconnectOnToolTimeout: Bool
    ) -> String {
        let sensitiveSlice = "sensitive:\(sensitiveToolNames.sorted().joined(separator: ","))"
        let escalationSlice = "escalationRequired:\(escalationRequiredToolNames.sorted().joined(separator: ","))"
        let approvalSlice = "approvalRequired:\(approvalRequiredToolNames.sorted().joined(separator: ","))"
        let elevatedSlice = "elevated:\(elevatedToolNames.sorted().joined(separator: ","))"
        let perCallElevatedSlice = "elevatedPerCall:\(perCallElevatedToolNames.sorted().joined(separator: ","))"
        let allowFromParts = elevatedAllowFrom.allowFrom.keys.sorted().map { surface -> String in
            let ids = elevatedAllowFrom.allowFrom[surface]?.sorted().joined(separator: ",") ?? ""
            return "\(surface)=\(ids)"
        }
        let elevatedAllowFromSlice = "elevatedAllowFrom:\(allowFromParts.joined(separator: ";"))"
        let hostingSlice = "subAgentHosting:\(subAgentHostingPolicyConfiguration.stableSignature())"
        let descriptorValidation = "descriptorValidation:\(descriptorValidationMode.rawValue)"
        let approvalTimeoutSlice = "approvalTimeoutMs:\(approvalTimeoutMilliseconds.map(String.init) ?? "disabled")"
        let approvalTimeoutBehaviorSlice = "approvalTimeoutBehavior:\(approvalTimeoutBehavior.rawValue)"
        let approvalSeveritySlice = "approvalSeverity:\(approvalSeverityDefault)"
        let approvalElevatedSeveritySlice = "approvalElevatedSeverity:\(approvalElevatedSeverityDefault)"
        let elevatedExecutionPolicySlice = "elevatedExecutionPolicy:\(elevatedExecutionPolicy.rawValue)"
        let envPolicySlice = "environmentPolicy:disallow=\(executionEnvironmentPolicy.disallowed.map(\.rawValue).sorted().joined(separator: ","));approval=\(executionEnvironmentPolicy.approvalRequired.map(\.rawValue).sorted().joined(separator: ","));escalation=\(executionEnvironmentPolicy.escalationRequired.map(\.rawValue).sorted().joined(separator: ","));disallowAdapters=\(executionEnvironmentPolicy.disallowedAdapterIDs.sorted().joined(separator: ","));approvalAdapters=\(executionEnvironmentPolicy.approvalRequiredAdapterIDs.sorted().joined(separator: ","));escalationAdapters=\(executionEnvironmentPolicy.escalationRequiredAdapterIDs.sorted().joined(separator: ","))"
        let parallel = "parallel:\(parallelDispatchEnabled ? "enabled" : "disabled")"
        let planner = "planner:\(dispatchPlannerMode?.rawValue ?? "nil")"
        let timeout = "pendingTimeout:\(pendingToolTimeoutSeconds.map { String(format: "%.3f", $0) } ?? "nil")"
        let toolCallTimeout = "toolCallTimeout:\(String(format: "%.3f", toolCallTimeoutSeconds))"
        let watchdog = "toolCallWatchdog:\(String(format: "%.3f", toolCallWatchdogIntervalSeconds))"
        let onTimeout = "onToolTimeout:\(onToolTimeout.rawValue)"
        let mcpReconnect = "mcpReconnectOnToolTimeout:\(mcpReconnectOnToolTimeout ? "true" : "false")"
        return [
            sensitiveSlice,
            escalationSlice,
            approvalSlice,
            elevatedSlice,
            perCallElevatedSlice,
            elevatedAllowFromSlice,
            "elevatedPath:\(elevatedPath.rawValue)",
            hostingSlice,
            descriptorValidation,
            approvalTimeoutSlice,
            approvalTimeoutBehaviorSlice,
            approvalSeveritySlice,
            approvalElevatedSeveritySlice,
            elevatedExecutionPolicySlice,
            envPolicySlice,
            parallel,
            planner,
            timeout,
            toolCallTimeout,
            watchdog,
            onTimeout,
            mcpReconnect,
        ]
            .joined(separator: "|")
    }

    func subAgentHostingPolicy(forDelegateToolName name: String) -> SubAgentHostingPolicy {
        subAgentHostingPolicyConfiguration.policy(forDelegateToolName: name)
    }

    func subAgentHostingPolicy(forHostPersonaID hostPersonaID: String) -> SubAgentHostingPolicy? {
        subAgentHostingPolicyConfiguration.policy(forHostPersonaID: hostPersonaID)
    }

    func coherencePolicyLists() -> [ToolPolicyCoherencePolicyList] {
        [
            ToolPolicyCoherencePolicyList(scope: .promptConfigSensitive, rules: sensitiveToolRules),
            ToolPolicyCoherencePolicyList(scope: .promptConfigRequireApproval, rules: approvalRequiredToolRules),
            ToolPolicyCoherencePolicyList(scope: .promptConfigEscalationRequired, rules: escalationRequiredToolRules),
            ToolPolicyCoherencePolicyList(scope: .promptConfigElevated, rules: elevatedToolRules),
        ]
    }

    public func isToolAllowed(name: String, context: ModePolicyContext) -> Bool {
        isToolAllowed(name: name, context: context, groupIndex: .empty, entry: nil)
    }

    func isToolAllowed(
        name: String,
        context: ModePolicyContext,
        groupIndex: ToolPolicyGroupIndex,
        entry: ToolRegistryEntry?
    ) -> Bool {
        Self.profileToolsSliceAllows(
            context.resolvedProfile.tools,
            toolName: name,
            groupIndex: groupIndex,
            entry: entry
        )
    }

    public func isToolDenied(name: String, context: ModePolicyContext) -> Bool {
        isToolDenied(name: name, context: context, groupIndex: .empty, entry: nil)
    }

    func isToolDenied(
        name: String,
        context: ModePolicyContext,
        groupIndex: ToolPolicyGroupIndex,
        entry: ToolRegistryEntry?
    ) -> Bool {
        Self.evalDenylist(
            context.resolvedProfile.tools.deny,
            toolName: name,
            groupIndex: groupIndex,
            entry: entry
        )
    }

    /// Composes PromptConfig approval tags with ``ModeProfileToolsSlice/approvalPolicy`` (`modes.md`).
    public func requiresApproval(
        toolName: String,
        context: ModePolicyContext,
        toolIsReadOnly: Bool,
        entryRequiresApprovalTag: Bool
    ) -> Bool {
        let base = requiresApproval(name: toolName) || entryRequiresApprovalTag
        guard let slicePolicy = context.resolvedProfile.tools.approvalPolicy else {
            return base
        }
        let sliceAdds: Bool = switch slicePolicy {
        case .never:
            false
        case .all:
            true
        case .sideEffects:
            !toolIsReadOnly
        }
        return base || sliceAdds
    }

    private static func profileToolsSliceAllows(
        _ slice: ModeProfileToolsSlice,
        toolName: String,
        groupIndex: ToolPolicyGroupIndex,
        entry: ToolRegistryEntry?
    ) -> Bool {
        guard let allow = slice.allow else { return true }
        return evalAllowlist(allow, toolName: toolName, groupIndex: groupIndex, entry: entry)
    }

    public func isToolSensitive(name: String) -> Bool {
        isToolSensitive(name: name, groupIndex: .empty)
    }

    func isToolSensitive(name: String, groupIndex: ToolPolicyGroupIndex) -> Bool {
        ToolPolicyNameMatcher.listMatches(
            rules: sensitiveToolRules,
            toolName: name,
            entry: nil,
            groupIndex: groupIndex
        )
    }

    public func requiresEscalation(name: String) -> Bool {
        requiresEscalation(name: name, groupIndex: .empty)
    }

    func requiresEscalation(name: String, groupIndex: ToolPolicyGroupIndex) -> Bool {
        ToolPolicyNameMatcher.listMatches(
            rules: escalationRequiredToolRules,
            toolName: name,
            groupIndex: groupIndex
        )
    }

    public func requiresApproval(name: String) -> Bool {
        requiresApproval(name: name, groupIndex: .empty)
    }

    func requiresApproval(name: String, groupIndex: ToolPolicyGroupIndex) -> Bool {
        ToolPolicyNameMatcher.listMatches(
            rules: approvalRequiredToolRules,
            toolName: name,
            groupIndex: groupIndex
        )
    }

    public func isElevatedTool(name: String) -> Bool {
        isElevatedTool(name: name, groupIndex: .empty)
    }

    func isElevatedTool(name: String, groupIndex: ToolPolicyGroupIndex) -> Bool {
        ToolPolicyNameMatcher.listMatches(
            rules: elevatedToolRules,
            toolName: name,
            groupIndex: groupIndex
        )
    }

    public func isPerCallElevatedTool(name: String) -> Bool {
        isPerCallElevatedTool(name: name, groupIndex: .empty)
    }

    func isPerCallElevatedTool(name: String, groupIndex: ToolPolicyGroupIndex) -> Bool {
        ToolPolicyNameMatcher.listMatches(
            rules: perCallElevatedToolRules,
            toolName: name,
            groupIndex: groupIndex
        )
    }

    /// Per-call elevation mode for a tool: sandboxed by default, elevating only
    /// when a call opts in, governed by the exec-approval path and `allowFrom`.
    public func perCallElevationMode(name: String) -> ElevatedMode? {
        isPerCallElevatedTool(name: name) ? .ask : nil
    }

    public func isExecutionEnvironmentAllowed(kind: ExecutionEnvironmentKind) -> Bool {
        !executionEnvironmentPolicy.disallowed.contains(kind)
    }

    public func requiresExecutionEnvironmentApproval(kind: ExecutionEnvironmentKind) -> Bool {
        executionEnvironmentPolicy.approvalRequired.contains(kind)
    }

    public func requiresExecutionEnvironmentEscalation(kind: ExecutionEnvironmentKind) -> Bool {
        executionEnvironmentPolicy.escalationRequired.contains(kind)
    }

    public func isExecutionEnvironmentAdapterAllowed(adapterID: String?) -> Bool {
        guard let adapterID = adapterID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !adapterID.isEmpty else {
            return true
        }
        return !executionEnvironmentPolicy.disallowedAdapterIDs.contains(adapterID)
    }

    public func requiresExecutionEnvironmentAdapterApproval(adapterID: String?) -> Bool {
        guard let adapterID = adapterID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !adapterID.isEmpty else {
            return false
        }
        return executionEnvironmentPolicy.approvalRequiredAdapterIDs.contains(adapterID)
    }

    public func requiresExecutionEnvironmentAdapterEscalation(adapterID: String?) -> Bool {
        guard let adapterID = adapterID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !adapterID.isEmpty else {
            return false
        }
        return executionEnvironmentPolicy.escalationRequiredAdapterIDs.contains(adapterID)
    }

    private static func evalAllowlist(
        _ list: [String]?,
        toolName: String,
        groupIndex: ToolPolicyGroupIndex = .empty,
        entry: ToolRegistryEntry? = nil
    ) -> Bool {
        guard let list else { return true }
        let rules = ToolPolicyRulesCache.parseList(list)
        return ToolPolicyNameMatcher.allowlistPermits(
            rules: rules,
            toolName: toolName,
            entry: entry,
            groupIndex: groupIndex
        )
    }

    private static func evalDenylist(
        _ list: [String]?,
        toolName: String,
        groupIndex: ToolPolicyGroupIndex = .empty,
        entry: ToolRegistryEntry? = nil
    ) -> Bool {
        guard let list else { return false }
        let rules = ToolPolicyRulesCache.parseList(list)
        return ToolPolicyNameMatcher.denylistBlocks(
            rules: rules,
            toolName: toolName,
            entry: entry,
            groupIndex: groupIndex
        )
    }

    public static func load(from document: PromptConfigDocument, logger: Logger? = nil) -> ToolPolicyConfiguration {
        guard let json = document.foundationRoot() else {
            return .unrestricted
        }
        return load(fromPromptConfigRoot: json, logger: logger)
    }

    @available(*, deprecated, message: "Pass HarnessConfigurationSet or load(from: PromptConfigDocument)")

    static func load(fromPromptConfigRoot json: [String: Any], logger: Logger? = nil) -> ToolPolicyConfiguration {
        guard let toolPolicy = json["toolPolicy"] as? [String: Any] else {
            return .unrestricted(approvers: parseApprovers(json["approvals"], logger: logger))
        }
        let sensitiveToolNames = ToolNamePolicyNormalization.normalizedPolicySet(
            Set(((toolPolicy["sensitive"] as? [String]) ?? []).map(ToolPolicyRulesCache.preserveTokenForStorage))
        )
        let escalationRequiredToolNames = ToolNamePolicyNormalization.normalizedPolicySet(
            Set(((toolPolicy["escalationRequired"] as? [String]) ?? []).map(ToolPolicyRulesCache.preserveTokenForStorage))
        )
        let approvalRequiredToolNames = ToolNamePolicyNormalization.normalizedPolicySet(
            Set(
                ((toolPolicy["requireApproval"] as? [String])
                    ?? (toolPolicy["approvalRequired"] as? [String])
                    ?? []).map(ToolPolicyRulesCache.preserveTokenForStorage)
            ).union(modeTransitionApprovalRequiredToolNames)
        )
        let parsedElevated = Self.parseElevatedBlock(toolPolicy["elevated"])
        let subAgentHostingPolicyConfiguration = SubAgentHostingPolicyConfiguration.fromPromptConfigRoot(json)
        let approvalBlock = toolPolicy["approval"] as? [String: Any]
        let descriptorValidationMode: DescriptorValidationMode = {
            guard let raw = toolPolicy["descriptorValidationMode"] as? String,
                  let mode = DescriptorValidationMode(
                    rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                  )
            else {
                return .warning
            }
            return mode
        }()
        // `timeoutMs: 0` (or any non-positive value) disables the timeout so the
        // approval waits indefinitely; absent/null keeps the default.
        let approvalTimeoutMilliseconds: Int? = {
            if let raw = approvalBlock?["timeoutMs"] as? Int {
                return raw <= 0 ? nil : max(1_000, raw)
            }
            if let raw = approvalBlock?["timeoutMs"] as? Double {
                return raw <= 0 ? nil : max(1_000, Int(raw))
            }
            return 120_000
        }()
        let approvalTimeoutBehavior: ApprovalTimeoutBehavior = {
            guard let raw = approvalBlock?["timeoutBehavior"] as? String else {
                return .autoDeny
            }
            return ApprovalTimeoutBehavior(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? .autoDeny
        }()
        let approvalSeverityDefault: String = {
            let raw = approvalBlock?["severityDefault"] as? String
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "medium" : trimmed
        }()
        let approvalElevatedSeverityDefault: String = {
            let raw = approvalBlock?["elevatedSeverityDefault"] as? String
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "high" : trimmed
        }()
        let elevatedExecutionPolicy: ElevatedExecutionPolicy = {
            guard let raw = toolPolicy["elevatedExecutionPolicy"] as? String else {
                return .privilegedDispatch
            }
            return ElevatedExecutionPolicy(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? .privilegedDispatch
        }()
        let executionEnvironmentPolicy: ExecutionEnvironmentPolicy = {
            guard let block = toolPolicy["executionEnvironment"] as? [String: Any] else {
                return .unrestricted
            }
            func parseSet(_ key: String) -> Set<ExecutionEnvironmentKind> {
                guard let values = block[key] as? [String] else { return [] }
                let kinds = values.compactMap { value in
                    ExecutionEnvironmentKind(rawValue: value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                }
                return Set(kinds)
            }
            func parseAdapterSet(_ key: String) -> Set<String> {
                guard let values = block[key] as? [String] else { return [] }
                return Set(
                    values
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                )
            }
            return ExecutionEnvironmentPolicy(
                disallowed: parseSet("disallow"),
                approvalRequired: parseSet("requireApproval"),
                escalationRequired: parseSet("requireEscalation"),
                disallowedAdapterIDs: parseAdapterSet("disallowAdapters"),
                approvalRequiredAdapterIDs: parseAdapterSet("requireApprovalAdapters"),
                escalationRequiredAdapterIDs: parseAdapterSet("requireEscalationAdapters")
            )
        }()
        let dispatchPolicy = Self.parseDispatchPolicyBlock(toolPolicy["dispatch"] as? [String: Any])
        if dispatchPolicy.dispatchPlannerMode == .allParallel {
            ToolDispatchPlannerNormalization.warnIfAllParallelRemapped(
                wasRemapped: true,
                fingerprint: "promptConfig:allParallel",
                logger: logger
            )
        }
        return ToolPolicyConfiguration(
            sensitiveToolNames: sensitiveToolNames,
            escalationRequiredToolNames: escalationRequiredToolNames,
            approvalRequiredToolNames: approvalRequiredToolNames,
            elevatedToolNames: parsedElevated.tools,
            perCallElevatedToolNames: parsedElevated.perCall,
            elevatedAllowFrom: parsedElevated.allowFrom,
            elevatedPath: parsedElevated.path,
            subAgentHostingPolicyConfiguration: subAgentHostingPolicyConfiguration,
            descriptorValidationMode: descriptorValidationMode,
            approvalTimeoutMilliseconds: approvalTimeoutMilliseconds,
            approvalTimeoutBehavior: approvalTimeoutBehavior,
            approvalApprovers: parseApprovers(json["approvals"], logger: logger),
            approvalSeverityDefault: approvalSeverityDefault,
            approvalElevatedSeverityDefault: approvalElevatedSeverityDefault,
            elevatedExecutionPolicy: elevatedExecutionPolicy,
            executionEnvironmentPolicy: executionEnvironmentPolicy,
            parallelDispatchEnabled: dispatchPolicy.parallelDispatchEnabled,
            dispatchPlannerMode: dispatchPolicy.dispatchPlannerMode,
            pendingToolTimeoutSeconds: dispatchPolicy.pendingToolTimeoutSeconds,
            toolCallTimeoutSeconds: dispatchPolicy.toolCallTimeoutSeconds,
            toolCallWatchdogIntervalSeconds: dispatchPolicy.toolCallWatchdogIntervalSeconds,
            onToolTimeout: dispatchPolicy.onToolTimeout,
            mcpReconnectOnToolTimeout: dispatchPolicy.mcpReconnectOnToolTimeout
        )
    }

    /// An entry that names no principal or no known ceiling lets nobody in, and is reported.
    private static func parseApprovers(_ block: Any?, logger: Logger?) -> [ApprovalApprover] {
        guard let entries = (block as? [String: Any])?["approvers"] as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            let principal = (entry["principal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !principal.isEmpty, let ceiling = (entry["ceiling"] as? String).flatMap(RiskClass.init(rawValue:)) else {
                logger?.warning("[ToolPolicy] ignoring an approvals.approvers entry without a principal and a known ceiling")
                return nil
            }
            return ApprovalApprover(principal: principal, ceiling: ceiling)
        }
    }

    struct ParsedElevatedPolicy {
        let tools: Set<String>
        let perCall: Set<String>
        let allowFrom: ElevatedAllowlist
        var path = ElevatedExecPath.gateway
    }

    static func parseElevatedBlock(_ value: Any?) -> ParsedElevatedPolicy {
        if let names = value as? [String] {
            return ParsedElevatedPolicy(
                tools: ToolNamePolicyNormalization.normalizedPolicySet(Set(names)),
                perCall: [],
                allowFrom: .cliDefault
            )
        }
        guard let block = value as? [String: Any] else {
            return ParsedElevatedPolicy(tools: [], perCall: [], allowFrom: .cliDefault)
        }
        let tools = ToolNamePolicyNormalization.normalizedPolicySet(
            Set((block["tools"] as? [String]) ?? [])
        )
        let perCall = ToolNamePolicyNormalization.normalizedPolicySet(
            Set((block["perCall"] as? [String]) ?? [])
        )
        var allowFrom: [String: Set<String>] = [:]
        if let raw = block["allowFrom"] as? [String: Any] {
            for (surface, idsValue) in raw {
                if let ids = idsValue as? [String] {
                    allowFrom[surface] = Set(ids)
                }
            }
        }
        return ParsedElevatedPolicy(
            tools: tools,
            perCall: perCall,
            allowFrom: ElevatedAllowlist(allowFrom: allowFrom),
            path: (block["path"] as? String).flatMap(ElevatedExecPath.init) ?? .gateway
        )
    }

    static func parseDispatchPolicyBlock(
        _ dispatch: [String: Any]?
    ) -> (
        parallelDispatchEnabled: Bool,
        dispatchPlannerMode: DispatchPlannerMode?,
        pendingToolTimeoutSeconds: TimeInterval?,
        toolCallTimeoutSeconds: TimeInterval,
        toolCallWatchdogIntervalSeconds: TimeInterval,
        onToolTimeout: OnToolTimeoutPolicy,
        mcpReconnectOnToolTimeout: Bool
    ) {
        let parallelDispatchEnabled = dispatch?["parallelEnabled"] as? Bool ?? false
        let dispatchPlannerMode: DispatchPlannerMode? = {
            guard let raw = dispatch?["plannerMode"] as? String else {
                return nil
            }
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch normalized {
            case DispatchPlannerMode.serial.rawValue.lowercased():
                return .serial
            case DispatchPlannerMode.allParallel.rawValue.lowercased():
                return .allParallel
            case DispatchPlannerMode.mixedDeterministic.rawValue.lowercased():
                return .mixedDeterministic
            default:
                return nil
            }
        }()
        let pendingToolTimeoutSeconds: TimeInterval?
        if let rawTimeout = dispatch?["pendingToolTimeoutSeconds"] as? Double {
            pendingToolTimeoutSeconds = rawTimeout > 0 ? rawTimeout : nil
        } else if let rawTimeoutInt = dispatch?["pendingToolTimeoutSeconds"] as? Int {
            let resolved = TimeInterval(rawTimeoutInt)
            pendingToolTimeoutSeconds = resolved > 0 ? resolved : nil
        } else {
            pendingToolTimeoutSeconds = nil
        }
        let toolCallTimeoutSeconds = Self.positiveTimeInterval(
            dispatch?["toolCallTimeoutSeconds"],
            default: 300
        )
        let toolCallWatchdogIntervalSeconds = Self.positiveTimeInterval(
            dispatch?["toolCallWatchdogIntervalSeconds"],
            default: 20
        )
        let onToolTimeout: OnToolTimeoutPolicy = {
            guard let raw = dispatch?["onToolTimeout"] as? String else {
                return .continue
            }
            return OnToolTimeoutPolicy(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? .continue
        }()
        let mcpReconnectOnToolTimeout = dispatch?["mcpReconnectOnToolTimeout"] as? Bool ?? false
        return (
            parallelDispatchEnabled: parallelDispatchEnabled,
            dispatchPlannerMode: dispatchPlannerMode,
            pendingToolTimeoutSeconds: pendingToolTimeoutSeconds,
            toolCallTimeoutSeconds: toolCallTimeoutSeconds,
            toolCallWatchdogIntervalSeconds: toolCallWatchdogIntervalSeconds,
            onToolTimeout: onToolTimeout,
            mcpReconnectOnToolTimeout: mcpReconnectOnToolTimeout
        )
    }

    private static func positiveTimeInterval(_ raw: Any?, default defaultValue: TimeInterval) -> TimeInterval {
        if let value = raw as? Double, value > 0 {
            return value
        }
        if let value = raw as? Int, value > 0 {
            return TimeInterval(value)
        }
        return defaultValue
    }
}

public struct SubAgentHostingPolicyConfiguration: Sendable {
    private let defaultPolicy: SubAgentHostingPolicy
    private let policiesByDelegateToolName: [String: SubAgentHostingPolicy]
    private let policiesByHostPersonaID: [String: SubAgentHostingPolicy]
    private let defaultLimits: SubAgentLimits
    let limitsByDelegateToolName: [String: SubAgentLimits]

    public static let empty = SubAgentHostingPolicyConfiguration(
        defaultPolicy: SubAgentHostingPolicy(),
        policiesByDelegateToolName: [:],
        policiesByHostPersonaID: [:]
    )

    public init(
        defaultPolicy: SubAgentHostingPolicy,
        policiesByDelegateToolName: [String: SubAgentHostingPolicy],
        policiesByHostPersonaID: [String: SubAgentHostingPolicy],
        defaultLimits: SubAgentLimits = SubAgentLimits(),
        limitsByDelegateToolName: [String: SubAgentLimits] = [:]
    ) {
        self.defaultPolicy = defaultPolicy
        self.policiesByDelegateToolName = policiesByDelegateToolName
        self.policiesByHostPersonaID = policiesByHostPersonaID
        self.defaultLimits = defaultLimits
        self.limitsByDelegateToolName = limitsByDelegateToolName
    }

    public func policy(forDelegateToolName name: String) -> SubAgentHostingPolicy {
        policiesByDelegateToolName[name] ?? defaultPolicy
    }

    public func limits(forDelegateToolName name: String) -> SubAgentLimits {
        limitsByDelegateToolName[name] ?? defaultLimits
    }

    public func policy(forHostPersonaID hostPersonaID: String) -> SubAgentHostingPolicy? {
        policiesByHostPersonaID[hostPersonaID]
    }

    func stableSignature() -> String {
        var chunks: [String] = []
        for key in policiesByDelegateToolName.keys.sorted() {
            guard let policy = policiesByDelegateToolName[key] else { continue }
            chunks.append("\(key):\(Self.signature(policy))")
        }
        return chunks.joined(separator: "|")
    }

    public static func load(from document: PromptConfigDocument, logger: Logger? = nil) -> SubAgentHostingPolicyConfiguration {
        guard let json = document.foundationRoot() else {
            return .empty
        }
        return fromPromptConfigRoot(json)
    }

    static func fromPromptConfigRoot(_ json: [String: Any]) -> SubAgentHostingPolicyConfiguration {
        guard let root = json["subAgentHostingPolicy"] as? [String: Any] else {
            return .empty
        }
        let defaultPolicy = parsePolicy(root["defaults"] as? [String: Any]) ?? SubAgentHostingPolicy()
        let defaultLimits = parseLimits(root["defaults"] as? [String: Any], inheriting: SubAgentLimits())
        var byToolName: [String: SubAgentHostingPolicy] = [:]
        var byHostPersonaID: [String: SubAgentHostingPolicy] = [:]
        var limitsByToolName: [String: SubAgentLimits] = [:]
        if let entries = root["entries"] as? [String: Any] {
            for (toolName, raw) in entries {
                guard let object = raw as? [String: Any],
                      let policy = parsePolicy(object) else { continue }
                byToolName[toolName] = policy
                limitsByToolName[toolName] = parseLimits(object, inheriting: defaultLimits)
                if let hostPersonaID = policy.hostPersonaID, !hostPersonaID.isEmpty {
                    byHostPersonaID[hostPersonaID] = policy
                }
            }
        }
        return SubAgentHostingPolicyConfiguration(
            defaultPolicy: defaultPolicy,
            policiesByDelegateToolName: byToolName,
            policiesByHostPersonaID: byHostPersonaID,
            defaultLimits: defaultLimits,
            limitsByDelegateToolName: limitsByToolName
        )
    }

    /// Reads a policy object's `limits`. A missing or invalid `idleTimeoutSeconds` keeps the inherited value.
    private static func parseLimits(_ raw: [String: Any]?, inheriting inherited: SubAgentLimits) -> SubAgentLimits {
        guard let limits = raw?["limits"] as? [String: Any],
              let rawIdle = limits["idleTimeoutSeconds"],
              let configured = SubAgentLimits(configuredIdleTimeoutSeconds: rawIdle)
        else { return inherited }
        return configured
    }

    private static func parsePolicy(_ raw: [String: Any]?) -> SubAgentHostingPolicy? {
        guard let raw else { return nil }
        let allowlist = (raw["delegationAllowlist"] as? [String]) ?? []
        let authScopeTags = (raw["authScopeTags"] as? [String]) ?? []
        return SubAgentHostingPolicy(
            hostPersonaID: raw["hostPersonaID"] as? String,
            delegationAllowlist: allowlist,
            authScopeTags: authScopeTags,
            routingDomain: raw["routingDomain"] as? String,
            tenantScope: raw["tenantScope"] as? String
        )
    }

    private static func signature(_ policy: SubAgentHostingPolicy) -> String {
        let host = policy.hostPersonaID ?? "*"
        let allow = policy.delegationAllowlist.sorted().joined(separator: ",")
        let scopes = policy.authScopeTags.sorted().joined(separator: ",")
        let domain = policy.routingDomain ?? "*"
        let tenant = policy.tenantScope ?? "*"
        return "host=\(host);allow=\(allow);scopes=\(scopes);domain=\(domain);tenant=\(tenant)"
    }
}
