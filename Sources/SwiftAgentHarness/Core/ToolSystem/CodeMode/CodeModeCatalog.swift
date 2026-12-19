import EasyJSON
import Foundation
import SwiftAgentKit

/// The tools a program may call, rendered as TypeScript declarations: one compact line per tool for the `code`
/// tool's description, and full declarations for `describeTool`.
struct CodeModeCatalog: Sendable {
    static let primaryTag = ToolPolicyTag(rawValue: ToolRegistryEntry.PolicyTag.codeModePrimary.rawValue)
    static let defaultSectionBudget = 12_000
    /// Result types longer than this are hoisted to their own `type` line instead of being inlined.
    static let inlineResultLimit = 60

    struct Tool: Sendable, Equatable {
        let name: String
        let namespace: String
        let primary: Bool
        let deferred: Bool
        /// `tools.name(args: {...}): Promise<Result>; // summary`
        let signature: String
        /// A `type` line the signature refers to, when its result type was too long to inline.
        let resultTypeLine: String?
        let searchCandidate: DeferredToolCandidate
        let entry: ToolRegistryEntry

        static func == (lhs: Tool, rhs: Tool) -> Bool {
            lhs.name == rhs.name && lhs.signature == rhs.signature && lhs.deferred == rhs.deferred
        }
    }

    let tools: [Tool]

    /// Builds the catalog from the tools programs may call. `deferredNames` are callable but left out of the section.
    init(entries: [ToolRegistryEntry], deferredNames: Set<String> = []) {
        tools = entries
            .filter { $0.callers.contains(.tools) }
            .map { entry in
                let namespace = DeferredToolLoading.sourceGroup(for: entry)
                let rendered = TypeScriptRenderer.signature(for: entry)
                return Tool(
                    name: entry.name,
                    namespace: namespace,
                    primary: entry.policyTags.contains(.codeModePrimary),
                    deferred: deferredNames.contains(entry.name),
                    signature: rendered.signature,
                    resultTypeLine: rendered.resultTypeLine,
                    searchCandidate: DeferredToolCandidate(entry: entry),
                    entry: entry
                )
            }
            .sorted { $0.name < $1.name }
    }

    var namespaces: [String] {
        Array(Set(tools.map(\.namespace))).sorted()
    }

    func tool(named name: String) -> Tool? {
        tools.first { $0.name == name }
    }

    /// Stable identity of what the program was written against; replay refuses a change.
    var declarationsHash: String {
        CodeModeJournal.hash(tools.map { "\($0.signature)\n\($0.resultTypeLine ?? "")" }.joined(separator: "\n"))
    }

    // MARK: - The description section

