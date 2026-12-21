import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Tool System — result channels: outputSchema and structuredOutput")
struct ToolResultChannelsTests {
    private let rowsSchema: JSON = .object([
        "type": .string("object"),
        "required": .array([.string("rows")]),
        "additionalProperties": .boolean(false),
        "properties": .object([
            "rows": .object([
                "type": .string("array"),
                "items": .object(["$ref": .string("#/$defs/Row")]),
                "maxItems": .integer(3),
            ]),
            "next": .object(["type": .array([.string("string"), .string("integer")])]),
        ]),
        "$defs": .object([
            "Row": .object([
                "type": .string("object"),
                "required": .array([.string("id")]),
                "properties": .object([
                    "id": .object(["type": .string("integer"), "minimum": .integer(1)]),
                    "state": .object(["enum": .array([.string("open"), .string("closed")])]),
                ]),
            ]),
        ]),
    ])

    private func row(_ id: Int, state: String = "open") -> JSON {
        .object(["id": .integer(id), "state": .string(state)])
    }

    @Test("A tool declares outputSchema through a policy tag, and the entry carries it")
    func declaration() throws {
        let entry = ToolRegistryEntry(descriptor: RegisteredToolDescriptor(
            definition: ToolDefinition(name: "list_rows", description: "", parameters: [], type: .function),
            source: .local,
            effectClass: .readOnly,
            parallelHint: .parallelizable,
            policyTags: [ToolResultChannels.outputSchemaTag(rowsSchema)],
            normalizedSchema: ToolSchemaNormalizer().normalize(rawSchema: .object([:]), source: .local)
        ))
        let schema = try #require(entry.outputSchema)
        #expect(JSONSchemaValidator.equal(schema, rowsSchema))
        #expect(ToolResultChannels.outputSchema(fromPolicyTags: [ToolPolicyTag(rawValue: "output-schema:not json")]) == nil)
    }

