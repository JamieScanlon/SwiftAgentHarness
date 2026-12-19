import EasyJSON
import Foundation
import SwiftAgentKit

/// Offers the owner's device-hosted tools. A tool is declared for as long as its device is enrolled; calling one whose
/// device is away gets a result that says so, and nothing runs anywhere else.
struct DeviceToolProvider: ToolProvider {
    typealias RunContext = @Sendable () async -> (conversationID: UUID, runID: UUID)?

    let name = "devices"
    let devices: DeviceService
    let calls: DeviceCalls
    let principal: String
    /// How long a call may hold its turn before it parks. Below the harness's own limit for a tool call.
    let parkAfter: TimeInterval
    /// The run the current call belongs to; `nil` where nothing can park.
    let runContext: RunContext

    static func parkAfter(toolCallTimeout: TimeInterval) -> TimeInterval { toolCallTimeout * 0.8 }

    func availableTools() async -> [ToolDefinition] {
        let tools = await devices.hostedTools(principal: principal).map { tool in
            let schema = tool.offering.inputSchema.asJSONValue
            return ToolDefinition(
                name: tool.registryName,
                description: "Runs on \(tool.device.name) (\(tool.device.deviceClass.rawValue)). \(tool.offering.description)",
                parameters: schema.map(MCPHarnessToolProvider.parameters(from:)) ?? [],
                type: .function,
                inputSchema: schema
            )
        }
        return await tools + devices.hostedAgents(principal: principal).map(\.definition)
    }

    private func agent(named name: String) async -> DeviceHostedAgent? {
        await devices.hostedAgents(principal: principal).first { $0.registryName == name }
    }

    private func tool(named name: String) async -> DeviceHostedTool? {
        await devices.hostedTools(principal: principal).first { $0.registryName == name }
    }

    func registrationSource(for definition: ToolDefinition) async -> ToolRegistrationSource { .unknown }

    func effectClass(for definition: ToolDefinition) async -> ToolEffectClass {
        await tool(named: definition.name)?.offering.risk == .read ? .readOnly : .mutating
    }

    func executionParallelHint(for definition: ToolDefinition) async -> ToolExecutionParallelHint {
        await tool(named: definition.name)?.offering.risk == .read ? .parallelizable : .serialOnly
    }

    func rawSchema(for definition: ToolDefinition) async -> JSON? {
        await tool(named: definition.name)?.offering.inputSchema
    }

    func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        guard let tool = await tool(named: definition.name) else { return await agent(named: definition.name)?.policyTags ?? [] }
        var tags = [ToolHost.device(tool.device.deviceId).policyTag, tool.offering.risk.policyTag]
        if tool.offering.risk > .read { tags.append(.init(rawValue: ToolRegistryEntry.PolicyTag.requiresApproval.rawValue)) }
        if tool.offering.risk == .elevated { tags.append(.init(rawValue: ToolRegistryEntry.PolicyTag.elevated.rawValue)) }
        if let schema = tool.offering.outputSchema { tags.append(ToolResultChannels.outputSchemaTag(schema)) }
        return tags
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        if await agent(named: toolCall.name) != nil { throw Error.agentCalledAsTool(toolCall.name) }
        guard let tool = await tool(named: toolCall.name) else {
            let text = "No connected or enrolled device offers \(toolCall.name)."
            return ToolResult(success: false, content: text, toolCallId: toolCall.id, error: text)
        }
        return try await DeviceCallRunner(devices: devices, calls: calls, parkAfter: parkAfter, runContext: runContext).run(
            kind: .tool,
            name: tool.offering.name,
            arguments: toolCall.arguments,
            toolCallID: toolCall.id,
            on: await host(for: tool),
            limits: .init(tool.offering)
        )
    }

    enum Error: Swift.Error, Equatable {
        /// The Sub-Agent Pool runs agents; a call for one never comes here.
        case agentCalledAsTool(String)
    }

    /// The device the tool names. Another one stands in only where both say their answers are interchangeable.
    private func host(for tool: DeviceHostedTool) async -> DeviceRecord {
        guard tool.offering.interchangeable, await !calls.isReachable(tool.device.deviceId) else { return tool.device }
        for other in await devices.hostedTools(principal: principal)
        where other.offering.interchangeable && other.offering.name == tool.offering.name && other.offering == tool.offering {
            if await calls.isReachable(other.device.deviceId) { return other.device }
        }
        return tool.device
    }
}

