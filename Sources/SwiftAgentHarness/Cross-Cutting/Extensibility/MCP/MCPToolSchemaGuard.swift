import Foundation
import SwiftAgentKit

/// What registration does with one MCP tool's input schema.
public struct MCPSchemaGuardVerdict: Sendable, Equatable {
    /// The schema with local `$ref`s resolved, ready to declare.
    public var schema: JSONValue
    /// `false` when the schema can't be declared to providers: the tool stays callable from programs only.
    public var offeredToModel: Bool
    /// Why the tool was demoted, for the one-time log line.
    public var demotionReason: String?
}

/// Checks a server-controlled input schema before it is declared. Only local `$ref`s are resolved, and never an
/// external one; depth and size are bounded. A schema that some provider would reject demotes its tool to
/// programs-only instead of failing every request that declares it.
public struct MCPToolSchemaGuard: Sendable {
    public var maxDepth: Int
    public var maxNodes: Int
    /// Property names some providers accept at every depth.
    static let propertyNamePattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9_.-]{1,64}$")

    public init(maxDepth: Int = 32, maxNodes: Int = 10_000) {
        self.maxDepth = maxDepth
        self.maxNodes = maxNodes
    }

    public func check(_ schema: JSONValue) -> MCPSchemaGuardVerdict {
        var state = ResolutionState(root: schema, maxNodes: maxNodes)
        let resolved: JSONValue
        do {
            resolved = try resolve(schema, depth: 0, refStack: [], state: &state)
        } catch let failure as Failure {
            return MCPSchemaGuardVerdict(schema: schema, offeredToModel: false, demotionReason: failure.reason)
        } catch {
            return MCPSchemaGuardVerdict(schema: schema, offeredToModel: false, demotionReason: "\(error)")
        }
        if let bad = Self.firstUndeclarablePropertyName(in: resolved) {
            return MCPSchemaGuardVerdict(
                schema: resolved,
                offeredToModel: false,
                demotionReason: "property name \"\(bad)\" is outside letters, digits, _, . and - (64 characters at most)"
            )
        }
        return MCPSchemaGuardVerdict(schema: resolved, offeredToModel: true, demotionReason: nil)
    }

    private struct Failure: Error {
        var reason: String
    }

    private struct ResolutionState {
        let root: JSONValue
        let maxNodes: Int
        var nodes = 0
    }

    private func resolve(_ value: JSONValue, depth: Int, refStack: [String], state: inout ResolutionState) throws -> JSONValue {
        state.nodes += 1
        if state.nodes > state.maxNodes {
            throw Failure(reason: "schema exceeds \(state.maxNodes) nodes")
        }
        if depth > maxDepth {
            throw Failure(reason: "schema nests deeper than \(maxDepth) levels")
        }
        switch value {
        case .object(var fields):
            if case .string(let ref)? = fields["$ref"] {
                guard ref.hasPrefix("#") else {
                    throw Failure(reason: "external $ref \(ref) is never fetched")
                }
                guard !refStack.contains(ref) else {
                    throw Failure(reason: "recursive $ref \(ref) can't be declared")
                }
                guard let target = Self.pointer(ref, in: state.root) else {
                    throw Failure(reason: "$ref \(ref) doesn't resolve")
                }
                fields.removeValue(forKey: "$ref")
                let resolvedTarget = try resolve(target, depth: depth + 1, refStack: refStack + [ref], state: &state)
                // Sibling keywords next to a $ref still apply; the target fills in what they don't say.
                guard case .object(let targetFields) = resolvedTarget else { return resolvedTarget }
                var merged = targetFields
                for (key, sibling) in fields where key != "$defs" && key != "definitions" {
                    merged[key] = try resolve(sibling, depth: depth + 1, refStack: refStack, state: &state)
                }
                return .object(merged)
            }
            var out: [String: JSONValue] = [:]
            for (key, child) in fields where key != "$defs" && key != "definitions" {
                out[key] = try resolve(child, depth: depth + 1, refStack: refStack, state: &state)
            }
            return .object(out)
        case .array(let values):
            return .array(try values.map { try resolve($0, depth: depth + 1, refStack: refStack, state: &state) })
        default:
            return value
        }
    }

    /// Follows a local JSON pointer such as `#/$defs/address`.
    static func pointer(_ ref: String, in root: JSONValue) -> JSONValue? {
        let path = ref.dropFirst()
        guard path.isEmpty || path.hasPrefix("/") else { return nil }
        var current = root
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            let token = raw.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            switch current {
            case .object(let fields):
                guard let next = fields[token] else { return nil }
                current = next
            case .array(let values):
                guard let index = Int(token), values.indices.contains(index) else { return nil }
                current = values[index]
            default:
                return nil
            }
        }
        return current
    }

    /// The first property name, at any depth, that some provider would reject.
    static func firstUndeclarablePropertyName(in schema: JSONValue) -> String? {
        switch schema {
        case .object(let fields):
            if case .object(let properties)? = fields["properties"] {
                for name in properties.keys.sorted() where !isDeclarable(name) {
                    return name
                }
            }
            for key in fields.keys.sorted() {
                if let bad = firstUndeclarablePropertyName(in: fields[key]!) { return bad }
            }
            return nil
        case .array(let values):
            for value in values {
                if let bad = firstUndeclarablePropertyName(in: value) { return bad }
            }
            return nil
        default:
            return nil
        }
    }

    static func isDeclarable(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..., in: name)
        return propertyNamePattern.firstMatch(in: name, range: range) != nil
    }
}
