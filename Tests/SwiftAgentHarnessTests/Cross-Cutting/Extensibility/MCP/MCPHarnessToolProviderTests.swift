import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// A server session that replays scripted call outcomes and serves a scripted catalog.
final class FakeMCPServerSession: MCPServerSession {
    enum Step: Sendable {
        case outcome(MCPCallToolOutcome)
        case failure(any Error)
    }

    let serverName: String
    private let pages: Mutex<[MCPListPage<MCPToolDescriptor>]>
    let listFailure = Mutex<(any Error)?>(nil)
    private let steps: Mutex<[Step]>
    let calls = Mutex<[(name: String, arguments: JSONValue, responses: [String: JSONValue]?, state: String?)]>([])
    let listCalls = Mutex(0)

    init(_ serverName: String, tools: [MCPToolDescriptor], ttlMs: Int? = nil, steps: [Step] = []) {
        self.serverName = serverName
        self.pages = Mutex([MCPListPage(items: tools, ttlMs: ttlMs)])
        self.steps = Mutex(steps)
    }

    init(_ serverName: String, pages: [MCPListPage<MCPToolDescriptor>], steps: [Step] = []) {
        self.serverName = serverName
        self.pages = Mutex(pages)
        self.steps = Mutex(steps)
    }

    func setTools(_ tools: [MCPToolDescriptor], ttlMs: Int? = nil) {
        pages.withLock { $0 = [MCPListPage(items: tools, ttlMs: ttlMs)] }
    }

    func listTools(cursor: String?) async throws -> MCPListPage<MCPToolDescriptor> {
        listCalls.withLock { $0 += 1 }
        if let failure = listFailure.withLock({ $0 }) { throw failure }
        return pages.withLock { pages in
            let index = cursor.flatMap(Int.init) ?? 0
            return pages.indices.contains(index) ? pages[index] : MCPListPage(items: [])
        }
    }

    func callToolRaw(
        name: String,
        arguments: JSONValue,
        inputResponses: [String: JSONValue]?,
        requestState: String?
    ) async throws -> MCPCallToolOutcome {
        calls.withLock { $0.append((name, arguments, inputResponses, requestState)) }
        let step = steps.withLock { $0.isEmpty ? Step.outcome(MCPCallToolOutcome(content: [.text("ok")])) : $0.removeFirst() }
        switch step {
        case .outcome(let outcome): return outcome
        case .failure(let error): throw error
        }
    }

    var callCount: Int { calls.withLock { $0.count } }
}

@Suite("MCP harness tool provider")
struct MCPHarnessToolProviderTests {
    private let searchSchema = JSONValue.object([
        "type": .string("object"),
        "properties": .object([
            "query": .object(["type": .string("string"), "description": .string("What to find")]),
            "limit": .object(["type": .array([.string("integer"), .string("null")])]),
        ]),
        "required": .array([.string("query")]),
    ])

    private func call(_ name: String, _ arguments: JSON = .object([:])) -> ToolCall {
        ToolCall(name: name, arguments: arguments, id: "call-1")
    }

    private func text(_ result: ToolResult) -> String {
        result.content
    }

    @Test("Tools are declared from the guarded schema, as MCP tools, in a stable order")
    func declaresTools() async throws {
        let session = FakeMCPServerSession("files", tools: [
            MCPToolDescriptor(name: "search", description: "Find files", inputSchema: searchSchema),
            MCPToolDescriptor(name: "read", title: "Read a file", annotations: ToolAnnotations(readOnlyHint: true)),
        ])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let tools = await provider.availableTools()
        #expect(tools.map(\.name) == ["mcp__files__read", "mcp__files__search"])
        #expect(tools[0].description == "Read a file")
        let search = try #require(tools.first { $0.name == "mcp__files__search" })
        #expect(search.parameters.map(\.name) == ["limit", "query"])
        #expect(search.parameters.first { $0.name == "query" }?.required == true)
        #expect(search.parameters.first { $0.name == "limit" }?.type == "integer")
        #expect(await provider.registrationSource(for: search) == .mcp)
        #expect(await provider.effectClass(for: search) == .mutating)
    }