/// Runs one tool call on a device: waits a while, parks when the device drops or takes long, and turns every ending
/// into a result that tells "never ran" from "may have run".
struct DeviceCallRunner: Sendable {
    struct Limits: Sendable {
        var hostGrace: TimeInterval
        var timeout: TimeInterval?
        var replaySafe: Bool
        var onInput: ParkInputPolicy

        init(hostGrace: TimeInterval, timeout: TimeInterval? = nil, replaySafe: Bool = false, onInput: ParkInputPolicy = .wait) {
            self.hostGrace = hostGrace
            self.timeout = timeout
            self.replaySafe = replaySafe
            self.onInput = onInput
        }

        init(_ offering: DeviceToolOffering) {
            self.init(
                hostGrace: offering.hostGrace,
                timeout: offering.timeoutSeconds,
                replaySafe: offering.replay == .safe,
                onInput: offering.onInput
            )
        }
    }

    let devices: DeviceService
    let calls: DeviceCalls
    let parkAfter: TimeInterval
    let runContext: DeviceToolProvider.RunContext

    func run(
        kind: DeviceInvoke.Kind,
        name: String,
        arguments: JSON,
        toolCallID: String?,
        on device: DeviceRecord,
        limits: Limits
    ) async throws -> ToolResult {
        if let wake = ToolParkWake.current, let checkpoint = DeviceCalls.Checkpoint(in: wake.checkpoint) {
            let settlement = await settlement(of: wake, checkpoint)
            guard case .notReceived = settlement, limits.replaySafe else {
                // A redispatch may have gone to a stand-in, so the result names the device the call was sent to.
                let host = (try? await devices.device(checkpoint.deviceId)) ?? device
                return await result(settlement, from: host, toolCallID: toolCallID)
            }
        }

        let context = toolCallID == nil ? nil : await runContext()
        let origin = context.flatMap { context in
            toolCallID.map { DeviceCalls.Origin(conversationID: context.conversationID, runID: context.runID, toolCallID: $0) }
        }
        let deadline = limits.timeout.map { Date().addingTimeInterval($0) }
        let call = DeviceInvoke(
            callId: Self.callID(origin), kind: kind, name: name, arguments: arguments, deadline: deadline
        )
        guard await calls.start(call, on: device.deviceId, origin: origin, grace: limits.hostGrace) else {
            return await result(.notDispatched, from: device, toolCallID: toolCallID)
        }
        let patience = min(parkAfter, limits.timeout ?? .infinity)
        switch try await calls.wait(for: call.callId, patience: patience) {
        case .settled(let settlement):
            if origin == nil { await calls.giveUp(call.callId) }
            return await result(settlement, from: device, toolCallID: toolCallID)
        case .pending(let connected):
            let timedOut = connected && (limits.timeout ?? .infinity) <= patience
            guard !timedOut, let checkpoint = await calls.prepareToPark(call.callId) else {
                let settlement = await calls.conclusion(of: call.callId)
                await calls.giveUp(call.callId)
                return await result(settlement, from: device, toolCallID: toolCallID)
            }
            let key = DeviceCalls.signalKey(call.callId)
            return ToolPark(
                signals: [key],
                until: connected ? deadline : [Date().addingTimeInterval(limits.hostGrace), deadline].compactMap(\.self).min(),
                checkpoint: checkpoint.json,
                onInput: limits.onInput,
                signalRules: [key: .device(device.deviceId)]
            ).toolResult(toolCallId: toolCallID)
        }
    }

    private func settlement(of wake: ToolParkWake, _ checkpoint: DeviceCalls.Checkpoint) async -> DeviceCalls.Settlement {
        if let value = wake.signal?.value, let settlement = try? value.decoded(as: DeviceCalls.Settlement.self) {
            return settlement
        }
        let settlement = await calls.conclusion(of: checkpoint.callId, received: checkpoint.received)
        await calls.giveUp(checkpoint.callId)
        return settlement
    }

    /// Starts with the tool call's own id, so logs on both sides can be matched. Models reuse those ids, even within a
    /// run, and the device must not take a new call for an old one, so each gets a tail of its own.
    private static func callID(_ origin: DeviceCalls.Origin?) -> String {
        let tail = UUID().uuidString.prefix(8).lowercased()
        guard let origin else { return String(tail) + UUID().uuidString.suffix(12).lowercased() }
        return "\(origin.conversationID.uuidString.lowercased())/\(origin.runID.uuidString.lowercased())/\(origin.toolCallID)/\(tail)"
    }

