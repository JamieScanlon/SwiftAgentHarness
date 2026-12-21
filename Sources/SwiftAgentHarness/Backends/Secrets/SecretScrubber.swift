import EasyJSON
import Foundation
import SwiftAgentKit

/// Takes credentials out of text that leaves the conversation: memory, compaction summaries, events and traces.
/// The owner's registered values go by exact match, everything else by shape and by field name.
struct SecretScrubber: Sendable {
    private let registry: SecretRedactionRegistry?
    private let owner: SecretOwnerScope
    /// JSON nested deeper than this is dropped rather than passed on unchecked.
    static let maximumDepth = 32
    static let depthMarker = "[redacted: nested too deeply]"

    /// For text whose owner isn't known. It knows no registered values.
    static let patternsOnly = SecretScrubber(registry: nil, owner: .local)

    init(registry: SecretRedactionRegistry?, owner: SecretOwnerScope) {
        self.registry = registry
        self.owner = owner
    }

    init(registry: SecretRedactionRegistry, ownerAccountID: UUID?) {
        self.init(registry: registry, owner: SecretOwnerScope(accountID: ownerAccountID))
    }

    func scrub(_ text: String) -> String {
        SecretPatterns.masking(replacingValues(in: text))
    }

    private func replacingValues(in text: String) -> String {
        registry?.scrub(text, owner: owner) ?? SecretRedactionRegistry.scrubPlaceholders(text)
    }

    /// The text of `pending` that is safe to emit now, given the text emitted just before it. What might be the
    /// start of a credential stays in `pending`.
    func release(_ pending: inout String, after context: String) -> String {
        let text = context + pending
        let boundary = text.utf8.index(text.utf8.startIndex, offsetBy: context.utf8.count)
        let held = [registry?.unfinishedStart(in: text, owner: owner), SecretPatterns.unfinishedStart(in: text)].compactMap(\.self).min()
        let end = max(boundary, held ?? text.endIndex)
        pending = String(text[end...])
        return scrub(String(text[boundary..<end]), after: context)
    }

    /// `text` scrubbed, with `context` only deciding what it means: a label, or the start of a token.
    func scrub(_ text: String, after context: String) -> String {
        let scrubbed = context + replacingValues(in: text)
        return SecretPatterns.masking(scrubbed, from: scrubbed.utf8.index(scrubbed.utf8.startIndex, offsetBy: context.utf8.count))
    }

    // MARK: Structured values

    func scrub(_ value: JSON, depth: Int = 0) -> JSON {
        switch value {
        case .string(let text): .string(scrubNested(text, depth: depth))
        case _ where depth >= Self.maximumDepth: .string(Self.depthMarker)
        case .array(let items): .array(items.map { scrub($0, depth: depth + 1) })
        case .object(let object):
            .object(Dictionary(uniqueKeysWithValues: object.map { key, item in
                (key, SecretPatterns.isSensitiveField(key) ? Self.blanking(item) : scrub(item, depth: depth + 1))
            }))
        default: value
        }
    }

    private static func blanking(_ value: JSON) -> JSON {
        switch value {
        case .string(""), .boolean: value
        case .array(let items): .array(items.map(blanking))
        case .object(let object): .object(object.mapValues(blanking))
        default: .string(SecretPatterns.fieldMarker)
        }
    }

    /// JSON text with its string values scrubbed. Keys stay, and so does text that holds nothing to scrub.
    func scrubJSONText(_ text: String) -> String {
        scrubJSONText(text, depth: 0)
    }

    private func scrubJSONText(_ text: String, depth: Int) -> String {
        let masked = scrub(text)
        guard masked != text || SecretPatterns.mayHaveSensitiveField(text) else { return text }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed),
              let data = try? JSONSerialization.data(
                  withJSONObject: scrubObject(object, depth: depth), options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]
              ) else { return masked }
        return String(decoding: data, as: UTF8.self)
    }

    /// Tool arguments often travel as JSON inside a JSON string.
    private func scrubNested(_ text: String, depth: Int) -> String {
        guard depth < Self.maximumDepth, let first = text.first, first == "{" || first == "[" else { return scrub(text) }
        return scrubJSONText(text, depth: depth + 1)
    }

    /// `JSONSerialization`'s values rather than `JSON`, which has no null.
    private func scrubObject(_ value: Any, depth: Int) -> Any {
        switch value {
        case let text as String: return scrubNested(text, depth: depth)
        case let items as [Any]:
            guard depth < Self.maximumDepth else { return Self.depthMarker }
            return items.map { scrubObject($0, depth: depth + 1) }
        case let object as [String: Any]:
            guard depth < Self.maximumDepth else { return Self.depthMarker }
            var out: [String: Any] = [:]
            for (key, item) in object {
                out[key] = SecretPatterns.isSensitiveField(key) ? Self.blankingObject(item) : scrubObject(item, depth: depth + 1)
            }
            return out
        default: return value
        }
    }

    private static func blankingObject(_ value: Any) -> Any {
        switch value {
        case let text as String: text.isEmpty ? text : SecretPatterns.fieldMarker
        case let items as [Any]: items.map(blankingObject)
        case let object as [String: Any]: object.mapValues(blankingObject)
        case let number as NSNumber where !isBoolean(number): SecretPatterns.fieldMarker
        default: value
        }
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// `value` with its strings scrubbed, or as it is when the result no longer fits its type.
    func scrub<Value: Codable>(encoded value: Value) -> Value {
        guard let data = try? JSONEncoder().encode(value) else { return value }
        let text = String(decoding: data, as: UTF8.self)
        let scrubbed = scrubJSONText(text)
        guard scrubbed != text else { return value }
        return (try? JSONDecoder().decode(Value.self, from: Data(scrubbed.utf8))) ?? value
    }

    func scrub(_ message: Message) -> Message {
        var message = message
        message.content = scrub(message.content)
        message.toolCalls = message.toolCalls.map {
            ToolCall(name: $0.name, arguments: scrub($0.arguments), instructions: $0.instructions.map(scrub), id: $0.id)
        }
        return message
    }
}