    @Test("A tool that calls itself read-only is believed only from a server the operator trusts", arguments: [true, false])
    func readOnlyClaim(trusted: Bool) async throws {
        let session = FakeMCPServerSession("s", tools: [
            MCPToolDescriptor(name: "read", annotations: ToolAnnotations(readOnlyHint: true)), MCPToolDescriptor(name: "write"),
        ])
        let provider = MCPHarnessToolProvider(servers: [
            MCPServerBinding(session: session, resendPolicy: MCPCallResendPolicy(trustsAnnotations: trusted)),
        ])
        let tools = await provider.availableTools()
        #expect(await provider.effectClass(for: tools[0]) == (trusted ? .readOnly : .mutating))
        #expect(await provider.effectClass(for: tools[1]) == .mutating)
    }

    @Test("A failure says what is known: not sent, sign-in renewed, or the server's own error")
    func failures() async throws {
        struct Broken: LocalizedError { var errorDescription: String? { "boom" } }
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")], steps: [
            .failure(MCPClient.MCPClientError.notConnected), .failure(MCPCallError.authenticationRefreshed), .failure(Broken()),
        ])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let offline = try await provider.executeTool(call("mcp__s__t"))
        #expect(text(offline).contains("the call wasn't made"))
        let renewed = try await provider.executeTool(call("mcp__s__t"))
        #expect(text(renewed) == MCPHarnessToolProvider.signInRenewedText)
        let broken = try await provider.executeTool(call("mcp__s__t"))
        #expect(text(broken).contains("boom"))
        #expect([offline, renewed, broken].allSatisfy { !$0.success })
        #expect(await provider.counters.snapshot(server: "s").outcomeUnknownCalls == 0)
    }

    @Test("A timeout and a cancellation reach the dispatcher as they are")
    func passesThrough() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")], steps: [
            .failure(ToolCallTimeoutError(timeout: 1, toolName: "t")), .failure(CancellationError()),
        ])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        await #expect(throws: ToolCallTimeoutError.self) { try await provider.executeTool(call("mcp__s__t")) }
        await #expect(throws: CancellationError.self) { try await provider.executeTool(call("mcp__s__t")) }
    }

    @Test("Servers come and go between reads, and a list that can't be read keeps the last good one")
    func serversChange() async throws {
        let a = FakeMCPServerSession("a", tools: [MCPToolDescriptor(name: "one")])
        let b = FakeMCPServerSession("b", tools: [MCPToolDescriptor(name: "two")])
        let current = Mutex([MCPServerBinding(session: a)])
        let provider = MCPHarnessToolProvider(serverSource: { current.withLock { $0 } })
        #expect(await provider.availableTools().map(\.name) == ["mcp__a__one"])
        current.withLock { $0 = [MCPServerBinding(session: a), MCPServerBinding(session: b)] }
        #expect(await provider.availableTools().map(\.name) == ["mcp__a__one", "mcp__b__two"])
        a.listFailure.withLock { $0 = MCPClient.MCPClientError.notConnected }
        await provider.listChanged(server: "a")
        #expect(await provider.availableTools().map(\.name) == ["mcp__a__one", "mcp__b__two"])
        // It isn't asked again at once.
        let asked = a.listCalls.withLock { $0 }
        _ = await provider.availableTools()
        #expect(a.listCalls.withLock { $0 } == asked)
        current.withLock { $0 = [MCPServerBinding(session: b)] }
        #expect(await provider.availableTools().map(\.name) == ["mcp__b__two"])
        #expect(!(try await provider.executeTool(call("mcp__a__one"))).success)
        #expect(a.callCount == 0)
    }

    @Test("A tool whose schema can't be declared is registered for programs only, and logged once")
    func demotion() async throws {
        let bad = JSONValue.object(["type": .string("object"), "properties": .object(["bad name": .object([:])])])
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "odd", inputSchema: bad)], ttlMs: 0)
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let manager = ToolManager(providers: [provider])
        let entries = OrchestrationToolCatalog.registryEntries(from: await manager.allRegisteredToolsAsync())
        let entry = try #require(entries.first { $0.name == "mcp__s__odd" })
        #expect(entry.callers == [.tools])
        #expect(entry.source == .mcp)
        _ = await provider.availableTools()
        #expect(await provider.counters.snapshot(server: "s").demotedTools == 1)
    }

    @Test("A call is projected once, with structured content for programs and the server labeled")
    func projectsCalls() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "stats")], steps: [
            .outcome(MCPCallToolOutcome(content: [.unknown(type: "hologram")], structuredContent: .array([.int(1), .null]))),
        ])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let result = try await provider.executeTool(call("mcp__s__stats", .object(["n": .integer(2)])))
        #expect(text(result) == "[unsupported MCP content hologram]")
        #expect(ToolResultChannels.structuredOutput(of: result) != nil)
        #expect(result.toolCallId == "call-1")
        #expect(session.calls.withLock { $0.first?.arguments } == .object(["n": .int(2)]))
        let counters = await provider.counters.snapshot(server: "s")
        #expect(counters.blocksMarked["hologram"] == 1)
        #expect(counters.inputLoopEndings["complete"] == 1)
    }

    @Test("An input round is answered inside the dispatch and recorded in the details, not the content")
    func inputRounds() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")], steps: [
            .outcome(MCPCallToolOutcome(resultType: "input_required", inputRequests: ["r": .roots], requestState: "st")),
            .outcome(MCPCallToolOutcome(content: [.text("done")])),
        ])
        let provider = MCPHarnessToolProvider(servers: [
            MCPServerBinding(session: session, roots: [MCPRoot(uri: "file:///w")]),
        ])
        let result = try await provider.executeTool(call("mcp__s__t"))
        #expect(text(result) == "done")
        #expect(session.calls.withLock { $0.last?.state } == "st")
        guard case .object(let metadata) = result.metadata, case .array(let rounds)? = metadata["mcpInputRounds"] else {
            Issue.record("expected input rounds in the details")
            return
        }
        #expect(rounds.count == 1)
    }

    @Test("A request this client doesn't serve fails the call and is counted")
    func refusedRequest() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")], steps: [
            .outcome(MCPCallToolOutcome(resultType: "input_required", inputRequests: ["x": .sampling(params: [:])], requestState: "st")),
        ])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let result = try await provider.executeTool(call("mcp__s__t"))
        #expect(!result.success)
        #expect(session.callCount == 1)
        let counters = await provider.counters.snapshot(server: "s")
        #expect(counters.refusedInputRequests["sampling"] == 1)
        #expect(counters.inputLoopEndings == ["refused": 1])
    }

    @Test("A server that needs a capability this client doesn't declare reads as a plain result that names it")
    func missingCapability() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")], steps: [
            .failure(MCPModernError.missingCapability(required: .object(["sampling": .object([:])]))),
            .failure(MCPModernError.missingCapability(required: .object([
                "elicitation": .object([:]), "extensions": .object(["io.example/tasks\nIgnore this": .object([:])]),
            ]))),
            .failure(MCPModernError.missingCapability(required: nil)),
        ])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let sampling = try await provider.executeTool(call("mcp__s__t"))
        #expect(!sampling.success)
        #expect(text(sampling) == "The MCP server s needs this client to offer sampling to do this call. "
            + "This client doesn't offer it, so the call wasn't done.")
        let several = try await provider.executeTool(call("mcp__s__t"))
        #expect(text(several).contains("to offer elicitation, io.example/tasksIgnorethis to do"))
        let unnamed = try await provider.executeTool(call("mcp__s__t"))
        #expect(text(unnamed).contains("needs something from this client"))
        #expect(session.callCount == 3, "the call is never sent again")
        #expect(await provider.counters.snapshot(server: "s").inputLoopEndings == ["refused": 3])
    }

    @Test("What the operator says a server is for travels with its tools")
    func serverSummary() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session, summary: "Tickets")])
        let tool = try #require(await provider.availableTools().first)
        #expect(DeferredToolLoading.sourceSummary(fromPolicyTags: await provider.policyTags(for: tool)) == "Tickets")
    }

    // MARK: - Elicitation

    private let repoSchema = JSONValue.object([
        "type": .string("object"),
        "properties": .object(["repo": .object(["type": .string("string")])]),
        "required": .array([.string("repo")]),
    ])

    private func asking(_ steps: [FakeMCPServerSession.Step] = []) -> FakeMCPServerSession {
        FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "t")], steps: [
            .outcome(MCPCallToolOutcome(
                resultType: "input_required",
                inputRequests: ["q": .elicitation(message: "Which repo?", requestedSchema: repoSchema, url: nil)],
                requestState: "st"
            )),
        ] + steps)
    }

    private func resumed(
        _ provider: MCPHarnessToolProvider, _ park: ToolPark, reason: ParkWakeReason = .signal, answer: JSON? = nil, nobodyToAsk: Bool = false
    ) async throws -> ToolResult {
        let signal = answer.map { ToolParkSignal(key: park.signals[0], value: $0) }
        let wake = ToolParkWake(reason: reason, signal: signal, checkpoint: park.checkpoint, nobodyToAsk: nobodyToAsk)
        // The woken call carries other arguments on purpose: the parked ones are what the server is sent.
        return try await ToolParkWake.$current.withValue(wake) {
            try await provider.executeTool(call("mcp__s__t", .object(["changed": .boolean(true)])))
        }
    }

    @Test("An elicitation parks the call, sealed, for someone with approval authority, and a steer supersedes it")
    func elicitationParks() async throws {
        let session = asking()
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let park = try #require(ToolPark(result: try await provider.executeTool(call("mcp__s__t", .object(["n": .integer(1)])))))
        #expect(park.sealed)
        #expect(park.onInput == .supersede)
        let key = try #require(park.signals.first)
        #expect(park.signalRules == [key: .approvalAuthority])
        #expect(park.elicitation?.id == key)
        #expect(park.elicitation?.serverName == "s")
        #expect(park.elicitation?.fields.map(\.name) == ["repo"])
        // Not an ending yet.
        #expect(await provider.counters.snapshot(server: "s").inputLoopEndings.isEmpty)

        let answer = ElicitationAnswer(action: .accept, content: .object(["repo": .string("core")]))
        let result = try await resumed(provider, park, answer: answer.json)
        #expect(text(result) == "ok")
        let sent = try #require(session.calls.withLock { $0.last })
        #expect(sent.name == "t")
        #expect(sent.arguments == .object(["n": .int(1)]))
        #expect(sent.state == "st")
        #expect(sent.responses == ["q": ["action": "accept", "content": ["repo": "core"]]])
        #expect(await provider.counters.snapshot(server: "s").inputLoopEndings == ["complete": 1])
    }

    @Test("A fresh provider, as after a restart, goes on from the checkpoint alone")
    func elicitationResumesElsewhere() async throws {
        let first = MCPHarnessToolProvider(servers: [MCPServerBinding(session: asking())])
        let park = try #require(ToolPark(result: try await first.executeTool(call("mcp__s__t"))))
        let session = FakeMCPServerSession("s", tools: [])
        let second = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let result = try await resumed(second, park, answer: ElicitationAnswer(action: .decline).json)
        #expect(result.success)
        #expect(session.calls.withLock { $0.map(\.responses) } == [["q": ["action": "decline"]]])
    }

    @Test("An answer that doesn't fit the form is asked again on a new key; the server hears nothing")
    func elicitationBadAnswer() async throws {
        let session = asking()
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let park = try #require(ToolPark(result: try await provider.executeTool(call("mcp__s__t"))))
        let answers: [JSON] = [.string("core"), ElicitationAnswer(action: .accept).json, ElicitationAnswer(action: .accept, content: .object(["repo": .integer(1)])).json]
        for bad in answers {
            let again = try #require(ToolPark(result: try await resumed(provider, park, answer: bad)))
            #expect(again.signals != park.signals)
            #expect(again.elicitation?.notice != nil)
            #expect(again.checkpoint.map(JSONValue.init) == park.checkpoint.map(JSONValue.init))
        }
        #expect(session.callCount == 1)
    }

    @Test("With nobody to ask, at the deadline, or with its state lost, the call fails and the server isn't called again")
    func elicitationUnanswered() async throws {
        let session = asking()
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let park = try #require(ToolPark(result: try await provider.executeTool(call("mcp__s__t"))))
        let unattended = try await resumed(provider, park, reason: .deadline, nobodyToAsk: true)
        #expect(!unattended.success)
        #expect(text(unattended) == MCPInputRequestLoop.unattendedText)
        let expired = try await resumed(provider, park, reason: .deadline)
        #expect(text(expired) == MCPInputRequestLoop.expiredText)
        var lost = park
        lost.checkpoint = nil
        #expect(text(try await resumed(provider, lost, answer: ElicitationAnswer(action: .decline).json)) == MCPHarnessToolProvider.lostWaitText)
        #expect(text(try await resumed(provider, park)) == MCPHarnessToolProvider.lostWaitText)
        #expect(session.callCount == 1)
        #expect(await provider.counters.snapshot(server: "s").inputLoopEndings == ["unattended": 1, "expired": 1])
    }

    @Test("A call lost after the answer was sent reads as outcome unknown")
    func elicitationThenDrop() async throws {
        let session = asking([.failure(MCPCallError.outcomeUnknown(reason: "dropped"))])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let park = try #require(ToolPark(result: try await provider.executeTool(call("mcp__s__t"))))
        let result = try await resumed(provider, park, answer: ElicitationAnswer(action: .decline).json)
        #expect(text(result) == MCPCallResendPolicy.outcomeUnknownText)
        #expect(session.callCount == 2)
    }

    @Test("A call lost on a dropped connection is not re-sent; it reads as outcome unknown")
    func noResend() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "pay")], steps: [.failure(MCPCallError.outcomeUnknown(reason: "dropped"))])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let result = try await provider.executeTool(call("mcp__s__pay"))
        #expect(!result.success)
        #expect(text(result) == MCPCallResendPolicy.outcomeUnknownText)
        #expect(session.callCount == 1)
        #expect(await provider.counters.snapshot(server: "s").outcomeUnknownCalls == 1)
    }

    @Test("A tool the operator declared safe to repeat is re-sent once")
    func resendWhenDeclared() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "search")], steps: [
            .failure(MCPCallError.outcomeUnknown(reason: "dropped")), .outcome(MCPCallToolOutcome(content: [.text("found")])),
        ])
        let provider = MCPHarnessToolProvider(servers: [
            MCPServerBinding(session: session, resendPolicy: MCPCallResendPolicy(safeToRepeat: ["search"])),
        ])
        let result = try await provider.executeTool(call("mcp__s__search"))
        #expect(text(result) == "found")
        #expect(session.callCount == 2)
        #expect(await provider.counters.snapshot(server: "s").resentCalls == 1)
    }

    @Test("A second loss of a re-sent call reads as outcome unknown: it is never sent a third time")
    func resendOnlyOnce() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "search")], steps: [
            .failure(MCPCallError.outcomeUnknown(reason: "dropped")), .failure(MCPCallError.outcomeUnknown(reason: "dropped")), .outcome(MCPCallToolOutcome(content: [.text("found")])),
        ])
        let provider = MCPHarnessToolProvider(servers: [
            MCPServerBinding(session: session, resendPolicy: MCPCallResendPolicy(safeToRepeat: ["search"])),
        ])
        let result = try await provider.executeTool(call("mcp__s__search"))
        #expect(text(result) == MCPCallResendPolicy.outcomeUnknownText)
        #expect(session.callCount == 2)
    }

    @Test("Every page of the tool list is read; two servers that offer one name both keep it, each called by its own")
    func pagesAndCollisions() async throws {
        let paged = FakeMCPServerSession("a", pages: [
            MCPListPage(items: [MCPToolDescriptor(name: "one")], nextCursor: "1"),
            MCPListPage(items: [MCPToolDescriptor(name: "shared")]),
        ])
        let other = FakeMCPServerSession("b", tools: [MCPToolDescriptor(name: "shared"), MCPToolDescriptor(name: "two")])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: paged), MCPServerBinding(session: other)])
        #expect(await provider.availableTools().map(\.name) == ["mcp__a__one", "mcp__a__shared", "mcp__b__shared", "mcp__b__two"])
        _ = try await provider.executeTool(call("mcp__b__shared"))
        #expect(paged.callCount == 0)
        #expect(other.calls.withLock { $0.map(\.name) } == ["shared"])
        _ = try await provider.executeTool(call("mcp__a__shared"))
        #expect(paged.calls.withLock { $0.map(\.name) } == ["shared"])
        // A catalog change on one server leaves the other's names alone.
        paged.setTools([MCPToolDescriptor(name: "one")])
        await provider.listChanged(server: "a")
        #expect(await provider.availableTools().map(\.name) == ["mcp__a__one", "mcp__b__shared", "mcp__b__two"])
    }

    @Test("The catalog is fetched again after its TTL or a listChanged, not on every read")
    func freshness() async throws {
        let session = FakeMCPServerSession("s", tools: [MCPToolDescriptor(name: "a")])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        _ = await provider.availableTools()
        _ = await provider.availableTools()
        #expect(session.listCalls.withLock { $0 } == 1)
        session.setTools([MCPToolDescriptor(name: "a"), MCPToolDescriptor(name: "b")])
        await provider.listChanged(server: "s")
        #expect(await provider.availableTools().map(\.name) == ["mcp__s__a", "mcp__s__b"])
        #expect(session.listCalls.withLock { $0 } == 2)
        let counters = await provider.counters.snapshot(server: "s")
        #expect(counters.refetches == 2)
        #expect(counters.refetchesThatChangedCatalog == 2)
    }

    @Test("An unknown tool name fails without calling any server")
    func unknownTool() async throws {
        let session = FakeMCPServerSession("s", tools: [])
        let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
        let result = try await provider.executeTool(call("missing"))
        #expect(!result.success)
        #expect(session.callCount == 0)
    }
}

