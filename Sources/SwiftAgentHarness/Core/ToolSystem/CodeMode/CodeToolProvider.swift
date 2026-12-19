import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization

/// Everything the `code` tool needs that outlives one call.
struct CodeModeInstallation: Sendable {
    /// The engine, or why it couldn't start. Code mode never falls back to the full catalog when it is missing.
    let engine: @Sendable () -> Result<any ProgramEngine, ProgramEngineError>
    let journals: any CodeModeJournalStoring
    let store: any CodeModeStorePersisting
    var limits = ProgramLimits()

    static func bundled(journals: any CodeModeJournalStoring, store: any CodeModeStorePersisting) -> CodeModeInstallation {
        CodeModeInstallation(engine: { BundledProgramEngine.shared.load() }, journals: journals, store: store)
    }
}

/// The bundled engine, parsed on first use and kept for the life of the process.
final class BundledProgramEngine: Sendable {
    static let shared = BundledProgramEngine()
    private let loaded = Mutex<Result<any ProgramEngine, ProgramEngineError>?>(nil)

    func load() -> Result<any ProgramEngine, ProgramEngineError> {
        loaded.withLock { loaded in
            if let loaded { return loaded }
            let result: Result<any ProgramEngine, ProgramEngineError>
            do {
                result = .success(try QuickJSWasmProgramEngine.bundled())
            } catch let error as ProgramEngineError {
                result = .failure(error)
            } catch {
                result = .failure(.engine("\(error)"))
            }
            loaded = result
            return result
        }
    }
}

/// The model-facing `code` tool: the model writes a program, the program calls tools, and only its output and
/// return value come back as this call's result.
struct CodeToolProvider: ToolProvider {
    static let toolName = "code"
    static let resultMetadataKey = "codeMode"
    static let checkpointKey = "codeMode"
    static let approximateBytesPerToken = 4

    /// The fixed part of the description; the TypeScript declarations section is appended per turn.
    static let baseDescription = """
    Run a short JavaScript program that calls tools, so their intermediate results never enter your context. \
    The code is the body of an async function: call tools with `await tools.<name>(args)`, use loops, filters and \
    `Promise.all`, and `return` a JSON value. Only what the program prints with `text()` or `console.log()` and what \
    it returns come back to you. A tool with a declared result type resolves with that data; other tools resolve \
    with their text. A failed call rejects with its error. Use `await listTools(namespace)`, \
    `await searchTools(query)` and `await describeTool(name)` to find tools not listed below. \
    `await store(key, value)` and `await load(key)` keep JSON values between programs; writes are saved only if the \
    program succeeds. There are no timers, files, network or modules except through tools. An optional first line \
    `// @options: {"timeout_ms": 30000, "max_output_tokens": 2000}` tightens the limits.
    """

    static let definition = ToolDefinition(
        name: toolName,
        description: baseDescription,
        parameters: [
            ToolDefinition.Parameter(
                name: "code",
                description: "The program: the body of an async function.",
                type: "string",
                required: true
            ),
            ToolDefinition.Parameter(
                name: "title",
                description: "A few words saying what the program does, shown to the user.",
                type: "string",
                required: false
            ),
        ],
        type: .function
    )

    /// The description the model sees: the fixed text, then the declarations of the tools programs may call.
    static func description(section: String) -> String {
        section.isEmpty ? baseDescription : baseDescription + "\n\nTools:\n" + section
    }

    let installation: CodeModeInstallation
    let resolveConversationID: @Sendable () -> UUID?

    var name: String { "CodeMode" }

    func availableTools() async -> [ToolDefinition] {
        [Self.definition]
    }

    func executionParallelHint(for definition: ToolDefinition) async -> ToolExecutionParallelHint {
        .serialOnly
    }

