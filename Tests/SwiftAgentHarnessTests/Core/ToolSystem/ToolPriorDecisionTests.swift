import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private func priorDecisionEntry(_ name: String) -> ToolRegistryEntry {
    ToolRegistryEntry(
        definition: ToolDefinition(name: name, description: "", parameters: [], type: .function),
        source: .local
    )
}

private func bashCall(_ command: String, id: String = "c1") -> ToolCallRequest {
    ToolCallRequest(id: id, name: "bash", arguments: .object(["command": .string(command)]))
}

@Suite("Prior-decision matcher")
struct ToolPriorDecisionMatcherTests {
    private let grant = ToolStandingGrantCitation(
        grantID: "g-3f2a",
        automationName: "Nightly report",
        mintedBy: "alex",
        mintedAt: Date(timeIntervalSince1970: 1_764_547_200),
        useNumber: 14
    )

    private func match(_ call: ToolCallRequest, _ decisions: ToolPriorDecisions) -> ToolPriorDecisionMatch? {
        ToolPriorDecisionMatcher.match(
            call: call,
            entry: priorDecisionEntry("bash"),
            decisions: decisions,
            groupIndex: .empty
        )
    }

    @Test("A standing grant decides nothing above the class it names")
    func grantCeiling() {
        let call = bashCall("git status")
        func covered(_ ceiling: RiskClass, _ call: ToolCallRequest, isElevated: Bool = false) -> Bool {
            ToolPriorDecisionMatcher.match(
                call: call, entry: priorDecisionEntry("bash"),
                decisions: ToolPriorDecisions(standingGrants: [
                    ToolStandingGrantMatchCandidate(binding: .from(call: call), citation: grant, riskCeiling: ceiling),
                ]),
                groupIndex: .empty, options: .init(isElevated: isElevated)
            ) != nil
        }
        #expect(covered(.read, call) && covered(.execute, call))
        #expect(!covered(.execute, call, isElevated: true), "policy has moved the tool out of the sandbox since")
        #expect(!covered(.read, bashCall("npm test")) && covered(.execute, bashCall("npm test")))
    }

    @Test("When several decisions cover a call, the first in the fixed order is named")
    func fixedOrder() {
        let call = bashCall("npm test")
        let binding = ToolCallApprovalBinding.from(call: call)
        var decisions = ToolPriorDecisions(
            runBindings: [binding],
            sessionBindings: [binding],
            allowAlwaysRules: [ToolScopedRule(rule: .bareName("bash"), scopeLabel: "your settings")],
            standingGrants: [ToolStandingGrantMatchCandidate(binding: binding, citation: grant)],
            reviewerAllowances: [binding: "r-1"],
            timeoutAllowances: [binding]
        )
        #expect(match(call, decisions)?.source == .runBinding)
        decisions.runBindings = []
        #expect(match(call, decisions)?.source == .sessionApproval)
        decisions.sessionBindings = []
        #expect(match(call, decisions)?.source == .standingGrant)
        decisions.standingGrants = []
        #expect(match(call, decisions)?.source == .allowAlwaysRule)
        decisions.allowAlwaysRules = []
        #expect(match(call, decisions)?.source == .reviewer)
        decisions.reviewerAllowances = [:]
        #expect(match(call, decisions)?.source == .timeoutBehavior)
        decisions.timeoutAllowances = []
        #expect(match(call, decisions) == nil)
    }

    @Test("Bindings and grants cover only the exact operation")
    func exactOperation() {
        let approved = bashCall("npm test")
        let decisions = ToolPriorDecisions(
            runBindings: [ToolCallApprovalBinding.from(call: approved)],
            standingGrants: [ToolStandingGrantMatchCandidate(binding: ToolCallApprovalBinding.from(call: approved), citation: grant)]
        )
        #expect(match(bashCall("npm test "), decisions) == nil)
        #expect(match(bashCall("npm test"), decisions)?.source == .runBinding)
    }

    @Test("An argument rule covers only calls its pattern matches")
    func argumentRule() {
        let decisions = ToolPriorDecisions(allowAlwaysRules: [
            ToolScopedRule(rule: .argumentMatcher(toolName: "bash", pattern: "npm test"), scopeLabel: "your settings"),
        ])
        #expect(match(bashCall("npm test"), decisions)?.rule?.rule == .argumentMatcher(toolName: "bash", pattern: "npm test"))
        #expect(match(bashCall("rm -rf build"), decisions) == nil)
    }

