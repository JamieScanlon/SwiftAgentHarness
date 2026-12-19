import EasyJSON
import Foundation
import SwiftAgentKit

/// An agent that runs on the device, and that conversations can hand work to.
public struct DeviceAgentOffering: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var risk: RiskClass
    /// How long a task waits for a device whose connection dropped.
    public var hostGraceSeconds: TimeInterval?
    /// How long a task may take in all. Unset, it may take as long as the conversation's own limits allow.
    public var timeoutSeconds: TimeInterval?

    /// Longer than a tool's: a task takes minutes, and an agent carries on while its device is out of reach.
    public static let defaultHostGrace: TimeInterval = 10 * 60

    public init(
        name: String,
        description: String,
        risk: RiskClass = .execute,
        hostGraceSeconds: TimeInterval? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) {
        self.name = name
        self.description = description
        self.risk = risk
        self.hostGraceSeconds = hostGraceSeconds
        self.timeoutSeconds = timeoutSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try c.decode(String.self, forKey: .name),
            description: try c.decode(String.self, forKey: .description),
            risk: try c.decodeIfPresent(RiskClass.self, forKey: .risk) ?? .execute,
            hostGraceSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .hostGraceSeconds),
            timeoutSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .timeoutSeconds)
        )
    }

    var hostGrace: TimeInterval { hostGraceSeconds ?? Self.defaultHostGrace }
}

/// The task in a call to a device's agent. The agent answers with a ``DeviceToolReply``, which is its final report.
public struct DeviceAgentTask: Codable, Sendable, Equatable {
    public var instructions: String
    /// The folder the conversation works in, when that folder is on this device.
    public var workspaceRoot: String?

    public init(instructions: String, workspaceRoot: String? = nil) {
        self.instructions = instructions
        self.workspaceRoot = workspaceRoot
    }

    /// `nil` when the call isn't one for an agent.
    public init?(_ call: DeviceInvoke) {
        guard call.kind == .agent, let task = try? call.arguments.decoded(as: Self.self) else { return nil }
        self = task
    }
}

/// One agent the harness declares for a device.
struct DeviceHostedAgent: Sendable {
    var registryName: String
    var device: DeviceRecord
    var offering: DeviceAgentOffering
}

/// Gives tasks to the agents on an owner's devices.
struct DeviceDelegates: Sendable {
    let devices: DeviceService
    let calls: DeviceCalls
    /// Whose conversation it is, and where it works.
    let conversation: @Sendable (UUID) async -> (principal: String, workspace: WorkspaceRef?)?

    static func callID(lifecycleID: String) -> String {
        "agent/\(lifecycleID)/\(UUID().uuidString.prefix(8).lowercased())"
    }

    /// Runs a task to its end. `isWanted` is asked once the device has the task, in case it was cancelled meanwhile.
    func run(
        _ name: String,
        instructions: String,
        conversationID: UUID,
        callID: String,
        isWanted: @Sendable () async -> Bool
    ) async -> ToolResult {
        guard let conversation = await conversation(conversationID),
              let agent = await devices.hostedAgents(principal: conversation.principal).first(where: { $0.registryName == name })
        else {
            let text = "No enrolled device offers \(name)."
            return ToolResult(success: false, content: text, toolCallId: nil, error: text)
        }
        let workspace = conversation.workspace.flatMap { $0.deviceId == agent.device.deviceId ? $0.root : nil }
        let task = DeviceAgentTask(instructions: instructions, workspaceRoot: workspace)
        let call = DeviceInvoke(
            callId: callID,
            kind: .agent,
            name: agent.offering.name,
            arguments: (try? JSON(encoding: task)) ?? .object([:]),
            deadline: agent.offering.timeoutSeconds.map { Date().addingTimeInterval($0) }
        )
        let settlement = await calls.complete(
            call, on: agent.device.deviceId, grace: agent.offering.hostGrace, conversationID: conversationID, isWanted: isWanted
        )
        return await DeviceCallRunner(devices: devices, calls: calls, parkAfter: 0, runContext: { nil })
            .result(settlement, from: agent.device, toolCallID: nil)
    }
}

extension DeviceHostedAgent {
    var definition: ToolDefinition {
        ToolDefinition(
            name: registryName,
            description: """
            \(offering.description)

            Delegates to the "\(offering.name)" agent on \(device.name) (\(device.deviceClass.rawValue)). It cannot see this \
            conversation, so put the full brief in `instructions`. The call returns a handle immediately and the agent's report \
            arrives as a separate message later. Do not poll for it and never guess at it.
            """,
            parameters: [.init(
                name: InProcessLocalAgentToolProvider.instructionsParameterName,
                description: "The complete task brief: every file path, constraint and success criterion the agent needs.",
                type: "string",
                required: true
            )],
            type: .function
        )
    }

    var policyTags: [ToolPolicyTag] {
        var tags = [
            ToolHost.device(device.deviceId).policyTag,
            offering.risk.policyTag,
            ToolCallers.tag([.model]),
            ToolPolicyTag(rawValue: ExecutionEnvironmentTagParser.adapterPrefix + SubAgentTransportKind.device.rawValue),
            ToolRegistryResultFormattingPolicy.exactContentObservationPolicyTag(),
            ToolRegistryResultFormattingPolicy.compactionProtectedPolicyTag(),
        ]
        if offering.risk > .read { tags.append(.init(rawValue: ToolRegistryEntry.PolicyTag.requiresApproval.rawValue)) }
        if offering.risk == .elevated { tags.append(.init(rawValue: ToolRegistryEntry.PolicyTag.elevated.rawValue)) }
        return tags
    }
}
