import EasyJSON
import Foundation

/// A JSON Schema validator for the subset tools use to describe their arguments and output: `type`, `enum`, `const`,
/// `properties`, `required`, `additionalProperties`, `items`, `anyOf` / `oneOf` / `allOf`, local `$ref`, and the
/// numeric, string and array bounds. Unknown keywords are ignored. Depth and work are bounded, because a schema can
/// come from a third party.
struct JSONSchemaValidator {
    /// What a problem with the schema itself means: a `$ref` that doesn't resolve, an unknown type name, or a schema
    /// too deep or too large to check.
    enum SchemaProblems {
        /// The value fails.
        case fail
        /// That part goes unchecked. For arguments, whose sender didn't write the schema and can't fix it.
        case ignore
    }

    private static let maxDepth = 32
    private static let maxSteps = 200_000

    private let root: JSON
    private let schemaProblems: SchemaProblems
    private var steps = 0

    private init(root: JSON, schemaProblems: SchemaProblems) {
        self.root = root
        self.schemaProblems = schemaProblems
    }

    /// The first violation, as `path: problem`, or nil when `value` is valid.
    static func firstViolation(
        of value: JSON,
        against schema: JSON,
        path: String = "$",
        schemaProblems: SchemaProblems = .fail
    ) -> String? {
        var validator = JSONSchemaValidator(root: schema, schemaProblems: schemaProblems)
        return validator.violation(value, schema, path: path, depth: 0)
    }

    private func schemaProblem(_ text: String) -> String? {
        schemaProblems == .fail ? text : nil
    }

    private mutating func violation(_ value: JSON, _ schema: JSON, path: String, depth: Int) -> String? {
        guard depth < Self.maxDepth else { return schemaProblem("\(path): schema nests too deeply") }
        steps += 1
        guard steps <= Self.maxSteps else { return schemaProblem("\(path): schema is too large to check") }
        guard case .object(let rules) = schema else {
            if case .boolean(false) = schema { return "\(path): no value is allowed here" }
            return nil
        }
        if case .string(let ref)? = rules["$ref"] {
            if let target = Self.resolve(ref, in: root) {
                if let problem = violation(value, target, path: path, depth: depth + 1) { return problem }
            } else if let problem = schemaProblem("\(path): unresolvable $ref \(ref)") {
                return problem
            }
        }
        if let types = rules["type"], !matchesType(value, types) {
            return "\(path): expected \(Self.typeDescription(types)), got \(Self.typeName(value))"
        }
        if case .array(let options)? = rules["enum"], !options.contains(where: { Self.equal($0, value) }) {
            return "\(path): not one of the allowed values"
        }
        if let constant = rules["const"], !Self.equal(constant, value) {
            return "\(path): must equal the constant value"
        }
        if case .array(let all)? = rules["allOf"] {
            for sub in all {
                if let problem = violation(value, sub, path: path, depth: depth + 1) { return problem }
            }
        }
        if case .array(let any)? = rules["anyOf"],
           matchCount(value, any, path: path, depth: depth, stopAtFirst: true) == 0 {
            return "\(path): matches none of anyOf"
        }
        if case .array(let one)? = rules["oneOf"] {
            // With schema problems ignored, an option that couldn't be checked counts as a match.
            let anyMatchWillDo = schemaProblems == .ignore
            let matches = matchCount(value, one, path: path, depth: depth, stopAtFirst: anyMatchWillDo)
            if matches != 1 { return "\(path): must match exactly one of oneOf, matched \(matches)" }
        }
        switch value {
        case .object(let fields):
            var properties: [String: JSON] = [:]
            if case .object(let declared)? = rules["properties"] { properties = declared }
            if case .array(let required)? = rules["required"] {
                let missing = required.compactMap { name -> String? in
                    guard case .string(let key) = name, fields[key] == nil else { return nil }
                    // `JSON` has no null, so a null argument arrives as an absent one.
                    if schemaProblems == .ignore, let schema = properties[key], allowsNull(schema, depth: 0) { return nil }
                    return key
                }
                if !missing.isEmpty {
                    return "\(path): missing required \(missing.count == 1 ? "property" : "properties") \(missing.joined(separator: ", "))"
                }
            }
            for key in fields.keys.sorted() {
                guard let fieldValue = fields[key] else { continue }
                if let propertySchema = properties[key] {
                    if let problem = violation(fieldValue, propertySchema, path: "\(path).\(key)", depth: depth + 1) {
                        return problem
                    }
                } else if let additional = rules["additionalProperties"] {
                    if case .boolean(false) = additional { return "\(path): unexpected property \(key)" }
                    if let problem = violation(fieldValue, additional, path: "\(path).\(key)", depth: depth + 1) {
                        return problem
                    }
                }
            }
        case .array(let items):
            if let minimum = Self.integer(rules["minItems"]), items.count < minimum { return "\(path): fewer than \(minimum) items" }
            if let maximum = Self.integer(rules["maxItems"]), items.count > maximum { return "\(path): more than \(maximum) items" }
            if let itemSchema = rules["items"] {
                for (index, item) in items.enumerated() {
                    if let problem = violation(item, itemSchema, path: "\(path)[\(index)]", depth: depth + 1) {
                        return problem
                    }
                }
            }
        case .string(let text):
            if let minimum = Self.integer(rules["minLength"]), text.count < minimum { return "\(path): shorter than \(minimum) characters" }
            if let maximum = Self.integer(rules["maxLength"]), text.count > maximum { return "\(path): longer than \(maximum) characters" }
        case .integer, .double:
            let number = Self.numeric(value) ?? 0
            if let minimum = Self.numeric(rules["minimum"]), number < minimum { return "\(path): below the minimum \(minimum)" }
            if let maximum = Self.numeric(rules["maximum"]), number > maximum { return "\(path): above the maximum \(maximum)" }
        case .boolean:
            break
        }
        return nil
    }

    private mutating func matchCount(_ value: JSON, _ options: [JSON], path: String, depth: Int, stopAtFirst: Bool) -> Int {
        var count = 0
        for option in options where violation(value, option, path: path, depth: depth + 1) == nil {
            count += 1
            if stopAtFirst { break }
        }
        return count
    }

    private func allowsNull(_ schema: JSON, depth: Int) -> Bool {
        guard depth < 8, case .object(let rules) = schema else { return false }
        for key in ["nullable", "x-nullable"] {
            if case .boolean(true)? = rules[key] { return true }
        }
        switch rules["type"] {
        case .string("null")?: return true
        case .array(let types)? where types.contains(where: { Self.equal($0, .string("null")) }): return true
        default: break
        }
        if case .string(let ref)? = rules["$ref"], let target = Self.resolve(ref, in: root), allowsNull(target, depth: depth + 1) {
            return true
        }
        return ["anyOf", "oneOf"].contains { key in
            guard case .array(let options)? = rules[key] else { return false }
            return options.contains { allowsNull($0, depth: depth + 1) }
        }
    }

    private func matchesType(_ value: JSON, _ types: JSON) -> Bool {
        switch types {
        case .string(let type):
            return matches(value, type: type)
        case .array(let options):
            return options.contains { if case .string(let type) = $0 { return matches(value, type: type) } else { return false } }
        default:
            return true
        }
    }

    private func matches(_ value: JSON, type: String) -> Bool {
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
            return schemaProblems == .ignore && !Self.typeNames.contains(type)
        }
    }

    private static let typeNames: Set<String> = ["object", "array", "string", "boolean", "integer", "number", "null"]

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
