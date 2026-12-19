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

        enum CodingKeys: String, CodingKey {
            case deviceId, name, deviceClass = "class", presence, lastSeenAt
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
public enum DeviceClientFrame: Sendable, Equatable {
    case state(DeviceSurfaceState)

    static let kindPrefix = "device_"

    private struct Kind: Decodable { var kind: String }

    /// `nil` when the text isn't a frame this Gateway understands.
    static func decode(_ data: Data) -> DeviceClientFrame? {
        let decoder = JSONDecoder()
        guard let kind = try? decoder.decode(Kind.self, from: data).kind else { return nil }
        switch kind {
        case "device_state":
            return (try? decoder.decode(DeviceSurfaceState.self, from: data)).map(DeviceClientFrame.state)
        default:
            return nil
        }
    }
}

/// A frame to a device that isn't a topic message.
public enum DeviceServerFrame: Sendable, Equatable {
    case closing(DeviceCloseReason)

    private struct Closing: Encodable {
        var kind = "closing"
        var reason: DeviceCloseReason
    }

    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = switch self {
        case .closing(let reason): try? encoder.encode(Closing(reason: reason))
        }
        return String(decoding: data ?? Data("{}".utf8), as: UTF8.self)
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
