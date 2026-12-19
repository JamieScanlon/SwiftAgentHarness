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
            let isCleared = decision.blockReason == .approvalRequired && (ToolCallClearance.covers(call)
                || ToolPriorDecisionMatcher.match(
                    call: call,
                    entry: entry,
                    configuration: runtimeConfiguration,
                    groupIndex: groupIndex,
                    options: ToolPriorDecisionMatcher.Options(isElevated: decision.isElevated)
                ) != nil)
            let effectiveDecision: ToolAvailabilityDecision
            if isCleared {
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
    ) async -> (
        offered: [RuntimeToolAvailabilitySnapshot],
        callable: [RuntimeToolAvailabilitySnapshot],
        deferred: [RuntimeToolAvailabilitySnapshot]
    ) {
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
        let candidates = DeferredToolLoading.candidates(resolved)
        let directory = DeferredToolDirectory.render(candidates, budget: DeferredToolDirectory.budgetCharacters(
            contextWindowTokens: conversation.model.maxContextLength ?? 0,
            operatorTokens: deps.agentHarness.deferredToolDirectoryTokens
        ))
        await deps.deferredTools.setCandidates(candidates, directoryTier: directory?.tier, for: conversation.id)
        await persistDeferredToolDirectoryIfChanged(directory, toolCount: candidates.count, conversation: conversation)
        let unfitPins = DeferredToolPlacement.place(
            decisions.filter { $0.decision.isAdvertisedToModel }.map(\.entry)
        ).unfitPins
        for name in await deps.deferredTools.newlyUnfitPins(unfitPins) {
            deps.logger?.warning("[ToolSearch] pinned tool \(name) doesn't fit the pinned-tool budget and stays deferred")
        }
        let deferredNames = Set(candidates.map(\.name))
        let callableDecisions = ToolOfferResolution.callable(decisions)
        let presented = CodeModeActivation.offered(
            resolved,
            active: await isCodeModeActive(for: conversation),
            callable: callableDecisions.map(\.entry),
            deferredNames: deferredNames
        )
        let offered = presented
            .map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) }
            .sorted { $0.entry.name < $1.entry.name }
        let callable = callableDecisions
            .map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) }
            .sorted { $0.entry.name < $1.entry.name }
        let deferred = decisions
            .filter { deferredNames.contains($0.entry.name) }
            .map { RuntimeToolAvailabilitySnapshot(entry: $0.entry, decision: $0.decision) }
            .sorted { $0.entry.name < $1.entry.name }
        return (offered, callable, deferred)
    }

    /// Code mode for this conversation's model: configuration first, then the model's evaluated suitability.
    func isCodeModeActive(for conversation: ModelConversation) async -> Bool {
        if await deps.inputAdmission.inFlightRecord(conversationID: conversation.id)?.usesDirectCatalog == true { return false }
        let suitability = await deps.registryEntryProvider?(conversation.model.id)?.codeMode
        return CodeModeActivation.isActive(
            deps.agentHarness.codeMode,
            modelName: conversation.model.modelName,
            suitability: suitability
        )
    }

    /// Keeps the directory of loadable tools in conversation metadata, where prompt assembly (and its replay) reads
    /// it. Written only when the policy-filtered catalog or its budget changes, so the cached prefix stays byte-stable.
    private func persistDeferredToolDirectoryIfChanged(
        _ rendered: DeferredToolDirectory.Rendered?,
        toolCount: Int,
        conversation: ModelConversation
    ) async {
        guard rendered?.text != DeferredToolDirectory.text(from: conversation.metadata) else { return }
        await mutateConversationMetadata(conversationID: conversation.id) {
            DeferredToolDirectory.replacingText(rendered?.text, in: $0)
        }
        if let rendered {
            deps.logger?.info("[ToolSearch] directory conversation=\(conversation.id) tier=\(rendered.tier.rawValue) tools=\(toolCount)")
        }
    }

    private func mutateConversationMetadata(conversationID: UUID, _ change: @Sendable (JSON?) -> JSON?) async {
        do {
            try await deps.persistenceDomain.mutateConversationMetadata(conversationID: conversationID, change)
        } catch {
            deps.logger?.warning("[ToolSearch] Failed to persist conversation metadata for \(conversationID): \(error)")
        }
    }

    /// Records loaded deferred tools, so the conversation's next model request offers them. The loaded set lives in
    /// conversation metadata; each load is also journaled, so a branch can rebuild the set as of its fork point, and
    /// logged as a cache-breaking event, because it rewrites the cached tool block.
    func persistLoadedDeferredTools(
        _ names: [String],
        conversationID: UUID,
        trigger: DeferredToolLoadTrigger,
        queries: [String] = []
    ) async {
        guard !names.isEmpty, let conversation = await deps.persistenceDomain.modelConversation(id: conversationID) else { return }
        let newlyLoaded = Set(names).subtracting(DeferredToolLoading.loadedToolNames(from: conversation.metadata))
        guard !newlyLoaded.isEmpty else { return }
        let tier = await deps.deferredTools.directoryTier(for: conversationID)?.rawValue
        await deps.deferredTools.markLoaded(newlyLoaded, for: conversationID)
        do {
            try await deps.persistenceDomain.appendDeferredToolsLoadedEvent(
                conversationID: conversationID,
                payload: DeferredToolsLoadedEventPayload(toolNames: newlyLoaded.sorted(), via: trigger.rawValue, queries: queries, tier: tier)
            )
        } catch {
            deps.logger?.warning("[ToolSearch] Failed to journal loaded tools for \(conversationID): \(error)")
        }
        await contextProjection.recordCacheBreakEvent(conversationID: conversationID, reason: .deferredToolLoad)
        deps.logger?.info(
            "[ToolSearch] loaded conversation=\(conversationID) via=\(trigger.rawValue) tier=\(tier ?? 0) tools=\(newlyLoaded.sorted().joined(separator: ",")) queries=\(queries.joined(separator: " | "))"
        )
        await mutateConversationMetadata(conversationID: conversationID) {
            DeferredToolLoading.mergingLoadedToolNames(newlyLoaded, into: $0)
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
        // Result middleware looks entries up by name for nested calls too, so it sees every tool reachable this turn.
        var middlewareEntries = effectiveEntries
        for snapshot in resolvedAvailability.callable + resolvedAvailability.deferred
        where !middlewareEntries.contains(where: { $0.name == snapshot.entry.name }) {
            middlewareEntries.append(snapshot.entry)
        }
        await installTurnToolRegistryEntriesForRuntimeMiddleware(middlewareEntries)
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
            deferredSnapshots: resolvedAvailability.deferred,
            dispatchContract: dispatchContract,
            groupIndex: ToolPolicyGroupIndex.build(from: allEntries),
            nameIndex: nameIndexBuild.index,
            modePolicyContext: modeCtx,
            catalogEntriesForNameIndex: allEntries
        )
    }
}
