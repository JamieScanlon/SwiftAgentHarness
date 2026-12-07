import Foundation
import Testing
@testable import SwiftAgentHarness

/// The runtime lifecycle payload schema forbids unknown keys, so every field the admission events encode must be
/// declared there.
@Suite("Input admission wire payloads match the WebSocket schemas")
struct InputAdmissionWireSchemaTests {
    private static func schema(_ name: String) throws -> [String: Any] {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        let data = try Data(contentsOf: url.appending(path: "openapi/schemas/ws/\(name)"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func encodedObject(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private static func lifecyclePayloads() -> [RuntimeLifecycleEventPayload] {
        let conversationID = UUID()
        let runID = UUID()
        let submitter = InputSubmitter(principal: "alice", inputTrustRaw: "user", senderIsOwner: nil, origin: .interactive)
        var input = PendingInput(
            inputId: UUID(),
            conversationId: conversationID,
            delivery: .steer,
            content: PendingInputContent(text: "hi", attachments: [PendingInputAttachment(blobId: "b1", name: "a.png", mimeType: "image/png")]),
            submitter: submitter,
            turnProvenance: PendingInputTurnProvenance()
        )
        input.targetRunId = runID
        var held = input
        held.heldReason = PendingInputHeldReason.runErrored
        let events = [
            InputQueueEvent(kind: .queued, conversationID: conversationID, input: input, position: 0, runID: runID),
            InputQueueEvent(kind: .received, conversationID: conversationID, input: input, admission: .steer, runID: runID),
            InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .client),
            InputQueueEvent(kind: .converted, conversationID: conversationID, input: input),
            InputQueueEvent(kind: .held, conversationID: conversationID, input: held),
        ]
        let skipped = RuntimeLifecycleEventPayload(
            name: .toolCallCompleted,
            conversationID: conversationID,
            runID: runID,
            iteration: 1,
            toolName: "read_file",
            toolCallID: "call-2",
            inputID: input.inputId,
            reason: "steer",
            outcome: TranscriptToolResultOutcome.skipped.rawValue
        )
        return events.map(AgentRuntimeSessionService.lifecyclePayload(for:)) + [skipped]
    }

    @Test("input.* and skipped tool.callCompleted payloads use only declared names and keys")
    func lifecyclePayloadsMatchSchema() throws {
        let schema = try Self.schema("runtime-lifecycle-event-payload.schema.json")
        let properties = try #require(schema["properties"] as? [String: Any])
        let names = try #require((properties["name"] as? [String: Any])?["enum"] as? [String])
        let outcomes = try #require((properties["outcome"] as? [String: Any])?["enum"] as? [String])
        for payload in Self.lifecyclePayloads() {
            let object = try Self.encodedObject(payload)
            #expect(names.contains(payload.name.rawValue))
            let undeclared = Set(object.keys).subtracting(properties.keys)
            #expect(undeclared.isEmpty, "\(payload.name.rawValue) encodes undeclared keys \(undeclared.sorted())")
            if let outcome = payload.outcome {
                #expect(outcomes.contains(outcome))
            }
        }
        for name in RuntimeLifecycleEventName.allInputEventNames {
            #expect(names.contains(name.rawValue))
        }
    }

    @Test("pendingInputs on the state payload carries the declared counts")
    func pendingInputsMatchesSchema() throws {
        let schema = try Self.schema("conversation-state-payload.schema.json")
        let properties = try #require(schema["properties"] as? [String: Any])
        let pending = try #require(properties["pendingInputs"] as? [String: Any])
        let declared = try #require(pending["properties"] as? [String: Any])
        let object = try Self.encodedObject(PendingInputCounts(steer: 1, followup: 2, held: 3))
        #expect(Set(object.keys) == Set(declared.keys))
        #expect(Set(object.keys) == Set(try #require(pending["required"] as? [String])))
    }
}

private extension RuntimeLifecycleEventName {
    static let allInputEventNames: [RuntimeLifecycleEventName] = [
        .inputQueued, .inputReceived, .inputWithdrawn, .inputConverted, .inputHeld,
    ]
}
