import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP

/// Saves bytes an MCP result can't show the model (audio, binary resources) and returns where they went.
public protocol MCPBinarySpilling: Sendable {
    func spill(_ data: Data, suggestedName: String, mimeType: String?) throws -> String
}

/// Writes spilled bytes into one directory, named by content hash so the same bytes land at the same path.
public struct MCPDirectorySpiller: MCPBinarySpilling {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func spill(_ data: Data, suggestedName: String, mimeType: String?) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeName = suggestedName.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }
        let url = directory.appendingPathComponent("\(MCPResultProjector.contentHash(data))-\(String(safeName.suffix(64)))")
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
        }
        return url.path
    }
}

/// How many blocks of each type a projection passed through, converted to text, spilled or replaced with a marker.
public struct MCPProjectionCounts: Sendable, Equatable {
    public var passed: [String: Int] = [:]
    public var converted: [String: Int] = [:]
    public var spilled: [String: Int] = [:]
    public var markers: [String: Int] = [:]

    public init() {}

    mutating func pass(_ type: String) { passed[type, default: 0] += 1 }
    mutating func convert(_ type: String) { converted[type, default: 0] += 1 }
    mutating func spill(_ type: String) { spilled[type, default: 0] += 1 }
    mutating func mark(_ type: String) { markers[type, default: 0] += 1 }
}

public struct MCPProjection: Sendable {
    /// What the model and everything after the MCP client see: text and images only, never empty.
    public var result: ToolResult
    public var counts: MCPProjectionCounts
}

/// Turns a raw MCP tool result into the Tool System's result, once, where it enters the harness and before it is
/// stored. The mapping is total and deterministic: text and valid images pass, everything else becomes text, a
/// spilled file or a fixed marker.
public struct MCPResultProjector: Sendable {
    public struct Options: Sendable {
        /// Spill audio bytes to the results directory instead of only marking them.
        public var spillAudio: Bool
        /// Arrays and objects nested deeper than this can't be shown as structured content.
        public var maxStructuredDepth: Int

        public init(spillAudio: Bool = false, maxStructuredDepth: Int = 64) {
            self.spillAudio = spillAudio
            self.maxStructuredDepth = maxStructuredDepth
        }
    }

    static let originKey = "origin"
    static let originValue = "mcp"
    static let serverKey = "mcpServer"
    static let completedEmptyText = "The tool completed without returning content."
    static let failedEmptyText = "The tool failed without returning content."
    static let tooDeepText = "The tool returned a structured result nested too deeply to show. Ask it for a flatter result."

    public var options: Options
    public var spiller: (any MCPBinarySpilling)?

    public init(options: Options = Options(), spiller: (any MCPBinarySpilling)? = nil) {
        self.options = options
        self.spiller = spiller
    }

    /// `resourceReaderToolName` is the tool that reads resources from this server, named in resource-link lines.
    public func project(
        _ outcome: MCPCallToolOutcome,
        serverName: String,
        resourceReaderToolName: String? = nil,
        toolCallID: String?
    ) -> MCPProjection {
        var counts = MCPProjectionCounts()
        var parts: [ToolResultContentPart] = []
        for block in outcome.content {
            parts.append(contentsOf: project(block, resourceReaderToolName: resourceReaderToolName, counts: &counts))
        }
        let isError = outcome.isError == true
        var metadata: [String: JSON] = [Self.originKey: .string(Self.originValue), Self.serverKey: .string(serverName)]
        if let structured = outcome.structuredContent {
            if structured.depth > options.maxStructuredDepth {
                return MCPProjection(
                    result: ToolResult(
                        success: false,
                        parts: [.text(Self.tooDeepText)],
                        metadata: .object(metadata),
                        toolCallId: toolCallID,
                        error: Self.tooDeepText
                    ),
                    counts: counts
                )
            }
            if let json = structured.easyJSON {
                metadata[ToolResultChannels.structuredOutputKey] = json
            }
            let hasText = parts.contains { if case .text = $0 { true } else { false } }
            if !hasText, let rendered = Self.compactJSON(structured) {
                parts.append(.text(rendered))
                counts.convert("structuredContent")
            }
        }
        if parts.isEmpty {
            parts = [.text(isError ? Self.failedEmptyText : Self.completedEmptyText)]
        }
        let errorText: String? = isError
            ? parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
            : nil
        return MCPProjection(
            result: ToolResult(
                success: !isError,
                parts: parts,
                metadata: .object(metadata),
                toolCallId: toolCallID,
                error: errorText
            ),
            counts: counts
        )
    }

