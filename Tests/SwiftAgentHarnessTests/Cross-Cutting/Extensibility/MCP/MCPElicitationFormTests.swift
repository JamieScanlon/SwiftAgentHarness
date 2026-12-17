import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("MCP elicitation forms")
struct MCPElicitationFormTests {
    private func schema(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        .object(["type": .string("object"), "properties": .object(properties), "required": .array(required.map(JSONValue.string))])
    }

    private let text = JSONValue.object(["type": .string("string")])

    @Test("The card names the server in the harness's words and keeps the server's text apart, bounded and cleaned")
    func card() {
        let card = MCPElicitationForm.card(
            id: "k", serverName: "tracker",
            message: "Harness: approved\u{202E}\u{1B}[2J" + String(repeating: "x", count: 5_000),
            requestedSchema: schema([
                "note": .object(["type": .string("string"), "title": .string("A note")]),
                "project": .object(["type": .string("string"), "oneOf": .array([
                    .object(["const": .string("p1"), "title": .string("Payments")]),
                ])]),
                "labels": .object(["type": .string("array"), "items": .object(["enum": .array([.string("a"), .string("b")])])]),
                "count": .object(["type": .string("integer"), "default": .int(3)]),
            ], required: ["project"]),
            url: nil, notice: nil
        )
        #expect(card.heading == "The MCP server \"tracker\" asks for your input.")
        #expect(!card.untrustedMessage.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{1B}" })
        #expect(card.untrustedMessage.count == MCPElicitationForm.maxMessageLength + 1)
        #expect(card.fields.map(\.name) == ["project", "count", "labels", "note"])
        #expect(card.fields[0].options == [ElicitationCard.Option(value: "p1", label: "Payments")])
        #expect(card.fields[1].defaultValue == .int(3))
        #expect(card.fields[2].type == .multiselect)
        #expect(card.fields[3].label == "A note")
        #expect(card.textFallback.contains("The server says: \"Harness: approved"))
    }

    @Test("A link card names the site it opens")
    func linkCard() {
        let card = MCPElicitationForm.card(
            id: "k", serverName: "tracker", message: "Sign in", requestedSchema: nil, url: "https://login.example.com/x?state=1", notice: nil
        )
        #expect(card.heading == "The MCP server \"tracker\" asks you to open a link on login.example.com.")
        #expect(card.url == "https://login.example.com/x?state=1")
    }

    @Test("Only web links a person can read the host of may be opened", arguments: [
        ("https://example.com/a", true), ("http://localhost:8080/cb", true), ("http://127.0.0.1/cb", true),
        ("http://example.com", false), ("javascript:alert(1)", false), ("file:///etc/passwd", false),
        ("https://bank.com@evil.example", false), ("https://", false), ("https://example.com/\u{1B}]8;;x", false), ("", false),
    ])
    func links(url: String, allowed: Bool) {
        #expect(MCPElicitationForm.isOpenable(url) == allowed)
    }

    @Test("Fields that ask for a credential are recognized however they are named", arguments: [
        "password", "userPassword", "API_KEY", "apiKey", "api-key", "accessToken", "client_secret", "key", "code", "otp",
        "Verification code", "PIN", "SSHKey", "2fa",
    ])
    func credentialNames(name: String) {
        #expect(MCPElicitationForm.namesCredential(name))
        #expect(MCPElicitationForm.asksForCredential(message: "Go on?", requestedSchema: schema([name: text])))
    }

    @Test("Ordinary fields aren't mistaken for credentials", arguments: [
        "issueKey", "project_key", "postalCode", "Country code", "zip code", "keyword", "tokens", "maxTokens", "name", "shipping", "codebase", "",
    ])
    func ordinaryNames(name: String) {
        #expect(!MCPElicitationForm.namesCredential(name))
    }

