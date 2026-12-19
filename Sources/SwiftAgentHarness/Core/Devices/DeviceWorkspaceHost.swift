import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// Runs the harness's file and shell tools in folders on this device, for an app that answers ``DeviceHost`` calls.
///
/// Nothing outside the folders offered here is read or written through file tools, whatever the Gateway asks for.
/// Commands run in this machine's sandbox, and can't leave it.
public actor DeviceWorkspaceHost {
    private let offered: [DeviceWorkspaceOffering]
    private let sandbox: SandboxGlobalSettings
    private let logger: Logger?
    private var hintsBySession: [String: SubdirectoryHintTracker] = [:]

    public init(
        workspaces: [DeviceWorkspaceOffering],
        sandbox: SandboxGlobalSettings = SandboxGlobalSettings(),
        logger: Logger? = nil
    ) {
        offered = workspaces
        self.sandbox = sandbox
        self.logger = logger
    }

    /// Answers a call whose ``DeviceInvoke/kind`` is ``DeviceInvoke/Kind/workspace``.
    public func run(_ call: DeviceInvoke) async throws -> DeviceCallResult {
        guard let request = try? call.arguments.decoded(as: DeviceWorkspaceArguments.self) else {
            return DeviceCallResult(error: "The workspace call couldn't be read.")
        }
        let root = FilesystemCanonicalPath.resolve(request.root)
        guard request.root.hasPrefix("/"), isOffered(root) else {
            return DeviceCallResult(error: "This device doesn't offer the folder \(request.root).")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
            return DeviceCallResult(error: "The folder \(request.root) doesn't exist on this device.")
        }
        switch DeviceWorkspaceQuery(rawValue: call.name) {
        case .checkout:
            let checkout = ProjectIdentity.checkout(at: root)
            let id = ProjectIdentity.derive(from: checkout)?.id
            return DeviceCallResult(value: try JSON(encoding: DeviceCheckout(projectRoot: checkout.projectRoot, projectId: id)))
        case .instructions:
            // The Gateway is loading the conversation's instructions afresh, so hints it was given before are gone.
            hintsBySession[request.session] = nil
            let known = (try? request.arguments.decoded(as: [String: String].self)) ?? [:]
            return DeviceCallResult(value: try JSON(encoding: instructionFiles(at: root, known: known)))
        case nil:
            return DeviceCallResult(value: try JSON(encoding: await runTool(call, request, root: root)))
        }
    }

    private func isOffered(_ root: String) -> Bool {
        offered.contains { offering in
            let folder = FilesystemCanonicalPath.resolve(offering.root)
            return root == folder || root.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }
    }

    private func runTool(_ call: DeviceInvoke, _ request: DeviceWorkspaceArguments, root: String) async throws -> DeviceToolReply {
        let tools = WorkspaceFilesystemToolProvider(
            workspaceRoot: root,
            execRuntime: ExecRuntimeService(workspaceRoot: root, globalSettings: sandbox, logger: logger),
            runtimeContext: ExecRuntimeContext(
                sessionKey: request.session, agentID: request.session, isMainSession: true, headless: true
            ),
            logger: logger,
            sessionStoreRoot: nil
        )
        let toolCall = ToolCall(name: call.name, arguments: request.arguments, id: call.callId)
        var reply = DeviceToolReply(try await tools.executeTool(toolCall))
        if hintsBySession.count > 256 { hintsBySession = [:] }
        let hints = hintsBySession[request.session] ?? SubdirectoryHintTracker()
        hintsBySession[request.session] = hints
        let found = await hints.newInstructionFiles(
            toolName: call.name, toolArgumentsJSON: TransformingToolProvider.debugArgumentsString(for: toolCall), root: root
        )
        reply.instructions = found.isEmpty ? nil : found.map {
            let isLocal = ($0.path as NSString).lastPathComponent.hasSuffix(".local.md")
            return DeviceInstructionFile(path: $0.path, scope: isLocal ? .local : .project, content: $0.content)
        }
        return reply
    }

    private func instructionFiles(at root: String, known: [String: String]) -> [DeviceInstructionFile] {
        ProjectInstructionDiscovery.projectFiles(cwd: root).compactMap { file in
            guard let content = try? String(contentsOfFile: file.path, encoding: .utf8) else { return nil }
            var found = DeviceInstructionFile(path: file.path, scope: file.isLocal ? .local : .project, content: content)
            if known[file.path] == found.contentHash { found.content = nil }
            return found
        }
    }
}
