import Foundation
import Logging

/// The live connections of enrolled devices, and what follows from them: who is online, and which device the person
/// is using. A device may hold several connections, one per app or window.
public actor DeviceConnections {
    public typealias ConnectionID = UUID

    private struct Connection {
        var identity: DeviceSessionIdentity
        var transport: DeviceTransport
        var surface: DeviceSurfaceState?
        /// When the person last did something there, as far as anyone knows.
        var lastActiveAt: Date?
        /// Displays it serves, while it is the connection that takes the device's calls.
        var displays: Set<String> = []
    }

    private struct OpenChannel {
        var channel: DeviceChannel
        var connection: ConnectionID
    }

    private struct Subscriber {
        var principal: String
        var topics: Set<DeviceTopic> = []
        var send: @Sendable (HarnessOutboundWireLine) async throws -> Void
    }

    private struct TopicKey: Hashable {
        var topic: DeviceTopic
        var principal: String
    }

    /// How long a device stays attended after the person last used it.
    static let attentionWindow: TimeInterval = 5 * 60

    private let devices: DeviceService
    private let calls: DeviceCalls
    let now: @Sendable () -> Date
    private let logger: Logger?

    private var connections: [ConnectionID: Connection] = [:]
    private var channels: [String: OpenChannel] = [:]
    private var subscribers: [UUID: Subscriber] = [:]
    private var sequences: [TopicKey: Int] = [:]
    private var publishedRegistries: [String: DevicesRegistryPayload] = [:]
    private var attended: [String: AttentionPayload] = [:]
    private var decay: [String: Task<Void, Never>] = [:]
    /// Takes what happens on devices. Absent where the host runs no triggers.
    nonisolated let onEvent = LateBound<@Sendable (DeviceEvent, DeviceSessionIdentity) async -> DeviceEventOutcome>()
    /// Told of each new connection once it is up.
    nonisolated let onJoin = LateBound<@Sendable (DeviceSessionIdentity) async -> Void>()
    /// Takes a notification while none of the owner's devices is connected, for a host that can push to them.
    nonisolated let onUnreachable = LateBound<@Sendable (DeviceNotification, _ principal: String) async -> Void>()
    /// Told when what can be reached may have changed.
    nonisolated let onReachable = LateBound<@Sendable () async -> Void>()

    init(devices: DeviceService, calls: DeviceCalls = DeviceCalls(), logger: Logger? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.devices = devices
        self.calls = calls
        self.logger = logger
        self.now = now
        devices.observeRevocations { [weak self] revocation in await self?.disconnect(after: revocation) }
        devices.observeChanges { [weak self] principal in await self?.refresh(principal: principal) }
    }

    deinit {
        for task in decay.values { task.cancel() }
    }

    // MARK: - Connections

    /// Runs one device connection until `frames` ends or the device is revoked. Frames are handled in order.
    public func serve(
        _ identity: DeviceSessionIdentity,
        over transport: DeviceTransport,
        frames: AsyncStream<DeviceClientFrame>
    ) async {
        guard let id = await connect(identity, over: transport) else { return }
        for await frame in frames {
            guard connections[id] != nil else { break }
            await receive(frame, from: id)
        }
        await disconnect(id)
    }

    /// `nil` when the session was revoked before the connection was up.
    func connect(_ identity: DeviceSessionIdentity, over transport: DeviceTransport) async -> ConnectionID? {
        let id = ConnectionID()
        connections[id] = Connection(identity: identity, transport: transport)
        // Looked up after registering, so a revocation lands either here or on the registered connection.
        guard case .active = try? await devices.sessionStanding(identity.sessionId) else {
            await close(id, reason: .revoked)
            return nil
        }
        await devices.recordSeen(identity.deviceId)
        await refresh(principal: identity.principal)
        guard connections[id] != nil else { return nil }
        await onJoin.value?(identity)
        return connections[id] == nil ? nil : id
    }

    /// Sends a frame to every app the device has connected. One that fails is on its way out and needs no telling.
    /// - Returns: Whether any of them got it.
    @discardableResult
    func send(_ frame: DeviceServerFrame, to deviceID: String) async -> Bool {
        var isSent = false
        for connection in connections.values where connection.identity.deviceId == deviceID {
            if (try? await connection.transport.send(frame.json)) != nil { isSent = true }
        }
        return isSent
    }

    func connectedDevices(principal: String) -> [String] {
        Set(connections.values.filter { $0.identity.principal == principal }.map(\.identity.deviceId)).sorted()
    }

    func isQuiet(_ deviceID: String) -> Bool {
        connections.values.contains { $0.identity.deviceId == deviceID && $0.surface?.quiet == true }
    }

    func receive(_ frame: DeviceClientFrame, from id: ConnectionID) async {
        let connectionID = id
        guard let connection = connections[id] else { return }
        switch frame {
        case .state(let state):
            connections[id]?.surface = state
            connections[id]?.lastActiveAt = state.foreground && state.screenLocked != true
                ? now().addingTimeInterval(-max(0, state.idleSeconds ?? 0))
                : nil
            await refresh(principal: connection.identity.principal)
        case .host(let capabilities):
            await host(capabilities, for: id, connection)
        case .reconcile(let reports):
            await calls.reconciled(reports, from: connection.identity.deviceId, connection: id)
        case .received:
            // Good to know in a log, and no more: without it a call may have run all the same.
            logger?.debug("[Devices] a device took a call")
        case .result(let callId, let result):
            await calls.finished(callId, result, from: connection.identity.deviceId)
        case .channelData(let id, let data):
            if channels[id]?.connection == connectionID { channels[id]?.channel.receive(data) }
        case .channelClose(let id):
            if channels[id]?.connection == connectionID { channels.removeValue(forKey: id)?.channel.end() }
        case .event(let event):
            // Not awaited: the work an event starts may call this very device, whose answers come in here.
            Task { await self.take(event, from: connection) }
        }
    }

    private func take(_ event: DeviceEvent, from connection: Connection) async {
        let outcome: DeviceEventOutcome = if connection.identity.grants.surfaceOnly || !event.isWellFormed {
            .refused
        } else {
            await onEvent.value?(event, connection.identity) ?? .unavailable
        }
        try? await connection.transport.send(DeviceServerFrame.eventOutcome(eventId: event.eventId, outcome).json)
    }

    private func host(_ capabilities: DeviceCapabilities, for id: ConnectionID, _ connection: Connection) async {
        do {
            try await devices.publish(capabilities, by: connection.identity)
        } catch {
            let reason = (error as? DeviceError)?.message ?? "The offer could not be stored"
            try? await connection.transport.send(DeviceServerFrame.hostRefused(reason: reason).json)
            return
        }
        // The connection may have ended meanwhile, and its end must not come before its start.
        guard connections[id] != nil else { return }
        // The device's latest offer wins, for its displays as for its calls.
        for other in connections.keys where other != id && connections[other]?.identity.deviceId == connection.identity.deviceId {
            connections[other]?.displays = []
        }
        connections[id]?.displays = Set(capabilities.displays.map(\.id))
        await calls.hostJoined(connection.identity.deviceId, connection: id, transport: connection.transport)
        if connections[id] == nil { await calls.hostLeft(connection.identity.deviceId, connection: id) }
        await onReachable.value?()
    }

    func disconnect(_ id: ConnectionID) async {
        guard let connection = connections.removeValue(forKey: id) else { return }
        endChannels { $0 == id }
        await calls.hostLeft(connection.identity.deviceId, connection: id)
        await devices.recordSeen(connection.identity.deviceId)
        await refresh(principal: connection.identity.principal)
    }

    /// The person did something through this session, such as sending a message.
    func noteActivity(sessionID: String) async {
        let matching = connections.filter { $0.value.identity.sessionId == sessionID }
        guard let principal = matching.first?.value.identity.principal else { return }
        for id in matching.keys { connections[id]?.lastActiveAt = now() }
        await refreshAttention(principal: principal)
    }

    private func disconnect(after revocation: DeviceService.Revocation) async {
        let cut = connections.filter { _, connection in
            switch revocation {
            case .session(let sessionID, _): connection.identity.sessionId == sessionID
            case .device(let deviceID): connection.identity.deviceId == deviceID
            }
        }
        // All of them first: nothing one of these sends while another closes may still count.
        endChannels { cut[$0] != nil }
        let transports = cut.keys.compactMap { connections.removeValue(forKey: $0)?.transport }
        for transport in transports { await Self.close(transport, reason: .revoked) }
        switch revocation {
        case .device(let deviceID): await calls.hostRemoved(deviceID)
        case .session(_, let deviceID):
            for id in cut.keys { await calls.hostLeft(deviceID, connection: id) }
        }
        for principal in Set(cut.values.map(\.identity.principal)) { await refresh(principal: principal) }
    }

    private func close(_ id: ConnectionID, reason: DeviceCloseReason) async {
        guard let connection = connections.removeValue(forKey: id) else { return }
        await Self.close(connection.transport, reason: reason)
    }

    private static func close(_ transport: DeviceTransport, reason: DeviceCloseReason) async {
        try? await transport.send(DeviceServerFrame.closing(reason).json)
        await transport.close(reason)
    }

    // MARK: - Displays

    /// Whether a connected app of the device serves the display.
    func hosts(display: String, deviceID: String) -> Bool { connection(serving: display, deviceID: deviceID) != nil }

    func lastSeen(_ deviceID: String) async -> Date? { (try? await devices.device(deviceID))?.lastSeenAt }

    private func connection(serving display: String, deviceID: String) -> (key: ConnectionID, value: Connection)? {
        connections.first { $0.value.identity.deviceId == deviceID && $0.value.displays.contains(display) }
    }

    /// Opens a connection to a device's display over the device's session.
    func openDisplay(_ display: String, deviceID: String) async throws -> any DisplayHostConnection {
        guard let (id, connection) = connection(serving: display, deviceID: deviceID) else { throw DisplayHostError.connectionClosed }
        let channelID = UUID().uuidString.lowercased()
        let transport = connection.transport
        let channel = DeviceChannel(id: channelID) { [weak self] outgoing in
            switch outgoing {
            case .data(let data): try await transport.send(DeviceServerFrame.channelData(channelId: channelID, data).json)
            case .close:
                await self?.forgetChannel(channelID)
                try await transport.send(DeviceServerFrame.channelClose(channelId: channelID).json)
            }
        }
        channels[channelID] = OpenChannel(channel: channel, connection: id)
        do {
            try await transport.send(DeviceServerFrame.channelOpen(channelId: channelID, display: display).json)
        } catch {
            channels.removeValue(forKey: channelID)?.channel.end()
            throw error
        }
        return channel
    }

    private func forgetChannel(_ id: String) { channels[id] = nil }

    private func endChannels(where matches: (ConnectionID) -> Bool) {
        for (id, open) in channels where matches(open.connection) {
            channels[id] = nil
            open.channel.end()
        }
    }

    // MARK: - Presence and attention

    /// How well the device has served the agent since this Gateway started.
    public func health(of deviceID: String) async -> DeviceHealth { await calls.health(of: deviceID) }

    public func presence(of deviceID: String) -> DevicePresence {
        let own = connections.values.filter { $0.identity.deviceId == deviceID }
        if own.isEmpty { return .offline }
        return own.contains { $0.surface?.foreground != false } ? .online : .backgrounded
    }

    /// The device the owner is most plausibly using now; `nil` when none was used lately.
    public func attendedDevice(principal: String) async -> AttentionPayload.Attended? {
        await refreshAttention(principal: principal)
        return attended[principal]?.attended
    }

    func registry(principal: String) async -> DevicesRegistryPayload {
        let enrolled = (try? await devices.devices(principal: principal)) ?? []
        var entries: [DevicesRegistryPayload.Entry] = []
        for device in enrolled where !device.isRevoked {
            let offered = device.grants.mayHost ? await devices.capabilities(of: device.deviceId) : nil
            let presence = presence(of: device.deviceId)
            entries.append(.init(
                deviceId: device.deviceId,
                name: device.name,
                deviceClass: device.deviceClass,
                presence: presence,
                // While it is connected the time would change with every request and say nothing.
                lastSeenAt: presence == .offline ? device.lastSeenAt : nil,
                capabilities: .init(offered)
            ))
        }
        return DevicesRegistryPayload(devices: entries)
    }

    private func refresh(principal: String) async {
        for device in (try? await devices.devices(principal: principal)) ?? [] where !device.grants.mayHost {
            await calls.hostRemoved(device.deviceId)
            for (id, connection) in connections where connection.identity.deviceId == device.deviceId && !connection.displays.isEmpty {
                connections[id]?.displays = []
                endChannels { $0 == id }
            }
        }
        let payload = await registry(principal: principal)
        if publishedRegistries[principal] != payload {
            publishedRegistries[principal] = payload
            await publish(payload, to: TopicKey(topic: .registry, principal: principal))
        }
        await refreshAttention(principal: principal)
        await onReachable.value?()
    }

    private func refreshAttention(principal: String) async {
        let cutoff = now().addingTimeInterval(-Self.attentionWindow)
        let latest = connections.values
            .filter { $0.identity.principal == principal && ($0.lastActiveAt ?? .distantPast) > cutoff }
            .max { ($0.lastActiveAt ?? .distantPast) < ($1.lastActiveAt ?? .distantPast) }
        scheduleDecay(principal: principal, lastActiveAt: latest?.lastActiveAt)

        let current = attended[principal]?.attended
        var next: AttentionPayload.Attended?
        if let latest, let device = try? await devices.device(latest.identity.deviceId) {
            next = .init(
                deviceId: device.deviceId,
                name: device.name,
                deviceClass: device.deviceClass,
                since: current?.deviceId == device.deviceId ? current?.since ?? now() : now(),
                quiet: latest.surface?.quiet ?? false
            )
        }
        guard attended[principal]?.attended != next || attended[principal] == nil else { return }
        let payload = AttentionPayload(attended: next)
        attended[principal] = payload
        await publish(payload, to: TopicKey(topic: .attention, principal: principal))
    }

    /// Looks again when the attended device's time is up, since nothing arrives from a device nobody touches.
    private func scheduleDecay(principal: String, lastActiveAt: Date?) {
        decay[principal]?.cancel()
        decay[principal] = nil
        guard let lastActiveAt else { return }
        let remaining = lastActiveAt.addingTimeInterval(Self.attentionWindow).timeIntervalSince(now())
        decay[principal] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, remaining) + 0.05))
            guard !Task.isCancelled else { return }
            await self?.refreshAttention(principal: principal)
        }
    }

    // MARK: - Topics

    /// Subscribes to `devices/registry` or `attention`. These are state topics: a subscriber always starts from the
    /// current value, whatever it saw before.
    func subscribe(
        _ subscriberID: UUID,
        to topic: DeviceTopic,
        principal: String,
        send: @escaping @Sendable (HarnessOutboundWireLine) async throws -> Void
    ) async throws {
        var subscriber = subscribers[subscriberID] ?? Subscriber(principal: principal, send: send)
        subscriber.topics.insert(topic)
        subscribers[subscriberID] = subscriber
        let key = TopicKey(topic: topic, principal: principal)
        switch topic {
        case .registry:
            let payload = await registry(principal: principal)
            publishedRegistries[principal] = payload
            try await sendSnapshot(payload, of: key, send)
        case .attention:
            await refreshAttention(principal: principal)
            try await sendSnapshot(attended[principal] ?? AttentionPayload(attended: nil), of: key, send)
        }
    }

    func unsubscribe(_ subscriberID: UUID, from topic: DeviceTopic) {
        subscribers[subscriberID]?.topics.remove(topic)
    }

    func removeSubscriber(_ subscriberID: UUID) {
        subscribers[subscriberID] = nil
    }

    private func sendSnapshot(
        _ payload: some Codable & Sendable,
        of key: TopicKey,
        _ send: @Sendable (HarnessOutboundWireLine) async throws -> Void
    ) async throws {
        let envelope = CommResourceTopicMessage(snapshot: key.topic.rawValue, seq: sequences[key] ?? 0, value: payload)
        guard let line = HarnessOutboundWireLine.makeOrLog(from: envelope, hubLabel: "DeviceConnections", logger: logger) else { return }
        try await send(line)
    }

    private func publish(_ payload: some Codable & Sendable, to key: TopicKey) async {
        let seq = (sequences[key] ?? 0) + 1
        sequences[key] = seq
        let envelope = CommResourceTopicMessage(event: key.topic.rawValue, seq: seq, value: payload)
        guard let line = HarnessOutboundWireLine.makeOrLog(from: envelope, hubLabel: "DeviceConnections", logger: logger) else { return }
        for (id, subscriber) in subscribers where subscriber.principal == key.principal && subscriber.topics.contains(key.topic) {
            do {
                try await subscriber.send(line)
            } catch {
                logger?.debug("[Devices] dropping a subscriber whose connection failed: \(error)")
                subscribers[id] = nil
            }
        }
    }
}
