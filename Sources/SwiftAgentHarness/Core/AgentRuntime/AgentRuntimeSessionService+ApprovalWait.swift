import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator

/// How a call's approval wait ended.
enum ToolApprovalWait: Sendable {
    /// The classifier allowed the call once, before anyone was asked.
    case autoApproved
    /// A decision, made during this wait or before it.
    case decided(ToolApprovalResolution)
    /// The run stops on approval requests instead of waiting.
    case stopRequested
    /// The wait ended without a decision the call may act on; `content` is the call's result.
    case ended(content: String)
}

/// Where one approval wait happens and what it shows.
struct ToolApprovalWaitRequest: Sendable {
    /// The call being approved: its tool and arguments bind the decision.
    var call: ToolCallRequest
    /// The call the run parks on while it waits. A nested call parks its outer, model-emitted call, so recovery runs
    /// that call again and the nested call finds the decision already made.
    var parkCall: ToolCallRequest
    var conversationID: UUID
    var runID: UUID?
    var route: ToolApprovalRoute
    var isElevated: Bool
    var transcript: [Message]
    var iteration: Int
    var modelID: UUID
    var runtimePolicy: ModeProfileRuntimeSlice
    var lifecycleEmitter: AgentRuntimeLifecycleEmitter
}

/// Decides a nested call that needs approval, after waiting for it the way a model call does.
typealias NestedToolApproval = @Sendable (ToolCallRequest, ToolCallParent) async -> NestedToolCallOutcome

extension AgentRuntimeSessionService {
    /// Asks for and waits on a call's approval: the classifier first, then a decision already made, then a published
    /// prompt with the run parked until someone decides, the park's deadline passes or the wait is cancelled.
    func awaitToolApproval(_ request: ToolApprovalWaitRequest) async -> (wait: ToolApprovalWait, approvalConversationID: UUID) {
        let call = request.call
        let toolName = call.name
        let approvalConversationID = await toolApproval.approvalConversationID(for: request.conversationID, toolName: toolName)
        // Rules already resolved this call to *ask* (deny rules and the killswitch won earlier), so the classifier can
        // only turn it into allow-once before the human is asked or the run parks.
        if await toolApproval.classifierAutoApproval(
            conversationID: approvalConversationID,
            runID: request.runID,
            call: call,
            route: request.route,
            isElevated: request.isElevated,
            transcript: request.transcript,
            iteration: request.iteration,
            modelID: request.modelID,
            lifecycleEmitter: request.lifecycleEmitter
        ) {
            return (.autoApproved, approvalConversationID)
        }
        if request.runtimePolicy.stopOnApprovalRequest == true {
            return (.stopRequested, approvalConversationID)
        }
        let binding = ToolCallApprovalBinding.from(call: call)
        // A run woken from its approval park finds the decision already made: no second prompt.
        if let decided = await toolApproval.toolApprovalResolution(
            conversationID: approvalConversationID,
            runID: request.runID,
            binding: binding,
            route: request.route
        ), decided.status != .pending {
            return (.decided(decided), approvalConversationID)
        }
        _ = await registerPendingToolApproval(
            conversationID: approvalConversationID,
            runID: request.runID,
            call: call,
            route: request.route,
            isElevated: request.isElevated
        )
        let spec = await approvalContractSpec(
            toolName: toolName,
            route: request.route,
            isElevated: request.isElevated,
            arguments: call.arguments
        )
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
                    source: "runtime.toolDispatch"
                )
            ),
            conversationID: approvalConversationID,
            runID: request.runID
        )
        if let runID = request.runID {
            await parkForApproval(
                conversationID: request.conversationID,
                runID: runID,
                call: request.parkCall,
                approvalConversationID: approvalConversationID,
                route: request.route,
                isElevated: request.isElevated,
                timeoutMs: spec.timeoutMs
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
            if let runID = request.runID, let parkID = request.parkCall.id {
                _ = await wakeInProcessPark(conversationID: request.conversationID, runID: runID, toolCallID: parkID, reason: .cancelled)
            }
            return (.ended(content: "Tool dispatch denied: denied-cancelled."), approvalConversationID)
        }
        if let parkID = request.parkCall.id {
            switch await wakeInProcessPark(
                conversationID: request.conversationID,
                runID: request.runID,
                toolCallID: parkID,
                reason: Self.wakeReason(for: resolution)
            ) {
            case .proceed:
                break
            case .abortedByShutdown:
                // Shutdown kept the park for the next process, which asks again; the call must not run now.
                return (.ended(content: "Tool dispatch denied: denied-cancelled."), approvalConversationID)
            case .refused:
                return (.ended(content: Self.wakeRefusedToolResultText), approvalConversationID)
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
                        source: "runtime.approvalTimeout"
                    )
                ),
                conversationID: approvalConversationID,
                runID: request.runID
            )
        }
        return (.decided(resolution), approvalConversationID)
    }

    /// A decision the harness made for a wait it abandoned answers only this call: the model is told it may make the
    /// call again, and then a person decides.
    func forgetHarnessDecidedApproval(
        _ resolution: ToolApprovalResolution,
        call: ToolCallRequest,
        approvalConversationID: UUID,
        runID: UUID?,
        route: ToolApprovalRoute
    ) async {
        guard ApprovalParkSource.harnessDecided.contains(resolution.source) else { return }
        await toolApproval.forgetToolApprovalResolution(
            conversationID: approvalConversationID,
            runID: runID,
            binding: ToolCallApprovalBinding.from(call: call),
            route: route
        )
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
            let (wait, approvalConversationID) = await awaitToolApproval(ToolApprovalWaitRequest(
                call: call,
                parkCall: ToolCallRequest(id: parent.toolCallID, name: call.name, arguments: call.arguments),
                conversationID: conversationID,
                runID: runID,
                route: route,
                isElevated: evaluation?.decision.isElevated ?? false,
                transcript: conversation?.messages ?? [],
                iteration: iteration,
                modelID: modelID,
                runtimePolicy: runtimePolicy,
                lifecycleEmitter: lifecycleEmitter
            ))
            var provenance = ToolDispatchProvenance.fromMatch(observer: lifecycleEmitter.toolDispatchedObserver(
                conversationID: conversationID,
                runID: runID,
                iteration: iteration,
                modelID: modelID,
                parentToolCallID: parent.toolCallID
            ))
            switch wait {
            case .autoApproved:
                break
            case .stopRequested:
                return .approvalRequired(toolName: call.name, toolCallID: call.id ?? parent.toolCallID)
            case .ended(let content):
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
            }
            return await redispatchApprovedNestedCall(
                call: call,
                parent: parent,
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                configuration: configuration,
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
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) -> NestedToolCallObserver {
        { call, parent, phase in
            let lifecyclePhase: NestedToolCallLifecycleInfo.Phase
            var elapsed: Int?
            switch phase {
            case .started:
                lifecyclePhase = .started
            case .authorized(let match):
                let observe = lifecycleEmitter.toolDispatchedObserver(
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
