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

extension InputAdmissionWireSchemaTests {
    private static func parkPayloads() -> [RuntimeLifecycleEventPayload] {
        let conversationID = UUID()
        let runID = UUID()
        let park = ParkSummary(
            kind: .tool,
            toolCallIds: ["call-1"],
            signals: ["job:1"],
            until: Date(timeIntervalSince1970: 100),
            deadline: Date(timeIntervalSince1970: 200)
        )
        return [
            RuntimeLifecycleEventPayload(name: .runParked, conversationID: conversationID, runID: runID, toolCallID: "call-1", park: park),
            RuntimeLifecycleEventPayload(name: .runWoken, conversationID: conversationID, runID: runID, toolCallID: "call-1", reason: "signal"),
            RuntimeLifecycleEventPayload(
                name: .runRecovered,
                conversationID: conversationID,
                runID: runID,
                reason: "restart",
                recoveryAction: .continued,
                continuedRunID: UUID()
            ),
        ]
    }

    @Test("run.parked, run.woken and run.recovered payloads use only declared names and keys")
    func parkPayloadsMatchSchema() throws {
        let schema = try Self.schema("runtime-lifecycle-event-payload.schema.json")
        let properties = try #require(schema["properties"] as? [String: Any])
        let names = try #require((properties["name"] as? [String: Any])?["enum"] as? [String])
        let actions = try #require((properties["recoveryAction"] as? [String: Any])?["enum"] as? [String])
        #expect(Set(actions) == Set(RunRecoveryAction.allCases.map(\.rawValue)))
        let parkProperties = try #require((properties["park"] as? [String: Any])?["properties"] as? [String: Any])
        for payload in Self.parkPayloads() {
            let object = try Self.encodedObject(payload)
            #expect(names.contains(payload.name.rawValue))
            let undeclared = Set(object.keys).subtracting(properties.keys)
            #expect(undeclared.isEmpty, "\(payload.name.rawValue) encodes undeclared keys \(undeclared.sorted())")
            if let park = object["park"] as? [String: Any] {
                #expect(Set(park.keys).isSubset(of: Set(parkProperties.keys)))
            }
        }
    }

    @Test("recovery and parks on the state payload carry the declared keys")
    func recoveryAndParksMatchSchema() throws {
        let schema = try Self.schema("conversation-state-payload.schema.json")
        let properties = try #require(schema["properties"] as? [String: Any])
        let recovery = try #require(properties["recovery"] as? [String: Any])
        let recoveryObject = try Self.encodedObject(
            ConversationRecoveryState(status: .deferred, reason: "directory_down", nextAttemptAt: Date(timeIntervalSince1970: 10))
        )
        #expect(Set(recoveryObject.keys) == Set(try #require(recovery["properties"] as? [String: Any]).keys))
        #expect(Set(recoveryObject.keys) == Set(try #require(recovery["required"] as? [String])))

        let parks = try #require(properties["parks"] as? [String: Any])
        let item = try #require(parks["items"] as? [String: Any])
        let records = ["call-1.c1", "call-1.c2"].map { nestedCallID in
            ParkRecord(
                runId: UUID(), toolCallIds: ["call-1"], nestedCallID: nestedCallID, kind: .tool,
                wake: ParkWakeSources(signals: ["job:\(nestedCallID)"], until: Date(timeIntervalSince1970: 1)),
                deadline: Date(timeIntervalSince1970: 2), onInput: .wait, parkedAt: Date(timeIntervalSince1970: 0), approval: nil,
                toolName: "wait_for"
            )
        }
        let summaries = ParkSummary.summaries(of: records)
        #expect(summaries.count == 1, "a program's waits read as one park")
        let parkObject = try Self.encodedObject(try #require(summaries.first))
        #expect(Set(parkObject.keys) == Set(try #require(item["properties"] as? [String: Any]).keys))
        #expect(Set(try #require(item["required"] as? [String])).isSubset(of: Set(parkObject.keys)))
        #expect(parkObject["until"] as? Int == 1_000)
        #expect(parkObject["deadline"] as? Int == 2_000)

        let event = try Self.schema("runtime-lifecycle-event-payload.schema.json")
        let eventPark = try #require((event["properties"] as? [String: Any])?["park"] as? [String: Any])
        for declared in [item, eventPark] {
            let fields = try #require(declared["properties"] as? [String: Any])
            let kinds = try #require((fields["kind"] as? [String: Any])?["enum"] as? [String])
            #expect(Set(kinds) == Set(ParkSummary.Kind.allCases.map(\.rawValue)))
            #expect((fields["deadline"] as? [String: Any])?["type"] as? String == "integer")
            let nestedItem = try #require((fields["nested"] as? [String: Any])?["items"] as? [String: Any])
            let nestedObject = try #require((parkObject["nested"] as? [[String: Any]])?.first)
            #expect(Set(nestedObject.keys) == Set(try #require(nestedItem["properties"] as? [String: Any]).keys))
            #expect(Set(try #require(nestedItem["required"] as? [String])).isSubset(of: Set(nestedObject.keys)))
        }
        let outcomes = try #require((event["properties"] as? [String: Any])?["outcome"] as? [String: Any])
        #expect(Set(try #require(outcomes["enum"] as? [String])) == ["skipped", "superseded", "cancelled", "interrupted"])
    }
}

private extension RuntimeLifecycleEventName {
    static let allInputEventNames: [RuntimeLifecycleEventName] = [
        .inputQueued, .inputReceived, .inputWithdrawn, .inputConverted, .inputHeld,
    ]
}