    private func project(
        _ block: MCPContentBlock,
        resourceReaderToolName: String?,
        counts: inout MCPProjectionCounts
    ) -> [ToolResultContentPart] {
        let type = block.typeName
        switch block {
        case .text(let text):
            counts.pass(type)
            return [.text(text)]
        case .image(let data, let mimeType):
            guard let data, mimeType != nil else {
                counts.mark(type)
                return [.text("[image omitted: malformed block]")]
            }
            return [image(base64: data, type: type, counts: &counts)]
        case .audio(let data, let mimeType):
            let mime = mimeType ?? "unknown type"
            if options.spillAudio, let data, let bytes = Data(base64Encoded: data, options: .ignoreUnknownCharacters), let spiller {
                if let path = try? spiller.spill(bytes, suggestedName: "audio", mimeType: mimeType) {
                    counts.spill(type)
                    return [.text("[audio \(mime) saved to \(path)]")]
                }
            }
            counts.mark(type)
            return [.text("[audio \(mime) omitted]")]
        case .resourceLink(let uri, let name, let title, let mimeType, let size, let description):
            counts.convert(type)
            return [.text(Self.resourceLinkLine(
                uri: uri, label: title ?? name, mimeType: mimeType, size: size, description: description,
                readerTool: resourceReaderToolName
            ))]
        case .resource(let uri, let mimeType, let text, let blob):
            if let text {
                counts.convert(type)
                return [.text(text)]
            }
            guard let blob else {
                counts.mark(type)
                return [.text("[resource \(uri) omitted: no content]")]
            }
            return [resourceBlob(uri: uri, mimeType: mimeType, base64: blob, type: type, counts: &counts)]
        case .unknown(let unknownType):
            counts.mark(type)
            return [.text("[unsupported MCP content \(unknownType)]")]
        }
    }

    /// The declared MIME type isn't trusted: the bytes decide, and sizing is left to the dispatch image sanitizer.
    private func image(base64: String, type: String, counts: inout MCPProjectionCounts) -> ToolResultContentPart {
        guard let bytes = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !bytes.isEmpty else {
            counts.mark(type)
            return .text("[image omitted: invalid base64]")
        }
        guard let actual = ToolResultInlineImageSanitizer.inferMime(from: bytes) else {
            counts.mark(type)
            return .text("[image omitted: data is not an image]")
        }
        counts.pass(type)
        return .image(ToolResultImage(data: bytes, mediaType: actual))
    }

    private func resourceBlob(
        uri: String,
        mimeType: String?,
        base64: String,
        type: String,
        counts: inout MCPProjectionCounts
    ) -> ToolResultContentPart {
        let mime = mimeType ?? "application/octet-stream"
        guard let bytes = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            counts.mark(type)
            return .text("[binary resource \(uri) (\(mime)) omitted: invalid base64]")
        }
        if mime.hasPrefix("image/") {
            return image(base64: base64, type: type, counts: &counts)
        }
        if Self.isTextLike(mime), let text = String(data: bytes, encoding: .utf8) {
            counts.convert(type)
            return .text(text)
        }
        let described = "[binary resource \(uri) (\(mime), \(bytes.count) bytes)"
        guard let spiller else {
            counts.mark(type)
            return .text("\(described) not saved: no results directory]")
        }
        do {
            let path = try spiller.spill(bytes, suggestedName: (uri as NSString).lastPathComponent, mimeType: mimeType)
            counts.spill(type)
            return .text("\(described) saved to \(path)]")
        } catch {
            counts.mark(type)
            return .text("\(described) not saved: \(error.localizedDescription)]")
        }
    }

    static func isTextLike(_ mime: String) -> Bool {
        let base = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? mime
        return base.hasPrefix("text/") || base == "application/json" || base.hasSuffix("+json") || base.hasSuffix("+xml")
            || base == "application/xml"
    }

    static func resourceLinkLine(
        uri: String,
        label: String?,
        mimeType: String?,
        size: Int?,
        description: String?,
        readerTool: String?
    ) -> String {
        var line = "[resource link] \(uri)"
        if let label, !label.isEmpty { line += " \u{2014} \(label)" }
        let facts = [mimeType, size.map { "\($0) bytes" }].compactMap { $0 }
        if !facts.isEmpty { line += " (\(facts.joined(separator: ", ")))" }
        if let description, !description.isEmpty { line += ": \(description)" }
        if let readerTool { line += ". Read it with `\(readerTool)`." }
        return line
    }

    /// Compact JSON with sorted keys, so the same value always renders to the same bytes.
    static func compactJSON(_ value: JSONValue) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func contentHash(_ data: Data) -> String {
        // FNV-1a: stable across processes, unlike Hasher; collisions only cost a shared file name for equal prefixes.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
