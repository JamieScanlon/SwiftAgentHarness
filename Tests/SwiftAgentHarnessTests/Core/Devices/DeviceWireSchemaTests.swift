import EasyJSON
import Foundation
import Testing
@testable import SwiftAgentHarness

/// The published schemas forbid unknown keys, so every field a frame can carry must be declared there.
@Suite("Device frames match the WebSocket schemas")
struct DeviceWireSchemaTests {
    /// Checks the parts of JSON Schema these files use, and returns what doesn't hold.
    private struct Checker {
        let defs: [String: Any]

        init(_ name: String) throws {
            var url = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { url.deleteLastPathComponent() }
            let data = try Data(contentsOf: url.appending(path: "openapi/schemas/ws/\(name).schema.json"))
            root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            defs = root["$defs"] as? [String: Any] ?? [:]
        }

        let root: [String: Any]

        func problems(_ text: String) throws -> [String] {
            problems(try JSONSerialization.jsonObject(with: Data(text.utf8)), root, "$")
        }

        private func problems(_ value: Any, _ schema: [String: Any], _ path: String) -> [String] {
            if let ref = schema["$ref"] as? String {
                return problems(value, defs[String(ref.dropFirst("#/$defs/".count))] as? [String: Any] ?? [:], path)
            }
            if let options = schema["oneOf"] as? [[String: Any]] {
                let kind = (value as? [String: Any])?["kind"] as? String
                let match = options.first { (($0["properties"] as? [String: Any])?["kind"] as? [String: Any])?["const"] as? String == kind }
                guard let match else { return ["\(path): no schema for kind \(kind ?? "none")"] }
                return problems(value, match, path)
            }
            var found: [String] = []
            if let allowed = schema["enum"] as? [String], !allowed.contains(value as? String ?? "") { found.append("\(path): \(value)") }
            switch schema["type"] as? String {
            case "object":
                guard let object = value as? [String: Any] else { return found + ["\(path): not an object"] }
                let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
                for key in schema["required"] as? [String] ?? [] where object[key] == nil { found.append("\(path).\(key) missing") }
                for (key, item) in object {
                    if let inner = properties[key] {
                        found += problems(item, inner, "\(path).\(key)")
                    } else if schema["additionalProperties"] as? Bool == false {
                        found.append("\(path).\(key) undeclared")
                    }
                }
            case "array":
                guard let array = value as? [Any] else { return found + ["\(path): not an array"] }
                if let items = schema["items"] as? [String: Any] {
                    for (index, item) in array.enumerated() { found += problems(item, items, "\(path)[\(index)]") }
                }
            case "string": if !(value is String) { found.append("\(path): not a string") }
            case "number", "boolean": if !(value is NSNumber) { found.append("\(path): not a number or boolean") }
            default: break
            }
            return found
        }
    }

    private static let capabilities = DeviceCapabilities(
        tools: [DeviceToolOffering(
            name: "build", description: "Builds", outputSchema: .object([:]), risk: .elevated, hostGraceSeconds: 5, timeoutSeconds: 60,
            replay: .safe, onInput: .supersede, interchangeable: true
        )],
        workspaces: [DeviceWorkspaceOffering(root: "/w", name: "W")],
        runsCommands: true,
        displays: [FakeDisplayTarget.hostManifest],
        agents: [.init(name: "coder", description: "Writes code", hostGraceSeconds: 60, timeoutSeconds: 600)],
        models: [.init(
            id: "m", displayName: "M", family: "f", capabilities: [.completion, .tools], responseFormats: [.text, .jsonSchema],
            contextTokens: 1, maxOutputTokens: 1, useClasses: ["fast"]
        )]
    )

