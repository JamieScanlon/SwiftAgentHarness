import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitOrchestrator
import Testing
@testable import SwiftAgentHarness

@Suite("Tool argument validation")
struct ToolArgumentValidationTests {
    private func json(_ text: String) throws -> JSON {
        try JSON.decodingWithoutNulls(Data(text.utf8))
    }

    private func entry(_ schema: String, tags: Set<ToolRegistryEntry.PolicyTag> = []) throws -> ToolRegistryEntry {
        ToolRegistryEntry(
            definition: ToolDefinition(name: "lookup", description: "Looks things up.", parameters: [], type: .function),
            source: .local,
            policyTags: tags,
            canonicalParametersSchema: try json(schema),
            originalParametersSchema: try json(schema)
        )
    }

    private func failure(
        _ arguments: String, _ schema: String, parent: ToolCallParent? = nil, tags: Set<ToolRegistryEntry.PolicyTag> = []
    ) throws -> String? {
        ToolArgumentValidation.failure(
            for: ToolCallRequest(id: "c1", name: "lookup", arguments: try json(arguments), parent: parent),
            entry: try entry(schema, tags: tags)
        )
    }

    private let schema = #"{"type":"object","properties":{"city":{"type":"string"},"days":{"type":"integer","maximum":7}},"required":["city"]}"#

    @Test("a valid call passes, undeclared fields included unless the schema closes the object")
    func valid() throws {
        #expect(try failure(#"{"city":"Oslo","days":3}"#, schema) == nil)
        #expect(try failure(#"{"city":"Oslo","extra":true}"#, schema) == nil)
    }

    @Test("the error names the field, the constraint and the schema")
    func namesField() throws {
        let wrongType = try #require(try failure(#"{"city":"Oslo","days":"three"}"#, schema))
        #expect(wrongType.contains("lookup"))
        #expect(wrongType.contains("arguments.days: expected integer, got string"))
        #expect(wrongType.contains(#""required":["city"]"#))
        #expect(try #require(try failure("{}", schema)).contains("missing required property city"))
        #expect(try #require(try failure(#"{"city":"Oslo","days":9}"#, schema)).contains("above the maximum"))
    }

    @Test("a program gets the signature it writes against")
    func programSignature() throws {
        let parent = ToolCallParent(toolCallID: "outer", toolName: "code", callerKind: .program)
        let problem = try #require(try failure("{}", schema, parent: parent))
        #expect(problem.contains("tools.lookup(args: { city: string; days?: number })"))
    }

    @Test("a schema too large to repeat is replaced by the argument types")
    func largeSchema() throws {
        let padding = String(repeating: "x", count: ToolArgumentValidation.maxSchemaBytes)
        let large = #"{"type":"object","properties":{"city":{"type":"string","description":"\#(padding)"}},"required":["city"]}"#
        let problem = try #require(try failure("{}", large))
        #expect(!problem.contains(padding))
        #expect(problem.contains("{ city: string }"))
    }

    @Test("a fault in the schema never fails a call", arguments: [
        #"{"type":"object","properties":{"city":{"type":"str"}}}"#,
        #"{"type":"object","properties":{"city":{"$ref":"https://example.com/city.json"}}}"#,
        #"{"type":"object","additionalProperties":"object"}"#,
        ##"{"type":"object","properties":{"city":{"oneOf":[{"$ref":"#/missing"},{"type":"string"}]}}}"##,
        ##"{"type":"object","properties":{"city":{"$ref":"#/$defs/loop"}},"$defs":{"loop":{"anyOf":[{"$ref":"#/$defs/loop"},{"$ref":"#/$defs/loop"}]}}}"##,
        ##"{"type":"object","properties":{"city":{"$ref":"#/$defs/all"}},"$defs":{"all":{"allOf":[{"$ref":"#/$defs/all"},{"$ref":"#/$defs/all"}]}}}"##,
    ])
    func brokenSchemas(_ schema: String) throws {
        #expect(try failure(#"{"city":"Oslo"}"#, schema) == nil)
    }

    @Test("a required field sent as null passes when the schema allows null", arguments: [
        #"{"type":["string","null"]}"#, #"{"anyOf":[{"type":"string"},{"type":"null"}]}"#, #"{"type":"string","nullable":true}"#,
    ])
    func nullable(_ property: String) throws {
        let schema = #"{"type":"object","properties":{"city":\#(property)},"required":["city"]}"#
        #expect(try failure(#"{"city":null}"#, schema) == nil)
        #expect(try failure(#"{"city":null}"#, self.schema) != nil)
    }

    // MARK: - Dispatch

