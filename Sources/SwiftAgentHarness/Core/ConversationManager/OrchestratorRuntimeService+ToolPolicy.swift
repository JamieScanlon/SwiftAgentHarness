import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitOrchestrator

extension OrchestratorRuntimeService {
    struct ExecutionDispatchContext: Sendable {
        let executionEnvironmentKind: String
        let executionEnvironmentAdapterID: String
        let executionIsolationLevel: String
    }

    actor ToolSystemLivePreDispatchPolicyEvaluator: ToolPreDispatchPolicyEvaluating {
        private let gateway: any ToolSystemGatewaying
        private let deps: ConversationRuntimeDependencies
        private let modePolicy: any OrchestratorModePolicyProviding
        private let toolApproval: any ToolApprovalRuntimeServicing
        private let subAgentPool: any SubAgentPooling
        private let persistenceDomain: ConversationPersistenceDomain
        private let resolveOrchestrator: @Sendable () async -> SwiftAgentKitOrchestrator?
        private let resolveToolData: @Sendable () async -> ConversationsDataProviding
        private let resolveActiveTurnConfiguration: @Sendable (UUID, UUID?) async -> AgentRuntimeTurnConfiguration?
        private let logger: Logger?

        init(
            gateway: any ToolSystemGatewaying,
            deps: ConversationRuntimeDependencies,
            modePolicy: any OrchestratorModePolicyProviding,
            toolApproval: any ToolApprovalRuntimeServicing,
            subAgentPool: any SubAgentPooling,
            persistenceDomain: ConversationPersistenceDomain,
            resolveOrchestrator: @escaping @Sendable () async -> SwiftAgentKitOrchestrator?,
            resolveToolData: @escaping @Sendable () async -> ConversationsDataProviding,
            resolveActiveTurnConfiguration: @escaping @Sendable (UUID, UUID?) async -> AgentRuntimeTurnConfiguration?,
            logger: Logger?
        ) {
            self.gateway = gateway
            self.deps = deps
            self.modePolicy = modePolicy
            self.toolApproval = toolApproval
            self.subAgentPool = subAgentPool
            self.persistenceDomain = persistenceDomain
            self.resolveOrchestrator = resolveOrchestrator
            self.resolveToolData = resolveToolData
            self.resolveActiveTurnConfiguration = resolveActiveTurnConfiguration
            self.logger = logger
        }

        func decide(_ context: ToolPreDispatchPolicyContext) async -> ToolPreDispatchPolicyDecision {
            let requestedName = context.request.toolName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestedName.isEmpty else {
                return Self.unavailableDecision()
            }
            guard let conversationIDString = context.request.conversationID,
                  let conversationID = UUID(uuidString: conversationIDString),
                  let conversation = await persistenceDomain.modelConversation(id: conversationID) else {
                return Self.unavailableDecision()
            }
            let runID = context.request.runID.flatMap(UUID.init(uuidString:))
            let baseManagerConfig: HarnessRuntimeSession.Configuration
            if let active = await resolveActiveTurnConfiguration(conversationID, runID) {
                baseManagerConfig = HarnessRuntimeSession.Configuration(runtimeConfiguration: active)
            } else {
                baseManagerConfig = HarnessRuntimeSession.Configuration(enableTools: true, enableAgents: true)
            }
            let policyConfiguration = await toolApproval.configurationApplyingToolApprovals(
                baseManagerConfig,
                conversationID: conversationID,
                runID: runID
            )
            let runtimeConfiguration = AgentRuntimeTurnConfiguration(managerConfiguration: policyConfiguration)
            let modeCtx = await modePolicy.modePolicyContext(for: conversation)
            let entry: ToolRegistryEntry
            let turnEntries: [ToolRegistryEntry]
            if let orchestrator = await resolveOrchestrator() {
                turnEntries = await gateway.allRegisteredToolsForTurn(
                    orchestrator: orchestrator,
                    dataProvider: await resolveToolData(),
                    logger: logger
                )
                guard let resolved = turnEntries.first(where: { $0.name.caseInsensitiveCompare(requestedName) == .orderedSame }) else {
                    return Self.unavailableDecision()
                }
                entry = resolved
            } else if let descriptor = context.descriptor {
                turnEntries = []
                entry = ToolRegistryEntry(descriptor: descriptor)
            } else {
                return Self.unavailableDecision()
            }
            let parent = ToolCallParent(policyContext: context.request.policyContext)
            if let refusal = Self.callerRefusal(entry: entry, source: context.request.source, parent: parent) {
                return refusal
            }
            let groupIndex = ToolPolicyGroupIndex.build(from: turnEntries.isEmpty ? [entry] : turnEntries)
            let callArguments = context.request.argumentsPayload ?? .object([:])
            let call = ToolCallRequest(
                id: context.request.toolCallID,
                name: requestedName,
                arguments: callArguments,
                parent: parent
            )
            let decision = gateway.evaluateCallAvailability(
                entry: entry,
                call: call,
                conversation: conversation,
                modePolicyContext: modeCtx,
                configuration: runtimeConfiguration,
                toolPolicy: deps.toolPolicy,
                trustPolicy: deps.trustPolicyConfiguration,
                subAgentToolClassifier: subAgentPool,
                groupIndex: groupIndex
            )
            let gatingDecision = gateway.evaluateCallGating(
                entry: entry,
                call: call,
                conversation: conversation,
                configuration: runtimeConfiguration,
                toolPolicy: deps.toolPolicy,
                modePolicyContext: modeCtx,
                groupIndex: groupIndex,
                durableRules: runtimeConfiguration.preApprovedToolRules
            )
            if gatingDecision.behavior == .deny {
                return ToolPreDispatchPolicyDecision(
                    decision: .deny,
                    reasonCode: "tool_policy_gating_denied",
                    reasonText: "Tool blocked by call-level policy." + (parent?.reasonSuffix ?? "")
                )
            }
            let bindingPreApproved = ToolCallApprovalPolicy.isBindingPreApproved(
                call: ToolCallRequest(
                    id: context.request.toolCallID,
                    name: requestedName,
                    arguments: callArguments
                ),
                configuration: runtimeConfiguration
            )
            let effectiveDecision: ToolAvailabilityDecision
            if bindingPreApproved, decision.blockReason == .approvalRequired {
                effectiveDecision = ToolAvailabilityDecision(
                    allowed: true,
                    blockReason: nil,
                    isSensitive: decision.isSensitive,
                    requiresEscalation: decision.requiresEscalation,
                    requiresApproval: decision.requiresApproval,
                    isElevated: decision.isElevated,
                    approvalGranted: true,
                    approvalRoute: decision.approvalRoute,
                    delegationPermissionPolicy: decision.delegationPermissionPolicy,
                    delegationTrustLevel: decision.delegationTrustLevel
                )
            } else {
                effectiveDecision = decision
            }
            return Self.mapAvailabilityDecision(
                effectiveDecision,
                dispatchContext: OrchestratorRuntimeService.executionDispatchContext(for: entry),
                elevatedExecutionPolicy: deps.toolPolicy.elevatedExecutionPolicy,
                approvalContractSpec: toolApproval.approvalContractSpec(
                    toolName: entry.name,
                    route: effectiveDecision.approvalRoute ?? .user,
                    isElevated: effectiveDecision.isElevated,
                    arguments: callArguments
                )
            )
        }

        /// `callers`, enforced on both sides: a model call to a tools-only tool is refused as unavailable (it was never
        /// offered), and a nested call to a model-only tool is refused by name.
        static func callerRefusal(
            entry: ToolRegistryEntry,
            source: ToolInvocationSource,
            parent: ToolCallParent?
        ) -> ToolPreDispatchPolicyDecision? {
            if let parent {
                guard !entry.callers.contains(.tools) else { return nil }
                return ToolPreDispatchPolicyDecision(
                    decision: .deny,
                    reasonCode: "tool_caller_not_permitted",
                    reasonText: "\(entry.name) can only be called by the model, not from another tool." + parent.reasonSuffix
                )
            }
            if source == .model, !entry.callers.contains(.model) {
                return unavailableDecision()
            }
            return nil
        }

        private static func unavailableDecision() -> ToolPreDispatchPolicyDecision {
            ToolPreDispatchPolicyDecision(
                decision: .deny,
                reasonCode: "tool_not_available",
                reasonText: "Tool is not available for this invocation."
            )
        }

        private static func mapAvailabilityDecision(
            _ decision: ToolAvailabilityDecision,
            dispatchContext: ExecutionDispatchContext,
            elevatedExecutionPolicy: ToolPolicyConfiguration.ElevatedExecutionPolicy,
            approvalContractSpec: ToolApprovalContractSpec
        ) -> ToolPreDispatchPolicyDecision {
            if decision.allowed {
                if decision.isElevated {
                    return ToolPreDispatchPolicyDecision(
                        decision: .elevated,
                        reasonCode: "elevated.\(elevatedExecutionPolicy.rawValue)",
                        reasonText: "Tool executes under elevated policy '\(elevatedExecutionPolicy.rawValue)' in environment '\(dispatchContext.executionEnvironmentKind)'."
                    )
                }
                return ToolPreDispatchPolicyDecision(decision: .allow)
            }
            if decision.blockReason == .approvalRequired {
                return ToolPreDispatchPolicyDecision(
                    decision: .requireApproval,
                    reasonCode: ToolAvailabilityBlockReason.approvalRequired.rawValue,
                    reasonText: "Tool requires explicit approval before execution.",
                    approvalSpec: ToolApprovalSpec(
                        title: approvalContractSpec.title,
                        description: approvalContractSpec.description,
                        severity: approvalContractSpec.severity,
                        timeoutMs: approvalContractSpec.timeoutMs,
                        timeoutBehavior: approvalContractSpec.timeoutBehavior.rawValue
                    )
                )
            }
            return ToolPreDispatchPolicyDecision(
                decision: .deny,
                reasonCode: decision.blockReason?.rawValue ?? "blocked",
                reasonText: "Tool blocked by availability policy for environment '\(dispatchContext.executionEnvironmentKind)'."
            )
        }
    }