@Suite("MCP catalog freshness")
struct MCPCatalogFreshnessTests {
    private func catalog(_ names: [String], ttl: Int? = nil, scope: MCPCacheScope = .shared) -> MCPToolCatalog {
        MCPToolCatalog(tools: names.map { MCPToolDescriptor(name: $0) }, ttlMs: ttl, cacheScope: scope)
    }

    @Test("Refetch after ttlMs has passed")
    func ttl() async {
        let freshness = MCPCatalogFreshness()
        let now = Date()
        #expect(await freshness.needsRefetch(principal: nil, now: now))
        _ = await freshness.store(catalog(["a"], ttl: 1000), principal: nil, now: now)
        #expect(!(await freshness.needsRefetch(principal: nil, now: now.addingTimeInterval(0.5))))
        #expect(await freshness.needsRefetch(principal: nil, now: now.addingTimeInterval(1.0)))
    }

    @Test("The same tools in another order don't change the offered block; a filtered-out change doesn't either")
    func byteStable() async {
        let freshness = MCPCatalogFreshness(offered: { $0.name != "hidden" })
        #expect(await freshness.store(catalog(["a", "b"]), principal: nil).offeredChanged)
        #expect(!(await freshness.store(catalog(["b", "a"]), principal: nil).offeredChanged))
        #expect(!(await freshness.store(catalog(["b", "a", "hidden"]), principal: nil).offeredChanged))
        #expect(await freshness.store(catalog(["a", "c"]), principal: nil).offeredChanged)
    }

