import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: reports that come after the outcome was given as unknown")
struct DeviceLateCallTests {
    /// Collects what conversations are told, and can ask for patience.
    private final class Listener: Sendable {
        private struct State {
            var heard: [(record: DeviceCallRecord, outcome: String)] = []
            var isBusy = false
            var refused = 0
        }

        private let state = Mutex(State())
        var heard: [(record: DeviceCallRecord, outcome: String)] { state.withLock { $0.heard } }
        var refused: Int { state.withLock { $0.refused } }
        var isBusy: Bool {
            get { state.withLock { $0.isBusy } }
            set { state.withLock { $0.isBusy = newValue } }
        }

        func listen(to calls: DeviceCalls) {
            calls.onLateOutcome.install { [self] record, outcome, runID in
                state.withLock { state in
                    guard !state.isBusy || runID != nil else {
                        state.refused += 1
                        return false
                    }
                    let text = switch outcome {
                    case .completed(let result): result.error ?? "completed"
                    case .neverArrived: "never arrived"
                    case .stillUnknown: "still unknown"
                    }
                    state.heard.append((record, text))
                    return true
                }
            }
        }
    }

    private struct Rig {
        let store = TestDeviceStore()
        let journal = MemoryJournal()
        let work = DeviceWork(held: true)
        let listener = Listener()
        let service: DeviceService
        let calls: DeviceCalls
        let connections: DeviceConnections
        let mac: DeviceSessionIdentity
        let conversation = UUID()

        init() async throws {
            service = DeviceService(store: store)
            calls = DeviceCalls(store: store)
            connections = DeviceConnections(devices: service, calls: calls)
            mac = try await service.enrolled().identity
            listener.listen(to: calls)
        }

        func app() -> DeviceHost {
            DeviceHost(offering: [.init(name: "build", description: "")], journal: journal, work: work)
        }

        func connect(_ app: DeviceHost, calls: DeviceCalls? = nil, connections: DeviceConnections? = nil) async -> DeviceLink {
            let link = DeviceLink(app, as: mac, to: connections ?? self.connections)
            await waitUntil { await (calls ?? self.calls).isReachable(mac.deviceId) }
            return link
        }

        func runner() -> DeviceCallRunner {
            let run = UUID()
            return DeviceCallRunner(devices: service, calls: calls, parkAfter: 30) { (conversation, run) }
        }

        /// Runs a call whose device goes away in the middle, up to the result that says nobody knows.
        func loseTrack(of app: DeviceHost, id: String = "t1") async throws {
            let link = await connect(app)
            let (count, device) = (await work.started.count, try await service.device(mac.deviceId)!)
            let call = Task { try await runner().run(
                kind: .tool, name: "build", arguments: .object([:]), toolCallID: id, on: device, limits: .init(hostGrace: 60)
            ) }
            await waitUntil { await work.started.count == count + 1 }
            await link.cut()
            let park = try #require(ToolPark(result: try await call.value))
            // The wait ran out with the device still away.
            let wake = ToolParkWake(reason: .until, signal: nil, checkpoint: park.checkpoint)
            let result = try await ToolParkWake.$current.withValue(wake) {
                try await runner().run(
                    kind: .tool, name: "build", arguments: .object([:]), toolCallID: id, on: device, limits: .init(hostGrace: 60)
                )
            }
            #expect(result.content.contains("\"outcomeUnknown\":true"), "\(result.content)")
            await calls.committed(conversationID: conversation, toolCallID: id)
        }
    }

