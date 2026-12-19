import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: what a turn is told about them")
struct DeviceTurnNoteTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
    private let utc = TimeZone(identifier: "UTC")!

    private func attended(_ deviceClass: DeviceClass, name: String = "Phone") -> AttentionPayload.Attended {
        .init(deviceId: "d", name: name, deviceClass: deviceClass, since: now, quiet: false)
    }

    @Test("It says who can be reached, since when not, and what time it is when that matters")
    func availability() {
        let away = DeviceTurnNote.Host(name: "Studio Mac", presence: .offline, lastSeenAt: now.addingTimeInterval(-50 * 60))
        let there = DeviceTurnNote.Host(name: "Phone", presence: .backgrounded)
        #expect(DeviceTurnNote(hosts: [away, there], now: now, timeZone: utc).text
            == "Devices: Studio Mac offline since 07:10; Phone online. It is 08:00 now.")
        #expect(DeviceTurnNote(hosts: [there], now: now, timeZone: utc).text == "Devices: Phone online.")
        let longGone = DeviceTurnNote.Host(name: "Old\n Mac", presence: .offline, lastSeenAt: now.addingTimeInterval(-86_400))
        #expect(DeviceTurnNote(hosts: [longGone], now: now, timeZone: utc).text
            == "Devices: Old Mac offline since 2027-01-14 08:00. It is 08:00 now.")
        #expect(DeviceTurnNote(hosts: [.init(name: "New", presence: .offline)], now: now, timeZone: utc).text
            == "Devices: New offline. It is 08:00 now.")
        #expect(DeviceTurnNote(hosts: [], now: now).text == nil)
    }

    @Test("It names the device in use and says what its size asks for", arguments: DeviceClass.allCases)
    func attention(deviceClass: DeviceClass) throws {
        let text = try #require(DeviceTurnNote(attended: attended(deviceClass), hosts: [], now: now).text)
        #expect(text.hasPrefix("The person is using Phone (\(deviceClass.rawValue))."))
        #expect(text.contains("answer") == [.watch, .phone].contains(deviceClass))
    }

    @Test("Only devices that offer something are listed, and a sub-agent isn't told where the person is")
    func fromConnections() async throws {
        let service = DeviceService(store: TestDeviceStore())
        let connections = DeviceConnections(devices: service)
        let local = InputSubmitter.localPrincipal
        #expect(await connections.turnNote(principal: local, includesAttention: true) == nil)
        let mac = try await service.enrolled().identity
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone).identity
        try await service.publish(DeviceCapabilities(tools: [.init(name: "build", description: "")]), by: mac)
        let id = try #require(await connections.connect(phone, over: RecordingTransport().transport))
        await connections.receive(.state(.init(foreground: true, idleSeconds: 0)), from: id)
        let note = try #require(await connections.turnNote(principal: local, includesAttention: true))
        #expect(note.contains("The person is using Phone (phone)") && note.contains("Devices: Studio Mac offline since "))
        #expect(await connections.turnNote(principal: local, includesAttention: false)?.contains("The person") == false)
        #expect(await connections.turnNote(principal: "account:other", includesAttention: true) == nil)
    }

    @Test("The model gets the note with the turn")
    func throughATurn() async throws {
        let gateway = try await RestartRecoveryStore().boot(createConversation: true)
        let watch = try await gateway.host.devices.enrolled(name: "Wrist", deviceClass: .watch).identity
        let connections = gateway.host.deviceConnections
        let id = try #require(await connections.connect(watch, over: RecordingTransport().transport))
        await connections.receive(.state(.init(foreground: true, idleSeconds: 0)), from: id)
        try await gateway.append("hi", conversationID: try await gateway.conversationID())
        await waitUntil(timeoutMS: 10_000) { await !gateway.llm.requests.isEmpty }
        let prompt = try #require(await gateway.llm.requests.first)
        let carriers = prompt.filter { TurnContextCarrier.isCarrier($0) && $0.content.contains(HarnessInjectedMessagePrefixes.devices) }
        #expect(carriers.count == 1 && carriers.first?.content.contains("using Wrist (watch)") == true)
        #expect(prompt.last?.id == carriers.first?.id, "it has to come after everything that can be cached")
    }
}

