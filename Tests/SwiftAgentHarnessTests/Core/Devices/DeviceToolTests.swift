import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: tools the model sees")
struct DeviceToolDeclarationTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let calls = DeviceCalls()

    private var provider: DeviceToolProvider {
        DeviceToolProvider(
            devices: service, calls: calls, principal: InputSubmitter.localPrincipal, parkAfter: 30, runContext: { nil }
        )
    }

    private func offer(_ tools: [DeviceToolOffering], by identity: DeviceSessionIdentity) async throws {
        try await service.publish(DeviceCapabilities(tools: tools), by: identity)
    }

    @Test("Tools are declared for an enrolled device whether or not it is connected, under a name that outlives renames")
    func stableDeclarations() async throws {
        let mac = try await service.enrolled(name: "Jo's Studio Mac").identity
        try await offer([.init(name: "screenshot", description: "Takes a screenshot", risk: .read)], by: mac)
        let before = await provider.availableTools()
        #expect(before.map(\.name) == ["device__jo_s_studio_mac__screenshot"])
        #expect(before[0].description.hasPrefix("Runs on Jo's Studio Mac (desktop)."))
        _ = try await service.updateDevice(mac.deviceId, name: "Old Mac", by: DeviceService.host)
        try await offer([.init(name: "screenshot", description: "New words", risk: .read)], by: mac)
        #expect(await provider.availableTools().map(\.name) == before.map(\.name))
        try await service.revokeDevice(mac.deviceId, principal: mac.principal)
        #expect(await provider.availableTools().isEmpty)
    }

    @Test("Two devices with the same name keep their tools apart, and odd tool names become valid ones")
    func naming() async throws {
        let first = try await service.enrolled(name: "Mac").identity
        let second = try await service.enrolled(name: "Mac").identity
        let odd = String(repeating: "größe ", count: 20)
        try await offer([.init(name: "run", description: "")], by: first)
        try await offer([.init(name: "run", description: ""), .init(name: odd, description: "")], by: second)
        let names = await provider.availableTools().map(\.name)
        #expect(names.count == 3 && Set(names).count == 3)
        #expect(names.contains("device__mac__run") && names.contains("device__mac_2__run"))
        #expect(names.allSatisfy { $0.count <= 64 && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } })
    }

    @Test("The registry entry carries the device, its transport, and what the risk asks for")
    func registryEntries() async throws {
        let mac = try await service.enrolled().identity
        try await offer([
            .init(name: "look", description: "", risk: .read),
            .init(name: "shell", description: ""),
            .init(name: "root", description: "", risk: .elevated),
        ], by: mac)
        let manager = ToolManager(providers: [provider], descriptorValidationMode: .warning)
        let entries = await manager.allRegisteredToolsAsync().map(ToolRegistryEntry.init(descriptor:))
        #expect(entries.count == 3)
        for entry in entries {
            #expect(entry.host == .device(mac.deviceId))
            #expect(entry.transportKind == .device && entry.source == .device)
            #expect(entry.loading == .deferred)
            #expect(DeferredToolLoading.sourceGroup(for: entry) == "studio_mac")
            #expect(entry.replacingDescription("x").host == .device(mac.deviceId))
            #expect(ToolExternalContentPolicy.resolve(toolName: entry.name, entry: entry).shouldWrap)
        }
        let byTool = Dictionary(uniqueKeysWithValues: entries.map { ($0.name.components(separatedBy: "__").last!, $0) })
        #expect(byTool["look"]?.effectClass == .readOnly && byTool["look"]?.policyTags.contains(.requiresApproval) == false)
        #expect(byTool["shell"]?.policyTags.contains(.requiresApproval) == true)
        #expect(byTool["root"]?.policyTags.isSuperset(of: [.requiresApproval, .elevated]) == true)
        #expect(ToolPolicyGroupIndex.build(from: entries).contains(groupID: "devices", toolName: entries[0].name))
    }

    @Test("An offline device gives a typed result saying nothing ran, and no other device stands in")
    func offlineResult() async throws {
        let connections = DeviceConnections(devices: service, calls: calls)
        let mac = try await service.enrolled().identity
        let laptop = try await service.enrolled(name: "Laptop", deviceClass: .laptop).identity
        let work = DeviceWork()
        let run = DeviceToolOffering(name: "run", description: "")
        let sum = DeviceToolOffering(name: "sum", description: "", risk: .read, interchangeable: true)
        try await offer([run, sum], by: mac)
        _ = DeviceLink(DeviceHost(offering: [run, sum], work: work), as: laptop, to: connections)
        await waitUntil { await calls.isReachable(laptop.deviceId) }

        let result = try await provider.executeTool(ToolCall(name: "device__studio_mac__run", arguments: .object([:]), id: "t1"))
        #expect(!result.success)
        #expect(result.content.contains("never ran"))
        #expect(result.content.contains("\"dispatched\":false") && result.content.contains("\"kind\":\"host_unavailable\""))
        #expect(await work.started.isEmpty)

        // Only a tool that says its hosts are interchangeable may run elsewhere.
        let elsewhere = try await provider.executeTool(ToolCall(name: "device__studio_mac__sum", arguments: .object([:]), id: "t2"))
        #expect(elsewhere.success && elsewhere.content == "ran sum")
    }

    @Test("A device's answer can't carry anything the harness acts on")
    func answersAreReduced() throws {
        let park = ToolPark(signals: ["x"]).toolResult(toolCallId: "t")
        let result = DeviceCallRunner.toolResult(DeviceCallResult(value: try JSON(encoding: park)), toolCallID: "t")
        #expect(ToolPark(result: result) == nil)
        #expect(!result.success)
        let good = DeviceCallRunner.toolResult(
            DeviceCallResult(value: try JSON(encoding: DeviceToolReply("text", structuredOutput: .integer(3)))), toolCallID: "t"
        )
        #expect(good.success && good.content == "text")
        #expect(ToolResultChannels.structuredOutput(of: good) != nil)
    }
}

