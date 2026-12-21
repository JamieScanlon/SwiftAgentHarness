import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Tool result request guard")
struct ToolResultRequestGuardTests {
    private func tool(_ content: String, images: [Message.Image] = []) -> Message {
        Message(id: UUID(), role: .tool, content: content, timestamp: Date(), images: images, toolCalls: [], toolCallId: "c1")
    }

    private let png = Data(base64Encoded: mcpTestPNGBase64)!

    @Test("An empty stored tool result gets the projection's empty-result text")
    func emptyResult() {
        let (messages, repair) = ToolResultRequestGuard.guarding([tool("  ")])
        #expect(messages[0].content == "The tool completed without returning content.")
        #expect(repair.emptyResults == 1)
    }

    @Test("Images without bytes or with bytes that aren't an image become markers; valid ones stay")
    func malformedImages() {
        let (messages, repair) = ToolResultRequestGuard.guarding([tool("shot", images: [
            Message.Image(name: "ok", imageData: png),
            Message.Image(name: "empty"),
            Message.Image(name: "text", imageData: Data("hello".utf8)),
            Message.Image(name: "file", path: "/tmp/x.png"),
        ])])
        #expect(messages[0].images.map(\.name) == ["ok", "file"])
        #expect(messages[0].content == "shot\n[image omitted: malformed block]\n[image omitted: data is not an image]")
        #expect(repair.malformedImages == 2)
        #expect(repair.emptyResults == 0)
    }

    @Test("Healthy history and non-tool messages pass untouched")
    func untouched() {
        let user = Message(id: UUID(), role: .user, content: "", timestamp: Date(), toolCalls: [])
        let healthy = tool("fine", images: [Message.Image(name: "ok", imageData: png)])
        let (messages, repair) = ToolResultRequestGuard.guarding([user, healthy])
        #expect(messages.map(\.content) == ["", "fine"])
        #expect(messages[1].id == healthy.id)
        #expect(repair.isEmpty)
    }

    @Test("Each conversation logs its repair once")
    func logOnce() {
        let log = ToolResultRequestGuardLog()
        let conversation = UUID()
        #expect(log.shouldLog(conversationID: conversation))
        #expect(!log.shouldLog(conversationID: conversation))
        #expect(log.shouldLog(conversationID: UUID()))
    }

    @Test("Dispatch sanitization applies the guard")
    func dispatch() {
        let messages: [Message] = [
            Message(id: UUID(), role: .system, content: "sys", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .user, content: "go", timestamp: Date(), toolCalls: []),
            Message(id: UUID(), role: .assistant, content: "", timestamp: Date(), toolCalls: [ToolCall(name: "t", id: "c1")]),
            tool(""),
        ]
        let sanitized = RenderableMessageInvariant.sanitizeForDispatch(
            messages, logger: nil, conversationID: UUID(), guardLog: ToolResultRequestGuardLog()
        )
        #expect(sanitized.last?.content == "The tool completed without returning content.")
    }
}
