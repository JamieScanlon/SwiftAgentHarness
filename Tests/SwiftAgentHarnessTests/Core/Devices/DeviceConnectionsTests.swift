import EasyJSON
import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// A device's end of a connection, recording what the Gateway sends.
final class RecordingTransport: Sendable {
    private struct State {
        var sent: [String] = []
        var closed: DeviceCloseReason?
    }

    private let state = Mutex(State())
    var sent: [String] { state.withLock { $0.sent } }
    var closed: DeviceCloseReason? { state.withLock { $0.closed } }

    var transport: DeviceTransport {
        DeviceTransport(
            send: { [self] text in state.withLock { $0.sent.append(text) } },
            close: { [self] reason in state.withLock { $0.closed = reason } }
        )
    }
}

@Suite("Devices: connections, presence and attention")
struct DeviceConnectionsTests {
    private let clock = DeviceTestClock()
    private let service: DeviceService
    private let connections: DeviceConnections

    init() {
        let clock = clock
        service = DeviceService(store: TestDeviceStore(), now: { clock.now })
        connections = DeviceConnections(devices: service, now: { clock.now })
    }

    private let local = InputSubmitter.localPrincipal

    private func connect(_ identity: DeviceSessionIdentity, _ transport: RecordingTransport = RecordingTransport()) async throws -> UUID {
        try #require(await connections.connect(identity, over: transport.transport))
    }

    private func report(_ id: UUID, foreground: Bool, idle: TimeInterval? = nil, locked: Bool? = nil, quiet: Bool? = nil) async {
        await connections.receive(
            .state(DeviceSurfaceState(foreground: foreground, idleSeconds: idle, screenLocked: locked, quiet: quiet)), from: id
        )
    }

    /// Collects one topic's payloads.
    private final class Feed<Payload: Codable & Sendable>: Sendable {
        private let messages = Mutex<[CommResourceTopicMessage<Payload>]>([])
        var values: [Payload] { messages.withLock { $0.compactMap(\.value) } }
        var sequences: [Int?] { messages.withLock { $0.map(\.seq) } }

        func send(_ line: HarnessOutboundWireLine) throws {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let message = try decoder.decode(CommResourceTopicMessage<Payload>.self, from: Data(line.json.utf8))
            messages.withLock { $0.append(message) }
        }
    }

    @Test("A device is online while any of its connections is, backgrounded when none is in front, then offline")
    func presence() async throws {
        let mac = try await service.enrolled()
        let id = mac.identity.deviceId
        #expect(await connections.presence(of: id) == .offline)
        let app = try await connect(mac.identity)
        let daemon = try await connect(mac.identity)
        #expect(await connections.presence(of: id) == .online)
        await report(app, foreground: false)
        #expect(await connections.presence(of: id) == .online, "the other connection never said it was in the background")
        await report(daemon, foreground: false)
        #expect(await connections.presence(of: id) == .backgrounded)

        clock.advance(by: 100)
        await connections.disconnect(app)
        await connections.disconnect(daemon)
        #expect(await connections.presence(of: id) == .offline)
        #expect(try await service.device(id)?.lastSeenAt == clock.now)
    }

    @Test("Attention follows the last touch, and wears off")
    func attention() async throws {
        let mac = try await service.enrolled()
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        let macID = try await connect(mac.identity)
        let phoneID = try await connect(phone.identity)
        #expect(await connections.attendedDevice(principal: local) == nil, "being connected is not being used")

        await report(macID, foreground: true, idle: 0)
        #expect(await connections.attendedDevice(principal: local)?.name == "Studio Mac")
        clock.advance(by: 60)
        await report(phoneID, foreground: true, idle: 5, quiet: true)
        let attended = await connections.attendedDevice(principal: local)
        #expect(attended?.name == "Phone")
        #expect(attended?.quiet == true)
        await report(phoneID, foreground: true, idle: 5, locked: true)
        #expect(await connections.attendedDevice(principal: local)?.name == "Studio Mac")
        await report(macID, foreground: true, idle: 3600)
        #expect(await connections.attendedDevice(principal: local) == nil, "left open, not in use")

        await connections.noteActivity(sessionID: phone.identity.sessionId)
        #expect(await connections.attendedDevice(principal: local)?.name == "Phone")
        clock.advance(by: DeviceConnections.attentionWindow + 1)
        #expect(await connections.attendedDevice(principal: local) == nil)
        await report(macID, foreground: true, idle: -500)
        #expect(await connections.attendedDevice(principal: local)?.name == "Studio Mac")
        clock.advance(by: DeviceConnections.attentionWindow + 1)
        #expect(await connections.attendedDevice(principal: local) == nil, "a device can't claim activity in the future")
    }

