import EasyJSON
import Foundation
import SwiftAgentKit

/// A tool result's three audiences: `content` for the model on a direct call, `structuredOutput` for programs and
/// other tools that call this one, and display data for surfaces.
///
/// `structuredOutput` rides in ``ToolResult/metadata`` under ``structuredOutputKey``. A tool that declares an
/// `outputSchema` must return it on success; the harness validates it and, if it is missing or invalid, removes it
/// and records why under ``structuredOutputErrorKey``, so programs see the failure while the model still gets the
/// content.
enum ToolResultChannels {
    static let structuredOutputKey = "structuredOutput"
    static let structuredOutputErrorKey = "structuredOutputError"
    static let outputSchemaTagPrefix = "output-schema:"
    /// The most structured output one result may carry to a program.
    static let maxStructuredOutputBytes = 1_048_576

    // MARK: - Declaring an output schema

    /// Declares a tool's `outputSchema` through its policy tags.
    static func outputSchemaTag(_ schema: JSON) -> ToolPolicyTag {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(schema)) ?? Data("{}".utf8)
        return ToolPolicyTag(rawValue: outputSchemaTagPrefix + String(decoding: data, as: UTF8.self))
    }

    static func outputSchema(fromPolicyTags tags: [ToolPolicyTag]) -> JSON? {
        for tag in tags where tag.rawValue.hasPrefix(outputSchemaTagPrefix) {
            let raw = tag.rawValue.dropFirst(outputSchemaTagPrefix.count)
            if let schema = try? JSONDecoder().decode(JSON.self, from: Data(raw.utf8)), case .object = schema {
                return schema
            }
        }
        return nil
    }

    // MARK: - Reading and writing the structured channel

    static func structuredOutput(of result: ToolResult) -> JSON? {
        guard case .object(let fields) = result.metadata else { return nil }
        return fields[structuredOutputKey]
    }

    static func structuredOutputError(of result: ToolResult) -> String? {
        guard case .object(let fields) = result.metadata, case .string(let message)? = fields[structuredOutputErrorKey] else {
            return nil
        }
        return message
    }

    /// The result with `structuredOutput` set (or removed when nil), every other field unchanged.
    static func replacingStructuredOutput(_ value: JSON?, error: String? = nil, in result: ToolResult) -> ToolResult {
        var fields: [String: JSON] = [:]
        if case .object(let existing) = result.metadata { fields = existing }
        fields[structuredOutputKey] = value
        fields[structuredOutputErrorKey] = error.map(JSON.string)
        let metadata = JSON.object(fields)
        if result.parts.isEmpty {
            return ToolResult(success: result.success, content: result.content, metadata: metadata, toolCallId: result.toolCallId, error: result.error)
        }
        return ToolResult(success: result.success, parts: result.parts, metadata: metadata, toolCallId: result.toolCallId, error: result.error)
    }

    /// A successful result carrying both channels: `content` for the model, `structuredOutput` for callers.
    static func result(content: String, structuredOutput: JSON, toolCallId: String?) -> ToolResult {
        ToolResult(success: true, content: content, metadata: .object([structuredOutputKey: structuredOutput]), toolCallId: toolCallId)
    }

    /// Fields that keep their own caps, so trimming a result's other metadata leaves them alone.
    static let separatelyCappedKeys = [structuredOutputKey, ToolResultDetails.metadataKey]

    // MARK: - Enforcement

    /// Checks a result against the tool's `outputSchema`. Undeclared tools pass through; a declared tool's
    /// structured output is kept only when present and valid. Error results may omit it.
    static func validating(_ result: ToolResult, toolName: String, outputSchema: JSON?) -> ToolResult {
        guard let outputSchema, result.success else { return result }
        guard let output = structuredOutput(of: result) else {
            return replacingStructuredOutput(nil, error: "\(toolName) returned no structured output, but declares an output schema.", in: result)
        }
        if let size = try? JSONEncoder().encode(output).count, size > maxStructuredOutputBytes {
            return replacingStructuredOutput(nil, error: "\(toolName) returned \(size) bytes of structured output, more than the \(maxStructuredOutputBytes)-byte limit.", in: result)
        }
        if let problem = JSONSchemaValidator.firstViolation(of: output, against: outputSchema) {
            return replacingStructuredOutput(nil, error: "\(toolName) returned structured output that doesn't match its output schema: \(problem)", in: result)
        }
        return result
    }

    /// Applies a result hook so it can't leave the two channels disagreeing. A hook that rewrites `content` (a
    /// redaction, say) but leaves `structuredOutput` as it was would let a program read what the model was not
    /// allowed to, so the structured channel is dropped unless the hook changed it too.
    static func applyingContentHook(
        _ hook: (ToolResult) async -> ToolResult,
        to result: ToolResult,
        toolName: String
    ) async -> ToolResult {
        let before = structuredOutput(of: result)
        var after = await hook(result)
        guard after.content != result.content || after.parts != result.parts else { return after }
        // The details describe what the hook just took out.
        if case .object(var fields) = after.metadata, fields.removeValue(forKey: ToolResultDetails.metadataKey) != nil {
            after = after.replacingMetadata(.object(fields))
        }
        guard let before,
              let unchanged = structuredOutput(of: after),
              JSONSchemaValidator.equal(unchanged, before)
        else { return after }
        return replacingStructuredOutput(
            nil,
            error: "A result hook changed \(toolName)'s output without updating its structured output, so only the text is available.",
            in: after
        )
    }

    /// What a program or calling tool receives: the validated structured output when the tool declares a schema,
    /// otherwise the result's text. A declared tool whose structured output failed validation yields an error.
    static func programValue(of result: ToolResult, declaresOutputSchema: Bool) -> Result<JSON, ProgramValueError> {
        if declaresOutputSchema, result.success {
            if let output = structuredOutput(of: result) { return .success(output) }
            return .failure(ProgramValueError(message: structuredOutputError(of: result) ?? "Missing structured output."))
        }
        return .success(.string(result.success ? result.content : (result.error ?? result.content)))
    }

    struct ProgramValueError: Error, Sendable, Equatable {
        let message: String
    }
}

