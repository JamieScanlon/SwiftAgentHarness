import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP

/// A connection to one MCP server, whichever era it speaks. The harness's MCP logic is written against this;
/// ``SwiftAgentKitMCPServerSession`` is the implementation that talks to a server.
public protocol MCPServerSession: Sendable {
    /// The server's configured name, used in tool names and logs.
    var serverName: String { get }
    func listTools(cursor: String?) async throws -> MCPListPage<MCPToolDescriptor>
    /// `inputResponses` are the answers as the protocol writes them, by the keys of the request they answer.
    func callToolRaw(
        name: String,
        arguments: JSONValue,
        inputResponses: [String: JSONValue]?,
        requestState: String?
    ) async throws -> MCPCallToolOutcome
}

extension JSONValue {
    /// How deeply arrays and objects nest; a scalar is depth 0.
    var depth: Int {
        switch self {
        case .array(let values): return 1 + (values.map(\.depth).max() ?? 0)
        case .object(let fields): return 1 + (fields.values.map(\.depth).max() ?? 0)
        default: return 0
        }
    }
}
