import Foundation

public enum DevicePresence: String, Codable, Sendable {
    case online
    /// Connected, but none of its screens is in front.
    case backgrounded
    case offline
}

/// What a surface says about itself. It decides where things are shown first, and nothing else.
public struct DeviceSurfaceState: Codable, Sendable, Equatable {
    /// Whether the surface is in front of the person.
    public var foreground: Bool
    /// Seconds since the person last touched the device.
    public var idleSeconds: TimeInterval?
    public var screenLocked: Bool?
    /// A focus mode is on: show things, but don't make a sound.
    public var quiet: Bool?

    public init(foreground: Bool, idleSeconds: TimeInterval? = nil, screenLocked: Bool? = nil, quiet: Bool? = nil) {
        self.foreground = foreground
        self.idleSeconds = idleSeconds
        self.screenLocked = screenLocked
        self.quiet = quiet
    }
}

/// Payload of the `devices/registry` topic: the owner's enrolled devices and whether each can be reached.
public struct DevicesRegistryPayload: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var deviceId: String
        public var name: String
        public var deviceClass: DeviceClass
        public var presence: DevicePresence
        public var lastSeenAt: Date?
        /// Absent for a device that offers nothing.
        public var capabilities: Capabilities?

        enum CodingKeys: String, CodingKey {
            case deviceId, name, deviceClass = "class", presence, lastSeenAt, capabilities
        }
    }

    public struct Capabilities: Codable, Sendable, Equatable {
        public var tools: [String]
        public var workspaces: [String]
        /// Labels of the displays computer use can work on.
        public var displays: [String]
        public var runsCommands: Bool
        public var agents: [String]
        public var models: [String]

        init?(_ capabilities: DeviceCapabilities?) {
            guard let capabilities, capabilities != DeviceCapabilities() else { return nil }
            tools = capabilities.tools.map(\.name)
            workspaces = capabilities.workspaces.map(\.root)
            displays = capabilities.displays.map(\.label)
            runsCommands = capabilities.runsCommands
            agents = capabilities.agents.map(\.name)
            models = capabilities.models.map(\.id)
        }
    }

    public var devices: [Entry]
}

/// Payload of the `attention` topic: the device the person is most plausibly using. A hint for where to show things,
/// never a reason to allow them.
public struct AttentionPayload: Codable, Sendable, Equatable {
    public struct Attended: Codable, Sendable, Equatable {
        public var deviceId: String
        public var name: String
        public var deviceClass: DeviceClass
        public var since: Date
        public var quiet: Bool

        enum CodingKeys: String, CodingKey {
            case deviceId, name, deviceClass = "class", since, quiet
        }
    }

    /// Absent when no device was used lately.
    public var attended: Attended?
}

enum DeviceTopic: String, CaseIterable, Sendable {
    case registry = "devices/registry"
    case attention
}

/// Why the Gateway ended a device's connection.
public enum DeviceCloseReason: String, Codable, Sendable {
    /// The session or device behind the connection was revoked. Reconnecting won't help.
    case revoked

    /// Sent as the WebSocket close code, in the range left to applications.
    var webSocketCode: UInt16 {
        switch self {
        case .revoked: 4401
        }
    }
}

/// A frame from a device that isn't a topic subscription.
public enum DeviceClientFrame: Sendable {
    case state(DeviceSurfaceState)
    /// This connection takes calls, for what the device offers. Sent again when the offer changes.
    case host(DeviceCapabilities)
    /// Answers ``DeviceServerFrame/reconcile(callIds:)``.
    case reconcile([DeviceCallReport])
    /// The call is in the device's journal and about to run.
    case received(callId: String)
    case result(callId: String, DeviceCallResult)
    /// Something happened on the device. Sent again on the next connection until ``DeviceServerFrame/eventOutcome(eventId:_:)`` arrives.
    case event(DeviceEvent)
    /// A message on a channel the Gateway opened with ``DeviceServerFrame/channelOpen(channelId:display:)``.
    case channelData(channelId: String, Data)
    case channelClose(channelId: String)

