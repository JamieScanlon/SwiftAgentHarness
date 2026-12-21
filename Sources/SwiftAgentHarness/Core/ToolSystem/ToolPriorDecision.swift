import EasyJSON
import Foundation
import SwiftAgentKit

/// Which earlier decision let a flagged call run without asking a person at that moment.
///
/// Raw values are wire values: they appear as the provenance source on `tool.dispatched` events.
public enum ToolPriorDecisionSource: String, Sendable, Codable, Equatable, CaseIterable {
    /// A person approved this exact operation earlier in this run.
    case runBinding = "run-binding"
    /// A person approved this exact operation earlier in this conversation.
    case sessionApproval = "session-approval"
    /// A standing grant minted by a person's *allow always* on an automation's approval.
    case standingGrant = "standing-grant"
    /// An allow-always rule a person's answer wrote.
    case allowAlwaysRule = "allow-always-rule"
    /// The approval reviewer allowed this one call.
    case reviewer
    /// The approval timed out and the request's timeout behavior is *allow*.
    case timeoutBehavior = "timeout-behavior"

    /// Whether the decision covers a single call rather than every call it matches.
    var coversOneCall: Bool {
        switch self {
        case .runBinding, .sessionApproval, .reviewer, .timeoutBehavior: true
        case .standingGrant, .allowAlwaysRule: false
        }
    }
}

/// An approval-derived rule together with where it was written, for the provenance note.
public struct ToolScopedRule: Sendable, Equatable, Hashable {
    public let rule: ToolPolicyRule
    /// Display label of the rule's scope, such as "this conversation" or "your settings". `nil` when unknown.
    public let scopeLabel: String?

    public init(rule: ToolPolicyRule, scopeLabel: String?) {
        self.rule = rule
        self.scopeLabel = scopeLabel
    }
}

/// The facts a standing grant contributes to a provenance note.
public struct ToolStandingGrantCitation: Sendable, Equatable {
    public let grantID: String
    public let automationName: String
    public let mintedBy: String
    public let mintedAt: Date
    /// The use count including the use being cited.
    public let useNumber: Int

    public init(grantID: String, automationName: String, mintedBy: String, mintedAt: Date, useNumber: Int) {
        self.grantID = grantID
        self.automationName = automationName
        self.mintedBy = mintedBy
        self.mintedAt = mintedAt
        self.useNumber = useNumber
    }
}

/// The decisions a turn may consult for a flagged call, each kept apart so a match can say which one it was.
public struct ToolPriorDecisions: Sendable, Equatable {
    /// Bindings a person approved (allow once) in this run, whose one call hasn't run yet.
    public var runBindings: Set<ToolCallApprovalBinding>
    /// Bindings a person approved in this conversation ahead of the call, not yet used.
    public var sessionBindings: Set<ToolCallApprovalBinding>
    /// Allow-always rules from a person's answers, in session, user or host scope.
    public var allowAlwaysRules: [ToolScopedRule]
    /// Standing grants that cover this run's automation, already checked for state, generation and record.
    public var standingGrants: [ToolStandingGrantMatchCandidate]
    /// Single-use reviewer allows awaiting their dispatch, keyed by binding, with the reviewer's receipt.
    public var reviewerAllowances: [ToolCallApprovalBinding: String]
    /// Bindings whose approval timed out under a timeout behavior of *allow*.
    public var timeoutAllowances: Set<ToolCallApprovalBinding>

    public init(
        runBindings: Set<ToolCallApprovalBinding> = [],
        sessionBindings: Set<ToolCallApprovalBinding> = [],
        allowAlwaysRules: [ToolScopedRule] = [],
        standingGrants: [ToolStandingGrantMatchCandidate] = [],
        reviewerAllowances: [ToolCallApprovalBinding: String] = [:],
        timeoutAllowances: Set<ToolCallApprovalBinding> = []
    ) {
        self.runBindings = runBindings
        self.sessionBindings = sessionBindings
        self.allowAlwaysRules = allowAlwaysRules
        self.standingGrants = standingGrants
        self.reviewerAllowances = reviewerAllowances
        self.timeoutAllowances = timeoutAllowances
    }

    public static let none = ToolPriorDecisions()

