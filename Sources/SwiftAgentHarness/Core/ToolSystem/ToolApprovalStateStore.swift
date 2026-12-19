import EasyJSON
import Foundation

enum ToolApprovalResolutionStatus: String, Sendable, Codable {
    case approved
    case denied
    case pending
}

enum ToolApprovalResolutionKind: String, Sendable, Codable {
    case manual
    case timeoutDefault
    case runtimeAuto
    /// Allow-once from classifier-assisted gating (the `gatekeeper` decide role).
    case classifier
}

struct ToolApprovalResolution: Sendable, Codable, Equatable {
    let status: ToolApprovalResolutionStatus
    let decidedAt: Date
    let source: String
    let reason: String?
    let kind: ToolApprovalResolutionKind
    let decision: ApprovalDecision?
    /// The person who answered, when the surface authenticated them.
    let decidedBy: ApprovalDeciderIdentity?
    /// Whose message replaced the wait, when one did.
    let supersededBy: ParkWaker?

    init(
        status: ToolApprovalResolutionStatus,
        decidedAt: Date,
        source: String,
        reason: String?,
        kind: ToolApprovalResolutionKind,
        decision: ApprovalDecision? = nil,
        decidedBy: ApprovalDeciderIdentity? = nil,
        supersededBy: ParkWaker? = nil
    ) {
        self.status = status
        self.decidedAt = decidedAt
        self.source = source
        self.reason = reason
        self.kind = kind
        self.decision = decision
        self.decidedBy = decidedBy
        self.supersededBy = supersededBy
    }
}

/// Who settled an approval: every decision records it, so a person's consent is never inferred from an automated one.
enum ToolApprovalDecider: Sendable, Equatable {
    /// A person answered the card or `/approve`; the identity when the surface gave one.
    case person(ApprovalDeciderIdentity?)
    case reviewer(receiptID: String?)
    /// The request's declared timeout behavior.
    case timeout
    /// The harness settled it (a superseded, cancelled or expired wait, or a runtime auto-resolution).
    case harness(source: String)
}

extension ToolApprovalResolution {
    /// Whether a person made this decision. Reviewer allows, timeouts and harness-side settlements are not a
    /// person's decision and never count as one.
    var isPersonDecision: Bool {
        kind == .manual && !ApprovalParkSource.harnessDecided.contains(source)
    }

    /// Source of a person's *allow once* over a reviewer denial.
    static let reviewerOverruleSource = "reviewer-overrule"

    /// Covers exactly one call: every allow but *allow always*, whoever gave it.
    var isSingleUse: Bool {
        status == .approved && decision != .allowAlways
    }

    var decider: ToolApprovalDecider {
        switch kind {
        case .manual where isPersonDecision: .person(decidedBy)
        case .manual, .runtimeAuto: .harness(source: source)
        case .classifier: .reviewer(receiptID: receiptID)
        case .timeoutDefault: .timeout
        }
    }

    /// The reviewer's receipt for a reviewer allow, read from the reason the harness wrote.
    var receiptID: String? {
        guard kind == .classifier, let reason else { return nil }
        guard let range = reason.range(of: "receipt=") else { return nil }
        let tail = reason[range.upperBound...]
        let id = tail.prefix { !$0.isWhitespace }
        return id.isEmpty ? nil : String(id).lowercased()
    }
}

/// What became of an attempt to use an allowance that covers one call.
enum ToolAllowanceClaim: Sendable, Equatable {
    case claimed
    /// An identical call used it first.
    case spent
    /// No such allowance is recorded here.
    case unknown
}

struct ToolApprovalContractSpec: Sendable, Codable, Equatable {
    let title: String
    let description: String
    let severity: String
    /// `nil` disables the approval timeout (wait indefinitely for a response).
    let timeoutMs: Int?
    let timeoutBehavior: ToolPolicyConfiguration.ApprovalTimeoutBehavior
    var presentation: ApprovalPresentation?
    var approvalID: String?
    var placement: ToolCallPlacement?

