import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator

/// How a call's approval wait ended.
enum ToolApprovalWait: Sendable {
    /// The call was let through before anyone was asked, and no decision is on record for it.
    case autoApproved
    /// A decision, made during this wait or before it.
    case decided(ToolApprovalResolution)
    /// The run stops on approval requests instead of waiting.
    case stopRequested
    /// The wait ended without a decision the call may act on; `content` is the call's result.
    case ended(content: String)
    /// The wait was given up before anyone decided. The call never ran; `metadata` says why.
    case abandoned(content: String, metadata: TranscriptEntryMetadata)
}

/// Where one approval wait happens and what it shows.
struct ToolApprovalWaitRequest: Sendable {
    /// The call being approved: its tool and arguments bind the decision.
    var call: ToolCallRequest
    /// The tool's registry entry, which says where it runs.
    var entry: ToolRegistryEntry?
    /// For a call a tool makes: the tool's own call, which the run parks on while this one waits. Recovery runs the
    /// tool again, and this call finds the decision already made.
    var outerCallID: String? = nil
    var conversationID: UUID
    var runID: UUID?
    var route: ToolApprovalRoute
    var isElevated: Bool
    /// The tool carries the human-only tag: the reviewer never decides it.
    var isHumanOnly: Bool = false
    var transcript: [Message]
    /// `false` when no person can answer an approval for this run; reviewer escalations then deny.
    var canAskPerson: Bool = true
    var iteration: Int
    var modelID: UUID
    var runtimePolicy: ModeProfileRuntimeSlice
    var lifecycleEmitter: AgentRuntimeLifecycleEmitter
    /// Set for a program's nested call, which doesn't park the run itself: told when the call starts to wait, and its
    /// program parks once nothing else in it can run.
    var onWaiting: (@Sendable (ToolPark) async -> Void)?
}

/// The turn a nested call belongs to.
struct NestedCallTurn: Sendable {
    var iteration: Int
    var modelID: UUID
    var runtimePolicy: ModeProfileRuntimeSlice
    var lifecycleEmitter: AgentRuntimeLifecycleEmitter
}

/// What the runtime does for the calls made inside a model's call. Without one, a nested call that needs approval
/// fails, no events are published for it, and a program can't park.
struct NestedCallHandlers: Sendable {
    var approval: NestedToolApproval?
    var observer: NestedToolCallObserver?
    var programs: ProgramParkHost?
}

/// Decides a nested call that needs approval, after waiting for it the way a model call does.
typealias NestedToolApproval = @Sendable (ToolCallRequest, ToolCallParent) async -> NestedToolCallOutcome

extension AgentRuntimeSessionService {
    /// Asks for and waits on a call's approval. An allowance that covers one call is this call's once returned: when an
    /// identical call waiting on the same card took it first, this one is asked about again.
    func awaitToolApproval(_ request: ToolApprovalWaitRequest) async -> (wait: ToolApprovalWait, approvalConversationID: UUID) {
        while true {
            let (wait, approvalConversationID) = await settleToolApproval(request)
            guard case .decided(let resolution) = wait, resolution.isSingleUse else { return (wait, approvalConversationID) }
            if await toolApproval.claimAllowance(
                conversationID: approvalConversationID, runID: request.runID, binding: ToolCallApprovalBinding.from(call: request.call)
            ) { return (wait, approvalConversationID) }
        }
    }