    @Test("Name-level rules can be excluded for calls whose approval depends on the arguments")
    func nameLevelExclusion() {
        let decisions = ToolPriorDecisions(allowAlwaysRules: [ToolScopedRule(rule: .bareName("bash"), scopeLabel: nil)])
        let call = bashCall("npm test")
        #expect(match(call, decisions) != nil)
        #expect(ToolPriorDecisionMatcher.match(
            call: call,
            entry: priorDecisionEntry("bash"),
            decisions: decisions,
            groupIndex: .empty,
            options: .init(nameLevelRulesCover: false)
        ) == nil)
    }

    @Test("Configurations without typed decisions still match through the legacy unions")
    func legacyUnions() {
        let call = bashCall("ls")
        var configuration = AgentRuntimeTurnConfiguration()
        configuration.preApprovedToolNames = ["bash"]
        let matched = ToolPriorDecisionMatcher.match(
            call: call,
            entry: priorDecisionEntry("bash"),
            configuration: configuration,
            groupIndex: .empty
        )
        #expect(matched?.source == .allowAlwaysRule)
        #expect(matched?.rule?.rule == .bareName("bash"))

        configuration.preApprovedCallBindings = [ToolCallApprovalBinding.from(call: call)]
        #expect(ToolPriorDecisionMatcher.match(
            call: call,
            entry: priorDecisionEntry("bash"),
            configuration: configuration,
            groupIndex: .empty
        )?.source == .runBinding)
    }

    @Test("Typed decisions win over the legacy unions that also contain them")
    func typedFirst() {
        let call = bashCall("ls")
        var configuration = AgentRuntimeTurnConfiguration()
        configuration.preApprovedCallBindings = [ToolCallApprovalBinding.from(call: call)]
        configuration.priorDecisions = ToolPriorDecisions(sessionBindings: [ToolCallApprovalBinding.from(call: call)])
        #expect(ToolPriorDecisionMatcher.match(
            call: call,
            entry: priorDecisionEntry("bash"),
            configuration: configuration,
            groupIndex: .empty
        )?.source == .sessionApproval)
    }

    @Test("Merging keeps the receiving side's decisions first")
    func merge() {
        let binding = ToolCallApprovalBinding.from(call: bashCall("ls"))
        var mine = ToolPriorDecisions(
            runBindings: [binding],
            allowAlwaysRules: [ToolScopedRule(rule: .bareName("bash"), scopeLabel: "this conversation")],
            reviewerAllowances: [binding: "mine"]
        )
        mine.merge(ToolPriorDecisions(
            sessionBindings: [binding],
            allowAlwaysRules: [ToolScopedRule(rule: .bareName("bash"), scopeLabel: "your settings")],
            reviewerAllowances: [binding: "theirs"]
        ))
        #expect(mine.sessionBindings.isEmpty)
        #expect(mine.allowAlwaysRules == [ToolScopedRule(rule: .bareName("bash"), scopeLabel: "this conversation")])
        #expect(mine.reviewerAllowances[binding] == "mine")
    }
}