    @Test("The validator checks types, required, refs, enums, bounds and additional properties")
    func validator() {
        #expect(JSONSchemaValidator.firstViolation(of: .object(["rows": .array([row(1), row(2)])]), against: rowsSchema) == nil)
        #expect(JSONSchemaValidator.firstViolation(of: .object([:]), against: rowsSchema) == "$: missing required property rows")
        #expect(JSONSchemaValidator.firstViolation(of: .object(["rows": .array([row(0)])]), against: rowsSchema)
            == "$.rows[0].id: below the minimum 1.0")
        #expect(JSONSchemaValidator.firstViolation(of: .object(["rows": .array([row(1, state: "lost")])]), against: rowsSchema)
            == "$.rows[0].state: not one of the allowed values")
        #expect(JSONSchemaValidator.firstViolation(of: .object(["rows": .array([row(1), row(2), row(3), row(4)])]), against: rowsSchema)
            == "$.rows: more than 3 items")
        #expect(JSONSchemaValidator.firstViolation(of: .object(["rows": .array([]), "extra": .boolean(true)]), against: rowsSchema)
            == "$: unexpected property extra")
        #expect(JSONSchemaValidator.firstViolation(of: .object(["rows": .array([]), "next": .boolean(true)]), against: rowsSchema)
            == "$.next: expected string or integer, got boolean")
        #expect(JSONSchemaValidator.firstViolation(of: .double(2.0), against: .object(["type": .string("integer")])) == nil)
        #expect(JSONSchemaValidator.firstViolation(
            of: .string("x"),
            against: .object(["oneOf": .array([.object(["type": .string("string")]), .object(["minLength": .integer(1)])])])
        ) == "$: must match exactly one of oneOf, matched 2")
    }

    @Test("A declared tool's structured output is kept when valid and removed with a reason otherwise")
    func validation() {
        let valid = ToolResultChannels.result(content: "2 rows", structuredOutput: .object(["rows": .array([row(1), row(2)])]), toolCallId: "c")
        let checked = ToolResultChannels.validating(valid, toolName: "list_rows", outputSchema: rowsSchema)
        #expect(ToolResultChannels.structuredOutput(of: checked) != nil)
        #expect(ToolResultChannels.structuredOutputError(of: checked) == nil)

        let missing = ToolResultChannels.validating(
            ToolResult(success: true, content: "2 rows", toolCallId: "c"),
            toolName: "list_rows",
            outputSchema: rowsSchema
        )
        #expect(missing.content == "2 rows", "the model still gets the content")
        #expect(ToolResultChannels.structuredOutputError(of: missing)?.contains("returned no structured output") == true)

        let invalid = ToolResultChannels.validating(
            ToolResultChannels.result(content: "x", structuredOutput: .object(["rows": .string("nope")]), toolCallId: "c"),
            toolName: "list_rows",
            outputSchema: rowsSchema
        )
        #expect(ToolResultChannels.structuredOutput(of: invalid) == nil)
        #expect(ToolResultChannels.structuredOutputError(of: invalid)?.contains("$.rows: expected array, got string") == true)

        let failure = ToolResult(success: false, content: "", toolCallId: "c", error: "boom")
        #expect(ToolResultChannels.structuredOutputError(of: ToolResultChannels.validating(failure, toolName: "list_rows", outputSchema: rowsSchema)) == nil,
                "an error result may omit structured output")
        let undeclared = ToolResult(success: true, content: "text", toolCallId: "c")
        #expect(ToolResultChannels.validating(undeclared, toolName: "plain", outputSchema: nil) == undeclared)
    }

    @Test("A hook that redacts content but not structured output loses the structured channel")
    func redactionCoversBothChannels() async {
        let secret = ToolResultChannels.result(content: "token=abc", structuredOutput: .object(["token": .string("abc")]), toolCallId: "c")
        let contentOnly = await ToolResultChannels.applyingContentHook({ result in
            result.replacingText("token=[redacted]")
        }, to: secret, toolName: "read_env")
        #expect(contentOnly.content == "token=[redacted]")
        #expect(ToolResultChannels.structuredOutput(of: contentOnly) == nil)
        #expect(ToolResultChannels.structuredOutputError(of: contentOnly)?.contains("result hook") == true)

        let both = await ToolResultChannels.applyingContentHook({ result in
            ToolResultChannels.replacingStructuredOutput(.object(["token": .string("[redacted]")]), in: result.replacingText("token=[redacted]"))
        }, to: secret, toolName: "read_env")
        guard case .object(let fields)? = ToolResultChannels.structuredOutput(of: both), case .string(let token)? = fields["token"] else {
            Issue.record("expected the hook's redacted structured output")
            return
        }
        #expect(token == "[redacted]")

        let untouched = await ToolResultChannels.applyingContentHook({ $0 }, to: secret, toolName: "read_env")
        #expect(ToolResultChannels.structuredOutput(of: untouched) != nil)
    }

    @Test("Programs get validated structured output from declared tools and text from the rest")
    func programValue() {
        let declared = ToolResultChannels.result(content: "1 row", structuredOutput: .object(["rows": .array([row(1)])]), toolCallId: "c")
        guard case .success(.object(let fields)) = ToolResultChannels.programValue(of: declared, declaresOutputSchema: true) else {
            Issue.record("expected structured output")
            return
        }
        #expect(fields["rows"] != nil)
        guard case .success(.string(let text)) = ToolResultChannels.programValue(of: declared, declaresOutputSchema: false) else {
            Issue.record("expected text")
            return
        }
        #expect(text == "1 row")
        let broken = ToolResultChannels.replacingStructuredOutput(nil, error: "bad shape", in: declared)
        guard case .failure(let error) = ToolResultChannels.programValue(of: broken, declaresOutputSchema: true) else {
            Issue.record("expected the validation failure")
            return
        }
        #expect(error.message == "bad shape")
    }

    @Test("Runtime metadata trimming leaves structured output for programs")
    func trimmingKeepsStructuredOutput() {
        var result = ToolResultChannels.result(content: "ok", structuredOutput: .object(["rows": .array((1...50).map { row($0) })]), toolCallId: "c")
        result = ToolResult(
            success: true,
            content: "ok",
            metadata: .object([
                ToolResultChannels.structuredOutputKey: ToolResultChannels.structuredOutput(of: result)!,
                "payload": .string(String(repeating: "m", count: 4_000)),
            ]),
            toolCallId: "c"
        )
        let config = ToolResultFormattingConfiguration(runtimeMetadataMaxBytes: 120, metadataPlaceholder: "[meta omitted]")
        let runtime = ToolResultFormattingStack.apply(result: result, stage: .runtime, configuration: config)
        guard case .object(let fields)? = ToolResultChannels.structuredOutput(of: runtime), case .array(let rows)? = fields["rows"] else {
            Issue.record("expected structured output to survive")
            return
        }
        #expect(rows.count == 50)
        guard case .object(let metadata) = runtime.metadata, case .string(let status)? = metadata["status"] else {
            Issue.record("expected the rest of the metadata trimmed")
            return
        }
        #expect(status == "metadata_truncated")
    }
}