    /// Adds `other`'s decisions to these, keeping these first where both name the same thing.
    public mutating func merge(_ other: ToolPriorDecisions) {
        runBindings.formUnion(other.runBindings)
        sessionBindings.formUnion(other.sessionBindings.subtracting(runBindings))
        for rule in other.allowAlwaysRules where !allowAlwaysRules.contains(where: { $0.rule == rule.rule }) {
            allowAlwaysRules.append(rule)
        }
        for grant in other.standingGrants where !standingGrants.contains(where: { $0.binding == grant.binding }) {
            standingGrants.append(grant)
        }
        reviewerAllowances.merge(other.reviewerAllowances) { mine, _ in mine }
        timeoutAllowances.formUnion(other.timeoutAllowances)
    }

    var isEmpty: Bool { self == .none }

    /// What one just-made allowance lets through: the call it was made for.
    static func allowing(_ binding: ToolCallApprovalBinding, by resolution: ToolApprovalResolution) -> ToolPriorDecisions {
        switch resolution.kind {
        case .classifier: ToolPriorDecisions(reviewerAllowances: [binding: resolution.receiptID ?? ""])
        case .timeoutDefault: ToolPriorDecisions(timeoutAllowances: [binding])
        case .manual, .runtimeAuto: ToolPriorDecisions(runBindings: [binding])
        }
    }
}

/// A standing grant offered to the matcher: the exact binding it covers and the citation a use would carry.
public struct ToolStandingGrantMatchCandidate: Sendable, Equatable {
    public let binding: ToolCallApprovalBinding
    public let citation: ToolStandingGrantCitation
    /// The most a call may be able to change for the grant to decide it.
    public let riskCeiling: RiskClass

    public init(binding: ToolCallApprovalBinding, citation: ToolStandingGrantCitation, riskCeiling: RiskClass = .execute) {
        self.binding = binding
        self.citation = citation
        self.riskCeiling = riskCeiling
    }
}

/// The decision that matched, as the check used it. Provenance is rendered from this value, never from a second read.
public struct ToolPriorDecisionMatch: Sendable, Equatable {
    public let source: ToolPriorDecisionSource
    public let rule: ToolScopedRule?
    public let grant: ToolStandingGrantCitation?
    public let receiptID: String?

    public init(
        source: ToolPriorDecisionSource,
        rule: ToolScopedRule? = nil,
        grant: ToolStandingGrantCitation? = nil,
        receiptID: String? = nil
    ) {
        self.source = source
        self.rule = rule
        self.grant = grant
        self.receiptID = receiptID
    }