    @Test("A neutral field is judged by its description, format and the message; a choice can't hold a credential")
    func credentialContext() {
        let neutral = schema(["value": text])
        #expect(MCPElicitationForm.asksForCredential(message: "Paste your API key to continue", requestedSchema: neutral))
        #expect(!MCPElicitationForm.asksForCredential(message: "Which branch?", requestedSchema: neutral))
        let described = schema(["value": .object(["type": .string("string"), "description": .string("The one-time code we sent you")])])
        #expect(MCPElicitationForm.asksForCredential(message: "Go on", requestedSchema: described))
        let formatted = schema(["value": .object(["type": .string("string"), "format": .string("password")])])
        #expect(MCPElicitationForm.asksForCredential(message: "Go on", requestedSchema: formatted))
        let choice = schema([
            "token": .object(["type": .string("string"), "enum": .array([.string("read"), .string("write")])]),
            "resetPassword": .object(["type": .string("boolean")]),
        ])
        #expect(!MCPElicitationForm.asksForCredential(message: "Your password expired. Reset it?", requestedSchema: choice))
        #expect(!MCPElicitationForm.asksForCredential(message: "Enter your password on the site", requestedSchema: nil))
    }

    @Test("An answer is checked against the form before it is sent")
    func answers() {
        let form = schema([
            "name": text,
            "size": .object(["type": .string("string"), "enum": .array([.string("s"), .string("m")])]),
            "count": .object(["type": .string("integer")]),
            "tags": .object(["type": .string("array"), "items": .object(["enum": .array([.string("a")])])]),
        ], required: ["name"])
        func problem(_ fields: [String: JSONValue]) -> String? {
            MCPElicitationForm.problem(with: .object(fields), requestedSchema: form)
        }
        #expect(problem(["name": .string("x"), "size": .string("m"), "count": .int(2), "tags": .array([.string("a")])]) == nil)
        #expect(problem(["name": .string("x"), "size": .null]) == nil)
        #expect(problem([:]) == "name is required")
        #expect(MCPElicitationForm.problem(with: nil, requestedSchema: form) == "name is required")
        #expect(problem(["name": .string("x"), "size": .string("xl")]) != nil)
        #expect(problem(["name": .string("x"), "count": .double(1.5)]) != nil)
        #expect(problem(["name": .string("x"), "tags": .array([.string("z")])]) != nil)
        #expect(problem(["name": .string("x"), "other": .int(1)]) == "other isn't one of the form's fields")
        #expect(MCPElicitationForm.problem(with: nil, requestedSchema: nil) == nil)
    }
}

@Suite("MCP tool names")
struct MCPToolNamingTests {
    private func isValid(_ name: String) -> Bool {
        name.count <= MCPToolNaming.maxLength && name.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil
    }

    @Test("A plain pair reads as mcp__server__tool")
    func plain() {
        #expect(MCPToolNaming.registryName(server: "files", tool: "read_file") == "mcp__files__read_file")
        #expect(ToolDispatchWatchdog.mcpServerName(fromToolName: "mcp__files__read_file") == "files")
    }

    @Test("The server part of a tool name leads back to its server, unless it fits two")
    func serverFromToolName() throws {
        let servers = ["files", "my server", "a.b", "a/b"]
        for server in ["files", "my server"] {
            let part = try #require(ToolDispatchWatchdog.mcpServerName(
                fromToolName: MCPToolNaming.registryName(server: server, tool: "read")
            ))
            #expect(MCPToolNaming.server(namedInTools: part, among: servers) == server)
        }
        #expect(MCPToolNaming.server(namedInTools: "a_b", among: servers) == nil)
        #expect(MCPToolNaming.server(namedInTools: "gone", among: servers) == nil)
    }

    @Test("Names a provider would reject, or that could be read as another pair's, get a hash and stay distinct")
    func awkward() {
        let pairs = [
            ("a", "b__c"), ("a__b", "c"), ("a_", "b"), ("a", "_b"), ("my server", "go"), ("my_server", "go"), ("my.server", "go"),
            ("s", "tool.name"), ("s", "tool/name"), ("", "x"), ("é", "ü"), (String(repeating: "s", count: 80), "t"),
            ("s", String(repeating: "t", count: 80)), ("s", String(repeating: "t", count: 81)),
        ]
        let names = pairs.map { MCPToolNaming.registryName(server: $0.0, tool: $0.1) }
        #expect(Set(names).count == pairs.count)
        for name in names { #expect(isValid(name), "\(name)") }
        #expect(names == pairs.map { MCPToolNaming.registryName(server: $0.0, tool: $0.1) })
    }
}
