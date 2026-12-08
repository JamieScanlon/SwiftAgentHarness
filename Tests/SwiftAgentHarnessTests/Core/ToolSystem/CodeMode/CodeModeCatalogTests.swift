import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Code mode — TypeScript declarations and discovery")
struct CodeModeCatalogTests {
    static func entry(
        _ name: String,
        description: String = "",
        source: ToolRegistrationSource = .local,
        schema: JSON = .object(["type": .string("object"), "properties": .object([:])]),
        outputSchema: JSON? = nil,
        tags: [ToolPolicyTag] = [ToolCallers.tag([.model, .tools])]
    ) -> ToolRegistryEntry {
        var tags = tags
        if let outputSchema { tags.append(ToolResultChannels.outputSchemaTag(outputSchema)) }
        return ToolRegistryEntry(descriptor: RegisteredToolDescriptor(
            definition: ToolDefinition(name: name, description: description, parameters: [], type: source == .mcp ? .mcpTool : .function),
            source: source,
            effectClass: .readOnly,
            parallelHint: .parallelizable,
            policyTags: tags,
            normalizedSchema: ToolSchemaNormalizer().normalize(rawSchema: schema, source: source)
        ))
    }

    static let readFile = entry(
        "read_file",
        description: "Read a file. Returns its text.",
        schema: .object([
            "type": .string("object"),
            "required": .array([.string("path")]),
            "properties": .object([
                "path": .object(["type": .string("string"), "description": .string("Workspace-relative path")]),
                "limit": .object(["type": .string("integer"), "minimum": .integer(1)]),
            ]),
        ])
    )

    static let listIssues = entry(
        "mcp__github__list_issues",
        description: "List issues in a repository.",
        source: .mcp,
        schema: .object([
            "type": .string("object"),
            "properties": .object(["state": .object(["enum": .array([.string("open"), .string("closed")])])]),
        ]),
        outputSchema: .object([
            "type": .string("object"),
            "required": .array([.string("issues")]),
            "properties": .object([
                "issues": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "number": .object(["type": .string("integer")]),
                            "title": .object(["type": .string("string")]),
                            "labels": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                        ]),
                    ]),
                ]),
            ]),
        ])
    )

    @Test("Signatures render arguments, results and a one-line summary")
    func signatures() throws {
        let catalog = CodeModeCatalog(entries: [Self.readFile, Self.listIssues])
        let read = try #require(catalog.tool(named: "read_file"))
        #expect(read.signature == "tools.read_file(args: { limit?: number; path: string }): Promise<string>; // Read a file.")
        let issues = try #require(catalog.tool(named: "mcp__github__list_issues"))
        #expect(issues.signature == "tools.mcp__github__list_issues(args: { state?: \"open\" | \"closed\" }): Promise<McpGithubListIssuesResult>; // List issues in a repository.")
        #expect(issues.resultTypeLine == "type McpGithubListIssuesResult = { issues: { labels?: string[]; number?: number; title?: string }[] };",
                "a long result type is hoisted, never elided")
        #expect(issues.namespace == "github")
    }

    @Test("Only tools programs may call are listed")
    func callableOnly() {
        let modelOnly = Self.entry("ask_user", tags: [ToolCallers.tag([.model])])
        let catalog = CodeModeCatalog(entries: [Self.readFile, modelOnly])
        #expect(catalog.tools.map(\.name) == ["read_file"])
    }

    @Test("The section is sorted, puts primary tools first and leaves deferred tools out")
    func section() {
        let primary = Self.entry("write_file", tags: [ToolCallers.tag([.model, .tools]), CodeModeCatalog.primaryTag])
        let catalog = CodeModeCatalog(entries: [Self.readFile, primary, Self.listIssues], deferredNames: ["mcp__github__list_issues"])
        let section = catalog.section()
        #expect(section == """
        // core
        tools.write_file(args: {}): Promise<string>;
        tools.read_file(args: { limit?: number; path: string }): Promise<string>; // Read a file.
        """)
        #expect(catalog.section() == section, "byte-stable")
    }

    @Test("A cut section names what it cut and how to see it")
    func cutSection() {
        let many = (0..<30).map { Self.entry(String(format: "tool_%02d", $0), description: "Does thing \($0) in some detail.") }
        let other = (0..<5).map { Self.entry("mcp__zed__t\($0)", source: .mcp) }
        let catalog = CodeModeCatalog(entries: many + other)
        let section = catalog.section(budget: 1_000)
        #expect(section.count <= 1_000)
        let lines = section.split(separator: "\n").map(String.init)
        #expect(lines.contains { $0.hasPrefix("// +") && $0.contains("tool_29") && $0.hasSuffix("(listTools(\"core\"))") })
        #expect(lines.last?.contains("zed") == true, "a namespace cut entirely is still named")
        let tiny = catalog.section(budget: 300)
        #expect(tiny.contains("+"))
    }

    @Test("Discovery lists namespaces, searches with signatures and describes fields")
    func discovery() throws {
        let catalog = CodeModeCatalog(entries: [Self.readFile, Self.listIssues], deferredNames: ["mcp__github__list_issues"])
        guard case .array(let namespaces) = catalog.list(namespace: nil) else {
            Issue.record("expected namespaces")
            return
        }
        #expect(namespaces.count == 2)
        guard case .object(let github) = catalog.list(namespace: "github"), case .array(let declarations)? = github["declarations"] else {
            Issue.record("expected declarations")
            return
        }
        #expect(declarations.count == 2, "deferred tools are listed for programs, with their hoisted result type")

        guard case .object(let found) = catalog.search(queries: ["issues"], namespace: nil, limit: 5),
              case .array(let matches)? = found["matches"], case .object(let first)? = matches.first,
              case .string(let signature)? = first["signature"]
        else {
            Issue.record("expected a match")
            return
        }
        #expect(signature.hasPrefix("tools.mcp__github__list_issues("))

        guard case .success(.array(let described)) = catalog.describe(names: ["read_file"]), case .string(let text)? = described.first else {
            Issue.record("expected a declaration")
            return
        }
        #expect(text.contains("/** Workspace-relative path */"))
        #expect(text.contains("/** min 1 */"))
        guard case .failure(let error) = catalog.describe(names: ["read_fil"]) else {
            Issue.record("expected an unknown-tool error")
            return
        }
        #expect(error.message.contains("Closest matches:\ntools.read_file("))
    }

    @Test("Names that aren't identifiers use bracket access")
    func bracketAccess() {
        let dashed = Self.entry("fetch-url")
        #expect(CodeModeCatalog(entries: [dashed]).tools.first?.signature.hasPrefix("tools[\"fetch-url\"](") == true)
        #expect(TypeScriptRenderer.resultTypeName("2fa_check") == "T2faCheckResult")
    }

    @Test("The declarations hash changes when a signature does")
    func declarationsHash() {
        let before = CodeModeCatalog(entries: [Self.readFile]).declarationsHash
        let after = CodeModeCatalog(entries: [Self.entry("read_file", description: "Read a file differently.")]).declarationsHash
        #expect(before != after)
        #expect(before == CodeModeCatalog(entries: [Self.readFile]).declarationsHash)
    }
}