@Suite("Devices: availability and latency")
struct DeviceHealthTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Availability is the share of the time it took calls")
    func availability() {
        var track = DeviceHealthTrack()
        #expect(track.health(of: "d", at: start).availability == nil)
        track.joined(at: start)
        #expect(track.health(of: "d", at: start) == DeviceHealth(deviceId: "d", since: start, isReachable: true, availability: 1, drops: 0, calls: []))
        track.joined(at: start + 10)
        track.left(at: start + 60)
        track.left(at: start + 70)
        #expect(track.health(of: "d", at: start + 240).availability == 0.25)
        track.joined(at: start + 240)
        let health = track.health(of: "d", at: start + 300)
        #expect(health.availability == 0.4 && health.drops == 1 && health.isReachable)
    }

    @Test("Endings are counted by kind, and latency follows the latest answers")
    func calls() {
        var track = DeviceHealthTrack()
        let ok = DeviceCalls.Settlement.result(.init(value: .boolean(true)))
        for _ in 0..<200 { track.ended(.tool, as: ok, after: 9, at: start) }
        for second in 1...100 { track.ended(.tool, as: ok, after: Double(second) / 100, at: start) }
        track.ended(.tool, as: .result(.init(error: "no")), after: 0.5, at: start)
        for ending in [DeviceCalls.Settlement.notDispatched, .notReceived, .outcomeUnknown] { track.ended(.model, as: ending, after: 5, at: start) }
        let calls = track.health(of: "d", at: start).calls
        #expect(calls.map(\.kind) == [.model, .tool])
        #expect(calls[0].unavailable == 2 && calls[0].interrupted == 1 && calls[0].latencyMsP50 == nil)
        #expect(calls[1].answered == 300 && calls[1].failed == 1)
        #expect(calls[1].latencyMsP50 == 500 && calls[1].latencyMsP95 == 950)
    }

    @Test("Real calls are counted once each, whatever becomes of them")
    func counted() async throws {
        let clock = DeviceTestClock()
        let service = DeviceService(store: TestDeviceStore())
        let calls = DeviceCalls(now: { clock.now })
        let connections = DeviceConnections(devices: service, calls: calls)
        let mac = try await service.enrolled().identity
        func invoke() async throws -> DeviceInvokeResult {
            try await calls.invoke(mac.deviceId, kind: .tool, name: "build", arguments: .object([:]), deadline: Date() + 30)
        }
        _ = try await invoke()
        let work = DeviceWork()
        let host = DeviceHost(offering: [.init(name: "build", description: "")], work: work)
        let link = DeviceLink(host, as: mac, to: connections)
        await waitUntil { await calls.isReachable(mac.deviceId) }
        _ = try await invoke()
        clock.advance(by: 100)
        let held = DeviceWork(held: true)
        let busy = DeviceHost(offering: [.init(name: "build", description: "")], work: held)
        await link.cut()
        let second = DeviceLink(busy, as: mac, to: connections)
        await waitUntil { await calls.isReachable(mac.deviceId) }
        async let interrupted = invoke()
        await waitUntil { await held.started.count == 1 }
        // The receipt may still be on its way.
        await waitUntil { second.sent.contains { if case .invoke = $0 { true } else { false } } }
        try await Task.sleep(for: .milliseconds(50))
        await second.cut()
        _ = try await interrupted
        let health = await connections.health(of: mac.deviceId)
        let counts = try #require(health.calls.first)
        #expect(health.calls.count == 1)
        #expect(counts.answered == 1 && counts.failed == 0 && counts.unavailable == 1 && counts.interrupted == 1)
        #expect(health.drops == 2 && !health.isReachable && health.availability == 1)
        await held.release()
    }
}

@Suite("Devices: events name the machine")
struct DeviceEventHostTests {
    private static let tool = "device__studio_mac__build"