@Suite("Provenance notes")
struct ToolProvenanceNoteTests {
    @Test("Each source renders the spec's sentence shape")
    func shapes() {
        #expect(ToolPriorDecisionMatch(source: .sessionApproval).provenanceNote
            == "Ran without asking: you approved this operation earlier in this conversation.")
        #expect(ToolPriorDecisionMatch(source: .runBinding).provenanceNote
            == "Ran without asking: you approved this operation earlier in this run.")
        #expect(ToolPriorDecisionMatch(
            source: .allowAlwaysRule,
            rule: ToolScopedRule(rule: .argumentMatcher(toolName: "exec", pattern: "npm test"), scopeLabel: "project settings")
        ).provenanceNote == "Ran without asking: rule `exec(npm test)` in project settings.")
        #expect(ToolPriorDecisionMatch(
            source: .allowAlwaysRule,
            rule: ToolScopedRule(rule: .bareName("bash"), scopeLabel: nil)
        ).provenanceNote == "Ran without asking: rule `bash`.")
        #expect(ToolPriorDecisionMatch(
            source: .standingGrant,
            grant: ToolStandingGrantCitation(
                grantID: "g-3f2a",
                automationName: "Nightly report",
                mintedBy: "alex",
                mintedAt: Date(timeIntervalSince1970: 1_764_547_200),
                useNumber: 14
            )
        ).provenanceNote
            == "Ran without asking: standing grant g-3f2a for \"Nightly report\", approved by alex on 2025-12-01 (use 14).")
        #expect(ToolPriorDecisionMatch(source: .reviewer, receiptID: "r-91c0").provenanceNote
            == "Ran without asking: the approval reviewer cleared it (receipt r-91c0).")
        #expect(ToolPriorDecisionMatch(source: .timeoutBehavior).provenanceNote
            == "Ran without asking: the approval timed out and this request's timeout behavior is allow.")
    }

    @Test("The note is appended to the tool result as its own sentence, and absent without a match")
    func appended() {
        let message = AgentLoopToolDispatch.toolResultMessage(toolCallId: "c1", content: "ok")
        #expect(message.appendingProvenance(nil).content == "ok")
        let labeled = message.appendingProvenance(ToolPriorDecisionMatch(source: .sessionApproval))
        #expect(labeled.content == "ok\n\nRan without asking: you approved this operation earlier in this conversation.")
        #expect(labeled.toolCallId == "c1")
    }

    @Test("The event detail carries the source, note, rule and grant")
    func detail() {
        let detail = ApprovalDecisionDetail(match: ToolPriorDecisionMatch(
            source: .allowAlwaysRule,
            rule: ToolScopedRule(rule: .bareName("bash"), scopeLabel: "your settings")
        ))
        #expect(detail.provenanceSource == "allow-always-rule")
        #expect(detail.ruleToken == "bash")
        #expect(detail.ruleScope == "your settings")
        #expect(detail.provenanceNote?.hasPrefix("Ran without asking") == true)
    }
}

@Suite("Approval state store prior decisions")
struct ToolApprovalStatePriorDecisionTests {
    private func resolve(
        _ store: ToolApprovalStateStore,
        conversationID: UUID,
        runID: UUID?,
        call: ToolCallRequest,
        kind: ToolApprovalResolutionKind,
        decision: ApprovalDecision,
        reason: String? = nil
    ) async {
        let binding = ToolCallApprovalBinding.from(call: call)
        _ = await store.registerPendingApproval(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: .user,
            requestedAt: Date(),
            spec: ToolApprovalContractSpec(
                title: "t",
                description: "d",
                severity: "low",
                timeoutMs: nil,
                timeoutBehavior: .autoDeny
            ),
            toolCallId: call.id
        )
        await store.setResolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: .user,
            status: .approved,
            source: kind == .classifier ? "classifier" : "api",
            reason: reason,
            kind: kind,
            decision: decision
        )
    }

    @Test("Approvals are split by who decided and when")
    func classification() async {
        let store = ToolApprovalStateStore()
        let conversationID = UUID()
        let runID = UUID()
        let inRun = bashCall("in-run")
        let conversationWide = bashCall("conversation-wide")
        let reviewed = bashCall("reviewed")
        let timedOut = bashCall("timed-out")
        let otherRun = bashCall("other-run")
        await resolve(store, conversationID: conversationID, runID: runID, call: inRun, kind: .manual, decision: .allowOnce)
        await resolve(store, conversationID: conversationID, runID: nil, call: conversationWide, kind: .manual, decision: .allowOnce)
        await resolve(
            store, conversationID: conversationID, runID: runID, call: reviewed, kind: .classifier, decision: .allowOnce,
            reason: "classifier: clear p=0.970 model=g band=act receipt=ABCD-1234"
        )
        await resolve(store, conversationID: conversationID, runID: runID, call: timedOut, kind: .timeoutDefault, decision: .allowOnce)
        await resolve(store, conversationID: conversationID, runID: UUID(), call: otherRun, kind: .manual, decision: .allowOnce)

        let decisions = await store.priorDecisions(conversationID: conversationID, runID: runID)
        #expect(decisions.runBindings == [ToolCallApprovalBinding.from(call: inRun)])
        #expect(decisions.sessionBindings == [ToolCallApprovalBinding.from(call: conversationWide)])
        #expect(decisions.reviewerAllowances == [ToolCallApprovalBinding.from(call: reviewed): "abcd-1234"])
        #expect(decisions.timeoutAllowances == [ToolCallApprovalBinding.from(call: timedOut)])

        let union = await store.approvedCallBindings(conversationID: conversationID, runID: runID)
        #expect(!union.contains(ToolCallApprovalBinding.from(call: reviewed)))
    }

    @Test("A person's allow-always in the conversation becomes a session-scoped rule")
    func sessionAllowAlways() async {
        let store = ToolApprovalStateStore()
        let conversationID = UUID()
        await resolve(store, conversationID: conversationID, runID: nil, call: bashCall("x"), kind: .manual, decision: .allowAlways)
        let decisions = await store.priorDecisions(conversationID: conversationID, runID: UUID())
        #expect(decisions.allowAlwaysRules == [ToolScopedRule(rule: .bareName("bash"), scopeLabel: "this conversation")])
    }

    @Test("Only a person's decisions count as a person's")
    func personDecision() {
        func resolution(_ kind: ToolApprovalResolutionKind, source: String = "api") -> ToolApprovalResolution {
            ToolApprovalResolution(status: .approved, decidedAt: Date(), source: source, reason: nil, kind: kind)
        }
        #expect(resolution(.manual).isPersonDecision)
        #expect(!resolution(.classifier).isPersonDecision)
        #expect(!resolution(.timeoutDefault).isPersonDecision)
        #expect(!resolution(.runtimeAuto).isPersonDecision)
        #expect(!resolution(.manual, source: ApprovalParkSource.superseded).isPersonDecision)
    }
}

