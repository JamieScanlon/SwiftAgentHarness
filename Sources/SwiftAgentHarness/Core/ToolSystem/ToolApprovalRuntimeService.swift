import EasyJSON
import Foundation
import SwiftAgentKit

enum ToolApprovalOverruleError: Error, Equatable {
    /// Strict tenancy: only a conversation's owner may overrule the reviewer.
    case ownerRequired
}

actor ToolApprovalRuntimeService {
    let deps: ConversationRuntimeDependencies
    private let topics: ConversationTopicPublicationPort
    private let tenancyPolicy: TenancyPolicySettings
    nonisolated(unsafe) private var subAgentSpawnService: SubAgentSpawnService!
    /// Optional post-resolution hook for plan-exit park path (rewrite pending tool results + resume).
    nonisolated(unsafe) private var planExitApprovalPostResolve:
        (@Sendable (
            _ conversationID: UUID,
            _ runID: UUID?,
            _ status: ToolApprovalResolutionStatus,
            _ reason: String?,
            _ toolCallId: String?,
            _ binding: ToolCallApprovalBinding
        ) async -> Void)?
    let stateStore = ToolApprovalStateStore()
    private let permissionRules: any PermissionRuleStore
    private let denialHygiene: any ExecApprovalDenialHygieneHandling
    let standingGrants: StandingGrantLedger
    /// Installed by the triggers surface; without it no run is recognized as an automation's.
    var automationLookup: (any AutomationDefinitionLookup)?
    /// Installed by the host; without it an automation's owner is assumed reachable.
    var automationApprovalRouter: (any AutomationApprovalRouting)?
    var automationApprovalAuthority: any AutomationApprovalAuthorityChecking = OwnershipAutomationApprovalAuthority()
    let automationApprovalSlots = AutomationApprovalSingleFlight()

    init(
        deps: ConversationRuntimeDependencies,
        topics: ConversationTopicPublicationPort,
        permissionRules: any PermissionRuleStore = InMemoryPermissionRuleStore(),
        tenancyPolicy: TenancyPolicySettings = .disabled,
        standingGrantStore: any StandingGrantStoring = InMemoryStandingGrantStore(),
        denialHygiene: any ExecApprovalDenialHygieneHandling = NoOpExecApprovalDenialHygieneHandler()
    ) {
        self.deps = deps
        self.topics = topics
        self.permissionRules = permissionRules
        self.tenancyPolicy = tenancyPolicy
        self.denialHygiene = denialHygiene
        self.standingGrants = StandingGrantLedger(store: standingGrantStore)
        let deviceApprovals = deps.deviceApprovals
        stateStore.onSettled.install { await deviceApprovals.settled($0) }
    }

    // MARK: - Where a call runs

    /// Settles where `call` runs and how much it can change. Comes before the approval card, which says so.
    ///
    /// - Parameter known: What was settled for this call before a restart. The workspace may have moved since.
    func placeCall(
        _ call: ToolCallRequest,
        entry: ToolRegistryEntry?,
        isElevated: Bool,
        known: ToolCallPlacement? = nil,
        conversationID: UUID,
        approvalConversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute
    ) async -> PlacedToolCall {
        var placement = known ?? ToolCallPlacement(risk: ToolCallPlacement.risk(of: entry, isElevated: isElevated, arguments: call.arguments))
        if WorkspaceFilesystemToolProvider.toolNames.contains(ToolNamePolicyNormalization.canonical(call.name)) {
            let escape = DeviceWorkspaceToolProvider.asksToLeaveSandbox(call.name, call.arguments) ? deps.toolPolicy.elevatedPath.deviceID : nil
            placement.deviceId = if let escape { escape } else { await workspaceDeviceID(conversationID: conversationID) }
        } else if case .device(let id)? = entry?.host {
            placement.deviceId = id
        }
        placement.deviceName = nil
        if let id = placement.deviceId { placement.deviceName = (try? await deps.devices.device(id))?.name }
        if let entry, ToolRegistryResultFormattingPolicy.isDelegateTool(entry: entry) {
            placement.agent = ToolCallAgent(
                name: entry.name,
                transport: SubAgentTransportKind.resolve(for: entry),
                endpoint: await subAgentSpawnService?.subAgentPool.endpoint(of: entry)
            )
        }
        return await stateStore.place(
            placement, callIn: conversationID, brief: placement.agent == nil ? nil : PlacedToolCall.brief(call),
            conversationID: approvalConversationID, runID: runID, binding: .from(call: call), route: route
        )
    }

    /// The device that holds the conversation's workspace; `nil` when the Gateway does.
    func workspaceDeviceID(conversationID: UUID) async -> String? {
        await deps.persistenceDomain.modelConversation(id: conversationID)?.workspace.flatMap { $0.isOnGateway ? nil : $0.deviceId }
    }

    /// Puts a published approval card on the owner's devices too.
    func showOnDevices(
        _ spec: ToolApprovalContractSpec,
        conversationID: UUID,
        runID: UUID?,
        toolCallID: String?,
        requestedAt: Date = Date()
    ) async {
        guard let approvalID = spec.approvalID, let placement = spec.placement else { return }
        let card = DeviceApprovalCard(
            approvalId: approvalID,
            conversationId: conversationID,
            runId: runID,
            toolCallId: toolCallID,
            title: spec.title,
            presentation: spec.presentation,
            placement: placement,
            requestedAt: requestedAt,
            expiresAt: spec.timeoutMs.map { requestedAt.addingTimeInterval(Double($0) / 1000) },
            authority: .denied
        )
        await deps.deviceApprovals.asked(
            card, principal: InputSubmitter.ownerPrincipal(accountID: await ownerAccountID(for: conversationID))
        )
        // It may have been answered while it was on its way.
        if await !stateStore.isPending(approvalID: approvalID) { await deps.deviceApprovals.settled(approvalID) }
    }

    nonisolated var approvalAuthority: ApprovalAuthority { ApprovalAuthority(approvers: deps.toolPolicy.approvalApprovers) }

    /// Checks that the person answering may decide about this conversation's calls, then that their device may.
    ///
    /// - Returns: Whether they decide as the owner or the host's own user rather than as a listed approver.
    @discardableResult
    private func authorizeDecider(
        _ decidedBy: ApprovalDeciderIdentity?,
        over risk: RiskClass?,
        conversationID: UUID,
        automation: AutomationReference?,
        toolName: String,
        approvalID: String,
        approved: Bool
    ) async throws -> Bool {
        let principal = (decidedBy ?? .host).principal
        let root = await rootConversationID(for: conversationID)
        // Only an account can be told apart from the owner; everyone else answers on the host's own surface.
        var verdict: Bool?
        if principal.kind == .account {
            let owner = await ownerAccountID(for: root)
            if owner == nil, let automation, let definition = await automationLookup?.definition(for: automation) {
                // The conversation an automation runs in may belong to nobody; the automation's owner decides.
                verdict = await automationApprovalAuthority.holdsApprovalAuthority(principal, over: definition)
            } else {
                verdict = ConversationOwnerResolution.isOwner(
                    conversationOwnerAccountID: owner, authenticatedOwnerAccountID: principal.accountID
                )
            }
        }
        let opener = await deps.inputAdmission.inFlightRecord(conversationID: root)?.requester
        let level = risk ?? (isElevatedByPolicy(toolName) ? .elevated : .execute)
        guard approvalAuthority.covers(principal: principal.inputPrincipal, ownerVerdict: verdict, opener: opener, risk: level) else {
            throw ToolApprovalResolutionError.notAuthorized(toolName: toolName)
        }
        if let device = decidedBy?.device {
            try await deps.devices.authorizeDecision(by: device, over: level, approvalID: approvalID, approved: approved)
        }
        return ApprovalAuthority().covers(principal: principal.inputPrincipal, ownerVerdict: verdict, opener: opener, risk: level)
    }

    private func isElevatedByPolicy(_ toolName: String) -> Bool {
        deps.toolPolicy.isElevatedTool(name: toolName, groupIndex: ToolPolicyGroupIndex.build(from: []))
    }

    var publication: ConversationTopicPublicationPort { topics }

    private var strictTenancy: Bool {
        tenancyPolicy.requireAuthenticatedOwnerOnMutations
    }

    var strictTenancyEnabled: Bool { strictTenancy }

    private func ownerAccountID(for conversationID: UUID) async -> UUID? {
        await deps.persistenceDomain.modelConversation(id: conversationID)?.ownerAccountID
    }

    /// Persists an `allow-always` rule for a tool so future runs (and restarts when
    /// the store is disk-backed) auto-approve it for the conversation owner.
    func grantDurableToolRule(
        toolName: String,
        conversationID: UUID,
        arguments: JSON? = nil,
        deviceID: String? = nil
    ) async {
        let ownerAccountID = await ownerAccountID(for: conversationID)
        let rule: ToolPolicyRule
        if let arguments {
            rule = ToolPolicyDurableRuleFactory.ruleFromApprovedCall(toolName: toolName, arguments: arguments)
        } else {
            rule = .bareName(ToolNamePolicyNormalization.canonical(toolName))
        }
        if let deviceID, WorkspaceFilesystemToolProvider.toolNames.contains(ToolNamePolicyNormalization.canonical(toolName)) {
            // The same command on another machine is another question.
            if !strictTenancy || ownerAccountID != nil {
                await permissionRules.add(.deviceToolRule(rule, ownerAccountID: ownerAccountID, deviceID: deviceID))
            }
            return
        }
        await permissionRules.addToolRuleGrant(
            rule: rule,
            ownerAccountID: ownerAccountID,
            strictTenancy: strictTenancy
        )
        if rule.isNameLevelRule, let name = rule.canonicalToolName {
            await permissionRules.addToolGrant(
                toolName: name,
                ownerAccountID: ownerAccountID,
                strictTenancy: strictTenancy
            )
        }
    }

    /// Lists persisted durable tool-name grants for an owner, sorted ascending.
    func listDurableToolGrants(ownerAccountID: UUID?) async -> [String] {
        await permissionRules.grantedToolNames(
            ownerAccountID: ownerAccountID,
            strictTenancy: strictTenancy
        ).sorted()
    }

    /// Revokes a persisted durable tool-name grant for an owner.
    func revokeDurableToolGrant(toolName: String, ownerAccountID: UUID?) async {
        await permissionRules.removeToolGrant(
            toolName: toolName,
            ownerAccountID: ownerAccountID,
            strictTenancy: strictTenancy
        )
    }

    nonisolated func installSubAgentSpawnService(_ subAgentSpawnService: SubAgentSpawnService) {
        precondition(self.subAgentSpawnService == nil, "SubAgentSpawnService already installed")
        self.subAgentSpawnService = subAgentSpawnService
    }

    nonisolated func installPlanExitApprovalPostResolve(
        _ handler: @escaping @Sendable (
            _ conversationID: UUID,
            _ runID: UUID?,
            _ status: ToolApprovalResolutionStatus,
            _ reason: String?,
            _ toolCallId: String?,
            _ binding: ToolCallApprovalBinding
        ) async -> Void
    ) {
        precondition(self.planExitApprovalPostResolve == nil, "planExitApprovalPostResolve already installed")
        self.planExitApprovalPostResolve = handler
    }

    private var installedSubAgentSpawnService: SubAgentSpawnService {
        guard let subAgentSpawnService else {
            preconditionFailure("SubAgentSpawnService not installed; HarnessRuntimeSessionFactory incomplete")
        }
        return subAgentSpawnService
    }

    func approvalRouteForConversation(conversationID: UUID) async -> ToolApprovalRoute {
        if let conversation = await deps.persistenceDomain.modelConversation(id: conversationID),
           conversation.parentConversationID != nil {
            return .parent
        }
        return .user
    }

    /// Where a tool call's approval is asked and answered. A sub-agent's conversation is shown by no surface, so
    /// its approvals go to the top-level conversation it was spawned from, still keyed to the sub-agent's run.
    /// Mode transitions stay with the conversation whose mode they change.
    func approvalConversationID(for conversationID: UUID, toolName: String) async -> UUID {
        let canonical = ToolNamePolicyNormalization.canonical(toolName)
        guard !ToolPolicyConfiguration.modeTransitionApprovalRequiredToolNames.contains(canonical) else {
            return conversationID
        }
        return await rootConversationID(for: conversationID)
    }

    func rootConversationID(for conversationID: UUID) async -> UUID {
        var current = conversationID
        var visited: Set<UUID> = [current]
        while let parent = await deps.persistenceDomain.modelConversation(id: current)?.parentConversationID,
              visited.insert(parent).inserted {
            current = parent
        }
        return current
    }

    func configurationApplyingToolApprovals(
        _ configuration: HarnessRuntimeSession.Configuration,
        conversationID: UUID,
        runID: UUID?
    ) async -> HarnessRuntimeSession.Configuration {
        var out = configuration
        let workspaceDevice = await workspaceDeviceID(conversationID: conversationID)
        await stateStore.dropApprovals(forCallsIn: conversationID, notOn: workspaceDevice)
        let route = await approvalRouteForConversation(conversationID: conversationID)
        out.preApprovedCallBindings.formUnion(
            await stateStore.approvedCallBindings(
                conversationID: conversationID,
                runID: runID,
                route: route
            )
        )
        out.preApprovedToolNames.formUnion(
            await stateStore.approvedToolNames(
                conversationID: conversationID,
                runID: runID,
                route: route
            )
        )
        let root = await rootConversationID(for: conversationID)
        if root != conversationID {
            // Approvals answered in the user's conversation for this sub-agent's run, on whichever route asked.
            out.preApprovedCallBindings.formUnion(
                await stateStore.approvedCallBindings(conversationID: root, runID: runID, route: nil)
            )
            out.preApprovedToolNames.formUnion(
                await stateStore.approvedToolNames(conversationID: root, runID: runID, route: nil)
            )
        }
        let ownerAccountID = await ownerAccountID(for: conversationID)
        var durableNames = await permissionRules.grantedToolNames(
            ownerAccountID: ownerAccountID,
            strictTenancy: strictTenancy
        )
        if workspaceDevice != nil { durableNames.subtract(WorkspaceFilesystemToolProvider.toolNames) }
        out.preApprovedToolNames.formUnion(durableNames)
        out.preApprovedToolRules = await permissionRules.grantedToolRules(
            ownerAccountID: ownerAccountID,
            strictTenancy: strictTenancy
        )
        if let workspaceDevice {
            out.preApprovedToolRules.removeAll { rule in
                rule.canonicalToolName.map(WorkspaceFilesystemToolProvider.toolNames.contains) ?? true
            }
            if !strictTenancy || ownerAccountID != nil {
                out.preApprovedToolRules += await permissionRules.deviceToolRules(ownerAccountID: ownerAccountID, deviceID: workspaceDevice)
            }
        }
        var decisions = await stateStore.priorDecisions(conversationID: conversationID, runID: runID, route: route)
        if root != conversationID {
            decisions.merge(await stateStore.priorDecisions(conversationID: root, runID: runID, route: nil))
        }
        let durableScope = ownerAccountID == nil ? "host settings" : "your settings"
        let durableRules = durableNames.sorted().map { ToolPolicyRule.bareName($0) } + out.preApprovedToolRules
        for rule in durableRules {
            let scoped = ToolScopedRule(rule: rule, scopeLabel: durableScope)
            if !decisions.allowAlwaysRules.contains(where: { $0.rule == rule }) {
                decisions.allowAlwaysRules.append(scoped)
            }
        }
        decisions.standingGrants += await standingGrantCandidates(conversationID: conversationID, runID: runID)
        decisions.merge(configuration.priorDecisions)
        out.priorDecisions = decisions
        return out
    }

    nonisolated func approvalContractSpec(
        toolName: String,
        route: ToolApprovalRoute,
        isElevated: Bool,
        arguments: JSON? = nil
    ) -> ToolApprovalContractSpec {
        let canonicalName = ToolNamePolicyNormalization.canonical(toolName)
        if canonicalName == ModeTransitionToolProvider.exitPlanModeToolName {
            return planExitApprovalContractSpec(route: route, arguments: arguments)
        }
        let severity = isElevated
            ? deps.toolPolicy.approvalElevatedSeverityDefault
            : deps.toolPolicy.approvalSeverityDefault
        let title = isElevated ? "Elevated Tool Approval Required" : "Tool Approval Required"
        var description = "Approve \(toolName) for this call (route: \(route.rawValue))."
        var contextLines = [
            "Tool: \(toolName)",
            "Route: \(route.rawValue)  Severity: \(severity)",
            isElevated ? "This tool runs with elevated privileges." : "",
        ]
        if let arguments {
            let binding = ToolCallApprovalBinding.from(toolName: toolName, arguments: arguments)
            description += " Arguments fingerprint: \(binding.argumentsFingerprint.prefix(12))…"
            contextLines.append("Arguments: \(Self.argumentsSummary(arguments))")
        }
        let presentation = ApprovalPresentation.standard(
            title: title,
            context: contextLines
        )
        return ToolApprovalContractSpec(
            title: title,
            description: description,
            severity: severity,
            timeoutMs: deps.toolPolicy.approvalTimeoutMilliseconds,
            timeoutBehavior: deps.toolPolicy.approvalTimeoutBehavior,
            presentation: presentation
        )
    }

    private nonisolated func planExitApprovalContractSpec(
        route: ToolApprovalRoute,
        arguments: JSON?
    ) -> ToolApprovalContractSpec {
        let severity = deps.toolPolicy.approvalSeverityDefault
        let title = "Plan Approval Required"
        var description = "Approve exiting plan mode to begin implementation (route: \(route.rawValue))."
        var contextLines = [
            "Tool: \(ModeTransitionToolProvider.exitPlanModeToolName)",
            "Route: \(route.rawValue)  Severity: \(severity)",
            "Approve to leave plan mode and implement; request revision to stay in plan and revise plan.md.",
        ]
        if let arguments {
            let binding = ToolCallApprovalBinding.from(
                toolName: ModeTransitionToolProvider.exitPlanModeToolName,
                arguments: arguments
            )
            description += " Arguments fingerprint: \(binding.argumentsFingerprint.prefix(12))…"
            contextLines.append("Arguments: \(Self.argumentsSummary(arguments))")
        }
        let presentation = ApprovalPresentation.standard(
            title: title,
            context: contextLines,
            buttons: ApprovalButton.planExitDecisionButtons()
        )
        return ToolApprovalContractSpec(
            title: title,
            description: description,
            severity: severity,
            timeoutMs: deps.toolPolicy.approvalTimeoutMilliseconds,
            timeoutBehavior: deps.toolPolicy.approvalTimeoutBehavior,
            presentation: presentation
        )
    }

    /// Whether any tool approval for `runID` is still waiting on a person, wherever it is routed.
    func hasPendingApproval(runID: UUID) async -> Bool {
        await stateStore.hasPendingApproval(runID: runID)
    }

    @discardableResult
    func registerPendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute,
        isElevated: Bool,
        requestedAt: Date = Date()
    ) async -> Bool {
        await stateStore.registerPendingApproval(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route,
            requestedAt: requestedAt,
            spec: approvalContractSpec(
                toolName: binding.toolName,
                route: route,
                isElevated: isElevated,
                arguments: nil
            )
        )
    }

    func registerPendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isElevated: Bool,
        requestedAt: Date = Date()
    ) async -> Bool {
        let binding = ToolCallApprovalBinding.from(call: call)
        if await stateStore.recordedAutomation(conversationID: conversationID, runID: runID, binding: binding, route: route) == nil,
           let automation = await automation(conversationID: conversationID, runID: runID) {
            await stateStore.noteAutomation(
                PendingApprovalAutomation(reference: automation.reference, isHumanOnly: false),
                conversationID: conversationID, runID: runID, binding: binding, route: route
            )
        }
        return await stateStore.registerPendingApproval(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route,
            requestedAt: requestedAt,
            spec: approvalContractSpec(
                toolName: binding.toolName,
                route: route,
                isElevated: isElevated,
                arguments: call.arguments
            ),
            toolCallId: call.id,
            arguments: call.arguments
        )
    }

    /// Puts a flagged call that no prior decision covers to the approval reviewer. `nil` when no reviewer is
    /// configured. An allow records an `allow-once` resolution labelled `classifier`, which never persists; a deny
    /// clears earlier results of the same operation from the transcript.
    func reviewFlaggedCall(
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        route: ToolApprovalRoute,
        isElevated: Bool,
        risk: RiskClass,
        isHumanOnly: Bool = false,
        transcript: [Message],
        canAskPerson: Bool = true,
        iteration: Int? = nil,
        modelID: UUID? = nil,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter? = nil
    ) async -> ApprovalReviewDecision? {
        guard let gate = deps.toolApprovalClassifierGate else { return nil }
        let result = await gate.review(
            ToolApprovalClassifierInput(
                conversationID: conversationID,
                runID: runID,
                accountID: await ownerAccountID(for: conversationID),
                toolName: call.name,
                arguments: call.arguments,
                route: route,
                isElevated: isElevated,
                risk: risk,
                transcript: transcript,
                rolePatches: await DecisionRolePatchLoader.patches(
                    for: conversationID,
                    persistenceDomain: deps.persistenceDomain,
                    modeRegistry: deps.modeRegistry,
                    logger: deps.logger
                ),
                isHumanOnly: isHumanOnly,
                automationPrompt: await automation(conversationID: conversationID, runID: runID)?.definition?.prompt
            ),
            canAskPerson: canAskPerson
        )
        await emitReviewEvents(
            result,
            call: call,
            threshold: gate.configuration.breakerThreshold,
            conversationID: conversationID,
            runID: runID,
            iteration: iteration,
            modelID: modelID,
            lifecycleEmitter: lifecycleEmitter
        )
        switch result.decision {
        case .allow:
            guard case .allowOnce(let reason, _)? = result.outcome else { return result.decision }
            let binding = ToolCallApprovalBinding.from(call: call)
            _ = await registerPendingToolApproval(
                conversationID: conversationID,
                runID: runID,
                call: call,
                route: route,
                isElevated: isElevated
            )
            await applyToolApprovalResolution(
                conversationID: conversationID,
                runID: runID,
                binding: binding,
                route: route,
                status: .approved,
                source: ToolApprovalResolutionKind.classifier.rawValue,
                reason: reason,
                kind: .classifier,
                decision: .allowOnce,
                policyReason: ToolAvailabilityBlockReason.approvalRequired.rawValue,
                publicationSource: "runtime.approvalClassifier",
                iteration: iteration,
                modelID: modelID,
                approvalSpec: approvalContractSpec(
                    toolName: call.name,
                    route: route,
                    isElevated: isElevated,
                    arguments: call.arguments
                ),
                lifecycleEmitter: lifecycleEmitter
            )
        case .deny:
            if let command = ApprovalOperationSummary.shellCommand(call.arguments) {
                await denialHygiene.poisonPriorMatchingToolResults(
                    conversationID: conversationID,
                    deniedCommand: command,
                    excludingToolCallId: call.id
                )
            }
        case .person:
            break
        }
        return result.decision
    }

    /// A person decided a call in `conversationID` (the approval conversation): the reviewer's streak resets.
    func recordPersonApprovalDecision(conversationID: UUID) async {
        await deps.toolApprovalClassifierGate?.recordPersonDecision(conversationID: conversationID)
    }

    private func emitReviewEvents(
        _ result: ApprovalReviewResult,
        call: ToolCallRequest,
        threshold: Int,
        conversationID: UUID,
        runID: UUID?,
        iteration: Int?,
        modelID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter?
    ) async {
        guard let outcome = result.outcome else { return }
        if case .ask(let reason, _) = outcome, reason.isEligibilitySkip { return }
        let receipt = outcome.receipt
        var detail = ApprovalDecisionDetail()
        detail.provenanceSource = ToolPriorDecisionSource.reviewer.rawValue
        detail.verdict = outcome.verdictLabel
        detail.receiptID = receipt?.callID.uuidString.lowercased()
        detail.modelVersion = receipt?.resolved?.versionServed ?? receipt?.decision?.modelVersion
        detail.band = receipt?.decision?.verdict.rawValue
        detail.streak = result.streakCount
        detail.threshold = threshold
        switch result.decision {
        case .deny(_, let category): detail.category = category.rawValue
        case .person(let reason, let concern, _):
            detail.category = concern?.rawValue
            detail.stateReason = reason.rawValue
        case .allow: break
        }
        if case .deny(let category, _) = outcome { detail.category = category.rawValue }
        if let lifecycleEmitter {
            await lifecycleEmitter.emit(
                .approvalDecision(ApprovalDecisionEventInfo(
                    name: .approvalReviewed,
                    iteration: iteration,
                    modelID: modelID,
                    toolName: call.name,
                    toolCallID: call.id,
                    parentToolCallID: nil,
                    detail: detail
                )),
                conversationID: conversationID,
                runID: runID
            )
        }
        guard result.tripped else { return }
        deps.logger?.warning(
            "Approval reviewer breaker tripped for conversation \(conversationID): \(result.streakCount) denials in a row"
        )
        var tripped = ApprovalDecisionDetail()
        tripped.streak = result.streakCount
        tripped.threshold = threshold
        tripped.category = detail.category
        if let lifecycleEmitter {
            await lifecycleEmitter.emit(
                .approvalDecision(ApprovalDecisionEventInfo(
                    name: .approvalBreakerTripped,
                    iteration: iteration,
                    modelID: modelID,
                    toolName: call.name,
                    toolCallID: call.id,
                    parentToolCallID: nil,
                    detail: tripped
                )),
                conversationID: conversationID,
                runID: runID
            )
        }
    }

    func toolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) async -> ToolApprovalResolution? {
        await stateStore.resolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
    }

    func waitForToolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) async throws -> ToolApprovalResolution {
        try await stateStore.waitForResolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
    }

    func resolveToolApprovalForAPI(
        conversationID: UUID,
        runID: UUID?,
        toolName: String,
        route: ToolApprovalRoute,
        status: ToolApprovalResolutionStatus,
        source: String,
        reason: String?,
        durable: Bool = false,
        arguments: JSON? = nil,
        decidedBy: ApprovalDeciderIdentity? = nil,
        expiresAt: Date? = nil,
        approvalID: String? = nil
    ) async throws {
        let binding = try await stateStore.resolveBindingForAPI(
            conversationID: conversationID,
            runID: runID,
            toolName: toolName,
            route: route,
            arguments: arguments,
            approvalID: approvalID
        )
        var placement = await stateStore.placement(conversationID: conversationID, runID: runID, binding: binding, route: route)
        if placement == nil, let arguments {
            // Decided ahead of the call. It holds for the machine the call would run on now.
            placement = await placeCall(
                ToolCallRequest(id: nil, name: toolName, arguments: arguments),
                entry: nil,
                isElevated: isElevatedByPolicy(toolName),
                conversationID: conversationID,
                approvalConversationID: conversationID,
                runID: runID,
                route: route
            ).placement
        }
        let recorded = await stateStore.recordedAutomation(
            conversationID: conversationID, runID: runID, binding: binding, route: route
        )?.reference
        let live = await automation(conversationID: conversationID, runID: runID)?.reference
        let decidesAsOwner = try await authorizeDecider(
            decidedBy,
            over: placement?.risk,
            conversationID: conversationID,
            automation: recorded ?? live,
            toolName: toolName,
            approvalID: stateStore.approvalID(conversationID: conversationID, runID: runID, binding: binding, route: route),
            approved: status == .approved
        )
        try await stateStore.beginAnswer(conversationID: conversationID, runID: runID, binding: binding, route: route)
        var decision: ApprovalDecision? = switch status {
        case .approved:
            durable ? .allowAlways : .allowOnce
        case .denied, .pending:
            .deny
        }
        // A standing rule would cover later calls a listed approver's ceiling says nothing about, so theirs allows once.
        if durable, status == .approved, !decidesAsOwner { decision = .allowOnce }
        if durable, status == .approved, decidesAsOwner {
            var callArguments = arguments
            if callArguments == nil {
                callArguments = await stateStore.recordedArguments(
                    conversationID: conversationID, runID: runID, binding: binding, route: route
                )
            }
            switch await mintStandingGrantIfAutomation(
                conversationID: conversationID,
                runID: runID,
                binding: binding,
                route: route,
                arguments: callArguments,
                toolCallID: await stateStore.recordedToolCallId(
                    conversationID: conversationID, runID: runID, binding: binding, route: route
                ),
                decidedBy: decidedBy,
                expiresAt: expiresAt
            ) {
            case .notAutomation:
                await grantDurableToolRule(
                    toolName: toolName,
                    conversationID: conversationID,
                    // Answered by tool name alone on the Gateway, it has always covered the whole tool. For an agent
                    // it covers that agent: no two briefs are the same.
                    arguments: placement?.agent != nil ? nil
                        : approvalID != nil || placement?.deviceId != nil ? callArguments : arguments,
                    deviceID: placement?.deviceId
                )
            case .minted, .notGrantable:
                // On an automation's run, allow-always mints a standing grant (or, for an operation that can't be
                // granted, allows once); it never writes a general rule.
                decision = .allowOnce
            }
        }
        await applyToolApprovalResolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route,
            status: status,
            source: source,
            reason: reason,
            kind: .manual,
            decision: decision,
            policyReason: "approvalRequired",
            publicationSource: "api.toolApproval",
            decidedBy: decidedBy
        )
        await stateStore.endAnswer(conversationID: conversationID, runID: runID, binding: binding, route: route)
    }

    func resolvePendingToolApproval(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute,
        status: ToolApprovalResolutionStatus,
        source: String,
        reason: String?,
        kind: ToolApprovalResolutionKind,
        supersededBy: ParkWaker? = nil
    ) async {
        guard await stateStore.resolution(conversationID: conversationID, runID: runID, binding: binding, route: route)?.status == .pending
        else { return }
        await applyToolApprovalResolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route,
            status: status,
            source: source,
            reason: reason,
            kind: kind,
            decision: status == .approved ? .allowOnce : .deny,
            policyReason: ToolAvailabilityBlockReason.approvalRequired.rawValue,
            publicationSource: source,
            supersededBy: supersededBy
        )
    }

    /// Takes the allowance `binding` has in this run or conversation, or in the conversation a sub-agent's approvals are
    /// answered in. `false` when an identical call already used it.
    func claimAllowance(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding) async -> Bool {
        var mayRun = true
        for id in Set([conversationID, await rootConversationID(for: conversationID)]) {
            switch await stateStore.claimAllowance(conversationID: id, runID: runID, binding: binding) {
            case .claimed: return true
            case .spent: mayRun = false
            case .unknown: break
            }
        }
        return mayRun
    }

    /// A person with approval authority overrules a reviewer denial: the operation may run once, on their decision.
    /// It never offers *allow always*. Returns `false` when the reviewer hadn't denied this operation.
    @discardableResult
    func overruleReviewerDenial(
        conversationID: UUID,
        call: ToolCallRequest,
        route: ToolApprovalRoute = .user,
        decidedBy: ApprovalDeciderIdentity? = nil
    ) async throws -> Bool {
        if strictTenancy, await ownerAccountID(for: conversationID) == nil {
            throw ToolApprovalOverruleError.ownerRequired
        }
        guard let gate = deps.toolApprovalClassifierGate else { return false }
        let approvalConversationID = await approvalConversationID(for: conversationID, toolName: call.name)
        let binding = ToolCallApprovalBinding.from(call: call)
        try await authorizeDecider(
            decidedBy,
            over: await stateStore.placement(conversationID: approvalConversationID, runID: nil, binding: binding, route: route)?.risk,
            conversationID: conversationID,
            automation: await automation(conversationID: conversationID, runID: nil)?.reference,
            toolName: call.name,
            approvalID: stateStore.approvalID(conversationID: approvalConversationID, runID: nil, binding: binding, route: route),
            approved: true
        )
        guard await gate.recordOverrule(conversationID: approvalConversationID, binding: binding) != nil else { return false }
        await stateStore.setResolution(
            conversationID: approvalConversationID,
            runID: nil,
            binding: binding,
            route: route,
            status: .approved,
            source: ToolApprovalResolution.reviewerOverruleSource,
            reason: "a person overruled the approval reviewer",
            kind: .manual,
            decision: .allowOnce,
            decidedBy: decidedBy
        )
        return true
    }

    func forgetToolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) async {
        await stateStore.forgetResolution(conversationID: conversationID, runID: runID, binding: binding, route: route)
    }

    func consumeTimedOutToolApprovalsForRuntime(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int?,
        modelID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async {
        var expired = await stateStore.consumeTimedOutApprovals(
            conversationID: conversationID,
            runID: runID
        )
        let root = await rootConversationID(for: conversationID)
        if root != conversationID {
            expired += await stateStore.consumeTimedOutApprovals(conversationID: root, runID: runID)
        }
        for entry in expired {
            await applyToolApprovalResolution(
                conversationID: entry.conversationID,
                runID: entry.runID,
                binding: entry.binding,
                route: entry.route,
                status: entry.status,
                source: entry.source,
                reason: entry.reason,
                kind: .timeoutDefault,
                decision: entry.status == .approved ? .allowOnce : .deny,
                policyReason: ToolAvailabilityBlockReason.approvalRequired.rawValue,
                publicationSource: "runtime.approvalTimeout",
                iteration: iteration,
                modelID: modelID,
                approvalSpec: entry.spec,
                lifecycleEmitter: lifecycleEmitter
            )
        }
    }

    func applyToolApprovalResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute,
        status: ToolApprovalResolutionStatus,
        source: String,
        reason: String?,
        kind: ToolApprovalResolutionKind,
        decision: ApprovalDecision? = nil,
        policyReason: String,
        publicationSource: String,
        iteration: Int? = nil,
        modelID: UUID? = nil,
        approvalSpec: ToolApprovalContractSpec? = nil,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter? = nil,
        decidedBy: ApprovalDeciderIdentity? = nil,
        supersededBy: ParkWaker? = nil
    ) async {
        let toolCallId = await stateStore.recordedToolCallId(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
        let approvalID = stateStore.approvalID(conversationID: conversationID, runID: runID, binding: binding, route: route)
        let placement = await stateStore.placement(conversationID: conversationID, runID: runID, binding: binding, route: route)
        await stateStore.setResolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route,
            status: status,
            source: source,
            reason: reason,
            kind: kind,
            decision: decision,
            decidedBy: decidedBy,
            supersededBy: supersededBy
        )
        if kind == .manual, status != .pending, !ApprovalParkSource.harnessDecided.contains(source) {
            await recordPersonApprovalDecision(conversationID: conversationID)
        }
        await installedSubAgentSpawnService.applySubAgentTransportPermissionResolutionIfNeeded(
            conversationID: conversationID,
            toolName: binding.toolName,
            route: route,
            status: status,
            source: source
        )
        let approvalState: RuntimeLifecycleApprovalState = switch status {
        case .approved: .approved
        case .denied: .denied
        case .pending: .pending
        }
        if let lifecycleEmitter {
            await lifecycleEmitter.emit(
                .toolApprovalResolved(
                    ToolApprovalResolvedInfo(
                        iteration: iteration,
                        modelID: modelID,
                        toolName: binding.toolName,
                        toolCallID: toolCallId,
                        approvalState: approvalState,
                        policyReason: policyReason,
                        approvalSource: source,
                        approvalReason: reason,
                        route: route,
                        title: approvalSpec?.title,
                        description: approvalSpec?.description,
                        severity: approvalSpec?.severity,
                        timeoutMs: approvalSpec?.timeoutMs,
                        timeoutBehavior: approvalSpec?.timeoutBehavior.rawValue,
                        resolutionKind: kind.rawValue,
                        presentation: approvalSpec?.presentation,
                        source: publicationSource,
                        approvalID: approvalID,
                        placement: placement,
                        decidedBy: decidedBy
                    )
                ),
                conversationID: conversationID,
                runID: runID
            )
        } else {
            let payload = RuntimeLifecycleEventPayload(
                name: .toolApprovalResolved,
                conversationID: conversationID,
                runID: runID,
                iteration: iteration,
                modelID: modelID,
                toolName: binding.toolName,
                approvalState: approvalState,
                policyReason: policyReason,
                approvalSource: source,
                approvalReason: reason,
                approvalRoute: route,
                approvalTitle: approvalSpec?.title,
                approvalDescription: approvalSpec?.description,
                approvalSeverity: approvalSpec?.severity,
                approvalTimeoutMs: approvalSpec?.timeoutMs,
                approvalTimeoutBehavior: approvalSpec?.timeoutBehavior.rawValue,
                approvalResolutionKind: kind.rawValue,
                approvalPresentation: approvalSpec?.presentation,
                toolCallID: toolCallId,
                source: publicationSource,
                approvalID: approvalID,
                approvalPlacement: placement,
                approvalDecidedBy: decidedBy
            )
            await topics.publishRuntimeLifecycleWithFanout(payload)
        }

        if ToolNamePolicyNormalization.canonical(binding.toolName)
            == ModeTransitionToolProvider.exitPlanModeToolName,
           status == .approved || status == .denied,
           let handler = planExitApprovalPostResolve
        {
            await handler(conversationID, runID, status, reason, toolCallId, binding)
        }
    }

    private nonisolated static func argumentsSummary(_ arguments: JSON) -> String {
        switch arguments {
        case .object(let fields):
            if fields.isEmpty { return "{}" }
            let pairs = fields.keys.sorted().prefix(4).compactMap { key -> String? in
                guard let value = fields[key] else { return nil }
                return "\(key)=\(Self.jsonScalarSummary(value))"
            }
            let suffix = fields.count > 4 ? ", …" : ""
            return "{\(pairs.joined(separator: ", "))\(suffix)}"
        default:
            return Self.jsonScalarSummary(arguments)
        }
    }

    private nonisolated static func jsonScalarSummary(_ json: JSON) -> String {
        switch json {
        case .boolean(let value): return value ? "true" : "false"
        case .integer(let value): return String(value)
        case .double(let value): return String(value)
        case .string(let value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count <= 48 { return trimmed }
            return String(trimmed.prefix(45)) + "…"
        case .array(let values): return "[\(values.count) items]"
        case .object(let fields): return "{\(fields.count) keys}"
        }
    }
}