    /// A decision already made first, then the approval reviewer, then a published prompt with the run parked until
    /// someone decides, the park's deadline passes or the wait is cancelled.
    private func settleToolApproval(
        _ request: ToolApprovalWaitRequest
    ) async -> (wait: ToolApprovalWait, approvalConversationID: UUID) {
        let call = request.call
        let toolName = call.name
        let approvalConversationID = await toolApproval.approvalConversationID(for: request.conversationID, toolName: toolName)
        let binding = ToolCallApprovalBinding.from(call: call)
        let placed = await toolApproval.placeCall(
            call, entry: request.entry, isElevated: request.isElevated, known: nil,
            conversationID: request.conversationID, approvalConversationID: approvalConversationID,
            runID: request.runID, route: request.route
        )
        // A run woken from its approval park finds the decision already made: no second prompt, and the reviewer never
        // overrides a person's answer.
        if let decided = await toolApproval.toolApprovalResolution(
            conversationID: approvalConversationID,
            runID: request.runID,
            binding: binding,
            route: request.route
        ), decided.status != .pending {
            return (.decided(decided), approvalConversationID)
        }
        let automation = await toolApproval.automationApprovalContext(
            conversationID: approvalConversationID,
            runID: request.runID,
            call: call,
            route: request.route,
            isHumanOnly: request.isHumanOnly || placed.placement.risk == .elevated
        )
        let canAskPerson = request.canAskPerson && (automation?.canAskPerson ?? true)
        // Rules already resolved this call to *ask* (deny rules and the killswitch won earlier) and no prior decision
        // covers it, so the reviewer can only allow it once, deny it back to the agent, or leave it with a person.
        var reviewerContext: [String] = []
        switch await toolApproval.reviewFlaggedCall(
            conversationID: approvalConversationID,
            runID: request.runID,
            call: call,
            route: request.route,
            isElevated: request.isElevated,
            risk: placed.placement.risk,
            isHumanOnly: request.isHumanOnly,
            transcript: request.transcript,
            canAskPerson: canAskPerson,
            iteration: request.iteration,
            modelID: request.modelID,
            lifecycleEmitter: request.lifecycleEmitter
        ) {
        case .allow?:
            let allowance = await toolApproval.toolApprovalResolution(
                conversationID: approvalConversationID, runID: request.runID, binding: binding, route: request.route
            )
            return (allowance.map(ToolApprovalWait.decided) ?? .autoApproved, approvalConversationID)
        case .deny(let text, _)?:
            return (.ended(content: text), approvalConversationID)
        case .person(let reason, let concern, let streak)?:
            reviewerContext = Self.reviewerCardContext(reason: reason, concern: concern, streak: streak)
        case nil:
            break
        }
        if !canAskPerson, let automation {
            await toolApproval.recordUnansweredAutomationCall(automation, conversationID: approvalConversationID, call: call)
            return (
                .ended(content: AutomationApprovalText.noSurface(
                    automationName: automation.definition.name,
                    operation: ApprovalOperationSummary.oneLine(toolName: toolName, arguments: call.arguments)
                )),
                approvalConversationID
            )
        }
        if request.runtimePolicy.stopOnApprovalRequest == true {
            return (.stopRequested, approvalConversationID)
        }
        let cardContext = (automation.map { [$0.scopeLine] } ?? []) + reviewerContext
        let offersAllowAlways = automation?.grantable ?? true
        guard let reference = automation?.definition.reference else {
            return await presentApprovalAndWait(
                request, placed: placed, approvalConversationID: approvalConversationID, binding: binding, cardContext: cardContext,
                offersAllowAlways: offersAllowAlways
            )
        }
        let onWaiting = request.onWaiting
        guard await toolApproval.acquireAutomationApprovalSlot(reference, onQueued: {
            if let onWaiting { Task { await onWaiting(.queued) } }
        }) else {
            return (.abandoned(content: Self.cancelledBeforeStartText, metadata: .cancelled(reason: "run_cancelled")), approvalConversationID)
        }
        // The card this one queued behind may have decided the same operation.
        if let decided = await toolApproval.toolApprovalResolution(
            conversationID: approvalConversationID,
            runID: request.runID,
            binding: binding,
            route: request.route
        ), decided.status != .pending {
            await toolApproval.releaseAutomationApprovalSlot(reference)
            return (.decided(decided), approvalConversationID)
        }
        let outcome = await presentApprovalAndWait(
            request, placed: placed, approvalConversationID: approvalConversationID, binding: binding, cardContext: cardContext,
            offersAllowAlways: offersAllowAlways
        )
        await toolApproval.releaseAutomationApprovalSlot(reference)
        return outcome
    }

