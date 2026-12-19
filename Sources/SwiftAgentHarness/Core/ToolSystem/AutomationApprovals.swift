import EasyJSON
import Foundation

/// Says whether an automation's owner has a connected surface that can show approval cards. Approvals raised by an
/// automation's run go only there, never to the channel the automation announces to.
public protocol AutomationApprovalRouting: Sendable {
    func canDeliverApprovals(for automation: AutomationDefinition) async -> Bool
}

/// A router with a fixed answer, for hosts that know up front (a headless deployment answers `false`).
public struct StaticAutomationApprovalRouter: AutomationApprovalRouting {
    public let available: Bool

    public init(available: Bool) {
        self.available = available
    }

    public func canDeliverApprovals(for automation: AutomationDefinition) async -> Bool { available }
}

/// What an approval raised by an automation's run needs beyond an interactive one.
public struct AutomationApprovalContext: Sendable, Equatable {
    public var definition: AutomationDefinition
    /// `false` when no approval surface can reach the owner: the call is denied at once.
    public var canAskPerson: Bool
    /// Whether *allow always* on this call would mint a standing grant.
    public var grantable: Bool
    /// The card's line saying what *allow always* does here.
    public var scopeLine: String
}

public enum AutomationApprovalText {
    /// The line an automation's approval card shows up front. The operation may be shortened for display; the
    /// binding never is.
    public static func scopeLine(
        automationName: String,
        toolName: String,
        arguments: JSON,
        workingDirectory: String?,
        grantable: Bool
    ) -> String {
        guard grantable else {
            return "This operation can't become a standing grant for \u{201C}\(automationName)\u{201D}: it can only "
                + "be allowed once."
        }
        let place = workingDirectory.map { " in `\($0)`" } ?? ""
        return "\u{201C}Always allow\u{201D} lets \u{201C}\(automationName)\u{201D} \(operationPhrase(toolName: toolName, arguments: arguments))"
            + "\(place) on every future run, until you revoke it or the automation changes."
    }

    /// The tool result when nobody can be asked about an automation's call.
    public static func noSurface(automationName: String, operation: String) -> String {
        "Denied: no approval surface is connected for \u{201C}\(automationName)\u{201D}'s owner, so nobody could "
            + "approve \(operation). Connect an approval surface, approve the operation from the grants ledger, or "
            + "edit the automation."
    }

    static let displayLimit = 120

    static func operationPhrase(toolName: String, arguments: JSON) -> String {
        if let command = ApprovalOperationSummary.shellCommand(arguments) {
            let flat = command.replacingOccurrences(of: "\n", with: " \u{23CE} ")
            let shown = flat.count > displayLimit ? String(flat.prefix(displayLimit - 1)) + "\u{2026}" : flat
            return "run `\(shown)`"
        }
        return "call `\(ToolNamePolicyNormalization.canonical(toolName))` with exactly these arguments"
    }
}

/// Holds an automation's approval cards to one at a time. Automations are single-flight, and so are their
/// approvals: a second card waits until the first is answered.
actor AutomationApprovalSingleFlight {
    private var held: Set<AutomationReference> = []
    private var waiters: [AutomationReference: [(id: UUID, continuation: CheckedContinuation<Void, Never>)]] = [:]
    /// Waiters that `release` handed the slot to.
    private var granted: Set<UUID> = []

    /// Waits for the automation's slot. A cancelled waiter stops waiting and holds nothing.
    func acquire(_ reference: AutomationReference, onQueued: @Sendable () -> Void = {}) async -> Bool {
        if !held.contains(reference) {
            held.insert(reference)
            return true
        }
        onQueued()
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[reference, default: []].append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(id, reference: reference) }
        }
        guard granted.remove(id) != nil else { return false }
        if Task.isCancelled {
            release(reference)
            return false
        }
        return true
    }

    func release(_ reference: AutomationReference) {
        guard held.contains(reference) else { return }
        if var queue = waiters[reference], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[reference] = queue.isEmpty ? nil : queue
            granted.insert(next.id)
            next.continuation.resume()
        } else {
            held.remove(reference)
        }
    }

    func isHeld(_ reference: AutomationReference) -> Bool { held.contains(reference) }

    private func cancel(_ id: UUID, reference: AutomationReference) {
        guard var queue = waiters[reference], let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        waiters[reference] = queue.isEmpty ? nil : queue
        waiter.continuation.resume()
    }
}
