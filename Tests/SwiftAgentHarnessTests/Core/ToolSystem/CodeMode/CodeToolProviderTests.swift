import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Code mode — the code tool and its activation")
struct CodeToolProviderTests {
    private static let conversationID = UUID()

    // MARK: - Activation

    @Test("Auto turns code mode on only for evaluated models; overrides win")
    func activation() {
        let auto = CodeModeConfiguration()
        #expect(CodeModeActivation.isActive(auto, modelName: "m", suitability: .evaluated))
        #expect(!CodeModeActivation.isActive(auto, modelName: "m", suitability: .unsuitable))
        #expect(!CodeModeActivation.isActive(auto, modelName: "m", suitability: nil))
        #expect(CodeModeActivation.isActive(CodeModeConfiguration(activation: .on), modelName: "m", suitability: nil))
        #expect(!CodeModeActivation.isActive(CodeModeConfiguration(activation: .off), modelName: "m", suitability: .evaluated))
        let overridden = CodeModeConfiguration(activation: .off, modelOverrides: ["m": true, "n": false])
        #expect(CodeModeActivation.isActive(overridden, modelName: "m", suitability: nil))
        #expect(!CodeModeActivation.isActive(CodeModeConfiguration(activation: .on, modelOverrides: ["n": false]), modelName: "n", suitability: .evaluated))
    }

    private static func entry(_ name: String, callers: Set<ToolCaller>? = nil) -> ToolRegistryEntry {
        CodeModeCatalogTests.entry(
            name,
            description: "The \(name) tool.",
            tags: callers.map { [ToolCallers.tag($0)] } ?? []
        )
    }