    static let kindPrefix = "device_"

    private struct Kind: Decodable { var kind: String }

    /// `nil` when the text isn't a frame this Gateway understands.
    static func decode(_ data: Data) -> DeviceClientFrame? {
        let decoder = JSONDecoder()
        guard let kind = try? decoder.decode(Kind.self, from: data).kind else { return nil }
        switch kind {
        case "device_state":
            return (try? decoder.decode(DeviceSurfaceState.self, from: data)).map(DeviceClientFrame.state)
        case "device_host":
            return (try? decoder.decode(Host.self, from: data)).map { .host($0.capabilities) }
        case "device_reconcile":
            return (try? decoder.decode(Reconcile.self, from: data)).map { .reconcile($0.calls) }
        case "device_received":
            return (try? decoder.decode(Call.self, from: data)).map { .received(callId: $0.callId) }
        case "device_result":
            guard let call = try? decoder.decode(Call.self, from: data), let result = call.result else { return nil }
            return .result(callId: call.callId, result)
        case "device_event":
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(Event.self, from: data)).map { .event($0.event) }
        case "device_channel_data":
            guard let channel = try? decoder.decode(Channel.self, from: data), let message = channel.data else { return nil }
            return .channelData(channelId: channel.channelId, message)
        case "device_channel_close":
            return (try? decoder.decode(Channel.self, from: data)).map { .channelClose(channelId: $0.channelId) }
        default:
            return nil
        }
    }

    private struct Event: Codable {
        var kind = "device_event"
        var event: DeviceEvent
        enum CodingKeys: CodingKey { case kind, event }
    }

    private struct Channel: Codable {
        var kind: String
        var channelId: String
        var data: Data?
    }

    private struct Host: Codable {
        var kind = "device_host"
        var capabilities: DeviceCapabilities
        enum CodingKeys: CodingKey { case kind, capabilities }
    }

    private struct Reconcile: Codable {
        var kind = "device_reconcile"
        var calls: [DeviceCallReport]
        enum CodingKeys: CodingKey { case kind, calls }
    }

    private struct Call: Codable {
        var kind: String
        var callId: String
        var result: DeviceCallResult?
    }

    private struct State: Encodable {
        var kind = "device_state"
        var state: DeviceSurfaceState
        func encode(to encoder: any Encoder) throws {
            try state.encode(to: encoder)
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(kind, forKey: .kind)
        }
        enum CodingKeys: CodingKey { case kind }
    }

    /// The frame as a device sends it.
    public var json: String {
        switch self {
        case .state(let state): DeviceFrameCoding.text(State(state: state))
        case .host(let capabilities): DeviceFrameCoding.text(Host(capabilities: capabilities))
        case .reconcile(let calls): DeviceFrameCoding.text(Reconcile(calls: calls))
        case .received(let callId): DeviceFrameCoding.text(Call(kind: "device_received", callId: callId))
        case .result(let callId, let result):
            DeviceFrameCoding.text(Call(kind: "device_result", callId: callId, result: result))
        case .event(let event): DeviceFrameCoding.text(Event(event: event))
        case .channelData(let id, let data): DeviceFrameCoding.text(Channel(kind: "device_channel_data", channelId: id, data: data))
        case .channelClose(let id): DeviceFrameCoding.text(Channel(kind: "device_channel_close", channelId: id))
        }
    }
}

enum DeviceFrameCoding {
    static func text(_ frame: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: (try? encoder.encode(frame)) ?? Data("{}".utf8), as: UTF8.self)
    }
}

