import EasyJSON
import Foundation
import SwiftAgentKit

/// Checks a call's arguments against the tool's own schema before the permission gate, so nobody is asked to approve a
/// call that can't run, and the caller gets an error it can fix in one step.
enum ToolArgumentValidation {
    /// Past this, the error carries the one-line signature instead of the schema.
    static let maxSchemaBytes = 4 * 1024

    /// Why the arguments don't fit, or nil when they do.
    ///
    /// Vendor computer-use toolsets check their own actions: a failure there also has to stop the rest of the batch.
    static func failure(for call: ToolCallRequest, entry: ToolRegistryEntry) -> String? {
        guard !entry.policyTags.contains(.haltsBatchOnFailure),
              let problem = JSONSchemaValidator.firstViolation(
                  of: call.arguments,
                  against: entry.argumentSchema,
                  path: "arguments",
                  schemaProblems: .ignore
              )
        else { return nil }
        return "Invalid arguments for \(entry.name), so it didn't run. \(problem).\n" + expected(entry, forProgram: call.parent != nil)
    }

    private static func expected(_ entry: ToolRegistryEntry, forProgram: Bool) -> String {
        if forProgram { return "Expected: \(TypeScriptRenderer.signature(for: entry).signature)" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let schema = try? encoder.encode(entry.argumentSchema), schema.count <= maxSchemaBytes {
            return "Its schema: \(String(decoding: schema, as: UTF8.self))"
        }
        let arguments = TypeScriptRenderer.type(of: entry.argumentSchema, root: entry.argumentSchema, depth: 0, emptyObject: "{}")
        guard arguments.utf8.count <= maxSchemaBytes else { return "Its schema is too large to repeat here." }
        return "Expected arguments: \(arguments)"
    }
}

extension ToolRegistryEntry {
    /// The schema calls are checked against: the provider's own where there is one, because normalization for model
    /// providers drops alternatives and closes open objects.
    var argumentSchema: JSON {
        for case .object(let rules)? in [originalParametersSchema, canonicalParametersSchema] {
            return .object(rules)
        }
        return TypeScriptRenderer.schema(fromParameters: definition)
    }
}

extension JSON {
    /// Decodes JSON that may hold nulls. `JSON` can't represent one, so a null member or element is left out, instead
    /// of the whole document failing to decode.
    static func decodingWithoutNulls(_ data: Data) throws -> JSON {
        guard let value = try JSONDecoder().decode(NullableJSON.self, from: data).value else {
            throw DecodingError.valueNotFound(JSON.self, .init(codingPath: [], debugDescription: "The document is null."))
        }
        return value
    }

    /// A tool call's arguments as a provider sends them, in a string. Text that isn't JSON reads as no arguments.
    static func toolArguments(_ text: String) -> JSON {
        (try? decodingWithoutNulls(Data(text.utf8))) ?? .object([:])
    }
}

private struct NullableJSON: Decodable {
    let value: JSON?

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = nil
        } else if let members = try? container.decode([String: NullableJSON].self) {
            value = .object(members.compactMapValues(\.value))
        } else if let elements = try? container.decode([NullableJSON].self) {
            value = .array(elements.compactMap(\.value))
        } else {
            value = try container.decode(JSON.self)
        }
    }
}
