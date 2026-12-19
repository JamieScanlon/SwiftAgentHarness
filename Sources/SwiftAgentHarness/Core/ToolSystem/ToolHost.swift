import Foundation
import SwiftAgentKit

/// Where a tool runs. Part of its registry entry, and settled before the permission gate so an approval can say where.
enum ToolHost: Sendable, Equatable {
    case gateway
    case device(String)
    /// Whichever machine holds the conversation's workspace.
    case workspace

    private static let tagPrefix = "host:"

    var policyTag: ToolPolicyTag {
        ToolPolicyTag(rawValue: Self.tagPrefix + {
            switch self {
            case .gateway: "gateway"
            case .device(let id): "device:\(id)"
            case .workspace: "workspace"
            }
        }())
    }

    init?(policyTags: [ToolPolicyTag]) {
        for tag in policyTags where tag.rawValue.hasPrefix(Self.tagPrefix) {
            let value = tag.rawValue.dropFirst(Self.tagPrefix.count)
            if value == "gateway" { self = .gateway; return }
            if value == "workspace" { self = .workspace; return }
            if value.hasPrefix("device:") { self = .device(String(value.dropFirst("device:".count))); return }
        }
        return nil
    }
}
