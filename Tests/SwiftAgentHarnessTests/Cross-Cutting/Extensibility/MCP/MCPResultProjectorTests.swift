import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP
import Testing
@testable import SwiftAgentHarness

/// A 1×1 PNG.
let mcpTestPNGBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

private struct RecordingSpiller: MCPBinarySpilling {
    let directory: URL

    func spill(_ data: Data, suggestedName: String, mimeType: String?) throws -> String {
        try MCPDirectorySpiller(directory: directory).spill(data, suggestedName: suggestedName, mimeType: mimeType)
    }
}

private struct FailingSpiller: MCPBinarySpilling {
    struct Full: LocalizedError {
        var errorDescription: String? { "disk full" }
    }

    func spill(_ data: Data, suggestedName: String, mimeType: String?) throws -> String { throw Full() }
}

@Suite("MCP result projection")
struct MCPResultProjectorTests {
    private func project(
        _ outcome: MCPCallToolOutcome,
        projector: MCPResultProjector = MCPResultProjector(),
        reader: String? = nil
    ) -> MCPProjection {
        projector.project(outcome, serverName: "files", resourceReaderToolName: reader, toolCallID: "c1")
    }

    private func texts(_ result: ToolResult) -> [String] {
        result.parts.compactMap { if case .text(let text) = $0 { text } else { nil } }
    }

    private func images(_ result: ToolResult) -> [ToolResultImage] {
        result.parts.compactMap { if case .image(let image) = $0 { image } else { nil } }
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mcp-spill-\(UUID().uuidString)")
    }

    @Test("Text and valid images pass through; the origin is labeled")
    func passThrough() {
        let projection = project(MCPCallToolOutcome(content: [.text("hello"), .image(data: mcpTestPNGBase64, mimeType: "image/png")]))
        #expect(texts(projection.result) == ["hello"])
        #expect(images(projection.result).first?.mediaType == "image/png")
        #expect(projection.result.success)
        #expect(projection.counts.passed == ["text": 1, "image": 1])
        guard case .object(let metadata) = projection.result.metadata,
              case .string(let origin)? = metadata["origin"], case .string(let server)? = metadata["mcpServer"] else {
            Issue.record("expected origin metadata")
            return
        }
        #expect(origin == "mcp")
        #expect(server == "files")
    }