    /// Publishes the approval card, parks the run and waits for the decision.
    private func presentApprovalAndWait(
        _ request: ToolApprovalWaitRequest,
        placed: PlacedToolCall,
        approvalConversationID: UUID,
        binding: ToolCallApprovalBinding,
        cardContext: [String],
        offersAllowAlways: Bool
    ) async -> (wait: ToolApprovalWait, approvalConversationID: UUID) {
        let call = request.call
        let toolName = call.name
        _ = await registerPendingToolApproval(
            conversationID: approvalConversationID,
            runID: request.runID,
            call: call,
            route: request.route,
            isElevated: request.isElevated
        )
        var spec = await approvalContractSpec(
            toolName: toolName,
            route: request.route,
            isElevated: request.isElevated,
            arguments: call.arguments
        )
        spec.place(placed)
        spec.addToCard(context: cardContext, offersAllowAlways: offersAllowAlways)
        await request.lifecycleEmitter.emit(
            .toolApprovalRequired(
                ToolApprovalRequiredInfo(
                    iteration: request.iteration,
                    modelID: request.modelID,
                    toolName: toolName,
                    toolCallID: call.id,
                    route: request.route,
                    title: spec.title,
                    description: spec.description,
                    severity: spec.severity,
                    timeoutMs: spec.timeoutMs,
                    timeoutBehavior: spec.timeoutBehavior.rawValue,
                    resolutionKind: ToolApprovalResolutionKind.runtimeAuto.rawValue,
                    presentation: spec.presentation,
                    source: "runtime.toolDispatch",
                    approvalID: spec.approvalID,
                    placement: spec.placement
                )
            ),
            conversationID: approvalConversationID,
            runID: request.runID
        )
        await toolApproval.showOnDevices(
            spec, conversationID: approvalConversationID, runID: request.runID, toolCallID: call.id, requestedAt: Date()
        )
        if let onWaiting = request.onWaiting {
            await onWaiting(ToolPark(approval: ApprovalWaitDetail(
                detail: ApprovalParkDetail(
                    approvalConversationId: approvalConversationID,
                    toolName: toolName,
                    argumentsJSON: Self.encodedArguments(call.arguments),
                    route: request.route,
                    isElevated: request.isElevated,
                    isHumanOnly: request.isHumanOnly,
                    placement: placed.placement
                ),
                until: spec.timeoutMs.map { deps.restartRecovery.now.addingTimeInterval(TimeInterval($0) / 1000) },
                timeoutBehavior: spec.timeoutBehavior,
                approvalID: spec.approvalID
            )))
        } else if let runID = request.runID {
            await parkForApproval(
                conversationID: request.conversationID,
                runID: runID,
                call: call,
                outerCallID: request.outerCallID,
                approvalConversationID: approvalConversationID,
                route: request.route,
                isElevated: request.isElevated,
                isHumanOnly: request.isHumanOnly,
                placement: placed.placement,
                timeoutMs: spec.timeoutMs,
                timeoutBehavior: spec.timeoutBehavior
            )
            await supersedeParksForPendingSteers(conversationID: request.conversationID, runID: runID)
        }
        let resolution: ToolApprovalResolution
        do {
            resolution = try await waitForToolApprovalResolution(
                conversationID: approvalConversationID,
                runID: request.runID,
                binding: binding,
                route: request.route
            )
        } catch {
            if let runID = request.runID, let parkID = call.id {
                _ = await wakeInProcessPark(conversationID: request.conversationID, runID: runID, toolCallID: parkID, event: ParkWakeEvent(reason: .cancelled))
            }
            return (.abandoned(content: Self.cancelledBeforeStartText, metadata: .cancelled(reason: "run_cancelled")), approvalConversationID)
        }
        if let parkID = call.id {
            switch await wakeInProcessPark(
                conversationID: request.conversationID,
                runID: request.runID,
                toolCallID: parkID,
                event: Self.wakeEvent(for: resolution)
            ) {
            case .proceed:
                break
            case .abortedByShutdown:
                // Shutdown kept the park for the next process, which asks again; the call must not run now.
                return (.abandoned(content: Self.cancelledBeforeStartText, metadata: .cancelled(reason: "run_cancelled")), approvalConversationID)
            case .refused:
                return (.abandoned(content: Self.wakeRefusedToolResultText, metadata: .cancelled(reason: "wake_refused")), approvalConversationID)
            }
        }
        if resolution.kind == .timeoutDefault {
            let approvalState: RuntimeLifecycleApprovalState = resolution.status == .approved ? .approved : .denied
            await request.lifecycleEmitter.emit(
                .toolApprovalResolved(
                    ToolApprovalResolvedInfo(
                        iteration: request.iteration,
                        modelID: request.modelID,
                        toolName: toolName,
                        toolCallID: call.id,
                        approvalState: approvalState,
                        policyReason: ToolAvailabilityBlockReason.approvalRequired.rawValue,
                        approvalSource: resolution.source,
                        approvalReason: resolution.reason,
                        route: request.route,
                        title: spec.title,
                        description: spec.description,
                        severity: spec.severity,
                        timeoutMs: spec.timeoutMs,
                        timeoutBehavior: spec.timeoutBehavior.rawValue,
                        resolutionKind: resolution.kind.rawValue,
                        presentation: spec.presentation,
                        source: "runtime.approvalTimeout",
                        approvalID: spec.approvalID,
                        placement: spec.placement
                    )
                ),
                conversationID: approvalConversationID,
                runID: request.runID
            )
        }
        return (.decided(resolution), approvalConversationID)
    }

