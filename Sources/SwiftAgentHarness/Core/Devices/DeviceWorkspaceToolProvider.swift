import EasyJSON
import Foundation
import SwiftAgentKit

/// The file and shell tools of a conversation whose workspace is on a device. Calls travel to the device whole, and
/// are never run against the same path on the Gateway.
///
/// The conversation's memory and the results set aside for it stay on the Gateway, so calls that name those go to
/// `gatewayFiles`.
struct DeviceWorkspaceToolProvider: ToolProvider, ToolDescriptorHinting {
    let workspace: WorkspaceRef
    let session: String
    /// Reads and writes the conversation's own files on the Gateway. Its root isn't the workspace.
    let gatewayFiles: WorkspaceFilesystemToolProvider?
    let isGatewayPath: @Sendable (String) -> Bool
    /// The conversation may only write memory, so nothing it does concerns the device.
    let memoryOnly: Bool
    let devices: DeviceService
    let runner: DeviceCallRunner
    /// Where commands go that leave the sandbox. Without one there is no way out of the device's.
    var escapePath: DeviceEscapePath?

    var name: String { "WorkspaceFilesystem" }
    var descriptorHintsByToolName: [String: ToolDescriptorHints] { WorkspaceFilesystemToolProvider.descriptorHints }

    func availableTools() async -> [ToolDefinition] {
        WorkspaceFilesystemToolProvider.toolDefinitions.map { definition in
            guard definition.name == WorkspaceFilesystemToolProvider.bashToolName else { return definition }
            if let escapePath { return WorkspaceFilesystemToolProvider.bashDefinition(escapingTo: escapePath, definition) }
            return ToolDefinition(
                name: definition.name,
                description: definition.description,
                parameters: definition.parameters.filter { $0.name != "elevated" },
                type: definition.type
            )
        }
    }

    func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        WorkspaceFilesystemToolProvider.policyTags(forToolNamed: definition.name)
    }

    func parallelSafety(for toolCall: ToolCall) async -> ToolParallelSafety {
        WorkspaceFilesystemToolProvider.parallelSafety(forCall: toolCall)
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        if let gatewayFiles, memoryOnly || namesGatewayFile(toolCall) || leavesSandbox(toolCall) {
            return try await gatewayFiles.executeTool(toolCall)
        }
        guard let device = try? await devices.device(workspace.deviceId) else {
            let text = "This conversation's workspace is on a device that isn't enrolled, so the call never ran."
            return ToolResult(success: false, content: text, toolCallId: toolCall.id, error: text)
        }
        return try await runner.run(
            kind: .workspace,
            name: toolCall.name,
            arguments: try JSON(encoding: DeviceWorkspaceArguments(root: workspace.root, session: session, arguments: toolCall.arguments)),
            toolCallID: toolCall.id,
            on: device,
            limits: Self.limits(toolCall.name)
        )
    }

    /// The Gateway's own shell tool checks, asks, and then sends the command along the escape path.
    private func leavesSandbox(_ toolCall: ToolCall) -> Bool {
        escapePath != nil && DeviceWorkspaceToolProvider.asksToLeaveSandbox(toolCall.name, toolCall.arguments)
    }

    static func asksToLeaveSandbox(_ tool: String, _ arguments: JSON) -> Bool {
        guard ToolNamePolicyNormalization.canonical(tool) == WorkspaceFilesystemToolProvider.bashToolName,
              case .object(let fields) = arguments, case .boolean(true)? = fields["elevated"] else { return false }
        return true
    }

    private func namesGatewayFile(_ toolCall: ToolCall) -> Bool {
        guard case .object(let arguments) = toolCall.arguments else { return false }
        let key = toolCall.name == WorkspaceFilesystemToolProvider.grepToolName ? "path" : "file_path"
        guard case .string(let path)? = arguments[key] else { return false }
        return isGatewayPath(path.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Looking at files again is harmless. Anything that changes them may not be repeated blindly.
    private static func limits(_ tool: String) -> DeviceCallRunner.Limits {
        switch tool {
        case WorkspaceFilesystemToolProvider.readFileToolName, WorkspaceFilesystemToolProvider.globToolName,
             WorkspaceFilesystemToolProvider.grepToolName:
            .init(hostGrace: DeviceToolOffering.defaultHostGrace, replaySafe: true)
        case WorkspaceFilesystemToolProvider.bashToolName:
            // Builds and tests take a while, and a laptop that changes networks is back within minutes.
            .init(hostGrace: 300)
        default:
            .init(hostGrace: DeviceToolOffering.defaultHostGrace)
        }
    }
}