    @Test("Frames from a device, which also survive a round trip")
    func clientFrames() throws {
        let schema = try Checker("device-client-frame")
        let answer = DeviceCallResult(value: .object(["a": .integer(1)]))
        let frames: [DeviceClientFrame] = [
            .state(DeviceSurfaceState(foreground: true, idleSeconds: 1, screenLocked: false, quiet: true)),
            .host(Self.capabilities),
            .reconcile([
                DeviceCallReport(callId: "a", state: .completed, result: answer), DeviceCallReport(callId: "b", state: .running),
                DeviceCallReport(callId: "c", state: .interrupted), DeviceCallReport(callId: "d", state: .unknown),
            ]),
            .received(callId: "a/b"),
            .result(callId: "a/b", answer),
            .result(callId: "a/b", DeviceCallResult(error: "no")),
            .event(DeviceEvent(
                eventId: "e1", kind: "file", text: "changed", occurredAt: Date(timeIntervalSince1970: 1_000), workspace: "/w",
                conversationId: UUID(), fromStranger: true
            )),
            .channelData(channelId: "c", Data([1, 2, 3])), .channelClose(channelId: "c"),
        ]
        for frame in frames {
            #expect(try schema.problems(frame.json) == [])
            #expect(DeviceClientFrame.decode(Data(frame.json.utf8))?.json == frame.json)
        }
        #expect(try schema.problems(#"{"kind":"device_received"}"#) == ["$.callId missing"])
    }

    @Test("Frames to a device, which also survive a round trip")
    func serverFrames() throws {
        let schema = try Checker("device-server-frame")
        let call = DeviceInvoke(
            callId: "c", kind: .workspace, name: "read", arguments: .object(["path": .string("x")]), deadline: Date(timeIntervalSince1970: 1_000)
        )
        let frames: [DeviceServerFrame] = [
            .closing(.revoked), .hostRefused(reason: "no"), .reconcile(callIds: ["a"]), .invoke(call), .cancel(callId: "a"), .settled(callIds: ["a"]),
            .notification(DeviceNotification(
                .woken, conversationId: UUID(), runId: UUID(), title: "Build", createdAt: Date(timeIntervalSince1970: 1_000), quiet: true
            )),
            .approvals([]), .eventOutcome(eventId: "e1", .duplicate),
            .channelOpen(channelId: "c", display: "screen"), .channelData(channelId: "c", Data([1, 2, 3])), .channelClose(channelId: "c"),
            .approvals([DeviceApprovalCard(
                approvalId: "a|b", conversationId: UUID(), runId: UUID(), toolCallId: "t", title: "Run it", presentation: .standard(title: "Run it"),
                placement: ToolCallPlacement(risk: .write, deviceId: "dev_1", deviceName: "Mac"),
                requestedAt: Date(timeIntervalSince1970: 1_000), expiresAt: Date(timeIntervalSince1970: 2_000), authority: .needsVerification, nonce: "n"
            )]),
            .approvals([DeviceApprovalCard(
                approvalId: "a|c", conversationId: UUID(), title: "Delegate",
                placement: ToolCallPlacement(
                    risk: .execute, agent: ToolCallAgent(name: "Researcher", transport: .a2a, endpoint: URL(string: "https://a.example"))
                ),
                requestedAt: Date(timeIntervalSince1970: 1_000), authority: .allowed
            )]),
        ]
        for frame in frames {
            #expect(try schema.problems(frame.json) == [])
            #expect(DeviceServerFrame.decode(frame.json) == frame)
        }
    }

    @Test("Topic payloads", arguments: DeviceClass.allCases)
    func topics(deviceClass: DeviceClass) throws {
        let entry = DevicesRegistryPayload.Entry(
            deviceId: "d", name: "Mac", deviceClass: deviceClass, presence: .backgrounded, lastSeenAt: Date(), capabilities: .init(Self.capabilities)
        )
        #expect(try Checker("devices-registry-payload").problems(DeviceFrameCoding.text(DevicesRegistryPayload(devices: [entry]))) == [])
        let attended = AttentionPayload.Attended(deviceId: "d", name: "Mac", deviceClass: deviceClass, since: Date(), quiet: true)
        #expect(try Checker("attention-payload").problems(DeviceFrameCoding.text(AttentionPayload(attended: attended))) == [])
    }

    @Test("A conversation's state says which machine holds its files")
    func conversationState() async throws {
        let schema = try Checker("conversation-state-payload")
        for workspace in [WorkspaceRef(deviceId: "dev_1", root: "/code", projectId: "example.test/app"), nil] {
            var conversation = InputRouteSupport.conversation(id: UUID())
            conversation.workspace = workspace
            let payload = await ConversationStateSnapshotBuilder.build(
                conversationID: conversation.id,
                conversation: ProtocolOnlyConversationGatewayStub(conversationsByID: [conversation.id: conversation]),
                runtime: nil
            )
            #expect(payload.workspace == workspace)
            #expect(try schema.problems(DeviceFrameCoding.text(payload)) == [])
        }
    }
}