    private static func decisions() -> [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)] {
        [
            entry(CodeToolProvider.toolName, callers: [.model]),
            entry("read_file"),
            entry("lookup", callers: [.tools]),
            entry("ask_user"),
            entry(DeferredToolLoading.searchToolName),
        ].map { (entry: $0, decision: ToolAvailabilityDecision.allowedDefault) }
    }

    @Test("With code mode on, the model sees code, direct-only tools and tool_search; the rest sit behind code")
    func offeredWhenActive() throws {
        let decisions = Self.decisions()
        let callable = decisions.map(\.entry).filter { $0.callers.contains(.tools) }
        let offered = CodeModeActivation.offered(decisions, active: true, callable: callable, deferredNames: [])
        let advertised = offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry.name).sorted()
        #expect(advertised == ["ask_user", "code", "tool_search"])
        #expect(offered.first { $0.entry.name == "read_file" }?.decision.blockReason == .behindCodeMode)
        let code = try #require(offered.first { $0.entry.name == CodeToolProvider.toolName })
        #expect(code.entry.definition.description.hasPrefix(CodeToolProvider.baseDescription))
        #expect(code.entry.definition.description.contains("tools.read_file("))
        #expect(code.entry.definition.description.contains("tools.lookup("))
        #expect(!code.entry.definition.description.contains("tools.ask_user("))
    }

    @Test("With code mode off, only the code tool is withheld")
    func offeredWhenInactive() {
        let decisions = Self.decisions()
        let offered = CodeModeActivation.offered(decisions, active: false, callable: [], deferredNames: [])
        #expect(offered.first { $0.entry.name == CodeToolProvider.toolName }?.decision.blockReason == .behindCodeMode)
        let advertised = offered.filter { $0.decision.isAdvertisedToModel }.map(\.entry.name).sorted()
        #expect(advertised == ["ask_user", "lookup", "read_file", "tool_search"])
    }

    @Test("The code tool is model-only and has a fixed base description")
    func definition() async {
        let provider = CodeToolProvider(installation: Self.installation(), resolveConversationID: { nil })
        #expect(await provider.availableTools().map(\.name) == [CodeToolProvider.toolName])
        #expect(await provider.policyTags(for: CodeToolProvider.definition) == [ToolCallers.tag([.model])])
        #expect(CodeToolProvider.description(section: "") == CodeToolProvider.baseDescription)
    }

    // MARK: - The result

    private static func record(_ tool: String, _ status: CodeModeNestedCallRecord.Status, error: String? = nil) -> CodeModeNestedCallRecord {
        CodeModeNestedCallRecord(
            parentCallID: "outer",
            callID: 1,
            nestedCallID: "outer.c1",
            tool: tool,
            argumentsJSON: "{}",
            status: status,
            error: error,
            durationMilliseconds: 3,
            replayed: false
        )
    }

    @Test("Output comes back in order, images as image parts, then the return value")
    func assembleReturned() {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let run = CodeModeRun(
            ending: .returned(valueJSON: "{\"n\":1}"),
            output: [.text("first"), .image("data:image/png;base64," + png.base64EncodedString()), .text("second")],
            nestedCalls: [Self.record("read_file", .succeeded)],
            untrusted: false
        )
        let result = CodeToolProvider.assemble(run, title: "Count", toolCallId: "outer")
        #expect(result.success)
        #expect(result.parts == [
            .text("first"),
            .image(ToolResultImage(data: png, mediaType: "image/png")),
            .text("second\nReturn value:\n{\"n\":1}"),
        ])
        #expect(!CodeToolProvider.isUntrusted(result))
    }

    @Test("A code result asks to spill past its output budget, with a head-and-tail preview")
    func spillRequest() {
        let run = CodeModeRun(ending: .returned(valueJSON: "1"), output: [], nestedCalls: [], untrusted: false)
        let result = CodeToolProvider.assemble(run, title: nil, toolCallId: "outer", maxOutputTokens: 2_000)
        #expect(ToolResultSpillEnvelope.request(in: result) == ToolResultSpillEnvelope.Request(maxBytes: 8_000, headAndTail: true))
        #expect(!CodeToolProvider.isUntrusted(result), "the spill request leaves the code metadata intact")
    }

    @Test("A thrown error carries its stack and the nested calls already made")
    func assembleThrew() {
        let run = CodeModeRun(
            ending: .threw(error: "Error: boom", stack: "    at <anonymous> (program.js:3)"),
            output: [.text("before")],
            nestedCalls: [Self.record("write_file", .succeeded), Self.record("bash", .failed, error: "exit 1")],
            untrusted: true
        )
        let result = CodeToolProvider.assemble(run, title: nil, toolCallId: "outer")
        #expect(!result.success)
        #expect(result.error == "Error: boom")
        #expect(result.content.contains("before"))
        #expect(result.content.contains("program.js:3"))
        #expect(result.content.contains("- write_file (outer.c1): succeeded"))
        #expect(result.content.contains("- bash (outer.c1): failed: exit 1"))
        #expect(CodeToolProvider.isUntrusted(result))
    }

    @Test("A code result is wrapped as external content exactly when it is untrusted")
    func externalContent() {
        let clean = CodeToolProvider.assemble(
            CodeModeRun(ending: .returned(valueJSON: "1"), output: [], nestedCalls: [], untrusted: false),
            title: nil,
            toolCallId: "a"
        )
        let tainted = CodeToolProvider.assemble(
            CodeModeRun(ending: .returned(valueJSON: "1"), output: [], nestedCalls: [], untrusted: true),
            title: nil,
            toolCallId: "b"
        )
        #expect(!ToolExternalContentPolicy.resolve(toolName: "code", entry: nil, result: clean).shouldWrap)
        #expect(ToolExternalContentPolicy.resolve(toolName: "code", entry: nil, result: tainted).shouldWrap)
        let call = ToolCall(name: "code", arguments: .object([:]), instructions: nil, id: "b")
        let wrapped = ToolResultExternalContentMiddleware.apply(toolCall: call, result: tainted, entry: nil)
        #expect(ExternalContentEnvelope.isAlreadyWrapped(wrapped.content))
        #expect(ToolResultExternalContentMiddleware.apply(toolCall: call, result: clean, entry: nil).content == clean.content)
    }

    @Test("Unwrapping an envelope gives back the sanitized content")
    func unwrapEnvelope() {
        let wrapped = ExternalContentEnvelope.wrap(
            "line one\nline two",
            options: ExternalContentEnvelopeOptions(source: .webFetch, from: "web_fetch", subject: nil, includeSecurityPreamble: true)
        )
        #expect(ExternalContentEnvelope.unwrapped(wrapped) == "line one\nline two")
        #expect(ExternalContentEnvelope.unwrapped("plain") == nil)
    }

    @Test("A code call's wake names the nested call that woke it and what that call gets")
    func wakeRoundTrip() throws {
        let nested = ToolParkWake(
            reason: .deadline, signal: ToolParkSignal(key: "k", value: .boolean(true)), checkpoint: .object(["step": .integer(2)]), nobodyToAsk: true
        )
        let wake = CodeToolProvider.wake("outer.c4", reason: .deadline, action: .wake(nested), outerCallID: "outer")
        #expect(wake.toolCallID == "outer")
        let resume = try #require(CodeToolProvider.resume(from: wake))
        #expect(resume.nestedCallID == "outer.c4")
        guard case .wake(let carried) = resume.action else {
            Issue.record("expected a wake, got \(resume.action)")
            return
        }
        #expect(carried.toolCallID == "outer.c4")
        #expect(carried.signal?.key == "k")
        #expect(carried.nobodyToAsk)
        #expect(carried.checkpoint.map(JSONValue.init) == .object(["step": .int(2)]))

        let decided = CodeToolProvider.resume(from: CodeToolProvider.wake("outer.c1", reason: .signal, action: .decided, outerCallID: "outer"))
        guard case .decided? = decided?.action else { Issue.record("expected a decision"); return }
        let failed = CodeToolProvider.resume(from: CodeToolProvider.wake("outer.c1", reason: .superseded, action: .fail("no"), outerCallID: "outer"))
        guard case .fail("no")? = failed?.action else { Issue.record("expected a failure"); return }
        #expect(CodeToolProvider.resume(from: ToolParkWake(reason: .signal, signal: nil, checkpoint: .object([:]))) == nil)
    }

    // MARK: - Nested calls

    private static let issuesSchema: JSON = .object([
        "type": .string("object"),
        "properties": .object(["count": .object(["type": .string("integer")])]),
    ])

    private static let catalog = CodeModeCatalog(
        entries: [
            entry("read_file"),
            CodeModeCatalogTests.entry("count_issues", outputSchema: issuesSchema),
        ],
        deferredNames: []
    )

    private static func nestedCalls(_ outcome: @escaping @Sendable (ToolCallRequest) -> NestedToolCallOutcome) -> CodeModeNestedCalls {
        CodeModeNestedCalls(
            dispatcher: NestedToolDispatcher(callableEntries: catalog.tools.map(\.entry)) { call, _ in outcome(call) },
            catalog: catalog,
            outerCallID: "outer"
        )
    }

    private static func call(_ tool: String) -> ProgramCall {
        ProgramCall(id: 1, tool: tool, argumentsJSON: "{}")
    }

    @Test("Nested results resolve with their text, their declared data, or an error")
    func nestedOutcomes() async {
        let wrapped = ExternalContentEnvelope.wrap(
            "hello",
            options: ExternalContentEnvelopeOptions(source: .unknown, from: "read_file", subject: nil, includeSecurityPreamble: true)
        )
        let text = await Self.nestedCalls { _ in .completed(ToolResult(success: true, content: wrapped, toolCallId: "x")) }
            .perform(Self.call("read_file"), nestedCallID: "outer.c1")
        guard case .settled(.value(let json), let untrusted) = text else {
            Issue.record("expected a value, got \(text)")
            return
        }
        #expect(json == "\"hello\"", "the program reads the content, not the envelope")
        #expect(untrusted)

        let structured = await Self.nestedCalls { _ in
            .completed(ToolResultChannels.result(content: "3 issues", structuredOutput: .object(["count": .integer(3)]), toolCallId: "x"))
        }.perform(Self.call("count_issues"), nestedCallID: "outer.c2")
        guard case .settled(.value(let data), _) = structured else {
            Issue.record("expected declared data, got \(structured)")
            return
        }
        #expect(data == "{\"count\":3}")

        let failed = await Self.nestedCalls { _ in .completed(ToolResult(success: false, content: "no such file", toolCallId: "x", error: "no such file")) }
            .perform(Self.call("read_file"), nestedCallID: "outer.c3")
        guard case .settled(.error(let message), _) = failed else {
            Issue.record("expected an error, got \(failed)")
            return
        }
        #expect(message == "no such file")
    }

    @Test("Unknown tools point at discovery; approvals and parks map through")
    func nestedRefusalsAndParks() async {
        let unknown = await Self.nestedCalls { call in .refused("Unknown tool: \(call.name)") }
            .perform(Self.call("read_fiel"), nestedCallID: "outer.c1")
        guard case .settled(.error(let message), false) = unknown else {
            Issue.record("expected an error, got \(unknown)")
            return
        }
        #expect(message == Self.catalog.unknownToolMessage("read_fiel"))

        let approval = await Self.nestedCalls { call in .approvalRequired(toolName: call.name, toolCallID: "x") }
            .perform(Self.call("read_file"), nestedCallID: "outer.c2")
        guard case .denied(let denied) = approval else {
            Issue.record("expected a denial, got \(approval)")
            return
        }
        #expect(denied.contains("approval"))

        let parked = await Self.nestedCalls { _ in .parked(ToolPark(signals: ["go"])) }
            .perform(Self.call("read_file"), nestedCallID: "outer.c3")
        guard case .suspended(let park) = parked else {
            Issue.record("expected a suspension, got \(parked)")
            return
        }
        #expect(park.signals == ["go"])
    }

    @Test("Only tools that run in parallel are concurrency-safe")
    func concurrencySafety() async {
        let calls = Self.nestedCalls { _ in .refused("unused") }
        #expect(await calls.isConcurrencySafe(Self.call("read_file")))
        #expect(!(await calls.isConcurrencySafe(Self.call("missing"))))
    }

    // MARK: - End to end on the VM

    private actor RecordingStore: CodeModeStorePersisting {
        var commits: [String: [String: CodeModeStoreValue]] = [:]

        func committedStore(conversationID: UUID) -> [String: CodeModeStoreValue] {
            CodeModeStore.fold(commits.sorted { $0.key < $1.key }.map { CodeModeStoreCommittedEventPayload(outerCallID: $0.key, entries: $0.value) })
        }

        func commitStore(_ entries: [String: CodeModeStoreValue], outerCallID: String, conversationID: UUID) {
            if !entries.isEmpty { commits[outerCallID] = entries }
        }
    }

    private actor Wakes {
        var seen: [JSON?] = []
        func note(_ checkpoint: JSON?) { seen.append(checkpoint) }
    }

    private static func installation(
        engine: Result<any ProgramEngine, ProgramEngineError> = QuickJSWasmProgramEngineTests.engine.map { .success($0) } ?? .failure(.engine("bundled engine missing")),
        journals: any CodeModeJournalStoring = InMemoryCodeModeJournalStore(),
        store: any CodeModeStorePersisting = RecordingStore()
    ) -> CodeModeInstallation {
        CodeModeInstallation(engine: { engine }, journals: journals, store: store)
    }

    private static func run(
        _ code: String,
        installation: CodeModeInstallation,
        id: String = "toolu_1",
        wake: ToolParkWake? = nil,
        dispatch: @escaping @Sendable (ToolCallRequest) async -> NestedToolCallOutcome
    ) async throws -> ToolResult {
        let provider = CodeToolProvider(installation: installation, resolveConversationID: { conversationID })
        let dispatcher = NestedToolDispatcher(callableEntries: catalog.tools.map(\.entry)) { call, _ in await dispatch(call) }
        let call = ToolCall(name: CodeToolProvider.toolName, arguments: .object(["code": .string(code)]), instructions: nil, id: id)
        return try await NestedToolDispatcher.$current.withValue(dispatcher) {
            try await ToolParkWake.$current.withValue(wake) {
                try await provider.executeTool(call)
            }
        }
    }

    @Test("A program calls a tool, prints, stores and returns; the store commits on success")
    func endToEnd() async throws {
        let store = RecordingStore()
        let result = try await Self.run(
            """
            const page = await tools.read_file({ path: "a.txt" });
            await store("seen", page);
            text("read " + page.length);
            return { page };
            """,
            installation: Self.installation(store: store)
        ) { _ in .completed(ToolResult(success: true, content: "hello", toolCallId: "x")) }
        #expect(result.success)
        #expect(result.content == "read 5\nReturn value:\n{\"page\":\"hello\"}")
        #expect(CodeToolProvider.isUntrusted(result), "read_file returns external content")
        #expect(await store.commits["toolu_1"] == ["seen": CodeModeStoreValue(valueJSON: "\"hello\"", untrusted: true)])
    }

    @Test("A program that throws commits nothing")
    func failureDiscardsStore() async throws {
        let store = RecordingStore()
        let result = try await Self.run(
            """
            await store("k", 1);
            throw new Error("boom");
            """,
            installation: Self.installation(store: store)
        ) { _ in .refused("unused") }
        #expect(!result.success)
        #expect(result.content.contains("boom"))
        #expect(await store.commits.isEmpty)
    }

    @Test("A parked nested call parks the program; the wake resumes it from the journal")
    func parkAndResume() async throws {
        let installation = Self.installation()
        let wakes = Wakes()
        let dispatch: @Sendable (ToolCallRequest) async -> NestedToolCallOutcome = { call in
            if call.name == "read_file" {
                return .completed(ToolResult(success: true, content: "first", toolCallId: call.id))
            }
            guard let wake = ToolParkWake.current else {
                return .parked(ToolPark(signals: ["go"], checkpoint: .object(["waiting": .boolean(true)])))
            }
            await wakes.note(wake.checkpoint)
            return .completed(ToolResultChannels.result(content: "done", structuredOutput: .object(["count": .integer(7)]), toolCallId: call.id))
        }
        let program = """
        const a = await tools.read_file({ path: "a" });
        const b = await tools.count_issues({});
        return [a, b.count];
        """
        let parked = try await Self.run(program, installation: installation, dispatch: dispatch)
        let park = try #require(ToolPark(result: parked))
        let nested = try #require(park.nested)
        #expect(nested.map(\.nestedCallID) == ["toolu_1.c2"])
        #expect(nested.first?.park?.signals == ["go"])

        let resumed = try await Self.run(
            program,
            installation: installation,
            wake: CodeToolProvider.wake(
                "toolu_1.c2", reason: .signal,
                action: .wake(ToolParkWake(reason: .signal, signal: nil, checkpoint: nested.first?.park?.checkpoint)), outerCallID: "toolu_1"
            ),
            dispatch: dispatch
        )
        #expect(resumed.success)
        #expect(resumed.content == "Return value:\n[\"first\",7]")
        let seen = await wakes.seen
        #expect(seen.count == 1)
        guard case .object(let checkpoint)?? = seen.first, case .boolean(true)? = checkpoint["waiting"] else {
            Issue.record("the nested call should wake with its own checkpoint")
            return
        }
    }

    @Test("A resume whose journal is gone fails instead of running the program again")
    func lostJournal() async throws {
        let calls = Counter()
        let wake = CodeToolProvider.wake("toolu_1.c1", reason: .signal, action: .decided, outerCallID: "toolu_1")
        let result = try await Self.run("return await tools.read_file({});", installation: Self.installation(), wake: wake) { _ in
            await calls.increment()
            return .completed(ToolResult(success: true, content: "x", toolCallId: "x"))
        }
        #expect(!result.success)
        #expect(result.content.contains("journal"))
        #expect(await calls.value == 0)
    }

    @Test("Without an engine, code fails instead of falling back")
    func noEngine() async throws {
        let result = try await Self.run(
            "return 1;",
            installation: Self.installation(engine: .failure(.engine("module missing")))
        ) { _ in .refused("unused") }
        #expect(!result.success)
        #expect(result.content.contains("couldn't start"))
        #expect(result.content.hasPrefix("executor_unavailable"))
    }

    // MARK: - Receipts

    @Test("Every settled program leaves a receipt with digests, not arguments")
    func receipt() async throws {
        let result = try await Self.run(
            """
            const page = await tools.read_file({ path: "secret.txt" });
            try { await tools.count_issues({}); } catch (error) {}
            await store("seen", 1);
            return 1;
            """,
            installation: Self.installation()
        ) { call in
            call.name == "read_file"
                ? .completed(ToolResult(success: true, content: "hello", toolCallId: "x"))
                : .refused("Denied by policy.")
        }
        let receipt = try #require(ToolResultDetails(result: result)?.codeReceipt)
        #expect(receipt.outcome == .completed)
        #expect(receipt.attempts == 1)
        #expect(receipt.engine == QuickJSWasmProgramEngineTests.engine?.fingerprint)
        #expect(receipt.storeWrites == ["seen"])
        #expect(receipt.nestedCalls.map(\.tool) == ["read_file", "count_issues"])
        #expect(receipt.nestedCalls.map(\.outcome) == [.ok, .denied])
        #expect(receipt.nestedCalls.map(\.untrusted) == [true, nil])
        #expect(receipt.nestedCalls.first?.argsDigest == CodeModeJournal.hash("{\"path\":\"secret.txt\"}"))
        let stored = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        #expect(!stored.contains("secret.txt"))
        #expect(!result.content.contains("argsDigest"), "the model never sees the receipt")
    }

    @Test("A receipt's outcome follows how the program ended", arguments: [
        (CodeModeRun.Ending.threw(error: "boom", stack: nil), CodeReceipt.Outcome.failed),
        (.failed(.limit(.deadline)), .timedOut),
        (.failed(.limit(.memory)), .failed),
        (.failed(.aborted), .cancelled),
        (.failed(.divergence("changed")), .divergent),
        (.failed(.executorUnavailable("missing")), .failed),
    ])
    func receiptOutcome(_ ending: CodeModeRun.Ending, _ outcome: CodeReceipt.Outcome) {
        let run = CodeModeRun(ending: ending, output: [], nestedCalls: [], untrusted: false)
        #expect(CodeReceipt(run: run, engine: "e").outcome == outcome)
    }

    @Test("A receipt lists 200 nested calls and counts the rest")
    func receiptCap() {
        let calls = (1...230).map { id in
            var record = Self.record("read_file", .succeeded)
            record.callID = id
            return record
        }
        let run = CodeModeRun(ending: .returned(valueJSON: nil), output: [], nestedCalls: calls.reversed(), untrusted: false)
        let receipt = CodeReceipt(run: run, engine: "e")
        #expect(receipt.nestedCalls.map(\.vmCallId) == Array(1...200))
        #expect(receipt.omittedNestedCalls == 30)
    }

    @Test("The receipt of a program that ended while parked comes from its journal")
    func receiptFromJournal() {
        var journal = CodeModeJournal(start: CodeModeJournal.Start(
            outerCallID: "outer",
            start: ProgramStart(source: "", seed: 1, startedAt: Date(), limits: ProgramLimits()),
            engineFingerprint: "engine/1", declarationsHash: "d"
        ))
        journal.attempts = 2
        journal.activeMilliseconds = 40
        journal.deliveries = [CodeModeJournal.Delivery(
            sequence: 1, callID: 1, tool: "a", argumentsHash: "h1", clock: Date(), issuedCount: 3,
            outcome: .value(json: "1"), untrusted: true, durationMilliseconds: 7, status: .succeeded
        )]
        journal.unsettled = [
            2: CodeModeJournal.Unsettled(callID: 2, tool: "b", argumentsHash: "h2", state: .running),
            3: CodeModeJournal.Unsettled(callID: 3, tool: "c", argumentsHash: "h3", state: .awaitingApproval),
        ]
        journal.approvalIDs = [3: "approval-3"]
        let receipt = CodeReceipt(journal: journal, outcome: .interrupted)
        #expect(receipt.outcome == .interrupted)
        #expect(receipt.attempts == 2)
        #expect(receipt.activeMs == 40)
        #expect(receipt.nestedCalls.map(\.outcome) == [.ok, .interrupted, .cancelled])
        #expect(receipt.nestedCalls.last?.approvalId == "approval-3")
    }

    @Test("A hook that rewrites a result's content drops its details; trimming other metadata keeps them")
    func detailsSurviveTrimmingNotRewrites() async {
        let run = CodeModeRun(ending: .returned(valueJSON: "1"), output: [], nestedCalls: [], untrusted: false)
        let result = CodeToolProvider.assemble(run, title: nil, toolCallId: "outer", engine: "e")
        let same = await ToolResultChannels.applyingContentHook({ $0 }, to: result, toolName: "code")
        #expect(ToolResultDetails(result: same)?.codeReceipt != nil)
        let rewritten = await ToolResultChannels.applyingContentHook({ $0.replacingText("[redacted]") }, to: result, toolName: "code")
        #expect(ToolResultDetails(result: rewritten) == nil)
    }

    @Test("Outside a turn there is no dispatcher, and code says so")
    func outsideTurn() async throws {
        let provider = CodeToolProvider(installation: Self.installation(), resolveConversationID: { Self.conversationID })
        let result = try await provider.executeTool(
            ToolCall(name: CodeToolProvider.toolName, arguments: .object(["code": .string("return 1")]), instructions: nil, id: "a")
        )
        #expect(!result.success)
        #expect(result.content.contains("inside an agent turn"))
    }

    private actor Counter {
        var value = 0
        func increment() { value += 1 }
    }
}
