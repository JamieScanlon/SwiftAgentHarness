import EasyJSON
import Foundation

enum AnthropicPromptCacheWire {
    static func systemPayload(systemText: String, additionalParameters: JSON?) -> Any {
        guard let cacheControlType = cacheControlType(from: additionalParameters),
              includesStableSystemBreakpoint(from: additionalParameters)
        else {
            return systemText
        }

        let stable = SystemPromptStablePrefixAnalyzer.stablePrefixText(in: systemText)
        guard !stable.isEmpty else { return systemText }

        let volatile = SystemPromptStablePrefixAnalyzer.volatileSuffixText(in: systemText)
        let stableBlock: [String: Any] = [
            "type": "text",
            "text": stable,
            "cache_control": ["type": cacheControlType],
        ]
        if volatile.isEmpty {
            return [stableBlock]
        }
        return [
            stableBlock,
            ["type": "text", "text": volatile],
        ]
    }

    /// Marks the last tool definition when the plan selected the tool-schemas breakpoint.
    static func markingToolSchemasEnd(_ tools: [[String: Any]], additionalParameters: JSON?) -> [[String: Any]] {
        guard let type = cacheControlType(from: additionalParameters),
              !tools.isEmpty,
              breakpointEntries(from: additionalParameters).contains(where: { $0.kind == PromptCacheBreakpointKind.toolSchemasEnd.rawValue })
        else { return tools }
        var marked = tools
        marked[marked.count - 1]["cache_control"] = ["type": type]
        return marked
    }

    /// Messages the plan closes a conversation breakpoint on: the rolling tail and the previous request's tail.
    static func conversationBreakpointMessageIDs(from additionalParameters: JSON?) -> Set<UUID> {
        guard cacheControlType(from: additionalParameters) != nil else { return [] }
        let conversational: Set<String> = [
            PromptCacheBreakpointKind.rollingConversation.rawValue,
            PromptCacheBreakpointKind.previousConversation.rawValue,
        ]
        return Set(breakpointEntries(from: additionalParameters).compactMap { entry in
            conversational.contains(entry.kind) ? entry.messageID : nil
        })
    }

    /// Puts a cache marker on the last content block of an encoded message, turning string content into a text block.
    static func markingLastBlock(of message: [String: Any], additionalParameters: JSON?) -> [String: Any] {
        guard let type = cacheControlType(from: additionalParameters) else { return message }
        var marked = message
        if let text = message["content"] as? String {
            guard !text.isEmpty else { return message }
            marked["content"] = [["type": "text", "text": text, "cache_control": ["type": type]]]
        } else if var blocks = message["content"] as? [[String: Any]], !blocks.isEmpty {
            blocks[blocks.count - 1]["cache_control"] = ["type": type]
            marked["content"] = blocks
        }
        return marked
    }

    private static func breakpointEntries(from additionalParameters: JSON?) -> [(kind: String, messageID: UUID?)] {
        guard let additionalParameters,
              case .object(let root) = additionalParameters,
              case .array(let entries)? = root[PromptCacheKnobKey.breakpoints]
        else { return [] }
        return entries.compactMap { entry in
            guard case .object(let object) = entry, case .string(let kind)? = object["kind"] else { return nil }
            var messageID: UUID?
            if case .string(let raw)? = object["messageID"] { messageID = UUID(uuidString: raw) }
            return (kind, messageID)
        }
    }

    private static func cacheControlType(from additionalParameters: JSON?) -> String? {
        guard let additionalParameters,
              case .object(let root) = additionalParameters,
              case .string(let mode)? = root[PromptCacheKnobKey.mode]
        else { return nil }
        switch mode {
        case "ephemeral":
            return "ephemeral"
        case "persistent":
            return "persistent"
        default:
            return nil
        }
    }

    private static func includesStableSystemBreakpoint(from additionalParameters: JSON?) -> Bool {
        guard let additionalParameters,
              case .object(let root) = additionalParameters,
              case .array(let entries)? = root[PromptCacheKnobKey.breakpoints]
        else { return false }
        return entries.contains { entry in
            guard case .object(let object) = entry,
                  case .string(let kind)? = object["kind"]
            else { return false }
            return kind == PromptCacheBreakpointKind.stableSystemPrefixEnd.rawValue
        }
    }
}