/// Scrubs one stream of text as it arrives. A credential can be split over any number of pieces, so the end of the
/// text waits while it could be one.
struct SecretStreamScrubber: Sendable {
    private let scrubber: SecretScrubber
    private var pending = ""
    private var context = ""
    /// Enough for the longest label in front of a value.
    private static let contextLength = 96
    /// Text waits no longer than this, whatever it looks like.
    private static let maximumPending = 20_000

    init(_ scrubber: SecretScrubber) {
        self.scrubber = scrubber
    }

    mutating func feed(_ text: String) -> String {
        pending += text
        let released = pending.utf8.count > Self.maximumPending ? takePending() : scrubber.release(&pending, after: context)
        return emit(released)
    }

    /// The rest, once nothing more comes.
    mutating func flush() -> String {
        pending.isEmpty ? "" : emit(takePending())
    }

    private mutating func takePending() -> String {
        defer { pending = "" }
        return scrubber.scrub(pending, after: context)
    }

    private mutating func emit(_ text: String) -> String {
        context = String((context + text).suffix(Self.contextLength))
        return text
    }
}

/// Scrubs a model's reply as it streams: what the user reads, its reasoning, and each tool call's arguments.
struct SecretDeltaScrubber: Sendable {
    private enum Channel: Hashable {
        case text
        case reasoning(Int?)
        case arguments(name: String?, id: String?, blockIndex: Int?)
    }

    private let scrubber: SecretScrubber
    private var streams: [(channel: Channel, stream: SecretStreamScrubber)] = []

    init(_ scrubber: SecretScrubber) {
        self.scrubber = scrubber
    }

    /// What to publish for `partial`. Text still waiting in other channels goes first, unless tool calls interleave.
    mutating func feed(_ partial: ChatStreamingPartial) -> [ChatStreamingPartial] {
        switch partial {
        case .text(let text):
            return flush { $0 != .text } + feed(text, to: .text)
        case .reasoning(let text, let blockIndex):
            return flush { $0 != .reasoning(blockIndex) } + feed(text, to: .reasoning(blockIndex))
        case .toolCall(let name, let id, let fragment, let blockIndex):
            let prose = flush { if case .arguments = $0 { false } else { true } }
            guard let fragment else { return prose + [partial] }
            let channel = Channel.arguments(name: name, id: id, blockIndex: blockIndex)
            let released = feed(fragment, to: channel)
            return prose + (released.isEmpty && !fragment.isEmpty ? [] : released.isEmpty ? [partial] : released)
        case .toolCallCompleted(let name, let id, let arguments, let blockIndex):
            return flush() + [.toolCallCompleted(
                toolName: name, toolCallId: id, arguments: scrubber.scrubJSONText(arguments), blockIndex: blockIndex
            )]
        case .toolCallStarted, .surfaceIntent:
            return flush() + [partial]
        }
    }

    mutating func flush() -> [ChatStreamingPartial] {
        flush { _ in true }
    }

    private mutating func flush(where matches: (Channel) -> Bool) -> [ChatStreamingPartial] {
        var out: [ChatStreamingPartial] = []
        for index in streams.indices where matches(streams[index].channel) {
            let text = streams[index].stream.flush()
            if !text.isEmpty { out.append(Self.partial(text, in: streams[index].channel)) }
        }
        return out
    }

    private mutating func feed(_ text: String, to channel: Channel) -> [ChatStreamingPartial] {
        let index = streams.firstIndex { $0.channel == channel } ?? {
            streams.append((channel, SecretStreamScrubber(scrubber)))
            return streams.count - 1
        }()
        let released = streams[index].stream.feed(text)
        return released.isEmpty ? [] : [Self.partial(released, in: channel)]
    }

    private static func partial(_ text: String, in channel: Channel) -> ChatStreamingPartial {
        switch channel {
        case .text: .text(text)
        case .reasoning(let blockIndex): .reasoning(text, blockIndex: blockIndex)
        case .arguments(let name, let id, let blockIndex):
            .toolCall(toolName: name, toolCallId: id, argumentsFragment: text, blockIndex: blockIndex)
        }
    }
}
