import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Secret scrubber")
struct SecretScrubberTests {
    private let owner = SecretOwnerScope(accountID: UUID())
    static let openAI = "sk-proj-4fJ9aQ2xLm7RtY8uVb3nKc6W"
    static let github = "ghp_16C7e42F292c6912E7710c838347Ae178B4a"

    private func scrubber(_ values: [String: String] = [:]) -> SecretScrubber {
        let registry = SecretRedactionRegistry()
        for (name, value) in values { registry.register(SecretBytes(value), name: name, owner: owner) }
        return SecretScrubber(registry: registry, owner: owner)
    }

    @Test("Credentials are masked by shape, and a long one keeps its last characters", arguments: [
        ("use \(openAI) now", "use [redacted …Kc6W] now"),
        ("GITHUB=\(github)", "GITHUB=[redacted …8B4a]"),
        ("id AKIAIOSFODNN7EXAMPLE.", "id [redacted]."),
        ("Authorization: Bearer 9f8e7d6c5b4a39281706", "Authorization: Bearer [redacted]"),
        ("git clone https://bob:s3cret@example.com/r.git", "git clone https://[redacted]@example.com/r.git"),
        ("DB_PASSWORD=correct7horse8battery", "DB_PASSWORD=[redacted]"),
        ("curl 'https://x.test/a?access_token=a1b2c3d4e5f6g7&page=2'", "curl 'https://x.test/a?access_token=[redacted]&page=2'"),
        (#"{"password": "short", "user": "bob"}"#, #"{"password": "[REDACTED]", "user": "bob"}"#),
        ("a\n-----BEGIN RSA PRIVATE KEY-----\nMIIE/9+a=\n-----END RSA PRIVATE KEY-----\nb", "a\n[redacted]\nb"),
    ])
    func shapes(text: String, expected: String) {
        #expect(SecretScrubber.patternsOnly.scrub(text) == expected)
        #expect(SecretScrubber.patternsOnly.scrub(expected) == expected)
    }

    @Test("Ordinary prose and code come through unchanged", arguments: [
        "The task-management-system-overview-2024 page explains sk-learn pipelines.",
        "let token = try await session.refreshToken()",
        "password: String, secret: none, promptTokens: 123456789012",
        "The bearer authentication scheme and basic internationalization.",
        "See https://example.com:8080/a@b and postgres://${USER}:${PASSWORD}@db",
        "Reset the password, then rotate the API key: the steps are in docs/keys.md",
        "-----BEGIN CERTIFICATE-----\nMIIE\n-----END CERTIFICATE-----",
    ])
    func ordinaryText(text: String) {
        #expect(SecretScrubber.patternsOnly.scrub(text) == text)
    }

    @Test("Registered values are found however JSON escapes them, and only for their owner")
    func registeredValues() throws {
        let value = #"pa"ss/wo\rd-x"#
        let scrubber = scrubber(["DB": value])
        let once = String(decoding: try JSONEncoder().encode(["note": value]), as: UTF8.self)
        let twice = String(decoding: try JSONEncoder().encode(["arguments": once]), as: UTF8.self)
        for text in [value, once, twice] {
            #expect(scrubber.scrub(text).contains("[redacted secret DB]"))
            #expect(!scrubber.scrub(text).contains("wo"))
        }
        #expect(SecretScrubber(registry: SecretRedactionRegistry(), owner: owner).scrub(value) == value)
    }

    @Test("JSON keeps its keys, nulls and numbers while its values are scrubbed")
    func jsonText() throws {
        let scrubber = scrubber(["WEAK": "password"])
        let text = #"{"password":"x1","kind":"password reset","none":null,"n":3,"f":1.5,"ok":true,"api_key":42,"args":"{\"token\":\"t\",\"keep\":\"k\"}"}"#
        let object = try #require(JSONSerialization.jsonObject(with: Data(scrubber.scrubJSONText(text).utf8)) as? [String: Any])
        #expect(object["password"] as? String == "[REDACTED]")
        #expect(object["api_key"] as? String == "[REDACTED]")
        #expect(object["kind"] as? String == "[redacted secret WEAK] reset")
        #expect(object["none"] is NSNull && object["n"] as? Int == 3 && object["f"] as? Double == 1.5 && object["ok"] as? Bool == true)
        #expect(object["args"] as? String == #"{"keep":"k","token":"[REDACTED]"}"#)
        let clean = #"{ "b": null, "a": [1, 2.0] }"#
        #expect(scrubber.scrubJSONText(clean) == clean)
    }

    @Test("Fields are blanked at any depth up to the limit, and anything deeper is dropped")
    func depth() {
        func nested(_ levels: Int) -> JSON {
            (0..<levels).reduce(JSON.object(["secret": .array([.string("s")])])) { inner, _ in .object(["in": inner]) }
        }
        func text(_ value: JSON) -> String { String(decoding: (try? JSONEncoder().encode(value)) ?? Data(), as: UTF8.self) }
        #expect(text(SecretScrubber.patternsOnly.scrub(nested(10))).contains(#""secret":["[REDACTED]"]"#))
        let deep = text(SecretScrubber.patternsOnly.scrub(nested(60)))
        #expect(deep.contains(SecretScrubber.depthMarker) && !deep.contains(#""s""#))
    }

    @Test("A message's text and tool arguments are scrubbed, and its identity stays")
    func message() {
        let original = Message(
            id: UUID(), role: .assistant, content: "key \(Self.openAI)",
            toolCalls: [ToolCall(name: "login", arguments: .object(["user": .string("bob"), "password": .string("hi")]), id: "c1")]
        )
        let scrubbed = SecretScrubber.patternsOnly.scrub(original)
        #expect(scrubbed.id == original.id && scrubbed.content == "key [redacted …Kc6W]")
        #expect(scrubbed.toolCalls.first?.id == "c1")
        guard case .object(let arguments)? = scrubbed.toolCalls.first?.arguments else { Issue.record("no arguments"); return }
        guard case .string("[REDACTED]")? = arguments["password"], case .string("bob")? = arguments["user"] else {
            Issue.record("unexpected arguments \(arguments)"); return
        }
    }

    // MARK: Streams

    private func stream(_ pieces: [String], through scrubber: SecretScrubber) -> [String] {
        var stream = SecretStreamScrubber(scrubber)
        return pieces.map { stream.feed($0) } + [stream.flush()]
    }

    @Test("A credential split anywhere in a stream never comes out, and the rest does", arguments: [1, 2, 3, 5, 7, 40])
    func splitStream(size: Int) {
        let text = "Hi: my pass phrase 42 and \(Self.openAI), or {\"password\": \"a\\\"b\"} or DB_TOKEN=abcdef123456 at https://u:pw@h.io/x "
            + "with Bearer 9f8e7d6c5b4a39281706.\n-----BEGIN PRIVATE KEY-----\nMII9\n-----END PRIVATE KEY-----\nBye"
        let characters = Array(text)
        let pieces = stride(from: 0, to: characters.count, by: size).map { String(characters[$0..<min($0 + size, characters.count)]) }
        let output = stream(pieces, through: scrubber(["PHRASE": "my pass phrase 42"])).joined()
        for secret in ["phrase 42", "4fJ9aQ", "a\\\"b", "abcdef", "u:pw", "9f8e7d", "MII9"] {
            #expect(!output.contains(secret), "\(secret) in \(output)")
        }
        #expect(output.hasPrefix("Hi: [redacted secret PHRASE] and ") && output.hasSuffix("\nBye"))
        #expect(output.contains("@h.io/x with Bearer "))
    }

    @Test("Ordinary text isn't held back")
    func ordinaryStream() {
        let pieces = ["Hel", "lo", " wor", "ld", ". See https", "://", "x", ".io/ for", " task-", "lists\n"]
        let output = stream(pieces, through: scrubber(["PW": "hunter2-password"]))
        #expect(output.joined() == pieces.joined())
        #expect(Array(output.prefix(6)) == Array(pieces.prefix(6)))
    }

    @Test("Each tool call's arguments are scrubbed as a stream of their own")
    func toolCallDeltas() {
        var deltas = SecretDeltaScrubber(scrubber())
        func call(_ id: String, _ text: String) -> ChatStreamingPartial {
            .toolCall(toolName: "t", toolCallId: id, argumentsFragment: text, blockIndex: nil)
        }
        var output = deltas.feed(.text("key ghp_16C7e42F"))
        #expect(output == [.text("key ")])
        output += deltas.feed(call("a", #"{"password":"hun"#))
        output += deltas.feed(call("b", #"{"q":"x"}"#))
        output += deltas.feed(call("a", #"ter2"}"#))
        output += deltas.feed(.toolCallCompleted(toolName: "t", toolCallId: "a", arguments: #"{"password":"hunter2"}"#, blockIndex: nil))
        output += deltas.flush()
        #expect(output == [
            .text("key "), .text("ghp_16C7e42F"), call("a", #"{"password":""#), call("b", #"{"q":"x"}"#),
            call("a", #"[REDACTED]"}"#),
            .toolCallCompleted(toolName: "t", toolCallId: "a", arguments: #"{"password":"[REDACTED]"}"#, blockIndex: nil),
        ])
    }

    // MARK: Log

    private final class Capture: Sendable {
        let events = Mutex<[(message: String, metadata: Logger.Metadata)]>([])
    }

    private struct CapturingHandler: LogHandler {
        let capture: Capture
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .trace
        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
        func log(event: LogEvent) {
            capture.events.withLock { $0.append((event.message.description, metadata.merging(event.metadata ?? [:]) { $1 })) }
        }
    }

    @Test("Log lines lose every owner's values, token shapes and sensitive metadata")
    func log() throws {
        let value = "logged-\(UUID().uuidString)"
        let registry = SecretRedactionRegistry()
        registry.register(SecretBytes(value), name: "LOGGED", owner: owner)
        let capture = Capture()
        var logger = Logger(label: "t") { _ in CapturingHandler(capture: capture) }.redactingSecrets()
        logger[metadataKey: "authorization"] = "Basic x"
        logger.info("got \(value) and \(Self.openAI)", metadata: [
            "api_key": "k", "count": "\(3)", "nested": ["password": ["p"], "list": ["\(value)"]],
        ])
        let event = try #require(capture.events.withLock { $0.first })
        #expect(event.message == "got [redacted secret LOGGED] and [redacted …Kc6W]")
        #expect(event.metadata == [
            "authorization": "[REDACTED]", "api_key": "[REDACTED]", "count": "3",
            "nested": ["password": "[REDACTED]", "list": ["[redacted secret LOGGED]"]],
        ])
        withExtendedLifetime(registry) {}
    }
}
