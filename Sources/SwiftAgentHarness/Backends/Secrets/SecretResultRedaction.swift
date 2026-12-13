import EasyJSON
import Foundation
import SwiftAgentKit

/// Scrubs every channel of a tool result (content, structured output, error) against the owner's registered values
/// and every placeholder, so a value that slipped through a delivery path doesn't reach context.
enum SecretResultRedaction {
    static func scrub(_ result: ToolResult, owner: SecretOwnerScope, registry: SecretRedactionRegistry) async -> ToolResult {
        let content = await registry.scrub(result.content, owner: owner)
        let error: String? = if let error = result.error { await registry.scrub(error, owner: owner) } else { nil }
        let structured: JSON? = if let value = ToolResultChannels.structuredOutput(of: result) { await scrub(value, owner: owner, registry: registry) } else { nil }
        guard content != result.content || error != result.error || structured.map({ !equal($0, ToolResultChannels.structuredOutput(of: result)) }) == true else {
            return result
        }
        var scrubbed = ToolResult(success: result.success, content: content, metadata: result.metadata, toolCallId: result.toolCallId, error: error)
        if let structured {
            scrubbed = ToolResultChannels.replacingStructuredOutput(structured, error: ToolResultChannels.structuredOutputError(of: result), in: scrubbed)
        }
        return scrubbed
    }

    static func mayCarryPlaceholder(_ result: ToolResult) -> Bool {
        let prefix = EgressPlaceholderCodec.prefix
        if result.content.contains(prefix) || result.error?.contains(prefix) == true { return true }
        guard let structured = ToolResultChannels.structuredOutput(of: result),
              let data = try? JSONEncoder().encode(structured) else { return false }
        return data.range(of: Data(prefix.utf8)) != nil
    }

    static func scrub(_ value: JSON, owner: SecretOwnerScope, registry: SecretRedactionRegistry) async -> JSON {
        switch value {
        case .string(let text):
            return .string(await registry.scrub(text, owner: owner))
        case .array(let items):
            var out: [JSON] = []
            for item in items { out.append(await scrub(item, owner: owner, registry: registry)) }
            return .array(out)
        case .object(let object):
            var out: [String: JSON] = [:]
            for (key, item) in object { out[key] = await scrub(item, owner: owner, registry: registry) }
            return .object(out)
        default:
            return value
        }
    }

    private static func equal(_ lhs: JSON, _ rhs: JSON?) -> Bool {
        guard let rhs else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(lhs)) == (try? encoder.encode(rhs))
    }
}

extension Optional {
    func asyncFlatMap<U>(_ transform: (Wrapped) async -> U?) async -> U? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}
