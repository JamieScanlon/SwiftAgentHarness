import Foundation
import Logging
import Testing
@testable import SwiftAgentHarness

private actor RememberingDedupe: TriggerDedupeChecking {
    private var seen: Set<String> = []
    func dedupePeek(key: String) -> Bool { seen.contains(key) }
    func dedupeCheckAndSet(key: String, ttlSeconds: Int) -> Bool { seen.insert(key).inserted }
}

@Suite("Devices: events")
struct DeviceEventTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let connections: DeviceConnections
    private let runtime = FileEventQueueIntegrationTests.CaptureRuntime()

    init() { connections = DeviceConnections(devices: service) }

    private func adapter(perWindow: Int = 100) -> DeviceEventIngressAdapter {
        let logger = Logger(label: "test")
        return DeviceEventIngressAdapter(
            dispatch: TriggerDispatchService(
                activationPolicy: TriggerActivationPolicy(
                    idempotency: TriggerIdempotencyGate(dedupe: RememberingDedupe()),
                    rateLimit: TriggerRateLimitGate(maxPerWindow: perWindow),
                    initiatorBurst: TriggerInitiatorBurstGate(maxPerWindow: 100),
                    auditLog: TriggerAuditLog(logger: logger)
                ),
                sessionRouter: TriggerSessionRouter(sessionIndex: TriggerSessionIndex(createConversation: { _ in UUID() })),
                promptBuilder: TriggerPromptBuilder(),
                runtime: runtime
            ),
            logger: logger
        )
    }

    private func install(_ adapter: DeviceEventIngressAdapter) {
        connections.onEvent.install { await adapter.ingest($0, from: $1) }
    }

    private func app() -> DeviceHost { DeviceHost(capabilities: DeviceCapabilities(), journal: MemoryJournal()) { _ in .init(error: "none") } }

    private func outcomes(_ link: DeviceLink) -> [DeviceEventOutcome] {
        link.sent.compactMap { if case .eventOutcome(_, let outcome) = $0 { outcome } else { nil } }
    }

    @Test("An event is trusted as the owner's device, never as the owner, and less when it carries a stranger's text")
    func mapping() async throws {
        let mac = try await service.enrolled().identity
        let at = Date(timeIntervalSince1970: 1_000)
        let trigger = DeviceEventIngressAdapter.trigger(
            for: DeviceEvent(eventId: "e1", kind: "file", text: "x", occurredAt: at, workspace: "/code"), from: mac, receivedAt: at
        )
        #expect(trigger.id == "device:\(mac.deviceId):e1" && trigger.source == .device)
        #expect(trigger.trust == .knownParty && trigger.initiator.id == mac.deviceId && trigger.initiator.kind == .external)
        #expect(trigger.routingMode == .isolated && trigger.sourceMetadata["workspace"] == "/code")
        #expect(trigger.receivedAt == 1_000_000)
        let conversation = UUID()
        let told = DeviceEventIngressAdapter.trigger(
            for: DeviceEvent(kind: "file", text: "x", conversationId: conversation, fromStranger: true), from: mac
        )
        #expect(told.trust == .unknownParty && told.routingMode == .threaded)
        #expect(told.sourceMetadata["conversationID"] == conversation.uuidString)
    }

    @Test("Events of one kind share a conversation, and devices and kinds don't")
    func sessions() async throws {
        let mac = try await service.enrolled().identity
        let laptop = try await service.enrolled(name: "Laptop").identity
        func key(_ kind: String, _ identity: DeviceSessionIdentity) -> String {
            let trigger = DeviceEventIngressAdapter.trigger(for: DeviceEvent(kind: kind, text: "x"), from: identity)
            return TriggerSessionKeyPrefix.make(source: trigger.source, routingMode: trigger.routingMode, metadata: trigger.sourceMetadata)
        }
        #expect(key("file", mac) == key("file", mac))
        #expect(Set([key("file", mac), key("focus", mac), key("file", laptop)]).count == 3)
    }

    @Test("An event reaches the agent once, however often the device sends it")
    func once() async throws {
        install(adapter())
        let mac = try await service.enrolled().identity
        let app = app()
        let link = DeviceLink(app, as: mac, to: connections)
        await app.report(DeviceEvent(eventId: "e1", kind: "file", text: "report.pdf changed"))
        await waitUntil { outcomes(link).count == 1 }
        await app.report(DeviceEvent(eventId: "e1", kind: "file", text: "report.pdf changed"))
        await waitUntil { outcomes(link).count == 2 }
        #expect(outcomes(link) == [.accepted, .duplicate])
        #expect(await runtime.texts.count == 1)
        #expect(await runtime.texts.first?.contains("report.pdf changed") == true)
    }

    @Test("An event sent while nothing listens, or while offline, arrives with a later connection")
    func resent() async throws {
        let mac = try await service.enrolled().identity
        let app = app()
        await app.report(DeviceEvent(eventId: "offline", kind: "focus", text: "on"))
        let first = DeviceLink(app, as: mac, to: connections)
        await waitUntil { outcomes(first).count == 1 }
        #expect(outcomes(first) == [.unavailable])
        await first.cut()

        install(adapter())
        let second = DeviceLink(app, as: mac, to: connections)
        await waitUntil { outcomes(second).count == 1 }
        #expect(outcomes(second) == [.accepted])
        await second.cut()
        let third = DeviceLink(app, as: mac, to: connections)
        await app.report(DeviceEvent(eventId: "later", kind: "focus", text: "off"))
        await waitUntil { outcomes(third).count == 1 }
        #expect(third.sent.contains(.eventOutcome(eventId: "later", .accepted)))
        #expect(!third.sent.contains { if case .eventOutcome("offline", _) = $0 { true } else { false } })
    }

    @Test("Refused: a device that may only show things, an event that isn't well formed, and more than the limits allow")
    func refused() async throws {
        install(adapter(perWindow: 1))
        let watch = try await service.enrolled(name: "Watch", deviceClass: .watch).identity
        let watchApp = app()
        let watchLink = DeviceLink(watchApp, as: watch, to: connections)
        await watchApp.report(DeviceEvent(kind: "focus", text: "on"))
        await waitUntil { outcomes(watchLink).count == 1 }
        #expect(outcomes(watchLink) == [.refused])
        #expect(await runtime.texts.isEmpty)

        let mac = try await service.enrolled().identity
        let app = app()
        let link = DeviceLink(app, as: mac, to: connections)
        await app.report(DeviceEvent(eventId: "a:b", kind: "file", text: "x"))
        await waitUntil { outcomes(link).count == 1 }
        await app.report(DeviceEvent(eventId: "ok", kind: "file", text: "x"))
        await waitUntil { outcomes(link).count == 2 }
        await app.report(DeviceEvent(eventId: "more", kind: "file", text: "x"))
        await waitUntil { outcomes(link).count == 3 }
        #expect(outcomes(link) == [.refused, .accepted, .refused])
        #expect(!DeviceEvent(kind: "file", text: String(repeating: "x", count: 65 * 1024)).isWellFormed)
        #expect(!DeviceEvent(kind: "", text: "x").isWellFormed)
    }
}
