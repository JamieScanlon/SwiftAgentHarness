import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: notifications")
struct DeviceNotificationTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let connections: DeviceConnections
    private let local = InputSubmitter.localPrincipal

    init() { connections = DeviceConnections(devices: service) }

    private func notifications(_ transport: RecordingTransport) -> [DeviceNotification] {
        transport.sent.compactMap { if case .notification(let one)? = DeviceServerFrame.decode($0) { one } else { nil } }
    }

    private func connect(_ name: String, _ transport: RecordingTransport, active: Bool, quiet: Bool = false) async throws -> UUID {
        let device = try await service.enrolled(name: name, deviceClass: .phone).identity
        let id = try #require(await connections.connect(device, over: transport.transport))
        await connections.receive(.state(.init(foreground: active, idleSeconds: active ? 0 : nil, quiet: quiet)), from: id)
        return id
    }

    private let news = DeviceNotification(.finished, conversationId: UUID(), runId: nil, title: "Nightly build", createdAt: Date(timeIntervalSince1970: 1_000))

    @Test("Only the device in use hears, and in a focus mode it hears quietly")
    func followsAttention() async throws {
        let (inUse, other) = (RecordingTransport(), RecordingTransport())
        _ = try await connect("Phone", inUse, active: true, quiet: true)
        _ = try await connect("Tablet", other, active: false)
        await connections.notify(news, principal: local)
        var quiet = news
        quiet.quiet = true
        #expect(notifications(inUse) == [quiet])
        #expect(notifications(other).isEmpty)
    }

    @Test("With none in use every connected device hears; with none connected the host does")
    func nobodyThere() async throws {
        let pushed = Mutex<[(DeviceNotification, String)]>([])
        connections.onUnreachable.install { notification, principal in pushed.withLock { $0.append((notification, principal)) } }
        let transports = [RecordingTransport(), RecordingTransport()]
        var ids: [UUID] = []
        for (index, transport) in transports.enumerated() { ids.append(try await connect("Device \(index)", transport, active: false)) }
        await connections.notify(news, principal: "account:other")
        #expect(pushed.withLock { $0.map(\.1) } == ["account:other"])
        await connections.notify(news, principal: local)
        #expect(transports.map { notifications($0).count } == [1, 1])
        #expect(pushed.withLock { $0.count } == 1)
        for id in ids { await connections.disconnect(id) }
        await connections.notify(news, principal: local)
        #expect(pushed.withLock { $0.last?.0 } == news)
    }

    @Test("A run is news when nobody started it in person, and only when it ended by itself")
    func whichRuns() {
        func kind(_ origin: RunLaneOriginKind, _ category: ConversationRunTerminalCategory) -> DeviceNotification.Kind? {
            DeviceNotification.kind(forRunFrom: origin, ending: ConversationRunTerminalReason(category: category))
        }
        for origin in [RunLaneOriginKind.trigger(.cron), .pendingCompletionResume] {
            #expect(kind(origin, .naturalStop) == .finished)
            #expect(kind(origin, .failure) == .failed)
            #expect(kind(origin, .boundedStop) == .failed)
            #expect(kind(origin, .externalCancellation) == nil)
        }
        for origin in [RunLaneOriginKind.interactive, .subagentSpawn, .planExitDenialResume] { #expect(kind(origin, .naturalStop) == nil) }
    }

    @Test("A wake is news after a real wait that no person ended")
    func whichWakes() {
        let now = Date()
        func park(_ kind: ParkKind, signals: [String] = [], waited: TimeInterval = 600) -> ParkRecord {
            ParkRecord(
                runId: UUID(), toolCallIds: ["t"], kind: kind, wake: ParkWakeSources(signals: signals), deadline: now, onInput: .wait,
                parkedAt: now.addingTimeInterval(-waited)
            )
        }
        #expect(park(.tool, signals: ["ci"]).isNewsWhenWoken(.signal, at: now))
        #expect(park(.tool).isNewsWhenWoken(.until, at: now))
        #expect(park(.pause).isNewsWhenWoken(.until, at: now))
        #expect(!park(.tool, waited: 5).isNewsWhenWoken(.until, at: now))
        #expect(!park(.pause).isNewsWhenWoken(.signal, at: now))
        #expect(!park(.approval).isNewsWhenWoken(.signal, at: now))
        #expect(!park(.tool).isNewsWhenWoken(.superseded, at: now))
        #expect(!park(.tool, signals: [DeviceCalls.signalKey("c")]).isNewsWhenWoken(.signal, at: now))
    }

    @Test("A trigger's finished run reaches the owner's device, and a message typed by the owner doesn't", arguments: [true, false])
    func throughARun(fromTrigger: Bool) async throws {
        let gateway = try await RestartRecoveryStore().boot(createConversation: true)
        let phone = try await gateway.host.devices.enrolled(name: "Phone", deviceClass: .phone).identity
        let transport = RecordingTransport()
        let connection = await gateway.host.deviceConnections.connect(phone, over: transport.transport)
        #expect(connection != nil)
        let id = try await gateway.conversationID()
        let outcome = try await gateway.runtime.appendInput(AppendInputCommand(
            conversationID: id, text: "check the mail", submitter: InputAdmissionHost.submitter("account-alice"),
            configuration: AgentRuntimeTurnConfiguration(
                originSurface: fromTrigger ? "cron" : InteractiveSurfaceID.rest, runLaneOrigin: fromTrigger ? .trigger(.cron) : .interactive
            )
        ))
        if let stream = outcome.stream { for await _ in stream.partialContent {} }
        await gateway.awaitIdle(id)
        if fromTrigger { await waitUntil { !notifications(transport).isEmpty } }
        #expect(notifications(transport).map(\.kind) == (fromTrigger ? [.finished] : []))
        #expect(notifications(transport).allSatisfy { $0.conversationId == id && $0.title == "check the mail" })
    }

    @Test("Background work that finishes is news for the owner's conversation, and a sub-agent's isn't")
    func backgroundWork() async throws {
        let gateway = try await RestartRecoveryStore().boot(createConversation: true)
        let phone = try await gateway.host.devices.enrolled(name: "Phone", deviceClass: .phone).identity
        let transport = RecordingTransport()
        let connection = await gateway.host.deviceConnections.connect(phone, over: transport.transport)
        #expect(connection != nil)
        let id = try await gateway.conversationID()
        let child = try await gateway.runtime.deps.persistenceDomain.createIsolatedSubAgent(
            parentConversationID: id, selectedModel: section6Model(), userSystemPrompt: "s", interactionMode: .chat
        )
        let orchestrator = await gateway.host.services.orchestratorSessionRuntimeService
        await orchestrator.resumeAfterDelegateCompletionIfIdle(conversationID: child.id)
        // A chat conversation doesn't start a run for it, so this is the only word the owner gets.
        await orchestrator.resumeAfterDelegateCompletionIfIdle(conversationID: id)
        #expect(notifications(transport).map(\.conversationId) == [id])
        #expect(notifications(transport).map(\.kind) == [.finished])
    }
}