    // MARK: - Results

    static let unavailableKind = "host_unavailable"
    static let interruptedKind = "interrupted"

    func result(_ settlement: DeviceCalls.Settlement, from device: DeviceRecord, toolCallID: String?) async -> ToolResult {
        switch settlement {
        case .result(let answer):
            return Self.toolResult(answer, toolCallID: toolCallID)
        case .notDispatched, .notReceived:
            let current = try? await devices.device(device.deviceId)
            let revoked = current?.isRevoked ?? false
            let seen = (current ?? device).lastSeenAt
            var fields: [String: JSON] = [
                "kind": .string(Self.unavailableKind),
                "deviceId": .string(device.deviceId),
                "dispatched": .boolean(false),
                "retryable": .boolean(!revoked),
            ]
            if let seen { fields["lastSeenAt"] = .integer(Int(seen.timeIntervalSince1970 * 1000)) }
            let since = seen.map { " It was last seen at \($0.ISO8601Format())." } ?? ""
            let advice = revoked
                ? "The device was removed, so this won't work again."
                : "Calling again is safe once the device is back. Nothing was run on another machine instead."
            return Self.failure(
                "\(device.name) can't be reached, so this call never ran.\(since) \(advice)", fields, toolCallID: toolCallID
            )
        case .outcomeUnknown:
            return Self.failure(
                "\(device.name) took this call and then went away before answering. It may have run, in part or in full: "
                    + "check what it did before you call it again.",
                [
                    "kind": .string(Self.interruptedKind),
                    "deviceId": .string(device.deviceId),
                    "outcomeUnknown": .boolean(true),
                ],
                toolCallID: toolCallID
            )
        }
    }

    private static func failure(_ text: String, _ fields: [String: JSON], toolCallID: String?) -> ToolResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let typed = (try? encoder.encode(JSON.object(fields))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let content = "\(text)\n\(typed)"
        return ToolResult(
            success: false, content: content, metadata: .object(["device": .object(fields)]), toolCallId: toolCallID, error: content
        )
    }

    /// Takes only what a device may say: the text, the images and the structured value. Anything else in the answer,
    /// such as metadata the harness itself acts on, is dropped.
    static func toolResult(_ answer: DeviceCallResult, toolCallID: String?) -> ToolResult {
        if let error = answer.error {
            return ToolResult(success: false, content: error, toolCallId: toolCallID, error: error)
        }
        guard let value = answer.value, var reply = try? value.decoded(as: DeviceToolReply.self) else {
            let text = "The device's answer couldn't be read. The call ran; check what it did."
            return ToolResult(success: false, content: text, toolCallId: toolCallID, error: text)
        }
        let metadata: JSON = .object(reply.structuredOutput.map { [ToolResultChannels.structuredOutputKey: $0] } ?? [:])
        if let hints = reply.instructions, !reply.isError {
            // The device found these and the Gateway decides whether the model may see them.
            let text = SubdirectoryHintTracker.appending(hints.compactMap { file in file.content.map { (file.path, $0) } }, to: "")
            if !text.isEmpty { reply.parts.append(.text(text)) }
        }
        let text = reply.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
        return ToolResult(
            success: !reply.isError, parts: reply.parts, metadata: metadata, toolCallId: toolCallID, error: reply.isError ? text : nil
        )
    }
}

/// What a device's tool returns.
public struct DeviceToolReply: Codable, Sendable {
    public var parts: [ToolResultContentPart]
    public var structuredOutput: JSON?
    public var isError: Bool
    /// Instruction files in folders a workspace tool touched for the first time.
    var instructions: [DeviceInstructionFile]?

    public init(parts: [ToolResultContentPart], structuredOutput: JSON? = nil, isError: Bool = false) {
        self.parts = parts
        self.structuredOutput = structuredOutput
        self.isError = isError
    }

    public init(_ text: String, structuredOutput: JSON? = nil, isError: Bool = false) {
        self.init(parts: [.text(text)], structuredOutput: structuredOutput, isError: isError)
    }

    public init(_ result: ToolResult) {
        self.init(
            parts: result.success ? result.contentParts : [.text(result.error ?? result.content)],
            structuredOutput: ToolResultChannels.structuredOutput(of: result),
            isError: !result.success
        )
    }
}

private extension JSON {
    var asJSONValue: JSONValue? {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}
