import CryptoKit
import EasyJSON
import Foundation
import SwiftAgentKit

/// What a device offers the harness while it is enrolled. The device publishes it when it connects and whenever it
/// changes.
public struct DeviceCapabilities: Codable, Sendable, Equatable {
    public var tools: [DeviceToolOffering]
    public var workspaces: [DeviceWorkspaceOffering]
    /// The device runs shell commands outside any sandbox, when the owner chose it for that and approves each one.
    public var runsCommands: Bool
    /// The device's screens, as targets for computer use. ``DeviceHost`` fills this in from the displays it serves.
    public var displays: [DisplayTargetManifest]
    public var agents: [DeviceAgentOffering]
    public var models: [DeviceModelOffering]

    public init(
        tools: [DeviceToolOffering] = [],
        workspaces: [DeviceWorkspaceOffering] = [],
        runsCommands: Bool = false,
        displays: [DisplayTargetManifest] = [],
        agents: [DeviceAgentOffering] = [],
        models: [DeviceModelOffering] = []
    ) {
        self.tools = tools
        self.workspaces = workspaces
        self.runsCommands = runsCommands
        self.displays = displays
        self.agents = agents
        self.models = models
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tools = try c.decodeIfPresent([DeviceToolOffering].self, forKey: .tools) ?? []
        workspaces = try c.decodeIfPresent([DeviceWorkspaceOffering].self, forKey: .workspaces) ?? []
        runsCommands = try c.decodeIfPresent(Bool.self, forKey: .runsCommands) ?? false
        displays = try c.decodeIfPresent([DisplayTargetManifest].self, forKey: .displays) ?? []
        agents = try c.decodeIfPresent([DeviceAgentOffering].self, forKey: .agents) ?? []
        models = try c.decodeIfPresent([DeviceModelOffering].self, forKey: .models) ?? []
    }

    static let maxTools = 256
    static let maxEncodedBytes = 1_048_576

    /// What is wrong with the offer, in words for the device's developer.
    func problem() -> String? {
        if tools.count > Self.maxTools { return "A device can offer at most \(Self.maxTools) tools" }
        if let size = try? JSONEncoder().encode(self).count, size > Self.maxEncodedBytes {
            return "The capabilities are larger than \(Self.maxEncodedBytes) bytes"
        }
        var seen: Set<String> = []
        for tool in tools {
            if tool.name.isEmpty { return "A tool has no name" }
            if !seen.insert(tool.name).inserted { return "Two tools are named \(tool.name)" }
            guard case .object = tool.inputSchema else { return "The input schema of \(tool.name) isn't an object" }
            if let grace = tool.hostGraceSeconds, !(grace >= 0) { return "The host grace of \(tool.name) isn't a duration" }
        }
        for agent in agents {
            if agent.name.isEmpty { return "An agent has no name" }
            // Both become tools of the conversation.
            if !seen.insert(agent.name).inserted { return "Two tools or agents are named \(agent.name)" }
            if let grace = agent.hostGraceSeconds, !(grace >= 0) { return "The host grace of \(agent.name) isn't a duration" }
        }
        if models.contains(where: { $0.id.isEmpty }) { return "A model has no id" }
        if Set(models.map(\.id)).count != models.count { return "Two models have the same id" }
        for workspace in workspaces where !workspace.root.hasPrefix("/") {
            return "The workspace root \(workspace.root) isn't an absolute path"
        }
        if displays.contains(where: { $0.id.isEmpty }) { return "A display has no id" }
        if Set(displays.map(\.id)).count != displays.count { return "Two displays have the same id" }
        return nil
    }
}

/// A tool that runs on the device.
public struct DeviceToolOffering: Codable, Sendable, Equatable {
    public enum Replay: String, Codable, Sendable {
        /// Running the call again finds the same work instead of doing it twice.
        case safe
        case never
    }

    public var name: String
    public var description: String
    public var inputSchema: JSON
    public var outputSchema: JSON?
    public var risk: RiskClass
    /// How long a call waits for a device whose connection dropped.
    public var hostGraceSeconds: TimeInterval?
    /// How long a call may run in all. Unset, it may run as long as a wait may last.
    public var timeoutSeconds: TimeInterval?
    public var replay: Replay
    /// What a new message from the user does to a call waiting for the device.
    public var onInput: ParkInputPolicy
    /// Any device offering the same tool gives the same answer, such as a calculator.
    public var interchangeable: Bool

    public static let defaultHostGrace: TimeInterval = 30