@Suite("Floors come first")
struct ToolApprovalFloorsTests {
    private let snapshotContract = AgentRuntimeToolDispatchContract(
        parallelDispatchEnabled: false,
        dispatchPlannerMode: nil,
        pendingToolTimeoutSeconds: nil,
        toolCallTimeoutSeconds: 300,
        toolCallWatchdogIntervalSeconds: 20,
        onToolTimeout: .continue,
        mcpReconnectOnToolTimeout: false
    )

    private func decision(
        blockReason: ToolAvailabilityBlockReason? = nil,
        requiresApproval: Bool = false
    ) -> ToolAvailabilityDecision {
        ToolAvailabilityDecision(
            allowed: blockReason == nil,
            blockReason: blockReason,
            isSensitive: false,
            requiresEscalation: false,
            requiresApproval: requiresApproval,
            isElevated: false,
            approvalGranted: false,
            approvalRoute: nil,
            delegationPermissionPolicy: nil,
            delegationTrustLevel: nil
        )
    }

    private func conversation() -> ModelConversation {
        ModelConversation(
            model: Model(
                protocol: .openAIAPI,
                modelName: "floors",
                serverURL: URL(string: "http://localhost:1")!,
                capabilities: [.completion],
                modelProtocol: .openAIAPI,
                maxContextLength: 8_000
            ),
            messages: [],
            systemPrompt: "s"
        )
    }