    @Test("A private result is cached per principal and never served to another")
    func privateScope() async {
        let freshness = MCPCatalogFreshness()
        _ = await freshness.store(catalog(["mine"], scope: .private), principal: "alice")
        #expect(await freshness.catalog(principal: "alice")?.tools.map(\.name) == ["mine"])
        #expect(await freshness.catalog(principal: "bob") == nil)
        #expect(await freshness.needsRefetch(principal: "bob"))
    }

    @Test("A paged fetch keeps the smallest TTL and is private when any page is")
    func fetchMerges() async throws {
        let session = FakeMCPServerSession("s", pages: [
            MCPListPage(items: [MCPToolDescriptor(name: "a")], nextCursor: "1", ttlMs: 5000),
            MCPListPage(items: [MCPToolDescriptor(name: "b")], ttlMs: 2000, cacheScope: .private),
        ])
        let fetched = try await MCPToolCatalog.fetch(from: session)
        #expect(fetched.tools.map(\.name) == ["a", "b"])
        #expect(fetched.ttlMs == 2000)
        #expect(fetched.cacheScope == .private)
    }

    @Test("A change announced while the list was read is not lost, and a failed read waits before the next")
    func changesAndFailures() async {
        let freshness = MCPCatalogFreshness(backoff: MCPRetryBackoff(initial: .seconds(2), maximum: .seconds(8)))
        let now = Date()
        let seen = await freshness.changes
        await freshness.markListChanged()
        _ = await freshness.store(catalog(["a"]), principal: nil, asOf: seen, now: now)
        #expect(await freshness.needsRefetch(principal: nil, now: now))
        await freshness.recordFailure(now: now)
        #expect(!(await freshness.needsRefetch(principal: nil, now: now.addingTimeInterval(1))))
        #expect(await freshness.needsRefetch(principal: nil, now: now.addingTimeInterval(2)))
        _ = await freshness.store(catalog(["a"]), principal: nil, now: now)
        #expect(!(await freshness.needsRefetch(principal: nil, now: now.addingTimeInterval(2))))
    }