    @Test("Revoking closes every connection of the device, says why, and ignores what it still sends")
    func revocation() async throws {
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        let mac = try await service.enrolled()
        let (first, second, other) = (RecordingTransport(), RecordingTransport(), RecordingTransport())
        let phoneID = try await connect(phone.identity, first)
        _ = try await connect(phone.identity, second)
        _ = try await connect(mac.identity, other)
        try await service.revokeDevice(phone.identity.deviceId, principal: local)
        for transport in [first, second] {
            #expect(transport.closed == .revoked)
            #expect(transport.sent == [#"{"kind":"closing","reason":"revoked"}"#])
        }
        #expect(other.closed == nil)
        await report(phoneID, foreground: true, idle: 0)
        #expect(await connections.attendedDevice(principal: local) == nil)
        #expect(await connections.presence(of: phone.identity.deviceId) == .offline)

        let late = RecordingTransport()
        #expect(await connections.connect(phone.identity, over: late.transport) == nil)
        #expect(late.closed == .revoked)
    }

    @Test("serve handles frames in order and cleans up when the connection ends")
    func serving() async throws {
        let mac = try await service.enrolled()
        let (frames, sink) = AsyncStream.makeStream(of: DeviceClientFrame.self)
        for foreground in [true, false, true, false] { sink.yield(.state(DeviceSurfaceState(foreground: foreground))) }
        let serving = Task { [connections] in
            await connections.serve(mac.identity, over: RecordingTransport().transport, frames: frames)
        }
        await waitUntil(timeoutMS: 10_000) { [connections] in
            await connections.presence(of: mac.identity.deviceId) == .backgrounded
        }
        sink.finish()
        await serving.value
        #expect(await connections.presence(of: mac.identity.deviceId) == .offline)
    }

    @Test("The registry topic starts from the current state and then reports changes, to the owner only")
    func registryTopic() async throws {
        let mac = try await service.enrolled()
        let feed = Feed<DevicesRegistryPayload>()
        let stranger = Feed<DevicesRegistryPayload>()
        try await connections.subscribe(UUID(), to: .registry, principal: local) { try feed.send($0) }
        try await connections.subscribe(UUID(), to: .registry, principal: "account:other") { try stranger.send($0) }
        #expect(feed.values.last?.devices.map(\.presence) == [.offline])

        let id = try await connect(mac.identity)
        #expect(feed.values.last?.devices.map(\.presence) == [.online])
        let before = feed.values.count
        await report(id, foreground: true, idle: 0)
        await report(id, foreground: true, idle: 1)
        #expect(feed.values.count == before, "nothing about presence changed")

        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        #expect(Set(feed.values.last?.devices.map(\.name) ?? []) == ["Studio Mac", "Phone"])
        _ = try await service.updateDevice(phone.identity.deviceId, name: "Old phone", by: DeviceService.host)
        #expect(Set(feed.values.last?.devices.map(\.name) ?? []) == ["Studio Mac", "Old phone"])
        try await service.revokeDevice(phone.identity.deviceId, principal: local)
        #expect(feed.values.last?.devices.map(\.name) == ["Studio Mac"])
        #expect(feed.sequences.compactMap(\.self) == feed.sequences.compactMap(\.self).sorted())
        #expect(stranger.values == [DevicesRegistryPayload(devices: [])])
    }

    @Test("The attention topic reports moves, not every touch")
    func attentionTopic() async throws {
        let mac = try await service.enrolled()
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        let (macID, phoneID) = (try await connect(mac.identity), try await connect(phone.identity))
        let feed = Feed<AttentionPayload>()
        let subscriber = UUID()
        try await connections.subscribe(subscriber, to: .attention, principal: local) { try feed.send($0) }
        for _ in 0..<3 {
            await report(macID, foreground: true, idle: 0)
            clock.advance(by: 1)
        }
        await report(phoneID, foreground: true, idle: 0)
        await report(phoneID, foreground: false)
        #expect(feed.values.map { $0.attended?.name } == [nil, "Studio Mac", "Phone", "Studio Mac"])
        await connections.unsubscribe(subscriber, from: .attention)
        await report(phoneID, foreground: true, idle: 0)
        #expect(feed.values.count == 4)
    }

    @Test("Device frames decode, and unknown ones don't")
    func frames() throws {
        let decoded = DeviceClientFrame.decode(Data(#"{"kind":"device_state","foreground":true,"idleSeconds":3}"#.utf8))
        guard case .state(let state)? = decoded else {
            Issue.record("not a state frame")
            return
        }
        #expect(state == DeviceSurfaceState(foreground: true, idleSeconds: 3))
        for bad in [#"{"kind":"device_state"}"#, #"{"kind":"device_nonsense"}"#, #"{"kind":"device_result","callId":"a"}"#, "[]", "x"] {
            #expect(DeviceClientFrame.decode(Data(bad.utf8)) == nil, "\(bad)")
        }
    }
}