    static func executionDispatchContext(for entry: ToolRegistryEntry) -> ExecutionDispatchContext {
        ExecutionDispatchContext(
            executionEnvironmentKind: entry.executionEnvironment.kind.rawValue,
            executionEnvironmentAdapterID: entry.executionEnvironment.adapterID,
            executionIsolationLevel: entry.executionEnvironment.isolationLevel.rawValue
        )
    }

    func executionDispatchContext(for entry: ToolRegistryEntry) -> ExecutionDispatchContext {
        Self.executionDispatchContext(for: entry)
    }

    func approvalContractSpec(
        toolName: String,
        route: ToolApprovalRoute,
        isElevated: Bool,
        arguments: JSON? = nil
    ) async -> ToolApprovalContractSpec {
        installedToolApproval.approvalContractSpec(
            toolName: toolName,
            route: route,
            isElevated: isElevated,
            arguments: arguments
        )
    }

    func effectiveAvailableToolEntries(
        allEntries: [ToolRegistryEntry],
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration
    ) async -> [ToolRegistryEntry] {
        let runtimeConfiguration = AgentRuntimeTurnConfiguration(managerConfiguration: configuration)
        let modeCtx = await installedModePolicy.modePolicyContext(for: conversation)
        return toolSystemGateway.effectiveEntriesForConversation(
            entries: allEntries,
            conversation: conversation,
            modePolicyContext: modeCtx,
            configuration: runtimeConfiguration,
            toolPolicy: deps.toolPolicy,
            trustPolicy: deps.trustPolicyConfiguration,
            subAgentToolClassifier: subAgentPool
        )
    }