    /// Publishes `tool.dispatched` for a call that ran under a prior decision, and counts a standing grant's use at
    /// the moment its call starts.
    static func provenanceObserver(
        toolApproval: any ToolApprovalRuntimeServicing,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter,
        conversationID: UUID,
        runID: UUID?,
        iteration: Int?,
        modelID: UUID?,
        parentToolCallID: String? = nil
    ) -> ToolProvenanceObserver {
        let publish = lifecycleEmitter.toolDispatchedObserver(
            conversationID: conversationID,
            runID: runID,
            iteration: iteration,
            modelID: modelID,
            parentToolCallID: parentToolCallID
        )
        return { call, match in
            if match.source == .standingGrant, let grant = match.grant {
                await toolApproval.recordStandingGrantUse(
                    grantID: grant.grantID,
                    conversationID: conversationID,
                    toolCallID: call.id
                )
            }
            await publish(call, match)
        }
    }

    /// What the card adds when the reviewer sent the call to a person: its concern, or the denials that tripped the
    /// breaker.
    static func reviewerCardContext(
        reason: ToolApprovalClassifierAskReason,
        concern: ApprovalConcernCategory?,
        streak: [ApprovalReviewerDenialRecord]
    ) -> [String] {
        var lines: [String] = []
        if reason == .breakerTripped, !streak.isEmpty {
            lines.append("The approval reviewer denied \(streak.count) operations in a row:")
            lines += streak.map { "- \($0.operation): \($0.category.reasonText)" }
        } else if reason == .alreadyDenied, let concern {
            lines.append("The approval reviewer already denied this operation: \(concern.reasonText).")
        } else if let concern {
            lines.append("Reviewer's concern: \(concern.reasonText).")
        }
        return lines
    }

    /// A denial the harness made because nobody answered answers only this call: if the model makes it again, a
    /// person is asked again.
    func forgetHarnessDecidedApproval(
        _ resolution: ToolApprovalResolution,
        call: ToolCallRequest,
        approvalConversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute
    ) async {
        guard resolution.status != .approved, ApprovalParkSource.harnessDecided.contains(resolution.source) else { return }
        await toolApproval.forgetToolApprovalResolution(
            conversationID: approvalConversationID,
            runID: runID,
            binding: ToolCallApprovalBinding.from(call: call),
            route: route
        )
    }