    @Test("A device tool's events, audit rows and spans carry the device, and the run's own carry the Gateway")
    func deviceTool() async throws {
        let model = ApprovalScriptedLLM(callToolName: Self.tool)
        let gateway = try await RestartRecoveryStore().boot(createConversation: true, model: model)
        let mac = try await gateway.host.devices.enrolled().identity
        let work = DeviceWork()
        let link = DeviceLink(
            DeviceHost(offering: [.init(name: "build", description: "Builds", risk: .read)], work: work), as: mac, to: gateway.host.deviceConnections
        )
        let calls = await gateway.runtime.deps.deviceCalls
        await waitUntil { await calls.isReachable(mac.deviceId) }
        let id = try await gateway.conversationID()
        try await gateway.append("build it", conversationID: id)
        await waitUntil(timeoutMS: 10_000) { await !gateway.lifecycleEvents(id, .turnCompleted).isEmpty }
        for name in [RuntimeLifecycleEventName.toolCallStarted, .toolCallCompleted] {
            let events = await gateway.lifecycleEvents(id, name).filter { $0.toolName == Self.tool }
            #expect(events.map(\.deviceId) == [mac.deviceId], "\(name)")
        }
        for name in [RuntimeLifecycleEventName.turnStarted, .modelCallStarted, .modelCallCompleted, .turnCompleted] {
            let events = await gateway.lifecycleEvents(id, name)
            #expect(!events.isEmpty && events.allSatisfy { $0.deviceId == "gateway" }, "\(name)")
        }
        let rows = await gateway.runtime.deps.persistenceDomain.loadConversationEventsWithFrontier(conversationID: id).0
            .compactMap { ConversationEventCodec.decode(ToolAuditLifecycleEventPayload.self, from: $0.payloadJSON) }
            .filter { $0.toolName == Self.tool && $0.name == .toolCallCompleted }
        #expect(rows.map(\.deviceId) == [mac.deviceId])
        let spans = await gateway.host.traceSnapshotForConversationAPI(conversationID: id).spans
        #expect(spans.filter { $0.attributes?["toolName"] == Self.tool }.allSatisfy { $0.attributes?["deviceId"] == mac.deviceId })
        #expect(spans.contains { $0.attributes?["deviceId"] == "gateway" })
        withExtendedLifetime(link) {}
    }

    @Test("A file tool's events name the workspace's device, and an elevated command's the machine it escapes to")
    func workspaceTools() async throws {
        let policy = ToolPolicyConfiguration(approvalRequiredToolNames: [], elevatedPath: .device("dev_escape"))
        let gateway = try await RestartRecoveryStore().boot(createConversation: true, toolPolicy: policy)
        let mac = try await gateway.host.devices.enrolled().identity
        try await gateway.host.devices.publish(DeviceCapabilities(workspaces: [.init(root: "/code")]), by: mac)
        let onGateway = try await gateway.conversationID()
        let onMac = try await gateway.host.createConversation(
            with: section6Model(), userSystemPrompt: "s", workspace: WorkspaceRef(deviceId: mac.deviceId, root: "/code")
        )
        func host(_ name: RuntimeLifecycleEventName, _ tool: String?, in id: UUID, asking: ToolCallPlacement? = nil) async -> String? {
            let call = UUID().uuidString
            var event = RuntimeLifecycleEventPayload(name: name, conversationID: id, toolName: tool, toolCallID: call)
            event.approvalPlacement = asking
            await gateway.host.runtimeLifecyclePublicationService.publishRuntimeLifecycleWithFanout(event)
            return await gateway.lifecycleEvents(id, name).first { $0.toolCallID == call }?.deviceId
        }
        #expect(await host(.toolCallStarted, "read_file", in: onMac) == mac.deviceId)
        #expect(await host(.toolCallStarted, "read_file", in: onGateway) == "gateway")
        #expect(await host(.toolCallStarted, "memory_search", in: onMac) == "gateway")
        #expect(await host(.toolElevatedExecuted, "bash", in: onMac) == "dev_escape")
        #expect(await host(.toolApprovalRequired, "read_file", in: onGateway, asking: .init(risk: .read, deviceId: "dev_asked")) == "dev_asked")
        #expect(await host(.toolCallStarted, "device__gone__build", in: onMac) == nil, "nobody offers it, so nobody can say where it ran")
    }
}
