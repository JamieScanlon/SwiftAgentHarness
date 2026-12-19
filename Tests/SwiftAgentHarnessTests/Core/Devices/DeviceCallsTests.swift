import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: calls and reconnects")
struct DeviceCallsTests {
    private let service: DeviceService
    private let calls: DeviceCalls
    private let connections: DeviceConnections

    init() {
        service = DeviceService(store: TestDeviceStore())
        calls = DeviceCalls()
        connections = DeviceConnections(devices: service, calls: calls)
    }

    private static let build = DeviceToolOffering(name: "build", description: "Builds the app")

    private func mac() async throws -> DeviceSessionIdentity { try await service.enrolled().identity }

    private func reachable(_ identity: DeviceSessionIdentity) async {
        await waitUntil { await calls.isReachable(identity.deviceId) }
    }

    private func invoke(_ identity: DeviceSessionIdentity, for seconds: TimeInterval = 30) async throws -> DeviceInvokeResult {
        try await calls.invoke(
            identity.deviceId, kind: .tool, name: "build", arguments: .object(["x": .integer(1)]), deadline: Date().addingTimeInterval(seconds)
        )
    }

    private func isResult(_ result: DeviceInvokeResult) -> Bool { if case .result(_, let answer) = result { answer.error == nil } else { false } }
    private func isUnavailable(_ result: DeviceInvokeResult) -> Bool { if case .hostUnavailable = result { true } else { false } }
    private func isInterrupted(_ result: DeviceInvokeResult) -> Bool { if case .interrupted = result { true } else { false } }

    @Test("A call runs on the device, and the device forgets it once the answer is taken")
    func roundTrip() async throws {
        let mac = try await mac()
        let (work, journal) = (DeviceWork(), MemoryJournal())
        let link = DeviceLink(DeviceHost(offering: [Self.build], journal: journal, work: work), as: mac, to: connections)
        await reachable(mac)
        #expect(isResult(try await invoke(mac)))
        #expect(await work.started.map(\.name) == ["build"])
        await waitUntil { await journal.stored.isEmpty }
        #expect(await journal.stored.isEmpty)
        #expect(await calls.openCallIDs.isEmpty)
        // Asked about earlier calls first, then given new ones.
        #expect(link.sent.first == .reconcile(callIds: []))
    }

    @Test("A call to a device that isn't there never leaves, and nothing else runs it")
    func offline() async throws {
        let mac = try await mac()
        #expect(isUnavailable(try await invoke(mac)))
        #expect(await calls.openCallIDs.isEmpty)
    }

    @Test("A call that was sent may have run, also when the receipt was lost with the connection", arguments: [true, false])
    func dropAfterSending(receipt: Bool) async throws {
        let mac = try await mac()
        let work = DeviceWork(held: true)
        let link = DeviceLink(
            DeviceHost(offering: [Self.build], work: work), as: mac, to: connections, losing: receipt ? [] : ["device_received"]
        )
        await reachable(mac)
        async let call = invoke(mac)
        await waitUntil { await work.started.count == 1 }
        await link.cut()
        #expect(isInterrupted(try await call))
        await work.release()
    }

    @Test("A call that couldn't be written to the connection never left, and leaves nothing behind")
    func failedWrite() async throws {
        let store = TestDeviceStore()
        let calls = DeviceCalls(store: store)
        let connection = UUID()
        await calls.hostJoined("d", connection: connection, transport: DeviceTransport(
            send: { text in if case .invoke? = DeviceServerFrame.decode(text) { throw CancellationError() } }, close: { _ in }
        ))
        await calls.reconciled([], from: "d", connection: connection)
        let call = DeviceInvoke(callId: "c", kind: .tool, name: "build", arguments: .object([:]))
        let origin = DeviceCalls.Origin(conversationID: UUID(), runID: UUID(), toolCallID: "t")
        #expect(await !calls.start(call, on: "d", origin: origin, grace: 60))
        #expect(await calls.openCallIDs.isEmpty)
        #expect(await calls.lateCallIDs.isEmpty)
        #expect(try await store.deviceCallRecords().isEmpty)
        #expect(await calls.health(of: "d").calls.first?.unavailable == 1)
    }

    @Test("A call whose deadline passes is stopped on the device")
    func deadline() async throws {
        let mac = try await mac()
        let work = DeviceWork(held: true, stubborn: true)
        let link = DeviceLink(DeviceHost(offering: [Self.build], work: work), as: mac, to: connections)
        await reachable(mac)
        #expect(isInterrupted(try await invoke(mac, for: 0.3)))
        await waitUntil { link.sent.contains { if case .cancel = $0 { true } else { false } } }
        await work.release()
        await waitUntil { await work.cancelled == 1 }
        #expect(await work.cancelled == 1)
    }

