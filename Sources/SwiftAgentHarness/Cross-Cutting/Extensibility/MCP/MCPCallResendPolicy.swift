import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP

/// Decides whether a `tools/call` that may already have run can be sent again. The answer is no unless the operator
/// declared the tool safe to repeat, or trusts the server's annotations and the tool says it is read-only or
/// idempotent. Annotations from a server the operator doesn't trust are hints, not guarantees.
public struct MCPCallResendPolicy: Sendable, Equatable {
    /// Tool names (as the server names them) the operator declared safe to repeat.
    public var safeToRepeat: Set<String>
    public var trustsAnnotations: Bool

    public init(safeToRepeat: Set<String> = [], trustsAnnotations: Bool = false) {
        self.safeToRepeat = safeToRepeat
        self.trustsAnnotations = trustsAnnotations
    }

    public static let outcomeUnknownText = "The connection to the MCP server dropped while this call was in flight, "
        + "so it may or may not have run. Check whether it took effect before calling it again."

    public func mayResend(toolName: String, annotations: ToolAnnotations?) -> Bool {
        if safeToRepeat.contains(toolName) { return true }
        guard trustsAnnotations, let annotations else { return false }
        return annotations.readOnlyHint == true || annotations.idempotentHint == true
    }
}