    /// The declarations section: namespaces sorted, primary tools first, deferred tools omitted. A namespace that
    /// doesn't fit whole shows as many signatures as leave room for a line naming the rest and how to list them;
    /// primary tools always keep their signatures while their namespace is shown.
    func section(budget: Int = Self.defaultSectionBudget) -> String {
        var lines: [String] = []
        var used = 0
        let shown = tools.filter { !$0.deferred }
        let byNamespace = Dictionary(grouping: shown, by: \.namespace)
        let ordered = byNamespace.keys.sorted()
        var cutNamespaces: [String] = []
        for (index, namespace) in ordered.enumerated() {
            let members = (byNamespace[namespace] ?? []).sorted {
                $0.primary != $1.primary ? $0.primary : $0.name < $1.name
            }
            let later = ordered[(index + 1)...].filter { !cutNamespaces.contains($0) }
            let finalReserve = later.isEmpty ? 0 : 60 + later.reduce(0) { $0 + $1.count + 2 }
            let header = "// \(namespace)"
            let available = budget - used - finalReserve - (header.count + 1)
            guard let packed = Self.pack(members, namespace: namespace, available: available) else {
                cutNamespaces.append(namespace)
                continue
            }
            for line in [header] + packed {
                lines.append(line)
                used += line.count + 1
            }
        }
        if !cutNamespaces.isEmpty {
            let count = cutNamespaces.reduce(0) { $0 + (byNamespace[$1]?.count ?? 0) }
            let noun = cutNamespaces.count == 1 ? "namespace" : "namespaces"
            let named = "// +\(count) more in \(cutNamespaces.count) \(noun): \(cutNamespaces.joined(separator: ", ")) (listTools(\"namespace\"))"
            let line = named.count + 1 <= budget - used ? named : "// +\(count) more (listTools())"
            if line.count + 1 <= budget - used { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }

    /// The lines for one namespace within `available` characters: the longest prefix of signatures followed by a
    /// line naming the rest, else by a line counting them, else nil when not even the primary tools fit.
    private static func pack(_ members: [Tool], namespace: String, available: Int) -> [String]? {
        let blocks = members.map { [$0.resultTypeLine, $0.signature].compactMap { $0 } }
        let sizes = blocks.map { $0.reduce(0) { $0 + $1.count + 1 } }
        let minimum = members.prefix { $0.primary }.count
        var prefixSize = [0]
        for size in sizes { prefixSize.append(prefixSize.last! + size) }
        for named in [true, false] {
            for count in stride(from: members.count, through: minimum, by: -1) {
                let rest = members[count...].map(\.name)
                let more = rest.isEmpty ? nil : moreLine(rest, namespace: namespace, named: named)
                if prefixSize[count] + (more.map { $0.count + 1 } ?? 0) <= available {
                    return blocks.prefix(count).flatMap { $0 } + (more.map { [$0] } ?? [])
                }
            }
        }
        return nil
    }

    private static func moreLine(_ names: [String], namespace: String, named: Bool) -> String {
        named
            ? "// +\(names.count) more: \(names.joined(separator: ", ")) (listTools(\"\(namespace)\"))"
            : "// +\(names.count) more (listTools(\"\(namespace)\"))"
    }

    // MARK: - Discovery

    /// `listTools()`: namespaces and how many tools each has. `listTools(ns)`: every signature line in it.
    func list(namespace: String?) -> JSON {
        guard let namespace else {
            return .array(namespaces.map { name in
                .object(["namespace": .string(name), "tools": .integer(tools.filter { $0.namespace == name }.count)])
            })
        }
        let members = tools.filter { $0.namespace == namespace }
        return .object([
            "namespace": .string(namespace),
            "declarations": .array(members.flatMap { [$0.resultTypeLine, $0.signature].compactMap { $0 }.map(JSON.string) }),
        ])
    }

    /// `searchTools(query | queries, { namespace?, limit? })`: ranked matches with their signatures.
    func search(queries: [String], namespace: String?, limit: Int) -> JSON {
        let pool = tools.filter { namespace == nil || $0.namespace == namespace }
        let ranked = DeferredToolLoading.rank(pool.map(\.searchCandidate), queries: queries, limit: max(1, min(limit, 25)))
        let matches: [JSON] = ranked.compactMap { candidate in
            guard let tool = pool.first(where: { $0.name == candidate.name }) else { return nil }
            var fields: [String: JSON] = [
                "name": .string(tool.name),
                "namespace": .string(tool.namespace),
                "signature": .string(tool.signature),
            ]
            if let typeLine = tool.resultTypeLine { fields["resultType"] = .string(typeLine) }
            return .object(fields)
        }
        return .object(["matches": .array(matches)])
    }

    /// `describeTool(name | names)`: full declarations with field documentation and constraints.
    func describe(names: [String]) -> Result<JSON, ProgramServiceError> {
        var described: [JSON] = []
        for name in names {
            guard let tool = tool(named: name) else {
                return .failure(ProgramServiceError(message: unknownToolMessage(name)))
            }
            described.append(.string(TypeScriptRenderer.declaration(for: tool.entry)))
        }
        return .success(.array(described))
    }

    /// An unknown name, with the closest tools' signatures so one retry can fix it.
    func unknownToolMessage(_ name: String) -> String {
        let spaced = name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let close = DeferredToolLoading.rank(tools.map(\.searchCandidate), query: spaced, limit: 3)
            .compactMap { candidate in tools.first { $0.name == candidate.name }?.signature }
        guard !close.isEmpty else { return "Unknown tool: \(name). Use searchTools() to find tools." }
        return "Unknown tool: \(name). Closest matches:\n" + close.joined(separator: "\n")
    }
}

/// Renders JSON Schema as compact TypeScript.
enum TypeScriptRenderer {
    struct Signature: Equatable {
        let signature: String
        let resultTypeLine: String?
    }

    static func signature(for entry: ToolRegistryEntry) -> Signature {
        let schema = entry.canonicalParametersSchema ?? Self.schema(fromParameters: entry.definition)
        let arguments = type(of: schema, root: schema, depth: 0, emptyObject: "{}")
        let summary = DeferredToolDirectory.sanitizedSummary(entry.definition.description)
        let comment = summary.isEmpty ? "" : " // \(summary)"
        let access = isIdentifier(entry.name) ? "tools.\(entry.name)" : "tools[\(quoted(entry.name))]"
        guard let outputSchema = entry.outputSchema else {
            return Signature(signature: "\(access)(args: \(arguments)): Promise<string>;\(comment)", resultTypeLine: nil)
        }
        let result = type(of: outputSchema, root: outputSchema, depth: 0, emptyObject: "{}")
        if result.count <= CodeModeCatalog.inlineResultLimit {
            return Signature(signature: "\(access)(args: \(arguments)): Promise<\(result)>;\(comment)", resultTypeLine: nil)
        }
        let typeName = resultTypeName(entry.name)
        return Signature(
            signature: "\(access)(args: \(arguments)): Promise<\(typeName)>;\(comment)",
            resultTypeLine: "type \(typeName) = \(result);"
        )
    }

    /// A multi-line declaration with each field's description and constraints as comments.
    static func declaration(for entry: ToolRegistryEntry) -> String {
        let schema = entry.canonicalParametersSchema ?? Self.schema(fromParameters: entry.definition)
        var lines: [String] = []
        let description = entry.definition.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty {
            lines.append("/** \(description.replacingOccurrences(of: "*/", with: "* /")) */")
        }
        let access = isIdentifier(entry.name) ? "tools.\(entry.name)" : "tools[\(quoted(entry.name))]"
        lines.append("\(access)(args: \(documentedObject(schema, root: schema, indent: "")))")
        if let outputSchema = entry.outputSchema {
            lines.append("  : Promise<\(documentedObject(outputSchema, root: outputSchema, indent: "  "))>;")
        } else {
            lines.append("  : Promise<string>;")
        }
        return lines.joined(separator: "\n")
    }

    /// A schema for tools registered with only a parameter list.
    static func schema(fromParameters definition: ToolDefinition) -> JSON {
        var properties: [String: JSON] = [:]
        var required: [JSON] = []
        for parameter in definition.parameters {
            properties[parameter.name] = .object([
                "type": .string(parameter.type),
                "description": .string(parameter.description),
            ])
            if parameter.required { required.append(.string(parameter.name)) }
        }
        return .object(["type": .string("object"), "properties": .object(properties), "required": .array(required)])
    }

    static func resultTypeName(_ toolName: String) -> String {
        let words = toolName.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let pascal = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        return (pascal.first?.isNumber == true ? "T" + pascal : pascal) + "Result"
    }

    static func type(of schema: JSON, root: JSON, depth: Int, emptyObject: String = "Record<string, unknown>") -> String {
        guard depth < 8, case .object(let rules) = schema else { return "unknown" }
        if case .string(let ref)? = rules["$ref"], let target = resolve(ref, in: root) {
            return type(of: target, root: root, depth: depth + 1, emptyObject: emptyObject)
        }
        if case .array(let options)? = rules["enum"], !options.isEmpty {
            return options.map(literal).joined(separator: " | ")
        }
        if let constant = rules["const"] { return literal(constant) }
        for key in ["anyOf", "oneOf"] {
            if case .array(let options)? = rules[key], !options.isEmpty {
                let union = Array(Set(options.map { type(of: $0, root: root, depth: depth + 1) }))
                    .sorted()
                return union.count == 1 ? union[0] : union.map { $0.contains(" ") && !$0.hasPrefix("{") ? "(\($0))" : $0 }.joined(separator: " | ")
            }
        }
        if case .array(let all)? = rules["allOf"], all.count == 1 {
            return type(of: all[0], root: root, depth: depth + 1, emptyObject: emptyObject)
        }
        switch rules["type"] {
        case .string(let name)?:
            return primitive(name, rules: rules, root: root, depth: depth, emptyObject: emptyObject)
        case .array(let names)?:
            let rendered = names.compactMap { value -> String? in
                guard case .string(let name) = value else { return nil }
                return primitive(name, rules: rules, root: root, depth: depth, emptyObject: emptyObject)
            }
            return rendered.isEmpty ? "unknown" : rendered.joined(separator: " | ")
        default:
            if rules["properties"] != nil { return object(rules, root: root, depth: depth, emptyObject: emptyObject) }
            return "unknown"
        }
    }

    private static func primitive(_ name: String, rules: [String: JSON], root: JSON, depth: Int, emptyObject: String) -> String {
        switch name {
        case "string": return "string"
        case "integer", "number": return "number"
        case "boolean": return "boolean"
        case "null": return "null"
        case "array":
            guard let items = rules["items"] else { return "unknown[]" }
            let element = type(of: items, root: root, depth: depth + 1)
            return element.contains(" ") && !element.hasPrefix("{") ? "(\(element))[]" : "\(element)[]"
        case "object":
            return object(rules, root: root, depth: depth, emptyObject: emptyObject)
        default:
            return "unknown"
        }
    }

    private static func object(_ rules: [String: JSON], root: JSON, depth: Int, emptyObject: String) -> String {
        guard case .object(let properties)? = rules["properties"], !properties.isEmpty else {
            if case .object(let additional)? = rules["additionalProperties"] {
                return "Record<string, \(type(of: .object(additional), root: root, depth: depth + 1))>"
            }
            return emptyObject
        }
        var required: Set<String> = []
        if case .array(let names)? = rules["required"] {
            for case .string(let name) in names { required.insert(name) }
        }
        let fields = properties.keys.sorted().map { key -> String in
            let name = isIdentifier(key) ? key : quoted(key)
            let marker = required.contains(key) ? "" : "?"
            return "\(name)\(marker): \(type(of: properties[key]!, root: root, depth: depth + 1))"
        }
        return "{ \(fields.joined(separator: "; ")) }"
    }

    private static func documentedObject(_ schema: JSON, root: JSON, indent: String) -> String {
        guard case .object(let rules) = schema else { return "unknown" }
        if case .string(let ref)? = rules["$ref"], let target = resolve(ref, in: root) {
            return documentedObject(target, root: root, indent: indent)
        }
        guard case .object(let properties)? = rules["properties"], !properties.isEmpty else {
            return type(of: schema, root: root, depth: 0, emptyObject: "{}")
        }
        var required: Set<String> = []
        if case .array(let names)? = rules["required"] {
            for case .string(let name) in names { required.insert(name) }
        }
        var lines = ["{"]
        for key in properties.keys.sorted() {
            let property = properties[key]!
            let notes = fieldNotes(property, root: root)
            if !notes.isEmpty { lines.append("\(indent)  /** \(notes) */") }
            let name = isIdentifier(key) ? key : quoted(key)
            lines.append("\(indent)  \(name)\(required.contains(key) ? "" : "?"): \(type(of: property, root: root, depth: 1));")
        }
        lines.append("\(indent)}")
        return lines.joined(separator: "\n")
    }

    private static func fieldNotes(_ schema: JSON, root: JSON) -> String {
        guard case .object(var rules) = schema else { return "" }
        if case .string(let ref)? = rules["$ref"], case .object(let target)? = resolve(ref, in: root) {
            rules = target.merging(rules) { _, own in own }
        }
        var notes: [String] = []
        if case .string(let description)? = rules["description"] {
            notes.append(description.replacingOccurrences(of: "*/", with: "* /").replacingOccurrences(of: "\n", with: " "))
        }
        let constraints: [(String, String)] = [
            ("minimum", "min"), ("maximum", "max"), ("minLength", "min length"), ("maxLength", "max length"),
            ("minItems", "min items"), ("maxItems", "max items"), ("pattern", "pattern"), ("format", "format"),
            ("default", "default"),
        ]
        for (key, label) in constraints {
            if let value = rules[key] { notes.append("\(label) \(literal(value))") }
        }
        return notes.joined(separator: "; ")
    }

    private static func literal(_ value: JSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "unknown"
    }

    private static func resolve(_ ref: String, in root: JSON) -> JSON? {
        guard ref.hasPrefix("#/") else { return ref == "#" ? root : nil }
        var node = root
        for component in ref.dropFirst(2).split(separator: "/") {
            let key = component.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            guard case .object(let fields) = node, let next = fields[key] else { return nil }
            node = next
        }
        return node
    }

    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || first == "$" || CharacterSet.letters.contains(first) else {
            return false
        }
        return name.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || CharacterSet.alphanumerics.contains($0) }
    }

    private static func quoted(_ text: String) -> String {
        literal(.string(text))
    }
}