    @Test("Cancelling the caller stops the work on the device")
    func cancellation() async throws {
        let mac = try await mac()
        let work = DeviceWork(held: true)
        let link = DeviceLink(DeviceHost(offering: [Self.build], work: work), as: mac, to: connections)
        await reachable(mac)
        let caller = Task { try await invoke(mac) }
        await waitUntil { await work.started.count == 1 }
        caller.cancel()
        await #expect(throws: CancellationError.self) { try await caller.value }
        await waitUntil { await work.cancelled == 1 }
        #expect(await work.cancelled == 1)
        #expect(link.sent.contains { if case .cancel = $0 { true } else { false } })
    }

    @Test("Removing a device ends its calls at once, told apart by whether the device had taken them")
    func revocation() async throws {
        let mac = try await mac()
        let work = DeviceWork(held: true)
        _ = DeviceLink(DeviceHost(offering: [Self.build], work: work), as: mac, to: connections)
        await reachable(mac)
        async let call = invoke(mac)
        await waitUntil { await work.started.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        try await service.revokeDevice(mac.deviceId, principal: mac.principal)
        #expect(isInterrupted(try await call))
        #expect(await !calls.isReachable(mac.deviceId))
        #expect(isUnavailable(try await invoke(mac)))
        await work.release()
    }

    @Test("A device can't answer for a call it wasn't given")
    func foreignAnswer() async throws {
        let mac = try await mac()
        let other = try await service.enrolled(name: "Laptop", deviceClass: .laptop).identity
        let work = DeviceWork(held: true)
        _ = DeviceLink(DeviceHost(offering: [Self.build], work: work), as: mac, to: connections)
        await reachable(mac)
        async let call = invoke(mac)
        await waitUntil { await work.started.count == 1 }
        let id = try #require(await work.started.first?.callId)
        await calls.finished(id, DeviceCallResult(error: "forged"), from: other.deviceId)
        await work.release()
        #expect(isResult(try await call))
    }

    @Test("An offer is refused when the grants don't allow hosting or the offer is malformed")
    func refusedOffers() async throws {
        let watch = try await service.enrolled(name: "Watch", deviceClass: .watch).identity
        let host = DeviceHost(offering: [Self.build], work: DeviceWork())
        _ = DeviceLink(host, as: watch, to: connections)
        await waitUntil { await host.refusal != nil }
        #expect(await host.refusal == DeviceError.mayNotHost.message)
        #expect(await !calls.isReachable(watch.deviceId))
        #expect(await service.hostedTools(principal: watch.principal).isEmpty)

        let mac = try await mac()
        let twice = DeviceHost(offering: [Self.build, Self.build], work: DeviceWork())
        _ = DeviceLink(twice, as: mac, to: connections)
        await waitUntil { await twice.refusal != nil }
        #expect(await twice.refusal == "Two tools are named build")
    }

    @Test("Taking the hosting grant away ends calls and declarations")
    func grantTakenAway() async throws {
        let mac = try await mac()
        _ = DeviceLink(DeviceHost(offering: [Self.build], work: DeviceWork()), as: mac, to: connections)
        await reachable(mac)
        #expect(await service.hostedTools(principal: mac.principal).count == 1)
        _ = try await service.updateDevice(mac.deviceId, grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .write), by: DeviceService.host)
        #expect(await service.hostedTools(principal: mac.principal).isEmpty)
        #expect(await !calls.isReachable(mac.deviceId))
    }
}

@Suite("Devices: the device's side of a call")
struct DeviceHostTests {
    /// Feeds frames to a host and collects what it answers.
    private actor Wire {
        private(set) var frames: [String] = []
        func add(_ text: String) { frames.append(text) }
        func kinds() -> [String] {
            frames.map { $0.components(separatedBy: "\"kind\":\"")[1].components(separatedBy: "\"")[0] }
        }
    }

    private static let call = DeviceInvoke(callId: "c1", kind: .tool, name: "build", arguments: .object([:]))

    private func serve(_ host: DeviceHost, _ wire: Wire) -> AsyncStream<String>.Continuation {
        let (frames, sink) = AsyncStream.makeStream(of: String.self)
        Task { await host.serve(send: { await wire.add($0) }, frames: frames) }
        return sink
    }

    private func reports(_ wire: Wire) async throws -> [DeviceCallReport] {
        let text = try #require(await wire.frames.last { $0.contains("device_reconcile") })
        guard case .reconcile(let reports)? = DeviceClientFrame.decode(Data(text.utf8)) else { return [] }
        return reports
    }