    init(
        title: String,
        description: String,
        severity: String,
        timeoutMs: Int?,
        timeoutBehavior: ToolPolicyConfiguration.ApprovalTimeoutBehavior,
        presentation: ApprovalPresentation? = nil
    ) {
        self.title = title
        self.description = description
        self.severity = severity
        self.timeoutMs = timeoutMs
        self.timeoutBehavior = timeoutBehavior
        self.presentation = presentation
    }

    /// Says on the card where the call runs.
    mutating func place(_ placed: PlacedToolCall) {
        approvalID = placed.approvalID
        placement = placed.placement
        presentation = (presentation ?? .standard(title: title))
            .appendingContext([placed.placement.cardLine] + (placed.brief.map { ["What is sent: \($0)"] } ?? []))
    }

    /// Adds what the card should say beyond the ordinary prompt, and drops *allow always* where it isn't offered.
    mutating func addToCard(context: [String], offersAllowAlways: Bool) {
        if !context.isEmpty {
            presentation = (presentation ?? .standard(title: title)).appendingContext(context)
        }
        if !offersAllowAlways {
            presentation = (presentation ?? .standard(title: title)).removingDecision(.allowAlways)
        }
    }
}

/// A call about to be asked about, once it is settled where it runs.
struct PlacedToolCall: Sendable, Equatable {
    var approvalID: String
    var placement: ToolCallPlacement
    /// The conversation the call runs in, which a sub-agent's card isn't shown in.
    var conversationID: UUID
    /// What a delegate call hands to the agent.
    var brief: String?

    static let maxBriefCharacters = 4_000

    static func brief(_ call: ToolCallRequest) -> String {
        let text = SubAgentSpawnService.delegateInstructions(from: call.arguments)
        guard text.count > maxBriefCharacters else { return text }
        return "\(text.prefix(maxBriefCharacters))… (\(text.count - maxBriefCharacters) more characters)"
    }
}

struct ToolApprovalTimedOutResolution: Sendable, Equatable {
    let conversationID: UUID
    let runID: UUID?
    let toolName: String
    let binding: ToolCallApprovalBinding
    let route: ToolApprovalRoute
    let status: ToolApprovalResolutionStatus
    let source: String
    let reason: String
    let spec: ToolApprovalContractSpec
    let resolvedAt: Date
}

/// What an approval raised by an automation's run remembers about it.
struct PendingApprovalAutomation: Sendable, Equatable {
    var reference: AutomationReference
    /// The tool carries the human-only tag, which the call's arguments alone don't show.
    var isHumanOnly: Bool
}

private struct ToolApprovalStateKey: Hashable, Sendable {
    let conversationID: UUID
    let runID: UUID?
    let binding: ToolCallApprovalBinding
    let route: ToolApprovalRoute

    var toolName: String { binding.toolName }

    /// A stable string id for the shared `ApprovalCoordinator` lifecycle engine.
    var coordinatorID: String {
        "tool|\(conversationID.uuidString)|\(runID?.uuidString ?? "-")|\(binding.toolName)|\(binding.argumentsFingerprint)|\(route.rawValue)"
    }
}

/// What an approval's id says about the call it asks about.
struct ToolApprovalTarget: Sendable, Equatable {
    let approvalID: String
    let conversationID: UUID
    let runID: UUID?
    let toolName: String
    let route: ToolApprovalRoute

    /// `nil` for the id of another kind of approval.
    init?(approvalID: String) {
        let parts = approvalID.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 6, parts[0] == "tool", let conversationID = UUID(uuidString: parts[1]),
              let route = ToolApprovalRoute(rawValue: parts[5]) else { return nil }
        self.approvalID = approvalID
        self.conversationID = conversationID
        runID = UUID(uuidString: parts[2])
        toolName = parts[3]
        self.route = route
    }
}

enum ToolApprovalWaitError: Error, Sendable {
    case pendingRequestNotFound
}