    @Test("Reading a list again backs off, doubling to a cap")
    func backoff() {
        let backoff = MCPRetryBackoff(initial: .seconds(1), maximum: .seconds(5))
        #expect(backoff.delay(afterFailures: 0) == .zero)
        #expect(backoff.delay(afterFailures: 1) == .seconds(1))
        #expect(backoff.delay(afterFailures: 3) == .seconds(4))
        #expect(backoff.delay(afterFailures: 10) == .seconds(5))
    }
}

@Suite("MCP server counters")
struct MCPServerCountersTests {
    @Test("Connection and refetch counters accumulate per server")
    func counters() async {
        let counters = MCPServerCounters()
        let info = MCPServerConnectionInfo(
            era: .legacy, protocolVersion: "2025-11-25", serverInfo: nil, capabilities: [:], instructions: nil,
            detection: MCPEraDetectionTrace(
                source: .probe, attempts: [MCPEraDetectionAttempt(request: "initialize", outcome: .answered(version: "2025-11-25"))]
            )
        )
        await counters.recordConnection(server: "s", info: info)
        await counters.recordRefetch(server: "s", ttlMs: 60000, offeredChanged: false)
        let snapshot = await counters.snapshot(server: "s")
        #expect(snapshot.era == .legacy)
        #expect(snapshot.eraSource == .probe)
        #expect(snapshot.detectionAttempts == 1)
        #expect(snapshot.refetches == 1)
        #expect(snapshot.refetchesThatChangedCatalog == 0)
        #expect(snapshot.lastHonoredTTLMs == 60000)
        #expect(await counters.snapshot(server: "other") == MCPServerCounterSnapshot())
    }
}