    @Test("A call is in the journal before it runs, and its result before the answer goes out")
    func journalFirst() async throws {
        let journal = MemoryJournal()
        let wire = Wire()
        let host = DeviceHost(capabilities: DeviceCapabilities(), journal: journal) { call in
            #expect(await journal.stored[call.callId] != nil)
            return DeviceCallResult(value: .string("done"))
        }
        let sink = serve(host, wire)
        sink.yield(DeviceServerFrame.reconcile(callIds: []).json)
        sink.yield(DeviceServerFrame.invoke(Self.call).json)
        await waitUntil { await wire.kinds().contains("device_result") }
        #expect(await wire.kinds() == ["device_host", "device_reconcile", "device_received", "device_result"])
        #expect(await journal.stored["c1"]?.result != nil)
        sink.yield(DeviceServerFrame.settled(callIds: ["c1"]).json)
        await waitUntil { await journal.stored.isEmpty }
        #expect(await journal.stored.isEmpty)
    }

    @Test("No call is taken before the open ones are reported")
    func reconcileFirst() async throws {
        let (wire, work) = (Wire(), DeviceWork())
        let sink = serve(DeviceHost(offering: [], work: work), wire)
        sink.yield(DeviceServerFrame.invoke(Self.call).json)
        sink.yield(DeviceServerFrame.reconcile(callIds: []).json)
        await waitUntil { await wire.kinds().contains("device_reconcile") }
        #expect(await work.started.isEmpty)
    }

    @Test("After a restart the device tells finished, lost and unknown calls apart, and drops what nobody waits for")
    func reportsAfterRestart() async throws {
        let journal = MemoryJournal()
        try await journal.record(DeviceJournalEntry(callId: "done", receivedAt: Date(), result: DeviceCallResult(value: .string("ok"))))
        try await journal.record(DeviceJournalEntry(callId: "cut", receivedAt: Date()))
        try await journal.record(DeviceJournalEntry(callId: "old", receivedAt: Date(), result: DeviceCallResult(value: .string("ok"))))
        let wire = Wire()
        let sink = serve(DeviceHost(offering: [], journal: journal, work: DeviceWork()), wire)
        sink.yield(DeviceServerFrame.reconcile(callIds: ["done", "cut", "never"]).json)
        await waitUntil { await wire.kinds().contains("device_reconcile") }
        #expect(try await reports(wire).map(\.state) == [.completed, .interrupted, .unknown])
        #expect(await Set(journal.stored.keys) == ["done", "cut"])
    }

    @Test("The same call sent twice runs once")
    func duplicateInvoke() async throws {
        let (wire, work) = (Wire(), DeviceWork(held: true))
        let sink = serve(DeviceHost(offering: [], work: work), wire)
        sink.yield(DeviceServerFrame.reconcile(callIds: []).json)
        sink.yield(DeviceServerFrame.invoke(Self.call).json)
        sink.yield(DeviceServerFrame.invoke(Self.call).json)
        await waitUntil { await wire.kinds().filter { $0 == "device_received" }.count == 2 }
        await work.release()
        await waitUntil { await wire.kinds().contains("device_result") }
        sink.yield(DeviceServerFrame.invoke(Self.call).json)
        await waitUntil { await wire.kinds().filter { $0 == "device_result" }.count == 2 }
        #expect(await work.started.count == 1)
    }

    @Test("Without a journal a call isn't run, and open calls count as possibly run")
    func journalFails() async throws {
        let (wire, work, journal) = (Wire(), DeviceWork(), MemoryJournal())
        await journal.setFailing(true)
        let sink = serve(DeviceHost(offering: [], journal: journal, work: work), wire)
        sink.yield(DeviceServerFrame.reconcile(callIds: ["open"]).json)
        sink.yield(DeviceServerFrame.invoke(Self.call).json)
        await waitUntil { await wire.kinds().contains("device_result") }
        #expect(try await reports(wire).map(\.state) == [.interrupted])
        #expect(await work.started.isEmpty)
    }

    @Test("The file journal keeps entries across instances and forgets removed ones")
    func fileJournal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let long = String(repeating: "x/", count: 200)
        let first = DeviceCallFileJournal(directory: directory)
        try await first.record(DeviceJournalEntry(callId: long + "1", receivedAt: Date()))
        try await first.record(DeviceJournalEntry(callId: long + "2", receivedAt: Date()))
        try await first.record(DeviceJournalEntry(callId: long + "1", receivedAt: Date(), result: DeviceCallResult(value: .string("v"))))
        let second = DeviceCallFileJournal(directory: directory)
        let entries = try await second.entries().sorted { $0.callId < $1.callId }
        #expect(entries.map { $0.result != nil } == [true, false])
        try await second.remove(long + "1")
        #expect(try await DeviceCallFileJournal(directory: directory).entries().map(\.callId) == [long + "2"])
    }
}