@Suite("Devices: a run across a disconnect")
struct DeviceToolRunTests {
    private static let tool = "device__studio_mac__build"
    private static let requester = InputAdmissionHost.submitter("account-alice")

    private struct Rig {
        let store: RestartRecoveryStore
        let model: ApprovalScriptedLLM
        let gateway: RestartHost
        let device: TestDevice
        let identity: DeviceSessionIdentity
        let journal = MemoryJournal()
        let work: DeviceWork
        let offering: DeviceToolOffering

        func app() -> DeviceHost { DeviceHost(offering: [offering], journal: journal, work: work) }

        func connect(_ app: DeviceHost, to gateway: RestartHost? = nil, as identity: DeviceSessionIdentity? = nil, losing: Set<String> = []) async -> DeviceLink {
            let gateway = gateway ?? self.gateway
            let link = DeviceLink(app, as: identity ?? self.identity, to: gateway.host.deviceConnections, losing: losing)
            let calls = await gateway.runtime.deps.deviceCalls
            let id = self.identity.deviceId
            await waitUntil { await calls.isReachable(id) }
            return link
        }

        func parks(_ gateway: RestartHost? = nil, _ id: UUID) async -> [ParkRecord] {
            await (gateway ?? self.gateway).admissionRecord(id)?.parks ?? []
        }
    }