/// A JSON Schema validator for the subset tools use to describe their output: `type`, `enum`, `const`,
/// `properties`, `required`, `additionalProperties`, `items`, `anyOf` / `oneOf` / `allOf`, local `$ref`, and the
/// numeric, string and array bounds. Unknown keywords are ignored.
enum JSONSchemaValidator {
    /// The first violation, as `path: problem`, or nil when `value` is valid.
    static func firstViolation(of value: JSON, against schema: JSON) -> String? {
        violation(value, schema, root: schema, path: "$", depth: 0)
    }

    private static func violation(_ value: JSON, _ schema: JSON, root: JSON, path: String, depth: Int) -> String? {
        guard depth < 32 else { return "\(path): schema nests too deeply" }
        guard case .object(let rules) = schema else {
            if case .boolean(false) = schema { return "\(path): no value is allowed here" }
            return nil
        }
        if case .string(let ref)? = rules["$ref"] {
            guard let target = resolve(ref, in: root) else { return "\(path): unresolvable $ref \(ref)" }
            if let problem = violation(value, target, root: root, path: path, depth: depth + 1) { return problem }
        }
        if let types = rules["type"], !matchesType(value, types) {
            return "\(path): expected \(typeDescription(types)), got \(typeName(value))"
        }
        if case .array(let options)? = rules["enum"], !options.contains(where: { equal($0, value) }) {
            return "\(path): not one of the allowed values"
        }
        if let constant = rules["const"], !equal(constant, value) {
            return "\(path): must equal the constant value"
        }
        if case .array(let all)? = rules["allOf"] {
            for sub in all {
                if let problem = violation(value, sub, root: root, path: path, depth: depth + 1) { return problem }
            }
        }
        if case .array(let any)? = rules["anyOf"],
           !any.contains(where: { violation(value, $0, root: root, path: path, depth: depth + 1) == nil }) {
            return "\(path): matches none of anyOf"
        }
        if case .array(let one)? = rules["oneOf"] {
            let matches = one.filter { violation(value, $0, root: root, path: path, depth: depth + 1) == nil }.count
            if matches != 1 { return "\(path): must match exactly one of oneOf, matched \(matches)" }
        }
        switch value {
        case .object(let fields):
            if case .array(let required)? = rules["required"] {
                for case .string(let key) in required where fields[key] == nil {
                    return "\(path): missing required property \(key)"
                }
            }
            var properties: [String: JSON] = [:]
            if case .object(let declared)? = rules["properties"] { properties = declared }
            for key in fields.keys.sorted() {
                guard let fieldValue = fields[key] else { continue }
                if let propertySchema = properties[key] {
                    if let problem = violation(fieldValue, propertySchema, root: root, path: "\(path).\(key)", depth: depth + 1) {
                        return problem
                    }
                } else if let additional = rules["additionalProperties"] {
                    if case .boolean(false) = additional { return "\(path): unexpected property \(key)" }
                    if let problem = violation(fieldValue, additional, root: root, path: "\(path).\(key)", depth: depth + 1) {
                        return problem
                    }
                }
            }
        case .array(let items):
            if let minimum = integer(rules["minItems"]), items.count < minimum { return "\(path): fewer than \(minimum) items" }
            if let maximum = integer(rules["maxItems"]), items.count > maximum { return "\(path): more than \(maximum) items" }
            if let itemSchema = rules["items"] {
                for (index, item) in items.enumerated() {
                    if let problem = violation(item, itemSchema, root: root, path: "\(path)[\(index)]", depth: depth + 1) {
                        return problem
                    }
                }
            }
        case .string(let text):
            if let minimum = integer(rules["minLength"]), text.count < minimum { return "\(path): shorter than \(minimum) characters" }
            if let maximum = integer(rules["maxLength"]), text.count > maximum { return "\(path): longer than \(maximum) characters" }
        case .integer, .double:
            let number = numeric(value) ?? 0
            if let minimum = numeric(rules["minimum"]), number < minimum { return "\(path): below the minimum \(minimum)" }
            if let maximum = numeric(rules["maximum"]), number > maximum { return "\(path): above the maximum \(maximum)" }
        case .boolean:
            break
        }
        return nil
    }