    @Test("A call that finished while nobody waited is reported on reconnect, then forgotten on both sides")
    func completed() async throws {
        let rig = try await Rig()
        let app = rig.app()
        try await rig.loseTrack(of: app)
        await rig.work.release()
        await waitUntil { await rig.journal.stored.values.first?.result != nil }
        #expect(await rig.calls.lateCallIDs.count == 1)
        let link = await rig.connect(app)
        await waitUntil { rig.listener.heard.count == 1 }
        let heard = try #require(rig.listener.heard.first)
        #expect(heard.outcome == "completed" && heard.record.wasReportedUnknown)
        #expect(heard.record.conversationID == rig.conversation && heard.record.toolCallID == "t1" && heard.record.name == "build")
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
        #expect(await rig.calls.lateCallIDs.isEmpty)
        #expect(try await rig.store.deviceCallRecords().isEmpty)
        withExtendedLifetime(link) {}
    }

    @Test("A call still running on reconnect goes on, and is reported when it is done")
    func stillRunning() async throws {
        let rig = try await Rig()
        let app = rig.app()
        try await rig.loseTrack(of: app)
        let link = await rig.connect(app)
        #expect(rig.listener.heard.isEmpty)
        #expect(await rig.work.cancelled == 0)
        await rig.work.release()
        await waitUntil { rig.listener.heard.count == 1 }
        #expect(rig.listener.heard.map(\.outcome) == ["completed"])
        withExtendedLifetime(link) {}
    }

    @Test("A device with no trace of the call says that it never arrived")
    func neverArrived() async throws {
        let rig = try await Rig()
        try await rig.loseTrack(of: rig.app())
        for id in await rig.journal.stored.keys { await rig.journal.remove(id) }
        let link = await rig.connect(rig.app())
        await waitUntil { rig.listener.heard.count == 1 }
        #expect(rig.listener.heard.map(\.outcome) == ["never arrived"])
        await rig.work.release()
        withExtendedLifetime(link) {}
    }

    @Test("A device that doesn't know either has nothing to tell")
    func interrupted() async throws {
        let rig = try await Rig()
        try await rig.loseTrack(of: rig.app())
        let link = await rig.connect(rig.app())
        await waitUntil { await rig.calls.lateCallIDs.isEmpty }
        #expect(await rig.calls.lateCallIDs.isEmpty)
        #expect(rig.listener.heard.isEmpty)
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
        await rig.work.release()
        withExtendedLifetime(link) {}
    }

    @Test("A busy conversation hears about it between two model calls, and the device keeps its entry until then")
    func busy() async throws {
        let rig = try await Rig()
        let app = rig.app()
        try await rig.loseTrack(of: app)
        await rig.work.release()
        await waitUntil { await rig.journal.stored.values.first?.result != nil }
        rig.listener.isBusy = true
        let link = await rig.connect(app)
        await waitUntil { rig.listener.refused > 0 }
        #expect(rig.listener.heard.isEmpty)
        #expect(await rig.journal.stored.count == 1)
        #expect(await rig.calls.lateCallIDs.count == 1)
        await rig.calls.deliverLateOutcomes(conversationID: UUID(), runID: UUID())
        #expect(rig.listener.heard.isEmpty, "another conversation's turn")
        await rig.calls.deliverLateOutcomes(conversationID: rig.conversation, runID: UUID())
        #expect(rig.listener.heard.count == 1)
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
        withExtendedLifetime(link) {}
    }

    @Test("A Gateway that restarted still asks, also about a call it died over", arguments: [true, false])
    func restart(toldUnknown: Bool) async throws {
        let rig = try await Rig()
        let app = rig.app()
        if toldUnknown {
            try await rig.loseTrack(of: app)
        } else {
            let link = await rig.connect(app)
            let origin = DeviceCalls.Origin(conversationID: rig.conversation, runID: UUID(), toolCallID: "t1")
            let call = DeviceInvoke(callId: "c1", kind: .tool, name: "build", arguments: .object([:]))
            #expect(await rig.calls.start(call, on: rig.mac.deviceId, origin: origin, grace: 60))
            await waitUntil { await rig.work.started.count == 1 }
            await link.cut()
        }
        await rig.work.release()
        await waitUntil { await rig.journal.stored.values.first?.result != nil }

        let calls = DeviceCalls(store: rig.store)
        let connections = DeviceConnections(devices: rig.service, calls: calls)
        let listener = Listener()
        listener.listen(to: calls)
        let link = await rig.connect(app, calls: calls, connections: connections)
        await waitUntil { listener.heard.count == 1 }
        #expect(listener.heard.map(\.record.wasReportedUnknown) == [toldUnknown])
        await waitUntil { await rig.journal.stored.isEmpty }
        #expect(await rig.journal.stored.isEmpty)
        #expect(try await rig.store.deviceCallRecords().isEmpty)
        withExtendedLifetime(link) {}
    }

