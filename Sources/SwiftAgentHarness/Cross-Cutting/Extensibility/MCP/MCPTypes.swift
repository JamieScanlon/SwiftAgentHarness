import EasyJSON
import Foundation

/// A JSON value that keeps `null` apart from every other value. MCP schemas, arguments and `structuredContent` can
/// all hold `null`, which `JSON` can't represent.
public indirect enum MCPValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([MCPValue])
    case object([String: MCPValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MCPValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: MCPValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public init(_ json: JSON) {
        switch json {
        case .string(let value): self = .string(value)
        case .integer(let value): self = .int(value)
        case .double(let value): self = .double(value)
        case .boolean(let value): self = .bool(value)
        case .array(let values): self = .array(values.map(MCPValue.init))
        case .object(let fields): self = .object(fields.mapValues(MCPValue.init))
        }
    }

    /// The value as `JSON`. `JSON` has no null: a null member of an object is left out, a null array element is
    /// left out, and a top-level null is `nil`.
    public var json: JSON? {
        switch self {
        case .null: return nil
        case .bool(let value): return .boolean(value)
        case .int(let value): return .integer(value)
        case .double(let value): return .double(value)
        case .string(let value): return .string(value)
        case .array(let values): return .array(values.compactMap(\.json))
        case .object(let fields): return .object(fields.compactMapValues(\.json))
        }
    }

    /// How deeply arrays and objects nest; a scalar is depth 0.
    public var depth: Int {
        switch self {
        case .array(let values): return 1 + (values.map(\.depth).max() ?? 0)
        case .object(let fields): return 1 + (fields.values.map(\.depth).max() ?? 0)
        default: return 0
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> MCPValue? {
        if case .object(let fields) = self { return fields[key] }
        return nil
    }
}

/// Which generation of the protocol a server speaks: the `initialize`-based revisions up to `2025-11-25`, or the
/// stateless revisions from `2026-07-28`.
public enum MCPProtocolEra: String, Sendable, Codable, Equatable {
    case legacy
    case modern
}

/// The operator's `protocol` setting for a server.
public enum MCPProtocolPin: String, Sendable, Codable, Equatable {
    case auto
    case modern
    case legacy
}

public enum MCPEraSource: String, Sendable, Codable, Equatable {
    case pin
    case probe
    case remembered
}

public struct MCPServerInfo: Sendable, Codable, Equatable {
    public var name: String
    public var version: String
    public var title: String?

    public init(name: String, version: String, title: String? = nil) {
        self.name = name
        self.version = version
        self.title = title
    }
}

/// One content block of a tool result as the server sent it. Decoding is total: an unknown type, or an image or
/// audio block missing a field, is still a block.
public enum MCPContentBlock: Sendable, Equatable {
    case text(String)
    case image(data: String?, mimeType: String?)
    case audio(data: String?, mimeType: String?)
    case resourceLink(uri: String, name: String?, title: String?, mimeType: String?, size: Int?, description: String?)
    case resource(uri: String, mimeType: String?, text: String?, blob: String?)
    /// A type the client doesn't know. Its payload isn't kept: it can be megabytes of base64.
    case unknown(type: String)

    public var typeName: String {
        switch self {
        case .text: return "text"
        case .image: return "image"
        case .audio: return "audio"
        case .resourceLink: return "resource_link"
        case .resource: return "resource"
        case .unknown(let type): return type
        }
    }
}

/// A request for input a modern server returned with `resultType: "input_required"`.
public enum MCPInputRequest: Sendable, Equatable, Codable {
    /// A question for a person. `url` is set for URL-mode elicitation (a sign-in link to open).
    case elicitation(message: String, requestedSchema: MCPValue?, url: String?)
    case roots
    case sampling
    case unknown(method: String)
}

/// The harness's answer to one input request; the session encodes it for the wire.
public enum MCPInputResponse: Sendable, Equatable, Codable {
    /// The roots the operator configured for this server.
    case roots([MCPRoot])
    /// A person's answer to an elicitation.
    case elicitation(MCPElicitationAnswer)
    /// The request was refused (sampling, or a method the harness doesn't answer).
    case refused(reason: String)
}

public struct MCPRoot: Sendable, Equatable, Codable {
    public var uri: String
    public var name: String?

    public init(uri: String, name: String? = nil) {
        self.uri = uri
        self.name = name
    }
}

public enum MCPElicitationAnswer: Sendable, Equatable, Codable {
    case accept(content: MCPValue?)
    case decline
    case cancel
}

/// A tool call's result with nothing lost. `_meta` is stripped.
public struct MCPCallToolOutcome: Sendable, Equatable {
    /// `nil` (an older server) means complete.
    public var resultType: String?
    public var content: [MCPContentBlock]
    /// Any JSON value, including null, arrays and scalars.
    public var structuredContent: MCPValue?
    public var isError: Bool?
    public var inputRequests: [String: MCPInputRequest]?
    /// Opaque server state, echoed back byte for byte.
    public var requestState: String?

    public init(
        resultType: String? = nil,
        content: [MCPContentBlock] = [],
        structuredContent: MCPValue? = nil,
        isError: Bool? = nil,
        inputRequests: [String: MCPInputRequest]? = nil,
        requestState: String? = nil
    ) {
        self.resultType = resultType
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
        self.inputRequests = inputRequests
        self.requestState = requestState
    }
}

public enum MCPCacheScope: String, Sendable, Codable, Equatable {
    case shared
    case `private`
}

/// One page of a list result with the server's freshness hints.
public struct MCPListPage<Item: Sendable>: Sendable {
    public var items: [Item]
    public var nextCursor: String?
    public var ttlMs: Int?
    public var cacheScope: MCPCacheScope?

    public init(items: [Item], nextCursor: String? = nil, ttlMs: Int? = nil, cacheScope: MCPCacheScope? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.ttlMs = ttlMs
        self.cacheScope = cacheScope
    }
}

extension MCPListPage: Equatable where Item: Equatable {}

public struct MCPToolAnnotations: Sendable, Codable, Equatable {
    public var readOnlyHint: Bool?
    public var destructiveHint: Bool?
    public var idempotentHint: Bool?
    public var openWorldHint: Bool?

    public init(readOnlyHint: Bool? = nil, destructiveHint: Bool? = nil, idempotentHint: Bool? = nil, openWorldHint: Bool? = nil) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

/// A tool as a server describes it, with its raw schemas.
public struct MCPToolDescriptor: Sendable, Equatable {
    public var name: String
    public var title: String?
    public var description: String?
    public var inputSchema: MCPValue
    public var outputSchema: MCPValue?
    public var annotations: MCPToolAnnotations?

    public init(
        name: String,
        title: String? = nil,
        description: String? = nil,
        inputSchema: MCPValue = .object(["type": .string("object")]),
        outputSchema: MCPValue? = nil,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }
}

/// Errors a server session reports that the harness acts on.
public enum MCPCallError: Error, Sendable, Equatable {
    /// The connection dropped while the call was in flight: it may or may not have run.
    case outcomeUnknown
    /// Credentials were refreshed after a 401 on a call that may have run; re-sending is the caller's decision.
    case authenticationRefreshed
}

/// The modern era's typed protocol errors.
public enum MCPModernError: Error, Sendable, Equatable {
    case headerMismatch
    case missingCapability
    case unsupportedProtocolVersion(supported: [String])

    public var code: Int {
        switch self {
        case .headerMismatch: return -32020
        case .missingCapability: return -32021
        case .unsupportedProtocolVersion: return -32022
        }
    }
}

/// A connection to one MCP server, whichever era it speaks. SwiftAgentKit's client provides the implementation; the
/// harness's MCP logic is written against this.
public protocol MCPServerSession: Sendable {
    /// The server's configured name, used in tool names and logs.
    var serverName: String { get }
    func listTools(cursor: String?) async throws -> MCPListPage<MCPToolDescriptor>
    func callToolRaw(
        name: String,
        arguments: MCPValue,
        inputResponses: [String: MCPInputResponse]?,
        requestState: String?
    ) async throws -> MCPCallToolOutcome
}