/// A frame to a device that isn't a topic message.
public enum DeviceServerFrame: Sendable, Equatable {
    case closing(DeviceCloseReason)
    /// The device's offer wasn't accepted, so this connection gets no calls.
    case hostRefused(reason: String)
    /// Every call the Gateway still waits for from this device. The device reports on each, and drops and stops
    /// whatever else it has. Calls follow only after its answer.
    case reconcile(callIds: [String])
    case invoke(DeviceInvoke)
    /// Nobody waits for this call any more: stop it and forget it.
    case cancel(callId: String)
    /// These results are stored, so the device may forget the calls.
    case settled(callIds: [String])
    /// Every open approval this device should show. It replaces the list sent before; a new connection starts with none.
    case approvals([DeviceApprovalCard])
    case eventOutcome(eventId: String, DeviceEventOutcome)
    /// Show this. Sent to the device the person is using, or to all of them when none is in use.
    case notification(DeviceNotification)
    /// Connects to one of the device's displays. The channel carries display-host messages both ways until either side
    /// closes it or the connection ends.
    case channelOpen(channelId: String, display: String)
    case channelData(channelId: String, Data)
    case channelClose(channelId: String)

    private struct Frame: Codable {
        var channelId: String?
        var display: String?
        var data: Data?
        var eventId: String?
        var outcome: DeviceEventOutcome?
        var kind: String
        var reason: String?
        var callIds: [String]?
        var callId: String?
        var call: DeviceInvoke?
        var approvals: [DeviceApprovalCard]?
        var notification: DeviceNotification?
    }

    public var json: String {
        let frame = switch self {
        case .closing(let reason): Frame(kind: "closing", reason: reason.rawValue)
        case .hostRefused(let reason): Frame(kind: "host_refused", reason: reason)
        case .reconcile(let ids): Frame(kind: "reconcile", callIds: ids)
        case .invoke(let call): Frame(kind: "invoke", call: call)
        case .cancel(let id): Frame(kind: "cancel", callId: id)
        case .settled(let ids): Frame(kind: "settled", callIds: ids)
        case .approvals(let cards): Frame(kind: "approvals", approvals: cards)
        case .eventOutcome(let id, let outcome): Frame(eventId: id, outcome: outcome, kind: "event_outcome")
        case .notification(let notification): Frame(kind: "notification", notification: notification)
        case .channelOpen(let id, let display): Frame(channelId: id, display: display, kind: "channel_open")
        case .channelData(let id, let data): Frame(channelId: id, data: data, kind: "channel_data")
        case .channelClose(let id): Frame(channelId: id, kind: "channel_close")
        }
        return DeviceFrameCoding.text(frame)
    }

    /// `nil` for topic messages and anything else that isn't one of these frames.
    public static func decode(_ text: String) -> DeviceServerFrame? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let frame = try? decoder.decode(Frame.self, from: Data(text.utf8)) else { return nil }
        switch frame.kind {
        case "closing": return frame.reason.flatMap(DeviceCloseReason.init).map(DeviceServerFrame.closing)
        case "host_refused": return .hostRefused(reason: frame.reason ?? "")
        case "reconcile": return frame.callIds.map(DeviceServerFrame.reconcile)
        case "invoke": return frame.call.map(DeviceServerFrame.invoke)
        case "cancel": return frame.callId.map(DeviceServerFrame.cancel)
        case "settled": return frame.callIds.map(DeviceServerFrame.settled)
        case "approvals": return frame.approvals.map(DeviceServerFrame.approvals)
        case "notification": return frame.notification.map(DeviceServerFrame.notification)
        case "event_outcome":
            guard let id = frame.eventId, let outcome = frame.outcome else { return nil }
            return .eventOutcome(eventId: id, outcome)
        case "channel_open":
            guard let id = frame.channelId, let display = frame.display else { return nil }
            return .channelOpen(channelId: id, display: display)
        case "channel_data":
            guard let id = frame.channelId, let data = frame.data else { return nil }
            return .channelData(channelId: id, data)
        case "channel_close": return frame.channelId.map(DeviceServerFrame.channelClose)
        default: return nil
        }
    }
}

/// The Gateway's end of a device's connection.
public struct DeviceTransport: Sendable {
    public var send: @Sendable (String) async throws -> Void
    public var close: @Sendable (DeviceCloseReason) async -> Void

    public init(
        send: @escaping @Sendable (String) async throws -> Void,
        close: @escaping @Sendable (DeviceCloseReason) async -> Void
    ) {
        self.send = send
        self.close = close
    }
}
