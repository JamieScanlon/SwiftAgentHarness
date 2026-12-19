import Foundation
import Logging
import Testing
@testable import SwiftAgentHarness

@Suite("Automation definition generations")
struct AutomationDefinitionGenerationTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("generation-\(UUID().uuidString)")
    }

    private func scheduleService() -> TriggerRegistrationService {
        TriggerRegistrationTestSupport.service(
            store: ScheduledTaskStore(fileURL: directory().appendingPathComponent("tasks.json"))
        )
    }

    private func webhookService() -> TriggerRegistrationService {
        let dynamic = WebhookDynamicRouteStore(fileURL: directory().appendingPathComponent("subs.json"))
        return TriggerRegistrationService(
            store: ScheduledTaskStore(fileURL: directory().appendingPathComponent("tasks.json")),
            webhookRoutes: WebhookRouteStore(staticRoutes: [], dynamicStore: dynamic),
            auditLog: TriggerAuditLog(logger: Logger(label: "test")),
            logger: Logger(label: "test")
        )
    }

    private let spec = ScheduleRegistrationSpec(
        schedule: ScheduledTaskSchedule(kind: .cron, expr: "0 9 * * *"),
        payloadKind: .agentTurn,
        payloadText: "summarise the night's reports",
        recurring: true,
        timezone: "UTC"
    )

    @Test("A new task starts at generation zero; prompt, routing and delegate edits bump it")
    func scheduleSubstantiveEdits() throws {
        let service = scheduleService()
        let created = try service.registerSchedule(spec, authority: .installer)
        #expect(created.definitionGeneration == 0)
        let prompt = try service.updateSchedule(id: created.id, authority: .installer) { $0.payloadText = "summarise it all" }
        #expect(prompt.definitionGeneration == 1)
        let delegate = try service.updateSchedule(id: created.id, authority: .installer) {
            $0.delegate = TriggerDelegateProfile(subagentType: "researcher")
        }
        #expect(delegate.definitionGeneration == 2)
        let restored = try service.updateSchedule(id: created.id, authority: .installer) {
            $0.payloadText = "summarise the night's reports"
            $0.delegate = nil
        }
        #expect(restored.definitionGeneration == 3)
    }

    @Test("Renames, schedule timing, pause and resume leave the generation alone")
    func scheduleNonSubstantiveEdits() throws {
        let service = scheduleService()
        let created = try service.registerSchedule(spec, authority: .installer)
        let renamed = try service.updateSchedule(id: created.id, authority: .installer) { $0.title = "Nightly report" }
        #expect(renamed.definitionGeneration == 0)
        let retimed = try service.updateSchedule(id: created.id, authority: .installer) {
            $0.schedule = ScheduledTaskSchedule(kind: .cron, expr: "0 10 * * *")
        }
        #expect(retimed.definitionGeneration == 0)
        let paused = try service.setScheduleEnabled(id: created.id, enabled: false, authority: .installer)
        let resumed = try service.setScheduleEnabled(id: created.id, enabled: true, authority: .installer)
        #expect(paused.definitionGeneration == 0)
        #expect(resumed.definitionGeneration == 0)
    }

    @Test("Rows written before generations existed decode at zero")
    func legacyScheduleRow() throws {
        let json = #"{"id":"t1","schedule":{"kind":"cron","expr":"0 9 * * *"},"payloadText":"x"}"#
        let task = try JSONDecoder().decode(ScheduledTask.self, from: Data(json.utf8))
        #expect(task.definitionGeneration == 0)
    }

    @Test("Webhook template edits bump the generation; pause and rate changes don't")
    func webhookGenerations() throws {
        let service = webhookService()
        let created = try service.registerWebhook(WebhookRegistrationSpec(name: "deploys"), authority: .installer).route
        #expect(created.resolvedDefinitionGeneration == 0)
        let rate = try service.updateWebhook(name: created.name, authority: .installer) { $0.rateLimitPerMin = 5 }.route
        #expect(rate.resolvedDefinitionGeneration == 0)
        let template = try service.updateWebhook(name: created.name, authority: .installer) {
            $0.promptTemplate = "A deploy finished: {__raw__}"
        }.route
        #expect(template.resolvedDefinitionGeneration == 1)
        let paused = try service.setWebhookEnabled(name: created.name, enabled: false, authority: .installer)
        #expect(paused.resolvedDefinitionGeneration == 1)
    }
}

@Suite("Trigger automation definitions")
struct TriggerAutomationDefinitionLookupTests {
    @Test("Schedules and webhooks read as automation definitions at their current generation")
    func lookup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lookup-\(UUID().uuidString)")
        let taskStore = ScheduledTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        let routes = WebhookRouteStore(
            staticRoutes: [],
            dynamicStore: WebhookDynamicRouteStore(fileURL: dir.appendingPathComponent("subs.json"))
        )
        let service = TriggerRegistrationService(
            store: taskStore,
            webhookRoutes: routes,
            auditLog: TriggerAuditLog(logger: Logger(label: "test")),
            logger: Logger(label: "test")
        )
        var spec = ScheduleRegistrationSpec(
            schedule: ScheduledTaskSchedule(kind: .cron, expr: "0 9 * * *"),
            payloadKind: .agentTurn,
            payloadText: "summarise",
            recurring: true,
            timezone: "UTC"
        )
        spec.title = "Nightly"
        let task = try service.registerSchedule(spec, authority: .installer)
        _ = try service.updateSchedule(id: task.id, authority: .installer) { $0.payloadText = "summarise it all" }
        _ = try service.registerWebhook(WebhookRegistrationSpec(name: "deploys", promptTemplate: "Deploy: {__raw__}"), authority: .installer)

        let lookup = TriggerAutomationDefinitionLookup(
            taskStore: taskStore,
            sessionTaskStore: SessionScopedScheduledTaskStore(),
            routeStore: routes
        )
        let schedule = try #require(await lookup.definition(for: AutomationReference(kind: .schedule, id: task.id)))
        #expect(schedule.name == "Nightly")
        #expect(schedule.generation == 1)
        #expect(schedule.prompt == "summarise it all")
        let webhook = try #require(await lookup.definition(for: AutomationReference(kind: .webhook, id: "deploys")))
        #expect(webhook.generation == 0)
        #expect(webhook.prompt == "Deploy: {__raw__}")
        #expect(await lookup.definition(for: AutomationReference(kind: .schedule, id: "missing")) == nil)
        #expect(await lookup.definition(for: AutomationReference(kind: .webhook, id: "missing")) == nil)
    }
}