    func toolAvailabilitySnapshots(
        allEntries: [ToolRegistryEntry],
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration
    ) async -> [RuntimeToolAvailabilitySnapshot] {
        await resolvedToolAvailability(allEntries: allEntries, conversation: conversation, configuration: configuration).offered
    }

    /// The turn's availability decisions resolved two ways: what the model is offered (callers, then deferral) and
    /// what nested calls may reach.
    private func resolvedToolAvailability(
        allEntries: [ToolRegistryEntry],
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration
    ) async -> (offered: [RuntimeToolAvailabilitySnapshot], callable: [RuntimeToolAvailabilitySnapshot]) {
        let modeCtx = await installedModePolicy.modePolicyContext(for: conversation)
        let runtimeConfiguration = AgentRuntimeTurnConfiguration(managerConfiguration: configuration)
        let groupIndex = ToolPolicyGroupIndex.build(from: allEntries)
        let decisions = allEntries
            .map { entry in
                (
                    entry: entry,
                    decision: toolSystemGateway.evaluateAvailability(
                        entry: entry,
                        conversation: conversation,
                        modePolicyContext: modeCtx,
                        configuration: runtimeConfiguration,
                        toolPolicy: deps.toolPolicy,
                        trustPolicy: deps.trustPolicyConfiguration,
                        subAgentToolClassifier: subAgentPool,
                        groupIndex: groupIndex
                    )
                )
            }
        let resolved = ToolOfferResolution.offered(decisions, conversation: conversation)
        await deps.deferredTools.setCandidates(DeferredToolLoading.candidates(resolved), for: conversation.id)
        let offered = resolved
            .map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) }
            .sorted { $0.entry.name < $1.entry.name }
        let callable = ToolOfferResolution.callable(decisions)
            .map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) }
            .sorted { $0.entry.name < $1.entry.name }
        return (offered, callable)
    }

    /// Records tools `tool_search` loaded, so the conversation's next turn snapshot offers them.
    func persistLoadedDeferredTools(_ names: [String], conversationID: UUID) async {
        guard !names.isEmpty, var conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else { return }
        conversation.metadata = DeferredToolLoading.mergingLoadedToolNames(Set(names), into: conversation.metadata)
        conversation.updatedAt = Date()
        await deps.persistenceDomain.replaceConversationInRegistry(conversation)
        if let metadata = conversation.metadata {
            do {
                try await deps.persistenceDomain.persistConversationMetadataToCache(conversationID: conversationID, metadata: metadata)
            } catch {
                deps.logger?.warning("[ToolSearch] Failed to persist loaded tools for \(conversationID): \(error)")
            }
        }
    }

    func buildToolTurnPolicySnapshot(
        allEntries: [ToolRegistryEntry],
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration
    ) async -> RuntimeToolTurnPolicySnapshot {
        let modeCtx = await installedModePolicy.modePolicyContext(for: conversation)
        let resolvedAvailability = await resolvedToolAvailability(
            allEntries: allEntries,
            conversation: conversation,
            configuration: configuration
        )
        let availabilitySnapshots = resolvedAvailability.offered
        let effectiveEntries = availabilitySnapshots
            .filter { $0.decision.isAdvertisedToModel }
            .map(\.entry)
            .sorted { $0.name < $1.name }
        let allowedEntries = availabilitySnapshots
            .filter { $0.decision.allowed }
            .map(\.entry)
            .sorted { $0.name < $1.name }
        let dispatchContract = toolSystemGateway.dispatchContract(
            from: deps.toolPolicy,
            effectiveEntries: allowedEntries
        )
        await installTurnToolRegistryEntriesForRuntimeMiddleware(effectiveEntries)
        let coherenceReport = ToolPolicyCoherenceAnalyzer.analyze(
            entries: allEntries,
            modePolicyContext: modeCtx,
            toolPolicy: deps.toolPolicy,
            conversation: conversation,
            grantTable: deps.visibilityGrants.snapshot()
        )
        await ToolPolicyCoherenceDiagnostics.shared.log(
            report: coherenceReport,
            catalogFingerprint: ToolPolicyCoherenceAnalyzer.catalogFingerprint(from: allEntries),
            logger: deps.logger
        )
        let nameIndexBuild = ToolRegistryNameIndex.buildWithDiagnostics(entries: allEntries)
        for dropped in nameIndexBuild.diagnostics.droppedAliases {
            deps.logger?.warning(
                "[ToolPolicy] Dropped alias '\(dropped.alias)' → '\(dropped.requestedCanonical)': \(dropped.reason)"
            )
        }
        return RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: availabilitySnapshots,
            effectiveEntries: effectiveEntries,
            callableSnapshots: resolvedAvailability.callable,
            dispatchContract: dispatchContract,
            groupIndex: ToolPolicyGroupIndex.build(from: allEntries),
            nameIndex: nameIndexBuild.index,
            modePolicyContext: modeCtx,
            catalogEntriesForNameIndex: allEntries
        )
    }
}