/// Tool-path façade over the core-owned `ApprovalCoordinator`. The coordinator owns
/// pending registration, dedupe, expiry/timeout, waiter resume, and cancellation;
/// this store keeps the tuple-indexed resolution map the runtime queries
/// (conversation-wide fallback, approved call bindings) and the per-key contract
/// specs needed to report timeouts.
actor ToolApprovalStateStore {
    private let coordinator: ApprovalCoordinator
    private var resolutions: [ToolApprovalStateKey: ToolApprovalResolution] = [:]
    private var specs: [ToolApprovalStateKey: ToolApprovalContractSpec] = [:]
    private var keyByID: [String: ToolApprovalStateKey] = [:]
    /// Optional tool-call id recorded when the pending approval was registered from a live call.
    private var toolCallIDs: [ToolApprovalStateKey: String] = [:]
    /// The pending call's arguments, so a decision made without them (an API answer by tool name) can still see the
    /// exact operation.
    private var pendingArguments: [ToolApprovalStateKey: JSON] = [:]
    /// The automation whose run asked, kept so an answer that arrives after the run ended still knows it.
    private var pendingAutomations: [ToolApprovalStateKey: PendingApprovalAutomation] = [:]
    private var placements: [ToolApprovalStateKey: PlacedToolCall] = [:]
    /// Asks with an answer being recorded, so a second one doesn't change it halfway.
    private var answering: Set<ToolApprovalStateKey> = []
    /// Allowances whose one call has started. They stay recorded, so a second device's late answer is still told that
    /// the first one stands.
    private var spent: Set<ToolApprovalStateKey> = []
    /// Counts how often each operation was asked about, so a waiter on an earlier ask never answers a later one.
    private var askNumbers: [ToolApprovalStateKey: Int] = [:]
    /// Told when an ask is over, however it ended.
    nonisolated let onSettled = LateBound<@Sendable (_ approvalID: String) async -> Void>()

    init(coordinator: ApprovalCoordinator = ApprovalCoordinator()) {
        self.coordinator = coordinator
    }

    // MARK: - Where a call runs

    func place(
        _ placement: ToolCallPlacement, callIn callConversationID: UUID, brief: String? = nil,
        conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding, route: ToolApprovalRoute
    ) async -> PlacedToolCall {
        let key = ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)
        if let earlier = placements[key]?.placement, earlier.deviceId != placement.deviceId || earlier.isForAnotherAgent(than: placement) {
            // The answer was for another machine, or for an agent that has moved since.
            await forgetResolution(conversationID: conversationID, runID: runID, binding: binding, route: route)
        }
        let placed = PlacedToolCall(
            approvalID: key.coordinatorID, placement: placement, conversationID: callConversationID, brief: brief
        )
        placements[key] = placed
        return placed
    }

    /// Without a run, the latest call of this kind in the conversation.
    func placement(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding, route: ToolApprovalRoute) -> ToolCallPlacement? {
        let key = ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)
        return (placements[key] ?? placements.first { $0.key.conversationID == conversationID && $0.key.binding == binding }?.value)?.placement
    }

    /// What was approved for one machine says nothing about another: after a conversation moves to a workspace on a
    /// different machine, its file and shell tools are asked about again.
    func dropApprovals(forCallsIn callConversationID: UUID, notOn deviceID: String?) async {
        for (key, placed) in placements where placed.conversationID == callConversationID
            && placed.placement.deviceId != deviceID && WorkspaceFilesystemToolProvider.toolNames.contains(key.toolName) {
            await forgetResolution(conversationID: key.conversationID, runID: key.runID, binding: key.binding, route: key.route)
        }
    }

    // MARK: - Answers

    /// Claims an ask for one answer. The first wins; a later one is told so and changes nothing.
    func beginAnswer(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding, route: ToolApprovalRoute) async throws {
        let key = ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)
        // Never asked about: a decision made ahead of the call, which may still change.
        guard specs[key] != nil else { return }
        guard answering.insert(key).inserted else { throw ToolApprovalResolutionError.closed(toolName: key.toolName) }
        var ended = resolutions[key].flatMap { $0.status == .pending ? nil : $0 }
        if ended == nil, let outcome = await coordinator.resolution(id: key.coordinatorID) { ended = persist(outcome: outcome, for: key) }
        guard let ended else { return }
        answering.remove(key)
        throw ended.isPersonDecision
            ? ToolApprovalResolutionError.alreadyAnswered(ended.status) : ToolApprovalResolutionError.closed(toolName: key.toolName)
    }

    func endAnswer(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding, route: ToolApprovalRoute) {
        answering.remove(ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route))
    }

    func isPending(approvalID: String) -> Bool {
        keyByID[approvalID].flatMap { resolutions[$0] }?.status == .pending
    }

    private func settled(_ key: ToolApprovalStateKey) {
        guard let onSettled = onSettled.value else { return }
        let id = key.coordinatorID
        Task { await onSettled(id) }
    }

    func setResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user,
        status: ToolApprovalResolutionStatus,
        source: String,
        reason: String? = nil,
        kind: ToolApprovalResolutionKind = .manual,
        decision: ApprovalDecision? = nil,
        decidedBy: ApprovalDeciderIdentity? = nil,
        supersededBy: ParkWaker? = nil,
        decidedAt: Date = Date()
    ) async {
        let key = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
        let resolvedDecision: ApprovalDecision? = switch status {
        case .approved:
            decision ?? .allowOnce
        case .denied, .pending:
            decision
        }
        let resolution = ToolApprovalResolution(
            status: status,
            decidedAt: decidedAt,
            source: source,
            reason: reason,
            kind: kind,
            decision: resolvedDecision,
            decidedBy: decidedBy,
            supersededBy: supersededBy
        )
        resolutions[key] = resolution
        spent.remove(key)
        guard status != .pending else { return }
        settled(key)
        _ = await coordinator.resolve(
            id: key.coordinatorID,
            decision: status == .approved ? (resolvedDecision ?? .allowOnce) : .deny,
            source: source,
            reason: reason,
            kind: kind.rawValue,
            decidedAt: decidedAt
        )
    }

    func waitForResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) async throws -> ToolApprovalResolution {
        let key = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
        if let existing = resolution(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        ), existing.status != .pending {
            return existing
        }
        let ask = askNumbers[key]
        let cancellation = ApprovalCoordinator.CancellationOutcome(
            source: "runtime.cancelled",
            reason: "denied-cancelled",
            kind: ToolApprovalResolutionKind.runtimeAuto.rawValue
        )
        return try await withTaskCancellationHandler {
            do {
                let outcome = try await coordinator.waitForResolution(
                    id: key.coordinatorID,
                    cancellation: cancellation
                )
                return persist(outcome: outcome, for: key, ask: ask)
            } catch is CancellationError {
                return cancelResolution(for: key)
            } catch ApprovalCoordinator.WaitError.pendingRequestNotFound {
                throw ToolApprovalWaitError.pendingRequestNotFound
            }
        } onCancel: {
            Task { await self.markCancelled(key: key) }
        }
    }

    func resolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) -> ToolApprovalResolution? {
        let scoped = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
        if let exact = resolutions[scoped], !spent.contains(scoped) {
            return exact
        }
        let conversationWide = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: nil,
            binding: binding,
            route: route
        )
        return spent.contains(conversationWide) ? nil : resolutions[conversationWide]
    }

    /// Takes an allowance for the one call it covers. Atomic, so of two identical calls that waited on one card, one
    /// runs and the other is asked about.
    func claimAllowance(conversationID: UUID, runID: UUID?, binding: ToolCallApprovalBinding) -> ToolAllowanceClaim {
        var claim = ToolAllowanceClaim.unknown
        for (key, value) in resolutions
        where key.conversationID == conversationID && key.binding == binding && (key.runID == runID || key.runID == nil) {
            if value.isSingleUse, spent.insert(key).inserted { return .claimed }
            if value.isSingleUse || value.status == .pending { claim = .spent }
        }
        return claim
    }

    /// Forgets a decided approval, so an identical call later in the run is asked about again.
    func forgetResolution(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) async {
        let key = ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)
        guard let existing = resolutions[key], existing.status != .pending else { return }
        pendingAutomations[key] = nil
        placements[key] = nil
        await clearAsk(key)
    }

    private func clearAsk(_ key: ToolApprovalStateKey) async {
        resolutions[key] = nil
        specs[key] = nil
        keyByID[key.coordinatorID] = nil
        toolCallIDs[key] = nil
        pendingArguments[key] = nil
        spent.remove(key)
        await coordinator.forget(id: key.coordinatorID)
    }

    func pendingBindings(
        conversationID: UUID,
        runID: UUID?,
        toolName: String,
        route: ToolApprovalRoute? = nil
    ) -> [ToolCallApprovalBinding] {
        let canonicalToolName = ToolNamePolicyNormalization.canonical(toolName)
        return resolutions.compactMap { key, value -> ToolCallApprovalBinding? in
            guard key.conversationID == conversationID,
                  key.runID == runID || key.runID == nil,
                  key.binding.toolName == canonicalToolName,
                  route == nil || key.route == route,
                  value.status == .pending
            else { return nil }
            return key.binding
        }
    }

    /// Whether any approval for `runID` is still waiting on a person.
    func hasPendingApproval(runID: UUID) -> Bool {
        resolutions.contains { key, value in key.runID == runID && value.status == .pending }
    }

    func resolveBindingForAPI(
        conversationID: UUID,
        runID: UUID?,
        toolName: String,
        route: ToolApprovalRoute,
        arguments: JSON?,
        approvalID: String? = nil
    ) throws -> ToolCallApprovalBinding {
        if let approvalID {
            guard let key = keyByID[approvalID], key.conversationID == conversationID, key.runID == runID, key.route == route,
                  key.toolName == ToolNamePolicyNormalization.canonical(toolName)
            else { throw ToolApprovalResolutionError.pendingApprovalNotFound(toolName: toolName) }
            return key.binding
        }
        if let arguments {
            return ToolCallApprovalBinding.from(toolName: toolName, arguments: arguments)
        }
        let pending = pendingBindings(
            conversationID: conversationID,
            runID: runID,
            toolName: toolName,
            route: route
        )
        switch pending.count {
        case 0:
            // Perhaps it was pending until another device answered.
            let canonical = ToolNamePolicyNormalization.canonical(toolName)
            let answered = specs.keys.filter {
                $0.conversationID == conversationID && $0.runID == runID && $0.route == route && $0.toolName == canonical
            }
            if answered.count == 1 { return answered[0].binding }
            throw ToolApprovalResolutionError.pendingApprovalNotFound(toolName: toolName)
        case 1:
            return pending[0]
        default:
            throw ToolApprovalResolutionError.ambiguousPendingApproval(
                toolName: toolName,
                pendingCount: pending.count
            )
        }
    }

    @discardableResult
    func registerPendingApproval(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user,
        requestedAt: Date = Date(),
        spec: ToolApprovalContractSpec,
        toolCallId: String? = nil,
        arguments: JSON? = nil
    ) async -> Bool {
        let key = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
        if let existing = resolutions[key], existing.status != .pending {
            guard spent.contains(key) else { return false }
            await clearAsk(key)
        }
        let registered = await coordinator.register(
            id: key.coordinatorID,
            presentation: spec.presentation,
            requestedAt: requestedAt,
            timeoutMs: spec.timeoutMs,
            timeoutResolution: spec.timeoutBehavior.timeoutResolution,
            timeoutSource: "runtime.approvalTimeout",
            timeoutReason: "approval_timeout_\(spec.timeoutBehavior.rawValue)",
            timeoutKind: ToolApprovalResolutionKind.timeoutDefault.rawValue
        )
        guard registered else { return false }
        askNumbers[key, default: 0] += 1
        specs[key] = spec
        keyByID[key.coordinatorID] = key
        if let toolCallId, !toolCallId.isEmpty {
            toolCallIDs[key] = toolCallId
        }
        if let arguments {
            pendingArguments[key] = arguments
        }
        resolutions[key] = ToolApprovalResolution(
            status: .pending,
            decidedAt: requestedAt,
            source: "runtime.approvalPending",
            reason: "awaiting_approval",
            kind: .runtimeAuto,
            decision: nil
        )
        return true
    }

    func noteAutomation(
        _ automation: PendingApprovalAutomation,
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) {
        pendingAutomations[
            ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)
        ] = automation
    }

    func recordedAutomation(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) -> PendingApprovalAutomation? {
        pendingAutomations[
            ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)
        ]
    }

    /// The id the coordinator knows an approval by; a standing grant records it as the approval that was answered.
    nonisolated func approvalID(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute
    ) -> String {
        ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route).coordinatorID
    }

    func recordedArguments(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) -> JSON? {
        pendingArguments[ToolApprovalStateKey(conversationID: conversationID, runID: runID, binding: binding, route: route)]
            ?? pendingArguments[ToolApprovalStateKey(conversationID: conversationID, runID: nil, binding: binding, route: route)]
    }

    func recordedToolCallId(
        conversationID: UUID,
        runID: UUID?,
        binding: ToolCallApprovalBinding,
        route: ToolApprovalRoute = .user
    ) -> String? {
        let scoped = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: runID,
            binding: binding,
            route: route
        )
        if let id = toolCallIDs[scoped] {
            return id
        }
        let conversationWide = ToolApprovalStateKey(
            conversationID: conversationID,
            runID: nil,
            binding: binding,
            route: route
        )
        return toolCallIDs[conversationWide]
    }

    func consumeTimedOutApprovals(
        conversationID: UUID,
        runID: UUID?,
        now: Date = Date()
    ) async -> [ToolApprovalTimedOutResolution] {
        let matchingIDs = Set(
            keyByID.compactMap { id, key -> String? in
                guard key.conversationID == conversationID, key.runID == runID else { return nil }
                return id
            }
        )
        let expired = await coordinator.consumeExpired(matchingIDs: matchingIDs, now: now)
        var out: [ToolApprovalTimedOutResolution] = []
        for entry in expired {
            guard let key = keyByID[entry.id], let spec = specs[key] else { continue }
            let status = ToolApprovalResolutionStatus(decision: entry.outcome.decision)
            let reason = entry.outcome.reason ?? "approval_timeout_\(spec.timeoutBehavior.rawValue)"
            resolutions[key] = ToolApprovalResolution(
                status: status,
                decidedAt: entry.outcome.decidedAt,
                source: entry.outcome.source,
                reason: reason,
                kind: .timeoutDefault,
                decision: entry.outcome.decision
            )
            out.append(
                ToolApprovalTimedOutResolution(
                    conversationID: key.conversationID,
                    runID: key.runID,
                    toolName: key.toolName,
                    binding: key.binding,
                    route: key.route,
                    status: status,
                    source: entry.outcome.source,
                    reason: reason,
                    spec: spec,
                    resolvedAt: entry.outcome.decidedAt
                )
            )
        }
        return out
    }

    func approvedCallBindings(
        conversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute? = nil
    ) -> Set<ToolCallApprovalBinding> {
        Set(
            resolutions.compactMap { key, value -> ToolCallApprovalBinding? in
                guard key.conversationID == conversationID,
                      route == nil || key.route == route,
                      value.isSingleUse,
                      value.kind != .classifier,
                      value.source != ToolApprovalResolution.reviewerOverruleSource,
                      !spent.contains(key)
                else { return nil }
                if let runID, let keyRunID = key.runID, keyRunID != runID {
                    return nil
                }
                return key.binding
            }
        )
    }

    /// This conversation's approvals, split by who decided and when, for the prior-decision match.
    ///
    /// A person's allow-once in this run is a run binding; one recorded conversation-wide is a session approval.
    /// Reviewer allows and timeout allows are kept apart, so the match never names them as a person's decision.
    func priorDecisions(
        conversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute? = nil
    ) -> ToolPriorDecisions {
        var decisions = ToolPriorDecisions()
        for (key, value) in resolutions {
            guard key.conversationID == conversationID,
                  route == nil || key.route == route,
                  value.status == .approved,
                  value.source != ToolApprovalResolution.reviewerOverruleSource,
                  !spent.contains(key)
            else { continue }
            if let runID, let keyRunID = key.runID, keyRunID != runID { continue }
            switch value.kind {
            case .classifier:
                decisions.reviewerAllowances[key.binding] = value.receiptID ?? ""
            case .timeoutDefault:
                decisions.timeoutAllowances.insert(key.binding)
            case .manual, .runtimeAuto:
                if value.decision == .allowAlways {
                    guard key.runID == nil || key.runID == runID else { continue }
                    let rule = ToolScopedRule(rule: .bareName(key.toolName), scopeLabel: "this conversation")
                    if !decisions.allowAlwaysRules.contains(rule) { decisions.allowAlwaysRules.append(rule) }
                } else if key.runID == nil {
                    decisions.sessionBindings.insert(key.binding)
                } else {
                    decisions.runBindings.insert(key.binding)
                }
            }
        }
        decisions.allowAlwaysRules.sort { $0.rule.rawToken < $1.rule.rawToken }
        return decisions
    }

    func approvedToolNames(
        conversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute? = nil
    ) -> Set<String> {
        let exact = resolutions.compactMap { key, value -> String? in
            guard key.conversationID == conversationID,
                  key.runID == runID,
                  (route == nil || key.route == route),
                  value.status == .approved,
                  value.decision == .allowAlways
            else { return nil }
            return key.toolName
        }
        let fallback = resolutions.compactMap { key, value -> String? in
            guard key.conversationID == conversationID,
                  key.runID == nil,
                  (route == nil || key.route == route),
                  value.status == .approved,
                  value.decision == .allowAlways
            else { return nil }
            return key.toolName
        }
        return Set(exact + fallback)
    }

    private func persist(outcome: ApprovalOutcome, for key: ToolApprovalStateKey, ask: Int? = nil) -> ToolApprovalResolution {
        let isThisAsk = ask == nil || ask == askNumbers[key]
        // An answer recorded here says more than its outcome: who gave it.
        if isThisAsk, let recorded = resolutions[key], recorded.status != .pending { return recorded }
        let resolution = ToolApprovalResolution(
            status: ToolApprovalResolutionStatus(decision: outcome.decision),
            decidedAt: outcome.decidedAt,
            source: outcome.source,
            reason: outcome.reason,
            kind: ToolApprovalResolutionKind(rawValue: outcome.kind ?? "") ?? .manual,
            decision: outcome.decision
        )
        guard isThisAsk else { return resolution }
        resolutions[key] = resolution
        settled(key)
        return resolution
    }

    private func cancelResolution(for key: ToolApprovalStateKey) -> ToolApprovalResolution {
        markCancelled(key: key)
        return resolutions[key] ?? ToolApprovalResolution(
            status: .denied,
            decidedAt: Date(),
            source: "runtime.cancelled",
            reason: "denied-cancelled",
            kind: .runtimeAuto,
            decision: .cancelled
        )
    }

    private func markCancelled(key: ToolApprovalStateKey) {
        settled(key)
        let resolution = ToolApprovalResolution(
            status: .denied,
            decidedAt: Date(),
            source: "runtime.cancelled",
            reason: "denied-cancelled",
            kind: .runtimeAuto,
            decision: .cancelled
        )
        resolutions[key] = resolution
        Task { [coordinator] in
            await coordinator.resolve(
                id: key.coordinatorID,
                decision: .cancelled,
                source: "runtime.cancelled",
                reason: "denied-cancelled",
                kind: ToolApprovalResolutionKind.runtimeAuto.rawValue
            )
        }
    }
}

extension ToolPolicyConfiguration.ApprovalTimeoutBehavior {
    var timeoutResolution: ApprovalTimeoutResolution {
        switch self {
        case .autoDeny: return .deny
        case .autoApprove: return .allow
        }
    }
}