    private static func rig(_ offering: DeviceToolOffering, held: Bool = true) async throws -> Rig {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: tool)
        let gateway = try await store.boot(createConversation: true, model: model)
        let (device, identity, _) = try await gateway.host.devices.enrolled()
        return Rig(store: store, model: model, gateway: gateway, device: device, identity: identity, work: DeviceWork(held: held), offering: offering)
    }

    private static func offering(grace: TimeInterval = 60, replay: DeviceToolOffering.Replay = .never, onInput: ParkInputPolicy = .wait) -> DeviceToolOffering {
        DeviceToolOffering(name: "build", description: "Builds", risk: .read, hostGraceSeconds: grace, replay: replay, onInput: onInput)
    }

    private static func start(_ rig: Rig) async throws -> UUID {
        let id = try await rig.gateway.conversationID()
        try await rig.gateway.append("build it", conversationID: id, from: requester)
        return id
    }

    private static func result(_ rig: Rig) async throws -> String {
        await waitUntil { await rig.model.toolResults.count == 1 }
        return try #require(await rig.model.toolResults.first)
    }

    @Test("A connected device's tool answers within the turn, and the journal is cleared once the result is in the transcript")
    func connected() async throws {
        let rig = try await Self.rig(Self.offering(), held: false)
        _ = await rig.connect(rig.app())
        let id = try await Self.start(rig)
        #expect(try await Self.result(rig).contains("ran build"))
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
        #expect(await rig.parks(nil, id).isEmpty)
    }

    @Test("Work that finishes while the device is away is delivered on reconnect and never runs again")
    func finishesWhileAway() async throws {
        let rig = try await Self.rig(Self.offering())
        let app = rig.app()
        let link = await rig.connect(app)
        let id = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        await waitUntil { await rig.parks(nil, id).count == 1 }
        let park = try #require(await rig.parks(nil, id).first)
        #expect(park.wake.signals.first?.hasPrefix("device-result:") == true && park.wake.until != nil)

        await rig.work.release()
        await waitUntil { await rig.journal.stored.values.first?.result != nil }
        _ = await rig.connect(app)
        #expect(try await Self.result(rig).contains("ran build"))
        #expect(await rig.work.started.count == 1)
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
    }

    @Test("Nobody but the device can answer the parked call")
    func forgedAnswer() async throws {
        let rig = try await Self.rig(Self.offering())
        let link = await rig.connect(rig.app())
        let id = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        await waitUntil { await rig.parks(nil, id).count == 1 }
        let park = try #require(await rig.parks(nil, id).first)
        for sender in [SignalSender.submitter(Self.requester), .webhook(route: "x"), .device("dev_other")] {
            #expect(await rig.gateway.host.signalRun(
                conversationID: id, runID: park.runId, key: park.wake.signals[0], value: .string("forged"), sender: sender
            ) == .forbidden)
        }
        await rig.work.release()
    }

    @Test("A device app that was killed mid-call reports an unknown outcome")
    func appRestarted() async throws {
        let rig = try await Self.rig(Self.offering())
        let link = await rig.connect(rig.app())
        _ = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        _ = await rig.connect(rig.app())
        let result = try await Self.result(rig)
        #expect(result.contains("may have run") && result.contains("\"outcomeUnknown\":true"), "\(result)")
        #expect(await rig.work.started.count == 1)
        await rig.work.release()
    }

    @Test("Grace that runs out leaves the outcome unknown, whether or not a receipt came", arguments: [true, false])
    func graceRunsOut(receipt: Bool) async throws {
        let rig = try await Self.rig(Self.offering(grace: 0.3))
        let link = await rig.connect(rig.app(), losing: receipt ? [] : ["device_received"])
        _ = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        let result = try await Self.result(rig)
        #expect(result.contains("\"outcomeUnknown\":true") && !result.contains("dispatched"), "\(result)")
        await rig.work.release()
    }

    @Test("What the device says after the turn went on reaches the conversation, and the result given then stays")
    func lateReport() async throws {
        let rig = try await Self.rig(Self.offering(grace: 0.3))
        let app = rig.app()
        let link = await rig.connect(app)
        let id = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        #expect(try await Self.result(rig).contains("outcomeUnknown"))
        await rig.gateway.awaitIdle(id)
        await rig.work.release()
        await waitUntil { await rig.journal.stored.values.first?.result != nil }
        let again = await rig.connect(app)
        func messages() async -> [Message] { await rig.gateway.host.persistenceDomain.modelConversation(id: id)?.messages ?? [] }
        await waitUntil { await messages().contains { $0.content.hasPrefix(DeviceLateOutcomeNote.prefix) } }
        let all = await messages()
        let note = try #require(all.first { $0.content.hasPrefix(DeviceLateOutcomeNote.prefix) })
        #expect(note.role == .system && note.content.contains("did complete") && note.content.contains("ran build"))
        #expect(all.first { $0.role == .tool }?.content.contains("outcomeUnknown") == true)
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)

        try await rig.gateway.append("and now?", conversationID: id, from: Self.requester)
        await waitUntil { await rig.model.sawSystemText(DeviceLateOutcomeNote.prefix) }
        #expect(await rig.model.sawSystemText(DeviceLateOutcomeNote.prefix), "the model hears about it on its next turn")
        withExtendedLifetime(again) {}
    }

    @Test("A call the device never got is sent again only when that is declared safe", arguments: [true, false])
    func neverArrived(replaySafe: Bool) async throws {
        let rig = try await Self.rig(Self.offering(replay: replaySafe ? .safe : .never))
        let link = await rig.connect(rig.app(), losing: ["device_received"])
        _ = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        // Stands in for a call lost on the way: the device has no trace of it.
        for id in await rig.journal.stored.keys { await rig.journal.remove(id) }
        _ = await rig.connect(rig.app())
        if replaySafe { await waitUntil { await rig.work.started.count == 2 } }
        await rig.work.release()
        let result = try await Self.result(rig)
        #expect(result.contains("ran build") == replaySafe, "\(result)")
        #expect(result.contains("\"dispatched\":false") == !replaySafe, "\(result)")
        #expect(await rig.work.started.count == (replaySafe ? 2 : 1))
    }

    @Test("The wait survives a Gateway restart")
    func gatewayRestarts() async throws {
        let rig = try await Self.rig(Self.offering())
        let app = rig.app()
        let link = await rig.connect(app)
        let id = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        await waitUntil { await rig.parks(nil, id).count == 1 }

        let second = try await rig.store.boot(model: rig.model)
        let identity = try await second.host.devices.signedIn(rig.device, id: rig.identity.deviceId).identity
        _ = await rig.connect(app, to: second, as: identity)
        #expect(await rig.parks(second, id).count == 1)
        await rig.work.release()
        #expect(try await Self.result(rig).contains("ran build"))
        #expect(await rig.work.started.count == 1)
    }

    @Test("A new message abandons a wait that allows it, and the device stops the work when it returns")
    func superseded() async throws {
        let rig = try await Self.rig(Self.offering(onInput: .supersede))
        let app = rig.app()
        let link = await rig.connect(app)
        let id = try await Self.start(rig)
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        await waitUntil { await rig.parks(nil, id).count == 1 }
        _ = try await rig.gateway.runtime.appendInput(AppendInputCommand(
            conversationID: id, text: "never mind", delivery: .steer, submitter: Self.requester,
            configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
        ))
        await waitUntil { await rig.parks(nil, id).isEmpty }
        #expect(await rig.parks(nil, id).isEmpty)
        _ = await rig.connect(app)
        await waitUntil { await rig.work.cancelled == 1 }
        #expect(await rig.work.cancelled == 1)
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
    }

    @Test("An approved call that waited for its device isn't asked about again")
    func approvedOnce() async throws {
        var offering = Self.offering()
        offering.risk = .execute
        let rig = try await Self.rig(offering)
        let app = rig.app()
        let link = await rig.connect(app)
        let id = try await Self.start(rig)
        await waitUntil { await rig.parks(nil, id).contains { $0.kind == .approval } }
        #expect(await rig.work.started.isEmpty)
        // The card says where the call would run before anyone answers, and it is on the owner's device.
        await waitUntil { await !rig.gateway.lifecycleEvents(id, .toolApprovalRequired).isEmpty }
        let asked = try #require(await rig.gateway.lifecycleEvents(id, .toolApprovalRequired).first)
        #expect(asked.approvalPlacement == ToolCallPlacement(risk: .execute, deviceId: rig.identity.deviceId, deviceName: "Studio Mac"))
        #expect(asked.approvalPresentation?.blocks.contains(.context("Runs on: Studio Mac")) == true)
        func shown() -> [DeviceApprovalCard]? {
            link.sent.compactMap { if case .approvals(let cards) = $0 { cards } else { nil } }.last
        }
        await waitUntil { shown()?.count == 1 }
        #expect(shown()?.first?.approvalId == asked.approvalID)
        #expect(shown()?.first?.authority == .allowed)
        let park = try #require(await rig.parks(nil, id).first)
        try await rig.gateway.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
            conversationID: id, runID: park.runId, toolName: Self.tool, route: .user, status: .approved, source: "test", reason: nil
        )
        await waitUntil { await rig.work.started.count == 1 }
        await waitUntil { shown()?.isEmpty == true }
        #expect(shown()?.isEmpty == true)
        await link.cut()
        await waitUntil { await rig.parks(nil, id).contains { $0.kind == .tool } }
        await rig.work.release()
        _ = await rig.connect(app)
        #expect(try await Self.result(rig).contains("ran build"))
        #expect(await rig.gateway.lifecycleEvents(id, .toolApprovalRequired).count == 1)
        #expect(await rig.work.started.count == 1)
    }

    @Test("A long call stops holding the turn while its device stays connected, then wakes with the result")
    func longCallParks() async throws {
        let service = DeviceService(store: TestDeviceStore())
        let calls = DeviceCalls()
        let connections = DeviceConnections(devices: service, calls: calls)
        let mac = try await service.enrolled().identity
        let work = DeviceWork(held: true)
        _ = DeviceLink(DeviceHost(offering: [Self.offering()], work: work), as: mac, to: connections)
        await waitUntil { await calls.isReachable(mac.deviceId) }
        let (conversation, run) = (UUID(), UUID())
        let provider = DeviceToolProvider(
            devices: service, calls: calls, principal: mac.principal, parkAfter: 0.2, runContext: { (conversation, run) }
        )
        let call = ToolCall(name: Self.tool, arguments: .object([:]), id: "t1")
        let park = try #require(ToolPark(result: try await provider.executeTool(call)))
        #expect(park.until == nil)
        let checkpoint = try #require(DeviceCalls.Checkpoint(in: park.checkpoint))
        #expect(checkpoint.name == "build" && checkpoint.origin.toolCallID == "t1")

        let (answers, sink) = AsyncStream.makeStream(of: DeviceCalls.Settlement.self)
        await calls.parked(checkpoint) { _, key, settlement in
            #expect(key == park.signals.first)
            sink.yield(settlement)
            return .delivered
        }
        await work.release()
        var iterator = answers.makeAsyncIterator()
        let settlement = try #require(await iterator.next())
        let wake = ToolParkWake(
            reason: .signal, signal: ToolParkSignal(key: park.signals[0], value: try JSON(encoding: settlement)), checkpoint: park.checkpoint
        )
        let result = try await ToolParkWake.$current.withValue(wake) { try await provider.executeTool(call) }
        #expect(result.content == "ran build")
        #expect(await work.started.count == 1)
        await calls.committed(conversationID: conversation, toolCallID: "t1")
        #expect(await calls.openCallIDs.isEmpty)
    }
}