    /// The result of a call whose approval was not granted. A wait the harness gave up says so in its metadata; a
    /// denial someone made has none.
    static func approvalDeniedOutcome(for resolution: ToolApprovalResolution, toolCallID: String?, toolName: String) -> ToolDispatchOutcome {
        func result(_ content: String) -> Message { AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: content) }
        switch resolution.source {
        case ApprovalParkSource.superseded:
            return .abandoned(result(supersededToolResultText), .supersededBySteer)
        case ApprovalParkSource.cancelled, ApprovalParkSource.waitCancelled:
            return .abandoned(result(cancelledBeforeStartText), .cancelled(reason: "run_cancelled"))
        default:
            return .denied(result(approvalDeniedContent(for: resolution, toolName: toolName)))
        }
    }

    /// The result text for a call whose approval was not granted.
    static func approvalDeniedContent(for resolution: ToolApprovalResolution, toolName: String) -> String {
        if resolution.status == .pending { return "Tool dispatch denied: approval pending." }
        if resolution.source == ApprovalParkSource.superseded { return supersededToolResultText }
        if ToolNamePolicyNormalization.canonical(toolName) == ModeTransitionToolProvider.exitPlanModeToolName {
            return PlanApprovalFeedback.deniedToolResultContent(reason: resolution.reason)
        }
        return "Tool dispatch denied."
    }

    /// What every dispatch of a model's call gives the calls made inside it.
    func nestedCallHandlers(
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        turn: NestedCallTurn
    ) -> NestedCallHandlers {
        let toolApproval = toolApproval
        return NestedCallHandlers(
            approval: nestedToolApproval(
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                snapshot: snapshot,
                configuration: configuration,
                iteration: turn.iteration,
                modelID: turn.modelID,
                runtimePolicy: turn.runtimePolicy,
                lifecycleEmitter: turn.lifecycleEmitter
            ),
            observer: Self.nestedToolCallObserver(
                conversationID: conversationID,
                runID: runID,
                iteration: turn.iteration,
                modelID: turn.modelID,
                lifecycleEmitter: turn.lifecycleEmitter,
                authorizedObserver: { parentToolCallID in
                    Self.provenanceObserver(
                        toolApproval: toolApproval,
                        lifecycleEmitter: turn.lifecycleEmitter,
                        conversationID: conversationID,
                        runID: runID,
                        iteration: turn.iteration,
                        modelID: turn.modelID,
                        parentToolCallID: parentToolCallID
                    )
                }
            ),
            programs: programParkHost(conversationID: conversationID, runID: runID)
        )
    }

    /// Nested calls that need approval wait for it the way a model call does, then run against a snapshot with the
    /// approval applied.
    func nestedToolApproval(
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) -> NestedToolApproval {
        { [self] call, parent in
            let evaluation = (snapshot.callableSnapshots + snapshot.availabilitySnapshots).first { $0.entry.name == call.name }
            let route = evaluation?.decision.approvalRoute ?? .user
            let conversation = await runtimeConversation(id: conversationID)
            let isProgram = parent.callerKind == .program
            let request = ToolApprovalWaitRequest(
                call: call,
                entry: evaluation?.entry,
                outerCallID: isProgram ? nil : parent.toolCallID,
                conversationID: conversationID,
                runID: runID,
                route: route,
                isElevated: evaluation?.decision.isElevated ?? false,
                isHumanOnly: evaluation?.entry.policyTags.contains(.humanOnly) ?? false,
                transcript: Self.reviewableTranscript(of: conversation),
                iteration: iteration,
                modelID: modelID,
                runtimePolicy: runtimePolicy,
                lifecycleEmitter: lifecycleEmitter
            )
            let wait: ToolApprovalWait
            let approvalConversationID: UUID
            if isProgram {
                switch await askAboutNestedCall(request) {
                case .waiting(let park): return .parked(park)
                case .settled(let settled, let askedIn): (wait, approvalConversationID) = (settled, askedIn)
                }
            } else {
                (wait, approvalConversationID) = await awaitToolApproval(request)
            }
            var provenance = ToolDispatchProvenance.decidedNow(observer: Self.provenanceObserver(
                    toolApproval: await self.toolApproval,
                    lifecycleEmitter: lifecycleEmitter,
                conversationID: conversationID,
                runID: runID,
                iteration: iteration,
                modelID: modelID,
                parentToolCallID: parent.toolCallID
            ))
            var decided: ToolApprovalResolution?
            switch wait {
            case .autoApproved:
                break
            case .stopRequested:
                return .approvalRequired(toolName: call.name, toolCallID: call.id ?? parent.toolCallID)
            case .ended(let content), .abandoned(let content, _):
                return .refused(content)
            case .decided(let resolution):
                await forgetHarnessDecidedApproval(
                    resolution,
                    call: call,
                    approvalConversationID: approvalConversationID,
                    runID: runID,
                    route: route
                )
                guard resolution.status == .approved else {
                    return .refused(Self.approvalDeniedContent(for: resolution, toolName: call.name))
                }
                if resolution.isPersonDecision { provenance = .personDecidedNow }
                decided = resolution
            }
            return await redispatchApprovedNestedCall(
                call: call,
                parent: parent,
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                configuration: configuration.allowing(call, by: decided),
                provenance: provenance
            )
        }
    }

    private func redispatchApprovedNestedCall(
        call: ToolCallRequest,
        parent: ToolCallParent,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        configuration: AgentRuntimeTurnConfiguration,
        provenance: ToolDispatchProvenance
    ) async -> NestedToolCallOutcome {
        let approvalConfig = await configurationApplyingToolApprovals(configuration, conversationID: conversationID, runID: runID)
        guard let conversation = await runtimeConversation(id: conversationID) else {
            return .refused("Tool dispatch denied: conversation not found.")
        }
        let entries = await allToolRegistryEntriesForOrchestration(orchestrator: orchestrator)
        let refreshed = await buildToolTurnPolicySnapshot(allEntries: entries, conversation: conversation, configuration: approvalConfig)
        return await AgentLoopToolDispatch.dispatchNested(
            call: call,
            parent: parent,
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            snapshot: refreshed,
            configuration: approvalConfig,
            conversation: conversation,
            gateway: toolSystemGateway,
            parentLookup: { [deps] id in
                await deps.persistenceDomain.modelConversation(id: id)
            },
            provenance: provenance
        )
    }

    /// Publishes a nested call's start and end as `tool.*` lifecycle events carrying the parent call.
    static func nestedToolCallObserver(
        conversationID: UUID,
        runID: UUID?,
        iteration: Int,
        modelID: UUID,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter,
        authorizedObserver: (@Sendable (String) -> ToolProvenanceObserver)? = nil
    ) -> NestedToolCallObserver {
        { call, parent, phase in
            let lifecyclePhase: NestedToolCallLifecycleInfo.Phase
            var elapsed: Int?
            switch phase {
            case .started:
                lifecyclePhase = .started
            case .authorized(let match):
                let observe = authorizedObserver?(parent.toolCallID) ?? lifecycleEmitter.toolDispatchedObserver(
                    conversationID: conversationID,
                    runID: runID,
                    iteration: iteration,
                    modelID: modelID,
                    parentToolCallID: parent.toolCallID
                )
                await observe(call, match)
                return
            case .finished(let outcome, let elapsedMilliseconds):
                elapsed = elapsedMilliseconds
                switch outcome {
                case .completed(let result) where result.success:
                    lifecyclePhase = .completed(outcome: nil)
                case .completed(let result):
                    lifecyclePhase = .failed(errorClass: "tool_error", message: result.error ?? result.content)
                case .refused(let reason):
                    lifecyclePhase = .failed(errorClass: "refused", message: reason)
                case .approvalRequired:
                    lifecyclePhase = .failed(errorClass: "approval_required", message: "\(call.name) needs approval.")
                case .parked:
                    lifecyclePhase = .completed(outcome: "parked")
                }
            }
            await lifecycleEmitter.emit(
                .nestedToolCall(NestedToolCallLifecycleInfo(
                    phase: lifecyclePhase,
                    iteration: iteration,
                    modelID: modelID,
                    toolName: call.name,
                    toolCallID: call.id,
                    parentToolCallID: parent.toolCallID,
                    elapsedMs: elapsed
                )),
                conversationID: conversationID,
                runID: runID
            )
        }
    }
}

extension AgentRuntimeTurnConfiguration {
    /// This configuration with `resolution` letting `call` through, for the dispatch that claimed it.
    func allowing(_ call: ToolCallRequest, by resolution: ToolApprovalResolution?) -> AgentRuntimeTurnConfiguration {
        guard let resolution, resolution.isSingleUse else { return self }
        var out = self
        let binding = ToolCallApprovalBinding.from(call: call)
        out.preApprovedCallBindings.insert(binding)
        out.priorDecisions.merge(.allowing(binding, by: resolution))
        return out
    }
}
