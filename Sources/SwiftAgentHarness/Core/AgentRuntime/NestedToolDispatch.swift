import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator

/// How a nested call ended, as the tool or program that made it sees it.
/// Where a nested call is: about to dispatch, or finished with its outcome.
enum NestedToolCallPhase: Sendable {
    case started
    /// The call was flagged and runs under this prior decision.
    case authorized(ToolPriorDecisionMatch)
    case finished(NestedToolCallOutcome, elapsedMilliseconds: Int)
}

/// Watches nested calls so they get the same events direct calls do, plus their parent.
typealias NestedToolCallObserver = @Sendable (ToolCallRequest, ToolCallParent, NestedToolCallPhase) async -> Void

enum NestedToolCallOutcome: Sendable {
    case completed(ToolResult)
    /// Refused before it ran: an unknown tool, one only the model may call, or a policy denial. The text says why
    /// and is meant for the caller to surface.
    case refused(String)
    /// The gate asks before this call may run.
    case approvalRequired(toolName: String, toolCallID: String)
    /// The tool returned a park instead of a result.
    case parked(ToolPark)
}

/// Dispatches nested calls for one model turn: same policy snapshot, sender, run and conversation as the turn.
///
/// Bound for the duration of each model-emitted call, so a tool reaches it through ``current`` while it executes.
/// Nested calls run inside the outer call; they never start runs or take lanes of their own.
struct NestedToolDispatcher: Sendable {
    @TaskLocal static var current: NestedToolDispatcher?

    private let dispatchCall: @Sendable (ToolCallRequest, ToolCallParent) async -> NestedToolCallOutcome
    /// The tools nested calls may reach this turn: enabled, past the availability plane, `callers` including tools.
    let callableEntries: [ToolRegistryEntry]
    /// Callable tools that are deferred: reachable by programs, left out of declarations shown to the model.
    let deferredToolNames: Set<String>
    /// The runtime's side of programs whose nested calls wait. `nil` where a program can't park.
    let programs: ProgramParkHost?

    init(
        callableEntries: [ToolRegistryEntry] = [],
        deferredToolNames: Set<String> = [],
        programs: ProgramParkHost? = nil,
        _ dispatch: @escaping @Sendable (ToolCallRequest, ToolCallParent) async -> NestedToolCallOutcome
    ) {
        self.callableEntries = callableEntries
        self.deferredToolNames = deferredToolNames
        self.programs = programs
        self.dispatchCall = dispatch
    }

    /// Dispatches `call` under `parent`, through the same resolution, validation, gate and hooks as a model call.
    func dispatch(_ call: ToolCallRequest, parent: ToolCallParent) async -> NestedToolCallOutcome {
        await dispatchCall(call, parent)
    }
}

extension ToolCallParent {
    static let policyContextKey = "parentToolCall"
    static let callerProvenancePrefix = "tool-call:"

    /// The value carried in `ToolInvocationRequest.policyContext` so the pre-dispatch gate sees the parent.
    var policyContext: JSON {
        .object([
            "caller": .string(ToolCaller.tools.rawValue),
            Self.policyContextKey: .object([
                "toolCallID": .string(toolCallID),
                "toolName": .string(toolName),
                "callerKind": .string(callerKind.rawValue),
            ]),
        ])
    }

    var callerProvenance: String {
        Self.callerProvenancePrefix + toolCallID
    }

    init?(policyContext: JSON?) {
        guard case .object(let root)? = policyContext,
              case .object(let fields)? = root[Self.policyContextKey],
              case .string(let id)? = fields["toolCallID"],
              case .string(let name)? = fields["toolName"]
        else { return nil }
        var kind = NestedToolCallerKind.tool
        if case .string(let raw)? = fields["callerKind"], let parsed = NestedToolCallerKind(rawValue: raw) {
            kind = parsed
        }
        self.init(toolCallID: id, toolName: name, callerKind: kind)
    }

    /// A clause naming the parent, for denial reasons and logs.
    var reasonSuffix: String {
        " (nested call from \(callerKind == .program ? "a program in " : "")\(toolName) call \(toolCallID))"
    }
}