    func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        [ToolCallers.tag([.model])]
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        guard case .object(let arguments) = toolCall.arguments, case .string(let code)? = arguments["code"],
              !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return Self.failure("code needs a non-empty `code` string.", toolCallId: toolCall.id)
        }
        guard let dispatcher = NestedToolDispatcher.current, let conversationID = resolveConversationID() else {
            return Self.failure("code can only run inside an agent turn.", toolCallId: toolCall.id)
        }
        let engine: any ProgramEngine
        switch installation.engine() {
        case .success(let loaded):
            engine = loaded
        case .failure(let error):
            return Self.failure("Code mode is on for this model, but its executor couldn't start: \(error).", toolCallId: toolCall.id)
        }
        let outerCallID = toolCall.id ?? "code-\(UUID().uuidString.prefix(8).lowercased())"
        let catalog = CodeModeCatalog(
            entries: dispatcher.callableEntries.filter { $0.name != Self.toolName },
            deferredNames: dispatcher.deferredToolNames
        )
        let start = CodeModeJournal.Start(
            outerCallID: outerCallID,
            start: ProgramStart(
                source: code,
                seed: UInt64.random(in: 1...UInt64.max),
                startedAt: Date(),
                limits: installation.limits.tightened(bySource: code)
            ),
            engineFingerprint: engine.fingerprint,
            declarationsHash: catalog.declarationsHash
        )
        let provenance = CodeModeProvenance()
        let services = CodeModeHostServices(
            catalog: catalog,
            committedStore: await installation.store.committedStore(conversationID: conversationID),
            provenance: provenance
        )
        let calls = CodeModeNestedCalls(dispatcher: dispatcher, catalog: catalog, outerCallID: outerCallID)
        let run = await CodeModeExecutor(engine: engine, journals: installation.journals).execute(
            conversationID: conversationID,
            start: start,
            services: services,
            calls: calls,
            resume: Self.resume(from: ToolParkWake.current),
            provenance: provenance
        )
        if case .suspended(let nestedCallID, let park) = run.ending {
            return Self.outerPark(park, nestedCallID: nestedCallID).toolResult(toolCallId: toolCall.id)
        }
        if case .returned = run.ending {
            do {
                try await installation.store.commitStore(services.pendingWrites, outerCallID: outerCallID, conversationID: conversationID)
            } catch {
                return Self.assemble(
                    run,
                    title: Self.title(arguments),
                    toolCallId: toolCall.id,
                    maxOutputTokens: start.start.limits.maxOutputTokens,
                    storeError: "\(error)"
                )
            }
        }
        return Self.assemble(run, title: Self.title(arguments), toolCallId: toolCall.id, maxOutputTokens: start.start.limits.maxOutputTokens)
    }

    // MARK: - Parking

    /// The outer call parks on the nested call's park; the checkpoint remembers which nested call to wake.
    static func outerPark(_ nested: ToolPark, nestedCallID: String) -> ToolPark {
        var outer = nested
        var checkpoint: [String: JSON] = ["nestedCallID": .string(nestedCallID)]
        if let inner = nested.checkpoint { checkpoint["checkpoint"] = inner }
        outer.checkpoint = .object([checkpointKey: .object(checkpoint)])
        return outer
    }

    /// The wake meant for the parked nested call, unwrapped from the outer call's checkpoint.
    static func resume(from wake: ToolParkWake?) -> CodeModeResume? {
        guard let wake, case .object(let root)? = wake.checkpoint, case .object(let fields)? = root[checkpointKey],
              case .string(let nestedCallID)? = fields["nestedCallID"]
        else { return nil }
        return CodeModeResume(
            nestedCallID: nestedCallID,
            wake: ToolParkWake(reason: wake.reason, signal: wake.signal, checkpoint: fields["checkpoint"], nobodyToAsk: wake.nobodyToAsk, toolCallID: nestedCallID)
        )
    }

    // MARK: - The result

    /// The program's output in order, then its return value as JSON, then on failure the error with program line
    /// numbers. Every case lists the nested calls already made.
    static func assemble(
        _ run: CodeModeRun,
        title: String?,
        toolCallId: String?,
        maxOutputTokens: Int? = nil,
        storeError: String? = nil
    ) -> ToolResult {
        var parts: [ToolResultContentPart] = []
        var text: [String] = []
        func flushText() {
            if !text.isEmpty {
                parts.append(.text(text.joined(separator: "\n")))
                text = []
            }
        }
        for item in run.output {
            switch item {
            case .text(let line):
                text.append(line)
            case .image(let url):
                if let image = image(fromDataURL: url) {
                    flushText()
                    parts.append(.image(image))
                } else {
                    text.append("[image omitted: not a readable data URL]")
                }
            }
        }
        var success = true
        var status = "returned"
        var error: String?
        switch run.ending {
        case .returned(let value):
            if let value { text.append("Return value:\n\(value)") }
            if let storeError {
                success = false
                status = "store_failed"
                error = "The program finished, but its store writes couldn't be saved: \(storeError)"
                text.append(error!)
            }
        case .threw(let message, let stack):
            success = false
            status = "threw"
            error = message
            text.append("Error: \(message)" + (stack.map { "\n\($0)" } ?? ""))
        case .failed(let failure):
            success = false
            status = "failed"
            error = failureText(failure)
            text.append("Error: \(error!)")
        case .suspended:
            status = "suspended"
        }
        if !success, !run.nestedCalls.isEmpty {
            text.append("Nested calls already made (their effects stand):\n" + run.nestedCalls.map(summary).joined(separator: "\n"))
        }
        if parts.isEmpty, text.isEmpty { text.append("The program finished with no output.") }
        flushText()
        var metadata: [String: JSON] = [
            "status": .string(status),
            "untrusted": .boolean(run.untrusted),
            "nestedCalls": .array(run.nestedCalls.map(recordJSON)),
        ]
        if let title { metadata["title"] = .string(title) }
        var root: [String: JSON] = [resultMetadataKey: .object(metadata)]
        // Past the program's output budget the result spills to a file, previewed by its head and tail.
        if case .object(let spill) = ToolResultSpillEnvelope.requestMetadata(
            maxBytes: maxOutputTokens.map { $0 * approximateBytesPerToken },
            headAndTail: true
        ) {
            root.merge(spill) { _, new in new }
        }
        return ToolResult(
            success: success,
            parts: parts,
            metadata: .object(root),
            toolCallId: toolCallId,
            error: error
        )
    }

    /// Whether a `code` result carries untrusted content from a nested call.
    static func isUntrusted(_ result: ToolResult) -> Bool {
        guard case .object(let root) = result.metadata, case .object(let fields)? = root[resultMetadataKey],
              case .boolean(let untrusted)? = fields["untrusted"]
        else { return false }
        return untrusted
    }

    static func failureText(_ failure: CodeModeFailure) -> String {
        switch failure {
        case .limit(.deadline): return "The program ran past its deadline."
        case .limit(.instructions): return "The program ran out of its instruction budget (an endless loop?)."
        case .limit(.memory): return "The program ran out of memory."
        case .limit(.output): return "The program printed more output than allowed."
        case .limit(.queuedCalls): return "The program queued too many tool calls at once."
        case .limit(.nestedCalls): return "The program made more tool calls than allowed in one run."
        case .aborted: return "The program was cancelled."
        case .engine(let message): return "The code-mode engine failed: \(message)"
        case .divergence(let message): return "The program couldn't resume: \(message)"
        case .journal(let message): return "The program's journal couldn't be written: \(message)"
        }
    }

    private static func summary(_ record: CodeModeNestedCallRecord) -> String {
        "- \(record.tool) (\(record.nestedCallID)): \(record.status.rawValue)" + (record.error.map { ": \($0)" } ?? "")
    }

    private static func recordJSON(_ record: CodeModeNestedCallRecord) -> JSON {
        var fields: [String: JSON] = [
            "nestedCallID": .string(record.nestedCallID),
            "tool": .string(record.tool),
            "status": .string(record.status.rawValue),
            "durationMs": .integer(record.durationMilliseconds),
            "replayed": .boolean(record.replayed),
        ]
        if let error = record.error { fields["error"] = .string(error) }
        return .object(fields)
    }

    private static func image(fromDataURL url: String) -> ToolResultImage? {
        guard url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
        let header = url[url.index(url.startIndex, offsetBy: 5)..<comma]
        guard header.hasSuffix(";base64"), let data = Data(base64Encoded: String(url[url.index(after: comma)...])) else { return nil }
        return ToolResultImage(data: data, mediaType: String(header.dropLast(";base64".count)))
    }

    private static func title(_ arguments: [String: JSON]) -> String? {
        if case .string(let title)? = arguments["title"], !title.isEmpty { return title }
        return nil
    }

    private static func failure(_ message: String, toolCallId: String?) -> ToolResult {
        ToolResult(success: false, content: message, toolCallId: toolCallId, error: message)
    }
}

