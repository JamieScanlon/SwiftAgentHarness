import Foundation

/// Reads scheduled tasks and webhook routes as automation definitions, for standing-grant checks and for the
/// reviewer's view of an automation run's request.
public struct TriggerAutomationDefinitionLookup: AutomationDefinitionLookup {
    let taskStore: ScheduledTaskStore
    let sessionTaskStore: SessionScopedScheduledTaskStore
    let routeStore: WebhookRouteStore

    init(taskStore: ScheduledTaskStore, sessionTaskStore: SessionScopedScheduledTaskStore, routeStore: WebhookRouteStore) {
        self.taskStore = taskStore
        self.sessionTaskStore = sessionTaskStore
        self.routeStore = routeStore
    }

    public func definition(for reference: AutomationReference) async -> AutomationDefinition? {
        switch reference.kind {
        case .schedule:
            guard let task = (try? taskStore.task(id: reference.id)) ?? sessionTaskStore.task(id: reference.id) else {
                return nil
            }
            return Self.definition(of: task)
        case .webhook:
            guard let route = try? routeStore.route(named: reference.id) else { return nil }
            return Self.definition(of: route)
        }
    }

    static func definition(of task: ScheduledTask) -> AutomationDefinition {
        AutomationDefinition(
            reference: AutomationReference(kind: .schedule, id: task.id),
            name: task.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? task.id,
            generation: task.definitionGeneration,
            prompt: task.payloadText,
            ownerAccountID: task.ownerAccountID,
            agent: task.delegate.flatMap { $0.agentID ?? $0.subagentType },
            senderVerdict: task.trust.rawValue
        )
    }

    static func definition(of route: WebhookRoute) -> AutomationDefinition {
        AutomationDefinition(
            reference: AutomationReference(kind: .webhook, id: route.name),
            name: route.name,
            generation: route.resolvedDefinitionGeneration,
            prompt: route.promptTemplate,
            ownerAccountID: route.createdBy?.ownerAccountID,
            agent: route.delegate.flatMap { $0.agentID ?? $0.subagentType },
            senderVerdict: route.trust.rawValue
        )
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
