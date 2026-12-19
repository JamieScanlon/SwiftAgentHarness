import EasyJSON
import Foundation
import SwiftAgentKit

/// Arguments of a call whose ``DeviceInvoke/kind`` is ``DeviceInvoke/Kind/command``.
struct DeviceCommandArguments: Codable, Sendable {
    var command: String
    /// Where to run it. Unset, the device decides.
    var directory: String?
}

/// The device where commands run that are let out of the sandbox, when the owner picked one for that.
struct DeviceEscapePath: Sendable {
    let deviceID: String
    let deviceName: String
    let principal: String
    let devices: DeviceService
    let runner: DeviceCallRunner
    /// The conversation's folder, when it is on this same device.
    let directory: String?

    /// Why the device can't be used at all. Being offline is no such reason: the call itself finds that out.
    func problem() async -> String? {
        guard let device = try? await devices.device(deviceID), device.principal == principal, !device.isRevoked else {
            return "Commands outside the sandbox are set to run on a device that isn't enrolled."
        }
        guard device.grants.mayHost, await devices.capabilities(of: deviceID)?.runsCommands == true else {
            return "Commands outside the sandbox are set to run on \(device.name), which doesn't offer to run any."
        }
        return nil
    }

    /// Whether the current call already went to the device before its run was parked, so it was approved then.
    static var isResuming: Bool { DeviceCalls.Checkpoint(in: ToolParkWake.current?.checkpoint) != nil }

    func run(_ command: String, toolCallID: String?) async throws -> ToolResult {
        guard let device = try await devices.device(deviceID) else { throw DeviceError.unknownDevice }
        return try await runner.run(
            kind: .command,
            name: "run",
            arguments: try JSON(encoding: DeviceCommandArguments(command: command, directory: directory)),
            toolCallID: toolCallID,
            on: device,
            limits: .init(hostGrace: 300)
        )
    }
}

/// Runs shell commands on this device with no sandbox around them, for an app that answers ``DeviceHost`` calls.
///
/// Only for a device whose ``DeviceCapabilities/runsCommands`` is set. The Gateway asks the owner before each command.
public struct DeviceCommandHost: Sendable {
    private let home: URL

    /// - Parameter home: Where a command runs that names no folder.
    public init(home: URL = URL(fileURLWithPath: NSHomeDirectory())) {
        self.home = home
    }

    /// Answers a call whose ``DeviceInvoke/kind`` is ``DeviceInvoke/Kind/command``.
    public func run(_ call: DeviceInvoke) async throws -> DeviceCallResult {
        guard let request = try? call.arguments.decoded(as: DeviceCommandArguments.self) else {
            return DeviceCallResult(error: "The command couldn't be read.")
        }
        let result = try await ShellProcessRunner.runSupervised(
            argv: ["/bin/bash", "-c", request.command], cwd: request.directory ?? home.path
        )
        try Task.checkCancellation()
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        let reply = result.exitCode == 0
            ? DeviceToolReply(output)
            : DeviceToolReply("\(output)\n[exit code \(result.exitCode)]", isError: true)
        return DeviceCallResult(value: try JSON(encoding: reply))
    }
}