    /// One sentence naming the decision that let the call through.
    public var provenanceNote: String {
        switch source {
        case .runBinding:
            return "Ran without asking: you approved this operation earlier in this run."
        case .sessionApproval:
            return "Ran without asking: you approved this operation earlier in this conversation."
        case .standingGrant:
            guard let grant else { return "Ran without asking: a standing grant covers this operation." }
            let day = Self.dayFormatter.string(from: grant.mintedAt)
            return "Ran without asking: standing grant \(grant.grantID) for \"\(grant.automationName)\", "
                + "approved by \(grant.mintedBy) on \(day) (use \(grant.useNumber))."
        case .allowAlwaysRule:
            guard let rule else { return "Ran without asking: an allow-always rule covers this operation." }
            let token = "rule `\(rule.rule.rawToken)`"
            guard let scope = rule.scopeLabel else { return "Ran without asking: \(token)." }
            return "Ran without asking: \(token) in \(scope)."
        case .reviewer:
            guard let receiptID else { return "Ran without asking: the approval reviewer cleared it." }
            return "Ran without asking: the approval reviewer cleared it (receipt \(receiptID))."
        case .timeoutBehavior:
            return "Ran without asking: the approval timed out and this request's timeout behavior is allow."
        }
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

/// Finds the prior decision that covers a flagged call, in the fixed order that makes the provenance deterministic:
/// this run's binding approval, the session approval, the standing grant, the allow-always rule, then the single-use
/// reviewer allow and the timeout behavior.
enum ToolPriorDecisionMatcher {
    struct Options: Sendable, Equatable {
        /// Whether a rule over a bare tool name can cover the call. Calls whose approval depends on the arguments
        /// (a schedule targeting another conversation, say) need an argument-level decision.
        var nameLevelRulesCover: Bool = true
        /// Policy runs the tool outside the sandbox, whatever the call's arguments say.
        var isElevated: Bool = false

        static let `default` = Options()
    }

    static func match(
        call: ToolCallRequest,
        entry: ToolRegistryEntry?,
        configuration: AgentRuntimeTurnConfiguration,
        groupIndex: ToolPolicyGroupIndex,
        nameIndex: ToolRegistryNameIndex = .builtIn,
        options: Options = .default
    ) -> ToolPriorDecisionMatch? {
        match(
            call: call,
            entry: entry,
            decisions: configuration.priorDecisions,
            legacyBindings: configuration.preApprovedCallBindings,
            legacyToolNames: configuration.preApprovedToolNames,
            legacyRules: configuration.preApprovedToolRules,
            groupIndex: groupIndex,
            nameIndex: nameIndex,
            options: options
        )
    }

    static func match(
        call: ToolCallRequest,
        entry: ToolRegistryEntry?,
        decisions: ToolPriorDecisions,
        legacyBindings: Set<ToolCallApprovalBinding> = [],
        legacyToolNames: Set<String> = [],
        legacyRules: [ToolPolicyRule] = [],
        groupIndex: ToolPolicyGroupIndex,
        nameIndex: ToolRegistryNameIndex = .builtIn,
        options: Options = .default
    ) -> ToolPriorDecisionMatch? {
        let binding = ToolCallApprovalBinding.from(call: call)
        if decisions.runBindings.contains(binding) {
            return ToolPriorDecisionMatch(source: .runBinding)
        }
        if decisions.sessionBindings.contains(binding) {
            return ToolPriorDecisionMatch(source: .sessionApproval)
        }
        let risk = ToolCallPlacement.risk(of: entry, isElevated: options.isElevated, arguments: call.arguments)
        if let grant = decisions.standingGrants.first(where: { $0.binding == binding && risk <= $0.riskCeiling }) {
            return ToolPriorDecisionMatch(source: .standingGrant, grant: grant.citation)
        }
        if let rule = decisions.allowAlwaysRules.first(where: {
            ruleCovers($0.rule, call: call, entry: entry, groupIndex: groupIndex, nameIndex: nameIndex, options: options)
        }) {
            return ToolPriorDecisionMatch(source: .allowAlwaysRule, rule: rule)
        }
        if let receipt = decisions.reviewerAllowances[binding] {
            return ToolPriorDecisionMatch(source: .reviewer, receiptID: receipt.isEmpty ? nil : receipt)
        }
        if decisions.timeoutAllowances.contains(binding) {
            return ToolPriorDecisionMatch(source: .timeoutBehavior)
        }
        // Configurations assembled without typed decisions (direct callers, older paths) still carry the unions.
        if legacyBindings.contains(binding) {
            return ToolPriorDecisionMatch(source: .runBinding)
        }
        if let rule = legacyRules.first(where: {
            ruleCovers($0, call: call, entry: entry, groupIndex: groupIndex, nameIndex: nameIndex, options: options)
        }) {
            return ToolPriorDecisionMatch(source: .allowAlwaysRule, rule: ToolScopedRule(rule: rule, scopeLabel: nil))
        }
        if options.nameLevelRulesCover, ToolNamePolicyNormalization.setContains(legacyToolNames, name: call.name) {
            let name = ToolNamePolicyNormalization.canonical(call.name)
            return ToolPriorDecisionMatch(
                source: .allowAlwaysRule,
                rule: ToolScopedRule(rule: .bareName(name), scopeLabel: nil)
            )
        }
        return nil
    }

    private static func ruleCovers(
        _ rule: ToolPolicyRule,
        call: ToolCallRequest,
        entry: ToolRegistryEntry?,
        groupIndex: ToolPolicyGroupIndex,
        nameIndex: ToolRegistryNameIndex,
        options: Options
    ) -> Bool {
        if !options.nameLevelRulesCover, rule.isNameLevelRule { return false }
        guard let entry else {
            guard rule.isNameLevelRule, let name = rule.canonicalToolName else { return false }
            return ToolNamePolicyNormalization.canonical(call.name) == name
        }
        return ToolPolicyCallMatcher.matches(
            rule: rule,
            entry: entry,
            arguments: call.arguments,
            groupIndex: groupIndex,
            nameIndex: nameIndex
        )
    }
}

/// Watches flagged calls that run under a prior decision, so the decision reaches the audit event and activity line.
typealias ToolProvenanceObserver = @Sendable (ToolCallRequest, ToolPriorDecisionMatch) async -> Void

/// How a dispatch labels a flagged call that runs.
struct ToolDispatchProvenance: Sendable {
    /// Whether the call carries the match's note. A call a person decided just now carries none: the person's
    /// answer is the authorization, not an earlier decision.
    var labels: Bool
    /// The decision was made for this very call, which has already claimed it.
    var isForThisCall = false
    var observer: ToolProvenanceObserver?

    static let fromMatch = ToolDispatchProvenance(labels: true)
    static let personDecidedNow = ToolDispatchProvenance(labels: false, isForThisCall: true)

    static func fromMatch(observer: ToolProvenanceObserver?) -> Self {
        ToolDispatchProvenance(labels: true, observer: observer)
    }

    static func decidedNow(observer: ToolProvenanceObserver?) -> Self {
        ToolDispatchProvenance(labels: true, isForThisCall: true, observer: observer)
    }

    /// Whether `call` may run under `match`: an earlier allowance that covers one call must still be unused.
    func admits(_ call: ToolCallRequest, under match: ToolPriorDecisionMatch?, claim: ToolAllowanceClaiming?) async -> Bool {
        guard let match, let claim, !isForThisCall, match.source.coversOneCall else { return true }
        return await claim(ToolCallApprovalBinding.from(call: call))
    }
}

/// The decision that cleared the call now being dispatched. The orchestrator's own gate checks the call again after a
/// one-call allowance is used up, and reads it here.
enum ToolCallClearance {
    @TaskLocal private static var cleared: ToolCallApprovalBinding?

    static func clearing<T: Sendable>(
        _ call: ToolCallRequest,
        when isCleared: Bool,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async rethrows -> T {
        try await $cleared.withValue(
            isCleared ? ToolCallApprovalBinding.from(call: call) : nil, operation: body, isolation: isolation
        )
    }

    /// Whether `call` was cleared for this dispatch, or is a parked call running again after it was.
    static func covers(_ call: ToolCallRequest) -> Bool {
        if let id = call.id, ToolParkWake.current?.toolCallID == id { return true }
        return cleared == ToolCallApprovalBinding.from(call: call)
    }
}

/// Uses up an allowance that covers one call. `false` when an identical call already used it.
typealias ToolAllowanceClaiming = @Sendable (ToolCallApprovalBinding) async -> Bool

extension Message {
    /// This tool message with the provenance note appended as its own sentence, or unchanged without a match.
    func appendingProvenance(_ match: ToolPriorDecisionMatch?) -> Message {
        guard let match else { return self }
        var copy = self
        copy.content = content.isEmpty ? match.provenanceNote : content + "\n\n" + match.provenanceNote
        return copy
    }
}

extension ApprovalDecisionDetail {
    /// The typed reason a `tool.dispatched` event carries for a call that ran under `match`.
    init(match: ToolPriorDecisionMatch) {
        self.init(
            provenanceSource: match.source.rawValue,
            provenanceNote: match.provenanceNote,
            ruleToken: match.rule?.rule.rawToken,
            ruleScope: match.rule?.scopeLabel,
            grantID: match.grant?.grantID,
            receiptID: match.receiptID,
            useCount: match.grant?.useNumber
        )
    }
}

extension AgentRuntimeLifecycleEmitter {
    /// Publishes `tool.dispatched` with the provenance of each flagged call that runs under a prior decision.
    func toolDispatchedObserver(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int?,
        modelID: UUID?,
        parentToolCallID: String? = nil
    ) -> ToolProvenanceObserver {
        { call, match in
            await emit(
                .approvalDecision(ApprovalDecisionEventInfo(
                    name: .toolDispatched,
                    iteration: iteration,
                    modelID: modelID,
                    toolName: ToolNamePolicyNormalization.canonical(call.name),
                    toolCallID: call.id,
                    parentToolCallID: parentToolCallID,
                    detail: ApprovalDecisionDetail(match: match)
                )),
                conversationID: conversationID,
                runID: runID
            )
        }
    }
}