extension AgentLoopToolDispatch {
    static func nestedDispatcher(
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        conversation: ModelConversation?,
        gateway: (any ToolSystemGatewaying)?,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)?,
        tenancyPolicy: TenancyPolicySettings,
        approval: NestedToolApproval? = nil,
        observer: NestedToolCallObserver? = nil,
        claimAllowance: ToolAllowanceClaiming? = nil,
        programs: ProgramParkHost? = nil
    ) -> NestedToolDispatcher {
        NestedToolDispatcher(
            callableEntries: snapshot.callableEntries,
            deferredToolNames: Set(snapshot.deferredSnapshots.map(\.entry.name)),
            programs: programs
        ) { call, parent in
            let call = ToolCallRequest(
                id: call.id ?? "\(parent.toolCallID).\(UUID().uuidString.prefix(8).lowercased())",
                name: call.name,
                arguments: call.arguments,
                parent: call.parent
            )
            await observer?(call, parent, .started)
            let started = ContinuousClock.now
            let outcome = await dispatchNested(
                call: call,
                parent: parent,
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                snapshot: snapshot,
                configuration: configuration,
                conversation: conversation,
                gateway: gateway,
                parentLookup: parentLookup,
                tenancyPolicy: tenancyPolicy,
                approval: approval,
                claimAllowance: claimAllowance,
                provenance: .fromMatch(observer: authorizedObserver(observer, parent: parent))
            )
            let elapsed = started.duration(to: .now)
            await observer?(call, parent, .finished(outcome, elapsedMilliseconds: Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)))
            return outcome
        }
    }

    private static func authorizedObserver(
        _ observer: NestedToolCallObserver?,
        parent: ToolCallParent
    ) -> ToolProvenanceObserver? {
        guard let observer else { return nil }
        return { call, match in await observer(call, parent, .authorized(match)) }
    }

    /// Dispatches one nested call. It resolves among the turn's callable tools (deferred ones included), passes the
    /// same gate a model call does with the parent attached, and runs with the outer call's sender and run.
    static func dispatchNested(
        call: ToolCallRequest,
        parent: ToolCallParent,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        conversation: ModelConversation? = nil,
        gateway: (any ToolSystemGatewaying)? = nil,
        parentLookup: (@Sendable (UUID) async -> ModelConversation?)? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        approval: NestedToolApproval? = nil,
        claimAllowance: ToolAllowanceClaiming? = nil,
        provenance: ToolDispatchProvenance = .fromMatch
    ) async -> NestedToolCallOutcome {
        guard let entry = snapshot.nameIndex.resolveEntry(named: call.name, in: snapshot.callableEntries) else {
            return .refused(nestedResolutionFailure(name: call.name, parent: parent, snapshot: snapshot))
        }
        let callID = call.id ?? "\(parent.toolCallID).\(UUID().uuidString.prefix(8).lowercased())"
        let nested = ToolCallRequest(id: callID, name: entry.name, arguments: call.arguments, parent: parent)
        let gate = await preflightOutcome(
            call: nested,
            entries: snapshot.callableEntries,
            availabilities: snapshot.callableSnapshots,
            snapshot: snapshot,
            configuration: configuration,
            conversation: conversation,
            gateway: gateway,
            parentLookup: parentLookup,
            tenancyPolicy: tenancyPolicy
        )
        let cleared: Bool
        switch gate {
        case .approvalRequired:
            if let approval { return await approval(nested, parent) }
            return .approvalRequired(toolName: entry.name, toolCallID: callID)
        case .denied(let outcome):
            return .refused(deniedText(outcome) + parent.reasonSuffix)
        case .invalidArguments(let problem):
            return .completed(ToolResult(success: false, content: "", toolCallId: callID, error: problem))
        case .ready(let match):
            guard await provenance.admits(nested, under: match, claim: claimAllowance) else {
                if let approval { return await approval(nested, parent) }
                return .approvalRequired(toolName: entry.name, toolCallID: callID)
            }
            cleared = match != nil
            // A program reads the raw result, so the note goes to the event stream rather than into the result.
            if provenance.labels, let match { await provenance.observer?(nested, match) }
        }
        let request = ToolInvocationRequest(
            toolName: entry.name,
            argumentsPayload: call.arguments,
            toolCallID: callID,
            conversationID: conversationID.uuidString,
            runID: runID?.uuidString,
            source: .direct,
            callerProvenance: parent.callerProvenance,
            policyContext: parent.policyContext
        )
        switch await ToolCallClearance.clearing(nested, when: cleared, { await orchestrator.invokeTool(request) }) {
        case .completed(let result, _):
            if let park = ToolPark(result: result) { return .parked(park) }
            return .completed(result)
        case .pending:
            return .refused("\(entry.name) started work that finishes later, which a nested call can't wait for.")
        case .denied(let metadata):
            let reason = metadata.policyDecision?.reasonText ?? "Tool dispatch denied."
            return .refused(reason + parent.reasonSuffix)
        case .approvalRequired:
            if let approval { return await approval(nested, parent) }
            return .approvalRequired(toolName: entry.name, toolCallID: callID)
        }
    }

    /// Why a nested call's name didn't resolve. A tool only the model may call says so; anything else reads as
    /// unknown, so a nested caller learns nothing about tools policy hides.
    private static func nestedResolutionFailure(
        name: String,
        parent: ToolCallParent,
        snapshot: RuntimeToolTurnPolicySnapshot
    ) -> String {
        let modelOnly = snapshot.availabilitySnapshots.first { availability in
            snapshot.nameIndex.matchesRegistryName(callName: name, entryName: availability.entry.name)
                && (availability.decision.isAdvertisedToModel || availability.decision.blockReason == .deferredUntilLoaded)
                && !availability.entry.callers.contains(.tools)
        }
        if let modelOnly {
            return "\(modelOnly.entry.name) can only be called by the model, not from another tool."
        }
        return "Unknown tool: \(name)."
    }

    private static func deniedText(_ outcome: ToolDispatchOutcome) -> String {
        if case .denied(let message) = outcome { return message.content }
        return "Tool dispatch denied."
    }
}
