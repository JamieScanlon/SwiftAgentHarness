import EasyJSON
import Foundation

/// One call from the Gateway to a device.
public struct DeviceInvoke: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// A tool the device offers.
        case tool
        /// A file or shell tool in one of the device's workspaces.
        case workspace
        /// A shell command outside any sandbox.
        case command
        /// A task for one of the device's agents; see ``DeviceAgentTask``.
        case agent
        /// A request to one of the device's models; see ``DeviceModelRequest``.
        case model
    }

    /// Names this call for as long as either side remembers it, across reconnects and restarts.
    public var callId: String
    public var kind: Kind
    public var name: String
    public var arguments: JSON
    /// When the Gateway stops waiting. The device should stop too.
    public var deadline: Date?

    public init(callId: String, kind: Kind, name: String, arguments: JSON, deadline: Date? = nil) {
        self.callId = callId
        self.kind = kind
        self.name = name
        self.arguments = arguments
        self.deadline = deadline
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.callId == b.callId && a.kind == b.kind && a.name == b.name && a.deadline == b.deadline
            && String(describing: a.arguments) == String(describing: b.arguments)
    }
}

/// What a device answers: a value, or why there is none.
public struct DeviceCallResult: Codable, Sendable {
    public var value: JSON?
    /// The call ran and failed.
    public var error: String?

    public init(value: JSON) { self.value = value }
    public init(error: String) { self.error = error }
}

/// How a call to a device ended.
public enum DeviceInvokeResult: Sendable {
    case result(callId: String, DeviceCallResult)
    /// The call was never sent, or the device has no trace of it. Nothing ran.
    case hostUnavailable(callId: String, lastSeenAt: Date?)
    /// The call was sent and no answer came. It may have run.
    case interrupted(callId: String)
}

/// What a device remembers about a call when it reconnects.
public struct DeviceCallReport: Codable, Sendable {
    public enum State: String, Codable, Sendable {
        case completed
        case running
        /// The device took the call, and the process running it is gone.
        case interrupted
        case unknown
    }

    public var callId: String
    public var state: State
    public var result: DeviceCallResult?

    public init(callId: String, state: State, result: DeviceCallResult? = nil) {
        self.callId = callId
        self.state = state
        self.result = result
    }
}