    private static func matchesType(_ value: JSON, _ types: JSON) -> Bool {
        switch types {
        case .string(let type):
            return matches(value, type: type)
        case .array(let options):
            return options.contains { if case .string(let type) = $0 { return matches(value, type: type) } else { return false } }
        default:
            return true
        }
    }

    private static func matches(_ value: JSON, type: String) -> Bool {
        switch (type, value) {
        case ("object", .object), ("array", .array), ("string", .string), ("boolean", .boolean):
            return true
        case ("integer", .integer):
            return true
        case ("integer", .double(let number)):
            return number.rounded() == number
        case ("number", .integer), ("number", .double):
            return true
        default:
            return false
        }
    }

    private static func typeName(_ value: JSON) -> String {
        switch value {
        case .object: return "object"
        case .array: return "array"
        case .string: return "string"
        case .boolean: return "boolean"
        case .integer: return "integer"
        case .double: return "number"
        }
    }

    private static func typeDescription(_ types: JSON) -> String {
        switch types {
        case .string(let type): return type
        case .array(let options):
            return options.compactMap { if case .string(let type) = $0 { return type } else { return nil } }.joined(separator: " or ")
        default: return "a value"
        }
    }

    private static func resolve(_ ref: String, in root: JSON) -> JSON? {
        if ref == "#" { return root }
        guard ref.hasPrefix("#/") else { return nil }
        var node = root
        for component in ref.dropFirst(2).split(separator: "/") {
            let key = component.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            guard case .object(let fields) = node, let next = fields[key] else { return nil }
            node = next
        }
        return node
    }

    private static func integer(_ value: JSON?) -> Int? {
        switch value {
        case .integer(let number)?: return number
        case .double(let number)? where number.rounded() == number: return Int(number)
        default: return nil
        }
    }

    private static func numeric(_ value: JSON?) -> Double? {
        switch value {
        case .integer(let number)?: return Double(number)
        case .double(let number)?: return number
        default: return nil
        }
    }

    /// Structural equality; integers and doubles compare by value.
    static func equal(_ lhs: JSON, _ rhs: JSON) -> Bool {
        switch (lhs, rhs) {
        case (.object(let left), .object(let right)):
            return left.count == right.count && left.allSatisfy { key, value in right[key].map { equal(value, $0) } ?? false }
        case (.array(let left), .array(let right)):
            return left.count == right.count && zip(left, right).allSatisfy { equal($0, $1) }
        case (.string(let left), .string(let right)):
            return left == right
        case (.boolean(let left), .boolean(let right)):
            return left == right
        default:
            if let left = numeric(lhs), let right = numeric(rhs) { return left == right }
            return false
        }
    }
}
