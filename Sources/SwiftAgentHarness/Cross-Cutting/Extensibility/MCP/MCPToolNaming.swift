import CryptoKit
import Foundation

/// The registry name of a server's tool: `mcp__<server>__<tool>`, so two servers can offer the same tool name and
/// neither can shadow a core tool. The name depends on nothing but the pair, so it never changes when another
/// server's catalog does.
public enum MCPToolNaming {
    /// The longest tool name every provider accepts.
    static let maxLength = 64
    private static let prefix = "mcp__"

    public static func registryName(server: String, tool: String) -> String {
        let plain = "\(prefix)\(server)__\(tool)"
        if plain.count <= maxLength, plain.unicodeScalars.allSatisfy(isAllowed),
           !server.isEmpty, !server.contains("__"), !server.hasSuffix("_") {
            return plain
        }
        // The plain form isn't a valid name or could be read as another pair's, so a hash of the pair settles it.
        let hash = SHA256.hash(data: Data("\(server.utf8.count):\(server)\(tool)".utf8))
            .prefix(4).map { String(format: "%02x", $0) }.joined()
        let serverPart = String(cleaned(server).prefix(24))
        let room = maxLength - prefix.count - serverPart.count - 2 - hash.count - 1
        return "\(prefix)\(serverPart)__\(cleaned(tool).prefix(room))_\(hash)"
    }

    /// The server whose tools carry `part` in their names, or `nil` when that fits none or several.
    static func server(namedInTools part: String, among servers: [String]) -> String? {
        if servers.contains(part) { return part }
        let matches = servers.filter { cleaned($0).prefix(24) == part }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "_", "-": return true
        default: return false
        }
    }

    /// `name` with every run of characters a tool name can't hold, or of underscores, as one underscore.
    private static func cleaned(_ name: String) -> String {
        let parts = name.unicodeScalars.split { !isAllowed($0) || $0 == "_" }
        return parts.isEmpty ? "x" : parts.map(String.init).joined(separator: "_")
    }
}