    public init(
        name: String,
        description: String,
        inputSchema: JSON = .object(["type": .string("object"), "properties": .object([:])]),
        outputSchema: JSON? = nil,
        risk: RiskClass = .execute,
        hostGraceSeconds: TimeInterval? = nil,
        timeoutSeconds: TimeInterval? = nil,
        replay: Replay = .never,
        onInput: ParkInputPolicy = .wait,
        interchangeable: Bool = false
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.risk = risk
        self.hostGraceSeconds = hostGraceSeconds
        self.timeoutSeconds = timeoutSeconds
        self.replay = replay
        self.onInput = onInput
        self.interchangeable = interchangeable
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try c.decode(String.self, forKey: .name),
            description: try c.decode(String.self, forKey: .description),
            inputSchema: try c.decode(JSON.self, forKey: .inputSchema),
            outputSchema: try c.decodeIfPresent(JSON.self, forKey: .outputSchema),
            // A device that doesn't say is taken to run code.
            risk: try c.decodeIfPresent(RiskClass.self, forKey: .risk) ?? .execute,
            hostGraceSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .hostGraceSeconds),
            timeoutSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .timeoutSeconds),
            replay: try c.decodeIfPresent(Replay.self, forKey: .replay) ?? .never,
            onInput: try c.decodeIfPresent(ParkInputPolicy.self, forKey: .onInput) ?? .wait,
            interchangeable: try c.decodeIfPresent(Bool.self, forKey: .interchangeable) ?? false
        )
    }

    var hostGrace: TimeInterval { hostGraceSeconds ?? Self.defaultHostGrace }

    public static func == (a: Self, b: Self) -> Bool { a.comparable == b.comparable }

    private var comparable: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)) ?? Data()
    }
}

/// A folder on the device the owner lets conversations work in.
public struct DeviceWorkspaceOffering: Codable, Sendable, Equatable {
    public var root: String
    public var name: String?

    public init(root: String, name: String? = nil) {
        self.root = root
        self.name = name
    }
}

/// A device's stored offer. The harness declares the device's tools from this, connected or not.
struct DeviceCapabilitiesRecord: Codable, Sendable, Equatable {
    var deviceId: String
    /// The device's part of its tools' names. Fixed at the first offer, so renaming the device renames no tool.
    var toolNamespace: String
    var capabilities: DeviceCapabilities
    var updatedAt: Date
}

/// One tool the harness declares for a device.
struct DeviceHostedTool: Sendable {
    var registryName: String
    var device: DeviceRecord
    var offering: DeviceToolOffering
}

/// The registry name of a device's tool: `device__<device>__<tool>`.
enum DeviceToolNaming {
    static let prefix = "device__"
    private static let maxLength = 64
    private static let maxNamespaceLength = 20

    /// The device's part, from its name when it first offers something.
    static func namespace(deviceName: String, taken: Set<String>) -> String {
        let parts = deviceName.lowercased().unicodeScalars.split { !("a"..."z" ~= $0 || "0"..."9" ~= $0) }
        let joined = parts.map(String.init).joined(separator: "_")
        let base = joined.isEmpty ? "device" : String(joined.prefix(maxNamespaceLength)).trimmingSuffix("_")
        if !taken.contains(base) { return base }
        return (2...).lazy.map { "\(base)_\($0)" }.first { !taken.contains($0) }!
    }

    static func registryName(namespace: String, tool: String) -> String {
        let plain = "\(prefix)\(namespace)__\(tool)"
        let allowed = tool.unicodeScalars.allSatisfy {
            "a"..."z" ~= $0 || "A"..."Z" ~= $0 || "0"..."9" ~= $0 || $0 == "_" || $0 == "-"
        }
        if allowed, plain.count <= maxLength { return plain }
        let hash = SHA256.hash(data: Data(tool.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let cleaned = String(String.UnicodeScalarView(tool.unicodeScalars.map {
            "a"..."z" ~= $0 || "A"..."Z" ~= $0 || "0"..."9" ~= $0 ? $0 : "_"
        }))
        let room = maxLength - prefix.count - namespace.count - 2 - hash.count - 1
        return "\(prefix)\(namespace)__\(cleaned.prefix(room))_\(hash)"
    }

    /// The device's part of a registry name; `nil` for a tool no device hosts.
    static func namespace(ofRegistryName name: String) -> String? {
        guard name.hasPrefix(prefix) else { return nil }
        return name.dropFirst(prefix.count).range(of: "__").map { String(name.dropFirst(prefix.count)[..<$0.lowerBound]) }
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)).trimmingSuffix(suffix) : self
    }
}
