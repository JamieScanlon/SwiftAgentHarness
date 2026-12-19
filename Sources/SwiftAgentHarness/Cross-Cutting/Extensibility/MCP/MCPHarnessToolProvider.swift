import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP

/// One connected server, as the provider routes calls to it.
public struct MCPServerBinding: Sendable {
    public var session: any MCPServerSession
    public var resendPolicy: MCPCallResendPolicy
    /// The roots the operator configured for this server.
    public var roots: [MCPRoot]
    public var negotiatedResultTypes: Set<String>
    /// The tool that reads this server's resources, named in resource-link lines.
    public var resourceReaderToolName: String?
    /// What the operator says the server is for.
    public var summary: String?

    public init(
        session: any MCPServerSession,
        resendPolicy: MCPCallResendPolicy = MCPCallResendPolicy(),
        roots: [MCPRoot] = [],
        negotiatedResultTypes: Set<String> = [],
        resourceReaderToolName: String? = nil,
        summary: String? = nil
    ) {
        self.summary = summary
        self.session = session
        self.resendPolicy = resendPolicy
        self.roots = roots
        self.negotiatedResultTypes = negotiatedResultTypes
        self.resourceReaderToolName = resourceReaderToolName
    }
}

/// Registers MCP tools through the harness's own Tool System, so every call is projected once where it enters the
/// harness: the input loop runs inside the dispatch and parks the call while a person answers, a call that may have run
/// is never re-sent unless declared safe, schemas are guarded at registration, and programs get `structuredContent` on
/// their own channel. Tools are named by ``MCPToolNaming``; servers are called with the names they use.
public actor MCPHarnessToolProvider: ToolProvider {
    /// The servers to offer now. It is asked before every read of the tool list, since servers come and go.
    public typealias ServerSource = @Sendable () async -> [MCPServerBinding]
    /// Where the running call may save bytes it can't show the model.
    public typealias SpillerSource = @Sendable () async -> (any MCPBinarySpilling)?

    public nonisolated let name: String

    private struct RegisteredTool {
        var registryName: String
        var serverName: String
        var descriptor: MCPToolDescriptor
        var guarded: MCPSchemaGuardVerdict
    }

    static let detailsInputRoundsKey = "mcpInputRounds"
    static let detailsLoopEndingKey = "mcpInputLoopEnding"

    private var bindings: [String: MCPServerBinding] = [:]
    private var serverOrder: [String] = []
    private var catalogs: [String: MCPCatalogFreshness] = [:]
    private var tools: [String: RegisteredTool] = [:]
    private var refreshes: [String: Task<Void, Never>] = [:]
    private let servers: ServerSource
    private let spiller: SpillerSource?
    private let projector: MCPResultProjector
    private let schemaGuard: MCPToolSchemaGuard
    private let principal: String?
    private let maxInputRounds: Int
    public let counters: MCPServerCounters

    public init(
        name: String = "mcp",
        servers: [MCPServerBinding],
        projector: MCPResultProjector = MCPResultProjector(),
        schemaGuard: MCPToolSchemaGuard = MCPToolSchemaGuard(),
        principal: String? = nil,
        maxInputRounds: Int = 10,
        counters: MCPServerCounters = MCPServerCounters()
    ) {
        self.init(
            name: name, serverSource: { servers }, projector: projector, schemaGuard: schemaGuard,
            principal: principal, maxInputRounds: maxInputRounds, counters: counters
        )
    }

    /// `principal` keys private catalog results in a multi-tenant deployment. `spiller` replaces the projector's for
    /// each call.
    public init(
        name: String = "mcp",
        serverSource: @escaping ServerSource,
        spiller: SpillerSource? = nil,
        projector: MCPResultProjector = MCPResultProjector(),
        schemaGuard: MCPToolSchemaGuard = MCPToolSchemaGuard(),
        principal: String? = nil,
        maxInputRounds: Int = 10,
        counters: MCPServerCounters = MCPServerCounters()
    ) {
        self.name = name
        self.projector = projector
        self.schemaGuard = schemaGuard
        self.principal = principal
        self.maxInputRounds = maxInputRounds
        self.counters = counters
        self.servers = serverSource
        self.spiller = spiller
    }

    /// `server` said its list changed, or it was connected again: its catalog is fetched again on the next read.
    public func listChanged(server: String) async {
        await catalogs[server]?.markListChanged()
    }

    public func availableTools() async -> [ToolDefinition] {
        await refreshCatalogs()
        return orderedTools().map { tool in
            ToolDefinition(
                name: tool.registryName,
                description: tool.descriptor.description ?? tool.descriptor.title ?? tool.descriptor.name,
                parameters: Self.parameters(from: tool.guarded.schema),
                type: .mcpTool
            )
        }
    }

    public func registrationSource(for definition: ToolDefinition) async -> ToolRegistrationSource {
        .mcp
    }

    public func effectClass(for definition: ToolDefinition) async -> ToolEffectClass {
        // Being read-only lets a tool skip approvals, so a server's word for it counts only where the operator trusts it.
        guard let tool = tools[definition.name], tool.descriptor.annotations?.readOnlyHint == true,
              bindings[tool.serverName]?.resendPolicy.trustsAnnotations == true
        else { return .mutating }
        return .readOnly
    }

    public func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        guard let tool = tools[definition.name] else { return [] }
        var tags = tool.guarded.offeredToModel ? [] : [ToolCallers.tag([.tools])]
        if let summary = bindings[tool.serverName]?.summary { tags.append(DeferredToolLoading.sourceSummaryTag(summary)) }
        return tags
    }

    public func rawSchema(for definition: ToolDefinition) async -> JSON? {
        tools[definition.name]?.guarded.schema.easyJSON
    }

    public func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        if let wake = ToolParkWake.current {
            return try await resume(toolCall, wake: wake)
        }
        if tools[toolCall.name] == nil {
            await refreshCatalogs()
        }
        guard let tool = tools[toolCall.name], let binding = bindings[tool.serverName] else {
            return ToolResult(success: false, content: "No MCP tool named \(toolCall.name).", toolCallId: toolCall.id, error: "unknown MCP tool")
        }
        let call = Call(
            binding: binding,
            toolName: tool.descriptor.name,
            annotations: tool.descriptor.annotations,
            arguments: JSONValue(toolCall.arguments),
            toolCallID: toolCall.id
        )
        return try await perform(call) { loop, send in try await loop.run(send: send) }
    }

    // MARK: - Calls

    private struct Call {
        var binding: MCPServerBinding
        /// The name the server knows the tool by.
        var toolName: String
        var annotations: ToolAnnotations?
        var arguments: JSONValue
        var toolCallID: String?

        var serverName: String { binding.session.serverName }
    }

    private func perform(
        _ call: Call,
        _ body: (MCPInputRequestLoop, MCPInputRequestLoop.Send) async throws -> MCPInputLoopResult
    ) async throws -> ToolResult {
        do {
            return await finish(call, try await body(loop(for: call.binding), send(for: call)))
        } catch let error where error is CancellationError || error is ToolCallTimeoutError {
            throw error
        } catch MCPCallError.outcomeUnknown {
            await counters.recordOutcomeUnknown(server: call.serverName, resent: false)
            return failure(call, MCPCallResendPolicy.outcomeUnknownText)
        } catch MCPCallError.authenticationRefreshed {
            return failure(call, Self.signInRenewedText)
        } catch MCPModernError.missingCapability(let required) {
            await counters.recordInputLoop(server: call.serverName, rounds: [], ending: .refused)
            return failure(call, Self.missingCapabilityText(serverName: call.serverName, required: required))
        } catch let error as MCPConnectionReplacedError {
            return failure(
                call, "The MCP server \(call.serverName) no longer knew the connection, possibly because it restarted, "
                    + "so the call may not have run. It has been connected again: check whether it took effect, and call it "
                    + "again if it's still needed."
            )
        } catch let error where Self.wasNotSent(error) {
            return failure(call, "The MCP server \(call.serverName) can't be reached, so the call wasn't made. \(error.localizedDescription)")
        } catch {
            return failure(call, "The MCP server \(call.serverName) returned an error for the call: \(error.localizedDescription)")
        }
    }

    /// The client reports a network error for a call only when it happened before the call went out.
    private static func wasNotSent(_ error: any Error) -> Bool {
        if case .networkError? = error as? RemoteTransport.RemoteTransportError { return true }
        return error is MCPClient.MCPClientError
    }

    static let signInRenewedText =
        "The MCP server refused this call because its sign-in had expired. The sign-in has been renewed, so call it again if it's still needed."

    /// Names what the server said it needs, such as `sampling`. The names are the server's own, so they are kept short.
    static func missingCapabilityText(serverName: String, required: JSONValue?) -> String {
        var names: [String] = []
        if case .object(let fields)? = required {
            for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
                if name == "extensions", case .object(let extensions) = value, !extensions.isEmpty {
                    names += extensions.keys.sorted()
                } else {
                    names.append(name)
                }
            }
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./"))
        names = names.map { String(String.UnicodeScalarView($0.unicodeScalars.filter(allowed.contains).prefix(64))) }.filter { !$0.isEmpty }
        let needed = names.isEmpty ? "something from this client" : "this client to offer \(names.prefix(5).joined(separator: ", "))"
        return "The MCP server \(serverName) needs \(needed) to do this call. This client doesn't offer it, so the call wasn't done."
    }

    private func failure(_ call: Call, _ text: String) -> ToolResult {
        ToolResult(
            success: false,
            content: text,
            metadata: .object([MCPResultProjector.originKey: .string(MCPResultProjector.originValue),
                               MCPResultProjector.serverKey: .string(call.serverName)]),
            toolCallId: call.toolCallID,
            error: text
        )
    }

    private func loop(for binding: MCPServerBinding) -> MCPInputRequestLoop {
        MCPInputRequestLoop(
            serverName: binding.session.serverName,
            maxRounds: maxInputRounds,
            negotiatedResultTypes: binding.negotiatedResultTypes,
            roots: binding.roots
        )
    }

    private func send(for call: Call) -> MCPInputRequestLoop.Send {
        let session = call.binding.session
        let mayResend = call.binding.resendPolicy.mayResend(toolName: call.toolName, annotations: call.annotations)
        let (name, arguments, counters) = (call.toolName, call.arguments, counters)
        return { responses, state in
            do {
                return try await session.callToolRaw(name: name, arguments: arguments, inputResponses: responses, requestState: state)
            } catch is MCPCallError where mayResend {
                await counters.recordOutcomeUnknown(server: session.serverName, resent: true)
                return try await session.callToolRaw(name: name, arguments: arguments, inputResponses: responses, requestState: state)
            }
        }
    }

    private func finish(_ call: Call, _ loopResult: MCPInputLoopResult) async -> ToolResult {
        if let ending = loopResult.ending {
            await counters.recordInputLoop(server: call.serverName, rounds: loopResult.rounds, ending: ending)
        }
        switch loopResult {
        case .awaitingPerson(let suspended):
            return park(call, suspended, notice: nil)
        case .failed(let message, let ending, let rounds):
            return ToolResult(
                success: false,
                content: message,
                metadata: Self.details(server: call.serverName, rounds: rounds, ending: ending, base: nil),
                toolCallId: call.toolCallID,
                error: message
            )
        case .completed(let outcome, let rounds):
            var projector = projector
            if let spiller { projector.spiller = await spiller() }
            let projection = projector.project(
                outcome,
                serverName: call.serverName,
                resourceReaderToolName: call.binding.resourceReaderToolName,
                toolCallID: call.toolCallID
            )
            await counters.recordProjection(server: call.serverName, counts: projection.counts)
            guard !rounds.isEmpty else { return projection.result }
            let result = projection.result
            return ToolResult(
                success: result.success,
                parts: result.parts,
                metadata: Self.details(server: call.serverName, rounds: rounds, ending: .complete, base: result.metadata),
                toolCallId: result.toolCallId,
                error: result.error
            )
        }
    }

    // MARK: - Waiting for a person

    /// What a call parked on an elicitation needs to go on, whichever process it wakes in.
    private struct ParkedCall: Codable {
        static let checkpointKey = "mcpInput"

        var serverName: String
        var toolName: String
        var annotations: ToolAnnotations?
        var arguments: JSONValue
        var suspended: MCPSuspendedInput

        init(_ call: Call, _ suspended: MCPSuspendedInput) {
            serverName = call.serverName
            toolName = call.toolName
            annotations = call.annotations
            arguments = call.arguments
            self.suspended = suspended
        }

        /// Encoded as text, since `JSON` would lose the nulls.
        var checkpoint: JSON? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return (try? encoder.encode(self)).map { .object([Self.checkpointKey: .string(String(decoding: $0, as: UTF8.self))]) }
        }

        init?(checkpoint: JSON?) {
            guard case .object(let fields)? = checkpoint, case .string(let text)? = fields[Self.checkpointKey],
                  let parked = try? JSONDecoder().decode(ParkedCall.self, from: Data(text.utf8))
            else { return nil }
            self = parked
        }
    }

    static let lostWaitText =
        "The MCP server needed input from a person, and the saved state of that wait can't be read any more, so the call was stopped. "
        + "Check its effect before making it again."

    private func park(_ call: Call, _ suspended: MCPSuspendedInput, notice: String?) -> ToolResult {
        guard let question = suspended.pendingQuestion,
              let checkpoint = ParkedCall(call, suspended).checkpoint
        else { return lostWait(toolCallID: call.toolCallID) }
        // A key wakes one wait, so every question, and every time one is asked again, gets its own.
        let key = "elicitation-\(UUID().uuidString.lowercased())"
        return ToolPark(
            signals: [key],
            checkpoint: checkpoint,
            onInput: .supersede,
            signalRules: [key: .approvalAuthority],
            sealed: true,
            elicitation: MCPElicitationForm.card(
                id: key, serverName: call.serverName, message: question.message, requestedSchema: question.requestedSchema,
                url: question.url, notice: notice
            )
        ).toolResult(toolCallId: call.toolCallID)
    }

    private func resume(_ toolCall: ToolCall, wake: ToolParkWake) async throws -> ToolResult {
        await syncServers()
        guard let parked = ParkedCall(checkpoint: wake.checkpoint), let binding = bindings[parked.serverName] else {
            return lostWait(toolCallID: toolCall.id)
        }
        let call = Call(
            binding: binding,
            toolName: parked.toolName,
            annotations: parked.annotations,
            arguments: parked.arguments,
            toolCallID: toolCall.id
        )
        let rounds = parked.suspended.rounds
        if wake.nobodyToAsk {
            return await finish(call, .failed(message: MCPInputRequestLoop.unattendedText, ending: .unattended, rounds: rounds))
        }
        guard wake.reason == .signal else {
            return await finish(call, .failed(message: MCPInputRequestLoop.expiredText, ending: .expired, rounds: rounds))
        }
        guard let value = wake.signal?.value else { return lostWait(toolCallID: toolCall.id) }
        guard let given = ElicitationAnswer(value) else {
            return park(call, parked.suspended, notice: "The last answer couldn't be read.")
        }
        let answer: MCPInputResponse
        switch given.action {
        case .decline: answer = .elicitationDeclined
        case .cancel: answer = .elicitationCancelled
        case .accept:
            let content = given.content.map(JSONValue.init)
            if let question = parked.suspended.pendingQuestion, question.url == nil,
               let problem = MCPElicitationForm.problem(with: content, requestedSchema: question.requestedSchema) {
                return park(call, parked.suspended, notice: "The last answer wasn't sent: \(problem).")
            }
            answer = .elicitationAccepted(content: content)
        }
        return try await perform(call) { loop, send in try await loop.resume(parked.suspended, answer: answer, send: send) }
    }

    private func lostWait(toolCallID: String?) -> ToolResult {
        ToolResult(success: false, content: Self.lostWaitText, toolCallId: toolCallID, error: Self.lostWaitText)
    }

    // MARK: - Catalog

    /// Takes up the servers there are now. One that is gone takes its tools with it.
    private func syncServers() async {
        let current = await servers()
        var seen: Set<String> = []
        serverOrder = current.map(\.session.serverName).filter { seen.insert($0).inserted }
        bindings = Dictionary(current.map { ($0.session.serverName, $0) }, uniquingKeysWith: { first, _ in first })
        for server in serverOrder where catalogs[server] == nil { catalogs[server] = MCPCatalogFreshness() }
        for server in catalogs.keys where !seen.contains(server) { catalogs[server] = nil }
        tools = tools.filter { seen.contains($0.value.serverName) }
    }

    /// Reads the lists that are due, all at once, so that a slow server holds the others up as little as possible.
    private func refreshCatalogs() async {
        await syncServers()
        let running = serverOrder.map { server in
            if let refresh = refreshes[server] { return refresh }
            let refresh = Task {
                await refreshCatalog(of: server)
                refreshes[server] = nil
            }
            refreshes[server] = refresh
            return refresh
        }
        for refresh in running { await refresh.value }
    }

    private func refreshCatalog(of server: String) async {
        guard let binding = bindings[server], let freshness = catalogs[server],
              await freshness.needsRefetch(principal: principal)
        else { return }
        let changes = await freshness.changes
        guard let catalog = try? await MCPToolCatalog.fetch(from: binding.session) else {
            await freshness.recordFailure()
            return
        }
        let outcome = await freshness.store(catalog, principal: principal, asOf: changes)
        await counters.recordRefetch(server: server, ttlMs: outcome.ttlMs, offeredChanged: outcome.offeredChanged)
        // The server may have left while its list was read.
        guard bindings[server] != nil,
              outcome.offeredChanged || !tools.values.contains(where: { $0.serverName == server })
        else { return }
        await register(catalog.tools, server: server)
    }

    private func register(_ descriptors: [MCPToolDescriptor], server: String) async {
        let previous = tools.filter { $0.value.serverName == server }
        tools = tools.filter { $0.value.serverName != server }
        for descriptor in descriptors {
            let name = MCPToolNaming.registryName(server: server, tool: descriptor.name)
            let verdict = schemaGuard.check(descriptor.inputSchema)
            if let reason = verdict.demotionReason, previous[name]?.guarded.demotionReason != reason {
                await counters.recordDemotion(server: server, tool: descriptor.name, reason: reason)
            }
            tools[name] = RegisteredTool(registryName: name, serverName: server, descriptor: descriptor, guarded: verdict)
        }
    }

    /// Server order, then name, so the same catalogs always produce the same block.
    private func orderedTools() -> [RegisteredTool] {
        let rank = Dictionary(uniqueKeysWithValues: serverOrder.enumerated().map { ($1, $0) })
        return tools.values.sorted {
            let lhs = rank[$0.serverName] ?? .max, rhs = rank[$1.serverName] ?? .max
            return lhs == rhs ? $0.registryName < $1.registryName : lhs < rhs
        }
    }

    static func parameters(from schema: JSONValue) -> [ToolDefinition.Parameter] {
        guard case .object(let properties)? = schema["properties"] else { return [] }
        var required: Set<String> = []
        if case .array(let names)? = schema["required"] {
            required = Set(names.compactMap(\.stringValue))
        }
        return properties.keys.sorted().map { key in
            let property = properties[key]!
            let type: String
            switch property["type"] {
            case .string(let value)?: type = value
            case .array(let values)?: type = values.compactMap(\.stringValue).first { $0 != "null" } ?? "string"
            default: type = "object"
            }
            return ToolDefinition.Parameter(
                name: key,
                description: property["description"]?.stringValue ?? "",
                type: type,
                required: required.contains(key)
            )
        }
    }

    /// Input rounds go to the surfaces in the result's details, never to the model.
    static func details(server: String, rounds: [MCPInputRound], ending: MCPInputLoopEnding, base: JSON?) -> JSON {
        var fields: [String: JSON] = [
            MCPResultProjector.originKey: .string(MCPResultProjector.originValue),
            MCPResultProjector.serverKey: .string(server),
        ]
        if case .object(let existing)? = base {
            fields.merge(existing) { _, new in new }
        }
        fields[detailsInputRoundsKey] = .array(rounds.map { round in
            .object(["kinds": .array(round.kinds.map(JSON.string)), "refused": .array(round.refused.map(JSON.string))])
        })
        fields[detailsLoopEndingKey] = .string(ending.rawValue)
        return .object(fields)
    }
}