    private func snapshot(
        _ availability: ToolAvailabilityDecision,
        modeDeny: [String] = []
    ) -> RuntimeToolTurnPolicySnapshot {
        let entry = priorDecisionEntry("bash")
        var profile = ResolvedModeProfile.builtIn(for: .agent)
        profile.tools = ModeProfileToolsSlice(allow: profile.tools.allow, deny: modeDeny, approvalPolicy: nil)
        return RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: [RuntimeToolAvailabilitySnapshot(entry: entry, decision: availability)],
            effectiveEntries: [entry],
            dispatchContract: snapshotContract,
            modePolicyContext: ModePolicyContext(interactionMode: .agent, resolvedProfile: profile)
        )
    }

    private func preflight(
        _ call: ToolCallRequest,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration
    ) async -> AgentLoopToolDispatch.PreflightResult {
        await AgentLoopToolDispatch.preflightOutcome(
            call: call,
            entries: snapshot.effectiveEntries,
            availabilities: snapshot.availabilitySnapshots,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation(),
            gateway: DefaultToolSystemGateway(visibilityGrants: ToolVisibilityGrantStore()),
            parentLookup: nil,
            tenancyPolicy: .disabled
        )
    }

    private func approvedEverything(_ call: ToolCallRequest) -> AgentRuntimeTurnConfiguration {
        var configuration = AgentRuntimeTurnConfiguration()
        configuration.preApprovedCallBindings = [ToolCallApprovalBinding.from(call: call)]
        configuration.preApprovedToolNames = ["bash"]
        configuration.priorDecisions = ToolPriorDecisions(
            runBindings: [ToolCallApprovalBinding.from(call: call)],
            allowAlwaysRules: [ToolScopedRule(rule: .bareName("bash"), scopeLabel: "your settings")]
        )
        return configuration
    }

    @Test("A call-level deny rule denies a call a person already approved")
    func denyRuleBeatsApproval() async {
        let call = bashCall("rm -rf build")
        let result = await preflight(
            call,
            snapshot: snapshot(decision(requiresApproval: true), modeDeny: ["bash(rm *)"]),
            configuration: approvedEverything(call)
        )
        guard case .denied(.denied(let message)) = result else {
            Issue.record("expected a denial, got \(result)")
            return
        }
        #expect(message.content == "Tool dispatch denied: call-level policy.")
    }

    @Test("An availability-plane block denies a call a durable rule covers")
    func availabilityBlockBeatsRule() async {
        let call = bashCall("ls")
        let result = await preflight(
            call,
            snapshot: snapshot(decision(blockReason: .escalationRequired, requiresApproval: true)),
            configuration: approvedEverything(call)
        )
        guard case .denied = result else {
            Issue.record("expected a denial, got \(result)")
            return
        }
    }

    @Test("A flagged call runs under the decision that covers it, and says which")
    func flaggedMatched() async {
        let call = bashCall("ls")
        var configuration = AgentRuntimeTurnConfiguration()
        configuration.priorDecisions = ToolPriorDecisions(allowAlwaysRules: [
            ToolScopedRule(rule: .argumentMatcher(toolName: "bash", pattern: "ls"), scopeLabel: "your settings"),
        ])
        let result = await preflight(
            call,
            snapshot: snapshot(decision(blockReason: .approvalRequired, requiresApproval: true)),
            configuration: configuration
        )
        guard case .ready(let match?) = result else {
            Issue.record("expected a match, got \(result)")
            return
        }
        #expect(match.source == .allowAlwaysRule)
        #expect(match.provenanceNote == "Ran without asking: rule `bash(ls)` in your settings.")
    }

    @Test("A flagged call with no covering decision needs approval")
    func flaggedUnmatched() async {
        let result = await preflight(
            bashCall("ls"),
            snapshot: snapshot(decision(blockReason: .approvalRequired, requiresApproval: true)),
            configuration: AgentRuntimeTurnConfiguration()
        )
        guard case .approvalRequired = result else {
            Issue.record("expected approval required, got \(result)")
            return
        }
    }

    @Test("A call the base rules allowed carries no provenance even when a rule also covers it")
    func unflaggedHasNoNote() async {
        let call = bashCall("ls")
        let result = await preflight(call, snapshot: snapshot(decision()), configuration: approvedEverything(call))
        guard case .ready(nil) = result else {
            Issue.record("expected ready without a match, got \(result)")
            return
        }
    }

    @Test("The gating evaluator checks deny rules and allowlists before an allow-once binding")
    func evaluatorOrder() {
        let entry = priorDecisionEntry("bash")
        let args: JSON = .object(["command": .string("rm -rf build")])
        let denied = ToolPolicyGatingEvaluator.evaluate(
            entry: entry,
            arguments: args,
            groupIndex: .empty,
            scopes: [ToolPolicyGatingScope(name: "mode-deny", denyRules: [.argumentMatcher(toolName: "bash", pattern: "rm *")])],
            bindingPreApproved: true
        )
        #expect(denied.behavior == .deny)
        let outsideAllowlist = ToolPolicyGatingEvaluator.evaluate(
            entry: entry,
            arguments: args,
            groupIndex: .empty,
            scopes: [ToolPolicyGatingScope(name: "mode-allow", allowRules: [.bareName("read_file")])],
            bindingPreApproved: true
        )
        #expect(outsideAllowlist.behavior == .deny)
        let allowed = ToolPolicyGatingEvaluator.evaluate(
            entry: entry,
            arguments: args,
            groupIndex: .empty,
            scopes: [],
            bindingPreApproved: true
        )
        #expect(allowed.behavior == .allow)
    }
}
