import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("MCP tool schema guard")
struct MCPToolSchemaGuardTests {
    private func object(_ properties: [String: JSONValue], extra: [String: JSONValue] = [:]) -> JSONValue {
        var fields: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties)]
        for (key, value) in extra { fields[key] = value }
        return .object(fields)
    }

    @Test("A plain schema is offered unchanged")
    func plain() {
        let schema = object(["path": .object(["type": .string("string")])])
        let verdict = MCPToolSchemaGuard().check(schema)
        #expect(verdict.offeredToModel)
        #expect(verdict.schema == schema)
        #expect(verdict.demotionReason == nil)
    }

    @Test("Local refs resolve, sibling keywords survive, and $defs are dropped")
    func localRefs() {
        let schema = object(
            ["address": .object(["$ref": .string("#/$defs/address"), "description": .string("where")])],
            extra: ["$defs": .object(["address": object(["street": .object(["type": .string("string")])])])]
        )
        let verdict = MCPToolSchemaGuard().check(schema)
        #expect(verdict.offeredToModel)
        #expect(verdict.schema["$defs"] == nil)
        let address = verdict.schema["properties"]?["address"]
        #expect(address?["description"] == .string("where"))
        #expect(address?["properties"]?["street"]?["type"] == .string("string"))
    }

    @Test("External, dangling and recursive refs demote the tool", arguments: [
        ("https://example.com/schema.json", "external $ref"),
        ("#/$defs/missing", "doesn't resolve"),
        ("#/$defs/node", "recursive $ref"),
    ])
    func badRefs(ref: String, reason: String) {
        let schema = object(
            ["x": .object(["$ref": .string(ref)])],
            extra: ["$defs": .object(["node": object(["next": .object(["$ref": .string("#/$defs/node")])])])]
        )
        let verdict = MCPToolSchemaGuard().check(schema)
        #expect(!verdict.offeredToModel)
        #expect(verdict.demotionReason?.contains(reason) == true)
    }

    @Test("An undeclarable property name at any depth demotes the tool")
    func propertyNames() {
        let nested = object(["outer": object(["bad name!": .object(["type": .string("string")])])])
        let verdict = MCPToolSchemaGuard().check(nested)
        #expect(!verdict.offeredToModel)
        #expect(verdict.demotionReason?.contains("\"bad name!\"") == true)
        let long = object([String(repeating: "a", count: 65): .object([:])])
        #expect(!MCPToolSchemaGuard().check(long).offeredToModel)
        let fine = object(["a.b-c_1": .object([:])])
        #expect(MCPToolSchemaGuard().check(fine).offeredToModel)
    }

    @Test("Depth and size are bounded")
    func bounds() {
        var deep = JSONValue.object(["type": .string("string")])
        for _ in 0..<10 { deep = object(["n": deep]) }
        #expect(!MCPToolSchemaGuard(maxDepth: 8).check(deep).offeredToModel)
        #expect(MCPToolSchemaGuard(maxDepth: 64).check(deep).offeredToModel)
        let wide = object(Dictionary(uniqueKeysWithValues: (0..<50).map { ("p\($0)", JSONValue.object(["type": .string("string")])) }))
        #expect(!MCPToolSchemaGuard(maxNodes: 20).check(wide).offeredToModel)
    }

    @Test("2020-12 combinators pass through")
    func combinators() {
        let schema = object(["v": .object(["oneOf": .array([.object(["type": .string("string")]), .object(["type": .string("null")])])])])
        #expect(MCPToolSchemaGuard().check(schema).offeredToModel)
    }
}