    private func snapshot(_ entry: ToolRegistryEntry) -> RuntimeToolTurnPolicySnapshot {
        let facts = AvailabilityFacts(
            isSensitive: false, requiresEscalation: false, requiresApproval: true, isElevated: false,
            approvalGranted: false, approvalRoute: nil, delegationPermissionPolicy: nil, delegationTrustLevel: nil
        )
        let asks = RuntimeToolAvailabilitySnapshot(entry: entry, decision: .blocked(.approvalRequired, facts: facts))
        return RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: [asks], effectiveEntries: [entry], callableSnapshots: [asks], dispatchContract: .conservativeDefault
        )
    }

    private func orchestrator() -> SwiftAgentKitOrchestrator {
        SwiftAgentKitOrchestrator(
            llm: StubTurnLoopLLM(),
            config: OrchestratorConfig(streamingEnabled: true, mcpEnabled: false, a2aEnabled: false),
            toolManager: ToolManager(providers: [])
        )
    }

    @Test("the model gets the error instead of an approval being asked for", arguments: [1, 2])
    func modelCall(batch: Int) async throws {
        let calls = (0..<batch).map { ToolCallRequest(id: "c\($0)", name: "lookup", arguments: .object([:])) }
        let outcomes = await AgentLoopToolDispatch.dispatchBatch(
            calls: calls, conversationID: UUID(), runID: nil, orchestrator: orchestrator(), snapshot: snapshot(try entry(schema))
        )
        #expect(outcomes.count == batch)
        for (call, outcome) in zip(calls, outcomes) {
            guard case .completed(let message) = outcome else { Issue.record("unexpected \(outcome)"); continue }
            #expect(message.toolCallId == call.id)
            #expect(message.content.contains("missing required property city"))
        }
        let fine = await AgentLoopToolDispatch.dispatch(
            call: ToolCallRequest(id: "ok", name: "lookup", arguments: try json(#"{"city":"Oslo"}"#)),
            conversationID: UUID(), runID: nil, orchestrator: orchestrator(), snapshot: snapshot(try entry(schema))
        )
        guard case .approvalRequired = fine else { Issue.record("unexpected \(fine)"); return }
    }

    @Test("a nested call fails with the error, not with a denial")
    func nestedCall() async throws {
        let outcome = await AgentLoopToolDispatch.dispatchNested(
            call: ToolCallRequest(id: "outer.1", name: "lookup", arguments: .object([:])),
            parent: ToolCallParent(toolCallID: "outer", toolName: "code", callerKind: .program),
            conversationID: UUID(), runID: nil, orchestrator: orchestrator(), snapshot: snapshot(try entry(schema)),
            configuration: AgentRuntimeTurnConfiguration(enableTools: true, enableAgents: true)
        )
        guard case .completed(let result) = outcome else { Issue.record("unexpected \(outcome)"); return }
        #expect(!result.success)
        #expect(result.error?.contains("tools.lookup(args:") == true)
    }

    @Test("a woken call runs again even if the tool's schema changed while it waited")
    func wokenCall() async throws {
        let call = ToolCallRequest(id: "c1", name: "lookup", arguments: .object([:]))
        let snapshot = snapshot(try entry(schema))
        let gate = await ToolParkWake.$current.withValue(ToolParkWake(reason: .deadline, toolCallID: "c1")) {
            await AgentLoopToolDispatch.preflightOutcome(
                call: call, entries: snapshot.effectiveEntries, availabilities: snapshot.availabilitySnapshots, snapshot: snapshot,
                configuration: AgentRuntimeTurnConfiguration(enableTools: true, enableAgents: true),
                conversation: nil, gateway: nil, parentLookup: nil, tenancyPolicy: .disabled
            )
        }
        guard case .ready = gate else { Issue.record("unexpected \(gate)"); return }
    }

    @Test("a vendor toolset's actions are left to the toolset")
    func vendorToolset() throws {
        #expect(try failure("{}", schema, tags: [.haltsBatchOnFailure]) == nil)
    }

    @Test("calls are checked against the provider's schema, not the one normalized for models")
    func originalSchemaWins() throws {
        let definition = ToolDefinition(name: "tag", description: "", parameters: [], type: .function)
        let normalized = ToolSchemaNormalizer().normalize(
            rawSchema: try json(#"{"type":"object","properties":{},"additionalProperties":{"type":"string"}}"#),
            source: .local, toolName: "tag"
        )
        let entry = ToolRegistryEntry(descriptor: RegisteredToolDescriptor(
            definition: definition, source: .local, effectClass: .readOnly, parallelHint: .parallelizable,
            policyTags: [], normalizedSchema: normalized
        ))
        #expect(ToolArgumentValidation.failure(for: ToolCallRequest(id: "1", name: "tag", arguments: try json(#"{"a":"b"}"#)), entry: entry) == nil)
        #expect(ToolArgumentValidation.failure(for: ToolCallRequest(id: "1", name: "tag", arguments: try json(#"{"a":1}"#)), entry: entry) != nil)
        let described = entry.replacingDescription("new")
        #expect(ToolArgumentValidation.failure(for: ToolCallRequest(id: "1", name: "tag", arguments: try json(#"{"a":"b"}"#)), entry: described) == nil)
    }

    @Test("a null argument no longer loses the others")
    func nullArguments() throws {
        let arguments = JSON.toolArguments(#"{"path":"a.txt","limit":null,"list":[1,null,true],"ratio":1.5}"#)
        let expected = JSON.object([
            "path": .string("a.txt"), "list": .array([.integer(1), .boolean(true)]), "ratio": .double(1.5),
        ])
        #expect(JSONSchemaValidator.equal(arguments, expected))
        #expect(JSONSchemaValidator.equal(JSON.toolArguments("not json"), .object([:])))
    }
}