    @Test("A call that was answered leaves nothing to ask about")
    func answered() async throws {
        let rig = try await Rig()
        await rig.work.release()
        let link = await rig.connect(rig.app())
        let device = try #require(await rig.service.device(rig.mac.deviceId))
        let result = try await rig.runner().run(
            kind: .tool, name: "build", arguments: .object([:]), toolCallID: "t1", on: device, limits: .init(hostGrace: 60)
        )
        #expect(result.success)
        #expect(try await rig.store.deviceCallRecords().count == 1)
        await rig.calls.committed(conversationID: rig.conversation, toolCallID: "t1")
        #expect(try await rig.store.deviceCallRecords().isEmpty)
        withExtendedLifetime(link) {}
    }

    @Test("A removed device is not waited for")
    func removed() async throws {
        let rig = try await Rig()
        try await rig.loseTrack(of: rig.app())
        try await rig.service.revokeDevice(rig.mac.deviceId, principal: rig.mac.principal)
        await waitUntil { await rig.calls.lateCallIDs.isEmpty }
        #expect(await rig.calls.lateCallIDs.isEmpty)
        #expect(try await rig.store.deviceCallRecords().isEmpty)
        await rig.work.release()
    }

    @Test("The entry says what happened, marks the device's words as someone else's, and stays short")
    func text() throws {
        let record = DeviceCallRecord(
            callId: "c", deviceId: "d", conversationID: UUID(), toolCallID: "t1", name: "build", sentAt: Date(), process: UUID()
        )
        func text(_ outcome: DeviceLateOutcome) -> String? { DeviceLateOutcomeNote.text(outcome, for: record, deviceName: "Mac") }
        let long = try DeviceCallResult(value: JSON(encoding: DeviceToolReply("ok " + String(repeating: "x", count: 20_000))))
        let completed = try #require(text(.completed(long)))
        #expect(completed.hasPrefix("[Late device report] Mac is back. Earlier, the outcome of \"build\" (call t1) was reported as unknown."))
        #expect(completed.contains("did complete") && completed.contains("EXTERNAL_UNTRUSTED_CONTENT") && completed.count < 9000)
        #expect(text(.completed(DeviceCallResult(error: "disk full")))?.contains("ended with an error") == true)
        #expect(text(.neverArrived)?.contains("never arrived") == true)
        #expect(text(.stillUnknown) == nil)
        #expect(DeviceLateOutcomeNote.messageID(callId: "c") == DeviceLateOutcomeNote.messageID(callId: "c"))
        #expect(DeviceLateOutcomeNote.messageID(callId: "c") != DeviceLateOutcomeNote.messageID(callId: "d"))
    }

    @Test("Records survive on disk and can be deleted")
    func onDisk() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "late-calls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let record = DeviceCallRecord(
            callId: "c", deviceId: "d", conversationID: UUID(), toolCallID: nil, name: "build",
            sentAt: Date(timeIntervalSince1970: 5), process: UUID(), wasReportedUnknown: true
        )
        try HarnessConversationTestFixtures.makeLocalPersistence(root: root).saveDeviceCallRecord(record)
        let second = try HarnessConversationTestFixtures.makeLocalPersistence(root: root)
        #expect(try second.deviceCallRecords() == [record])
        try second.deleteDeviceCallRecord("c")
        #expect(try second.deviceCallRecords().isEmpty)
    }
}