    @Test("Malformed, undecodable and mislabeled images become markers or are corrected from their bytes")
    func images() {
        let projection = project(MCPCallToolOutcome(content: [
            .image(data: nil, mimeType: "image/png"),
            .image(data: mcpTestPNGBase64, mimeType: nil),
            .image(data: "!!!not base64!!!", mimeType: "image/png"),
            .image(data: Data("plain text".utf8).base64EncodedString(), mimeType: "image/png"),
            .image(data: mcpTestPNGBase64, mimeType: "image/jpeg"),
        ]))
        #expect(texts(projection.result) == [
            "[image omitted: malformed block]",
            "[image omitted: malformed block]",
            "[image omitted: invalid base64]",
            "[image omitted: data is not an image]",
        ])
        #expect(images(projection.result).map(\.mediaType) == ["image/png"])
        #expect(projection.counts.markers["image"] == 4)
    }

    @Test("Audio is marked, or spilled when enabled")
    func audio() throws {
        let marked = project(MCPCallToolOutcome(content: [.audio(data: "AAAA", mimeType: "audio/wav")]))
        #expect(texts(marked.result) == ["[audio audio/wav omitted]"])
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let spilling = MCPResultProjector(options: .init(spillAudio: true), spiller: RecordingSpiller(directory: directory))
        let spilled = project(MCPCallToolOutcome(content: [.audio(data: "AAAA", mimeType: "audio/wav")]), projector: spilling)
        let line = try #require(texts(spilled.result).first)
        #expect(line.hasPrefix("[audio audio/wav saved to \(directory.path)"))
        #expect(spilled.counts.spilled["audio"] == 1)
    }

    @Test("A resource link is one line naming the tool that reads it")
    func resourceLink() {
        let projection = project(
            MCPCallToolOutcome(content: [.resourceLink(
                uri: "file:///srv/report.pdf", name: "report", title: "Q3 report", mimeType: "application/pdf",
                size: 2048, description: "the quarterly numbers"
            )]),
            reader: "mcp__files__read_resource"
        )
        #expect(texts(projection.result) == [
            "[resource link] file:///srv/report.pdf \u{2014} Q3 report (application/pdf, 2048 bytes): the quarterly numbers. Read it with `mcp__files__read_resource`.",
        ])
    }

    @Test("Embedded resources: text passes, images show, text-like blobs decode, other blobs spill")
    func resources() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projector = MCPResultProjector(spiller: RecordingSpiller(directory: directory))
        let binary = Data([0x00, 0xFF, 0x10, 0x80])
        let projection = project(MCPCallToolOutcome(content: [
            .resource(uri: "mem://a", mimeType: "text/plain", text: "inline text", blob: nil),
            .resource(uri: "mem://b", mimeType: "image/png", text: nil, blob: mcpTestPNGBase64),
            .resource(uri: "mem://c", mimeType: "application/json", text: nil, blob: Data(#"{"a":1}"#.utf8).base64EncodedString()),
            .resource(uri: "mem://d.bin", mimeType: "application/octet-stream", text: nil, blob: binary.base64EncodedString()),
            .resource(uri: "mem://e", mimeType: "text/plain", text: nil, blob: binary.base64EncodedString()),
        ]), projector: projector)
        let lines = texts(projection.result)
        #expect(lines[0] == "inline text")
        #expect(lines[1] == #"{"a":1}"#)
        #expect(lines[2].hasPrefix("[binary resource mem://d.bin (application/octet-stream, 4 bytes) saved to \(directory.path)"))
        // Invalid UTF-8 under a text type is binary.
        #expect(lines[3].hasPrefix("[binary resource mem://e (text/plain, 4 bytes) saved to"))
        #expect(images(projection.result).count == 1)
        #expect(projection.counts.spilled["resource"] == 2)
    }

    @Test("A blob that can't be spilled says why")
    func spillFailure() {
        let blob = Data([0x00, 0x01]).base64EncodedString()
        let none = project(MCPCallToolOutcome(content: [.resource(uri: "mem://x", mimeType: "application/zip", text: nil, blob: blob)]))
        #expect(texts(none.result) == ["[binary resource mem://x (application/zip, 2 bytes) not saved: no results directory]"])
        let failing = project(
            MCPCallToolOutcome(content: [.resource(uri: "mem://x", mimeType: "application/zip", text: nil, blob: blob)]),
            projector: MCPResultProjector(spiller: FailingSpiller())
        )
        #expect(texts(failing.result) == ["[binary resource mem://x (application/zip, 2 bytes) not saved: disk full]"])
    }

    @Test("An unknown block type becomes a marker naming the type, never its payload")
    func unknownType() {
        let projection = project(MCPCallToolOutcome(content: [.unknown(type: "hologram")]))
        #expect(texts(projection.result) == ["[unsupported MCP content hologram]"])
    }

    @Test("Structured content goes to programs, and to the model only when there is no text")
    func structuredContent() {
        let value = JSONValue.object(["b": .int(2), "a": .array([.int(1), .null])])
        let withText = project(MCPCallToolOutcome(content: [.text("two items")], structuredContent: value))
        #expect(texts(withText.result) == ["two items"])
        #expect(ToolResultChannels.structuredOutput(of: withText.result) != nil)
        let alone = project(MCPCallToolOutcome(content: [], structuredContent: value))
        #expect(texts(alone.result) == [#"{"a":[1,null],"b":2}"#])
        let array = project(MCPCallToolOutcome(structuredContent: .array([.string("x")])))
        #expect(texts(array.result) == [#"["x"]"#])
        let null = project(MCPCallToolOutcome(structuredContent: .null))
        #expect(texts(null.result) == ["null"])
        #expect(ToolResultChannels.structuredOutput(of: null.result) == nil)
    }

    @Test("Structured content nested too deeply becomes an error and isn't kept")
    func tooDeep() {
        var value = JSONValue.int(1)
        for _ in 0..<5 { value = .array([value]) }
        let projector = MCPResultProjector(options: .init(maxStructuredDepth: 3))
        let projection = project(MCPCallToolOutcome(content: [.text("x")], structuredContent: value), projector: projector)
        #expect(!projection.result.success)
        #expect(texts(projection.result) == [MCPResultProjector.tooDeepText])
        #expect(ToolResultChannels.structuredOutput(of: projection.result) == nil)
    }

    @Test("A result is never empty, and isError is kept")
    func neverEmpty() {
        let ok = project(MCPCallToolOutcome())
        #expect(texts(ok.result) == ["The tool completed without returning content."])
        #expect(ok.result.success)
        let failed = project(MCPCallToolOutcome(isError: true))
        #expect(texts(failed.result) == ["The tool failed without returning content."])
        #expect(!failed.result.success)
        let failedWithText = project(MCPCallToolOutcome(content: [.text("no such file")], isError: true))
        #expect(!failedWithText.result.success)
        #expect(failedWithText.result.error == "no such file")
    }

    @Test("The same result always renders to the same bytes")
    func deterministic() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projector = MCPResultProjector(spiller: MCPDirectorySpiller(directory: directory))
        let outcome = MCPCallToolOutcome(
            content: [.resource(uri: "mem://d", mimeType: "application/zip", text: nil, blob: Data([1, 2, 3]).base64EncodedString())],
            structuredContent: .object(["z": .int(1), "a": .bool(true)])
        )
        let first = project(outcome, projector: projector)
        let second = project(outcome, projector: projector)
        #expect(texts(first.result) == texts(second.result))
    }
}