/// Nested calls from a program, dispatched through the turn's nested dispatcher with the `code` call as parent.
struct CodeModeNestedCalls: CodeModeNestedCalling {
    let dispatcher: NestedToolDispatcher
    let catalog: CodeModeCatalog
    let outerCallID: String

    func isConcurrencySafe(_ call: ProgramCall) async -> Bool {
        guard let entry = catalog.tool(named: call.tool)?.entry else { return false }
        if ToolCallCapabilityClassifier.isPolymorphic(entry.name) {
            return ToolCallCapabilityClassifier.classify(toolName: entry.name, arguments: call.arguments).isConcurrencySafe
        }
        return entry.parallelHint == .parallelizable
    }

    func perform(_ call: ProgramCall, nestedCallID: String) async -> CodeModeNestedCallResult {
        let parent = ToolCallParent(toolCallID: outerCallID, toolName: CodeToolProvider.toolName, callerKind: .program)
        let outcome = await dispatcher.dispatch(
            ToolCallRequest(id: nestedCallID, name: call.tool, arguments: call.arguments),
            parent: parent
        )
        switch outcome {
        case .completed(let delivered):
            let entry = catalog.tool(named: call.tool)?.entry
            let untrusted = ToolExternalContentPolicy.resolve(toolName: call.tool, entry: entry).shouldWrap
            // Provenance travels as the untrusted flag; the program reads the content itself, not the envelope.
            let result = ExternalContentEnvelope.unwrapped(delivered.content).map { delivered.replacingText($0) } ?? delivered
            let declared = entry?.outputSchema != nil
            guard result.success else {
                // A declared tool may resolve with its own error-shaped value, such as a non-zero exit code.
                if declared, let structured = ToolResultChannels.structuredOutput(of: result) {
                    return .settled(.value(json: Self.text(structured)), untrusted: untrusted)
                }
                return .settled(.error(result.error ?? result.content), untrusted: untrusted)
            }
            switch ToolResultChannels.programValue(of: result, declaresOutputSchema: declared) {
            case .success(let value):
                return .settled(.value(json: Self.text(value)), untrusted: untrusted)
            case .failure(let error):
                return .settled(.error(error.message), untrusted: untrusted)
            }
        case .refused(let reason):
            if reason.hasPrefix("Unknown tool:") {
                return .settled(.error(catalog.unknownToolMessage(call.tool)), untrusted: false)
            }
            return .settled(.error(reason), untrusted: false)
        case .approvalRequired(let toolName, _):
            return .settled(.error("\(toolName) needs approval, and the approval wasn't granted."), untrusted: false)
        case .parked(let park):
            return .suspended(park)
        }
    }

    private static func text(_ value: JSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}
