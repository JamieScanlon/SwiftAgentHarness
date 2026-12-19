import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private actor AskedApprovals: ExecApprovalDelivering {
    private(set) var asked: [ExecApprovalRequest] = []
    private let answer: ExecApprovalDeliveryResult
    init(_ answer: ExecApprovalDeliveryResult = .approved) { self.answer = answer }
    func requestApproval(_ request: ExecApprovalRequest, headless: Bool) -> ExecApprovalDeliveryResult {
        asked.append(request)
        return answer
    }
    func sendFollowup(approvalID: String, approved: Bool) {}
}

@Suite("Devices: commands outside the sandbox")
struct DeviceCommandTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let calls = DeviceCalls()
    private let connections: DeviceConnections

    init() { connections = DeviceConnections(devices: service, calls: calls) }

    private func escape(_ device: String, name: String = "Studio Mac", directory: String? = nil) -> DeviceEscapePath {
        DeviceEscapePath(
            deviceID: device, deviceName: name, principal: InputSubmitter.localPrincipal, devices: service,
            runner: DeviceCallRunner(devices: service, calls: calls, parkAfter: 30, runContext: { nil }), directory: directory
        )
    }

    private func tools(_ path: DeviceEscapePath, _ approvals: AskedApprovals, root: String = NSTemporaryDirectory()) -> WorkspaceFilesystemToolProvider {
        WorkspaceFilesystemToolProvider(
            workspaceRoot: root,
            execRuntime: ExecRuntimeService(workspaceRoot: root, approvalDelivery: approvals),
            runtimeContext: ExecRuntimeContext(sessionKey: "s", agentID: "s", isMainSession: true),
            perCallElevationModes: ["bash": .ask],
            escapePath: path
        )
    }

    private func connect(_ identity: DeviceSessionIdentity, _ run: @escaping @Sendable (DeviceInvoke) async throws -> DeviceCallResult) async -> DeviceLink {
        let app = DeviceHost(capabilities: DeviceCapabilities(runsCommands: true), journal: MemoryJournal(), handler: run)
        let link = DeviceLink(app, as: identity, to: connections)
        await waitUntil { await calls.isReachable(identity.deviceId) }
        return link
    }

    private func bash(_ command: String, _ more: [String: JSON] = [:]) -> ToolCall {
        ToolCall(name: "bash", arguments: .object(["command": .string(command), "elevated": .boolean(true)].merging(more) { $1 }), id: "t")
    }

    @Test("The path is written as gateway or device:<id>, and read from the elevated policy")
    func path() throws {
        #expect(ElevatedExecPath(rawValue: "gateway") == .gateway)
        #expect(ElevatedExecPath(rawValue: "device:dev_1") == .device("dev_1"))
        for bad in ["node", "device:", "device", ""] { #expect(ElevatedExecPath(rawValue: bad) == nil) }
        let coded = try JSONEncoder().encode([ElevatedExecPath.device("dev_1"), .gateway])
        #expect(String(decoding: coded, as: UTF8.self) == #"["device:dev_1","gateway"]"#)
        #expect(try JSONDecoder().decode([ElevatedExecPath].self, from: coded) == [.device("dev_1"), .gateway])
        #expect(ToolPolicyConfiguration.parseElevatedBlock(["perCall": ["bash"], "path": "device:dev_1"]).path == .device("dev_1"))
        #expect(ToolPolicyConfiguration.parseElevatedBlock(["perCall": ["bash"]]).path == .gateway)
    }

    @Test("The command is approved by name of the machine, then runs there and nowhere else")
    func runs() async throws {
        let mac = try await service.enrolled().identity
        let work = DeviceWork()
        _ = await connect(mac) { try await work.run($0) }
        let approvals = AskedApprovals()
        let result = try await tools(escape(mac.deviceId, directory: "/code"), approvals).executeTool(bash("make"))
        #expect(result.success && result.content == "ran run", "\(result.content)")
        let call = try #require(await work.started.first)
        #expect(call.kind == .command)
        let arguments = try call.arguments.decoded(as: DeviceCommandArguments.self)
        #expect(arguments.command == "make" && arguments.directory == "/code")
        let asked = try #require(await approvals.asked.first)
        #expect(asked.deviceID == mac.deviceId)
        #expect(String(describing: asked.presentation).contains("Runs on Studio Mac outside any sandbox."))
        #expect(await approvals.asked.count == 1)
    }

    @Test("A denied command never reaches the device")
    func denied() async throws {
        let mac = try await service.enrolled().identity
        let work = DeviceWork()
        _ = await connect(mac) { try await work.run($0) }
        let result = try await tools(escape(mac.deviceId), AskedApprovals(.denied("no"))).executeTool(bash("make"))
        #expect(!result.success)
        #expect(await work.started.isEmpty)
    }

    @Test("Nobody is asked about a device that can't do it, and nothing runs on this machine instead")
    func unusable() async throws {
        let approvals = AskedApprovals()
        func result(_ device: String) async throws -> String {
            let result = try await tools(escape(device), approvals).executeTool(bash("echo here"))
            #expect(!result.success)
            return result.error ?? result.content
        }
        #expect(try await result("dev_gone").contains("isn't enrolled"))
        let mac = try await service.enrolled().identity
        #expect(try await result(mac.deviceId).contains("doesn't offer to run any"))
        try await service.publish(DeviceCapabilities(runsCommands: true), by: mac)
        let background = try await tools(escape(mac.deviceId), approvals).executeTool(bash("x", ["run_in_background": .boolean(true)]))
        #expect(!background.success && background.error?.contains("background") == true)
        #expect(await approvals.asked.isEmpty)
        // Offline is found out by the call itself.
        let offline = try await result(mac.deviceId)
        #expect(offline.contains("host_unavailable") && offline.contains("\"dispatched\":false"), "\(offline)")
        try await service.revokeDevice(mac.deviceId, principal: mac.principal)
        #expect(try await result(mac.deviceId).contains("isn't enrolled"))
    }

    @Test("The model is told which machine an elevated command runs on")
    func declared() async throws {
        let definitions = await tools(escape("d", directory: "/code"), AskedApprovals()).availableTools()
        let elevated = try #require(definitions.first { $0.name == "bash" }?.parameters.first { $0.name == "elevated" })
        #expect(elevated.description.contains("on Studio Mac") && elevated.description.contains("/code"))
        #expect(definitions.map(\.name) == WorkspaceFilesystemToolProvider.toolDefinitions.map(\.name))
    }

    @Test("An elevated command in a device's folder takes the escape path, and other commands the device's sandbox")
    func fromDeviceWorkspace() async throws {
        let mac = try await service.enrolled().identity
        let work = DeviceWork()
        _ = await connect(mac) { try await work.run($0) }
        let path = escape(mac.deviceId, directory: "/code")
        let provider = DeviceWorkspaceToolProvider(
            workspace: WorkspaceRef(deviceId: mac.deviceId, root: "/code"), session: "s", gatewayFiles: tools(path, AskedApprovals()),
            isGatewayPath: { _ in false }, memoryOnly: false, devices: service, runner: path.runner, escapePath: path
        )
        _ = try await provider.executeTool(bash("make"))
        _ = try await provider.executeTool(ToolCall(name: "bash", arguments: .object(["command": .string("ls")]), id: "u"))
        #expect(await work.started.map(\.kind) == [.command, .workspace])
        let bash = await provider.availableTools().first { $0.name == "bash" }
        #expect(bash?.parameters.contains { $0.name == "elevated" } == true)
    }

    #if os(macOS)
    @Test("On the device a command runs unsandboxed in the folder it names, and a failure says so")
    func onDevice() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cmd-\(UUID().uuidString)")
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("cmd-\(UUID().uuidString)")
        for url in [folder, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { for url in [folder, other] { try? FileManager.default.removeItem(at: url) } }
        let host = DeviceCommandHost(home: folder)
        func run(_ command: String, in directory: String? = nil) async throws -> ToolResult {
            let arguments = try JSON(encoding: DeviceCommandArguments(command: command, directory: directory))
            return DeviceCallRunner.toolResult(
                try await host.run(DeviceInvoke(callId: "c", kind: .command, name: "run", arguments: arguments)), toolCallID: "t"
            )
        }
        #expect(try await run("pwd").content.contains(folder.lastPathComponent))
        #expect(try await run("pwd", in: other.path).content.contains(other.lastPathComponent))
        #expect(try await run("echo x > '\(other.path)/made'").success)
        #expect(FileManager.default.fileExists(atPath: other.path + "/made"))
        let failed = try await run("echo oops >&2; exit 3")
        #expect(!failed.success && failed.content.contains("oops") && failed.content.contains("[exit code 3]"))
        #expect(try await host.run(DeviceInvoke(callId: "c", kind: .command, name: "run", arguments: .object([:]))).error != nil)
    }

    @Test("Stopping the call stops the command")
    func cancelled() async throws {
        let task = Task {
            try await DeviceCommandHost().run(DeviceInvoke(
                callId: "c", kind: .command, name: "run", arguments: JSON(encoding: DeviceCommandArguments(command: "sleep 30", directory: nil))
            ))
        }
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        task.cancel()
        _ = await task.result
        #expect(ContinuousClock.now - start < .seconds(10))
    }
    #endif
}
