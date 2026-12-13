import EasyJSON
import Foundation
import SwiftAgentKit

/// One connected server, as the provider routes calls to it.
public struct MCPServerBinding: Sendable {
    public var session: any MCPServerSession
    public var record: MCPServerConnectionRecord?
    public var resendPolicy: MCPCallResendPolicy
    /// The roots the operator configured for this server.
    public var roots: [MCPRoot]
    public var negotiatedResultTypes: Set<String>
    /// The tool that reads this server's resources, named in resource-link lines.
    public var resourceReaderToolName: String?

    public init(
        session: any MCPServerSession,
        record: MCPServerConnectionRecord? = nil,
        resendPolicy: MCPCallResendPolicy = MCPCallResendPolicy(),
        roots: [MCPRoot] = [],
        negotiatedResultTypes: Set<String> = [],
        resourceReaderToolName: String? = nil
    ) {
        self.session = session
        self.record = record
        self.resendPolicy = resendPolicy
        self.roots = roots
        self.negotiatedResultTypes = negotiatedResultTypes
        self.resourceReaderToolName = resourceReaderToolName
    }
}

/// Registers MCP tools through the harness's own Tool System, so every call is projected once where it enters the
/// harness: the input loop runs inside the dispatch, a call that may have run is never re-sent unless declared safe,
/// schemas are guarded at registration, and programs get `structuredContent` on their own channel.
public actor MCPHarnessToolProvider: ToolProvider {
    public nonisolated let name: String

    private struct RegisteredTool {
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
    private let projector: MCPResultProjector
    private let schemaGuard: MCPToolSchemaGuard
    private let elicitor: (any MCPElicitationAnswering)?
    private let principal: String?
    private let maxInputRounds: Int
    public let counters: MCPServerCounters

    /// `elicitor` is `nil` on runs with nobody present. `principal` keys private catalog results in a multi-tenant
    /// deployment.
    public init(
        name: String = "mcp",
        servers: [MCPServerBinding],
        projector: MCPResultProjector = MCPResultProjector(),
        schemaGuard: MCPToolSchemaGuard = MCPToolSchemaGuard(),
        elicitor: (any MCPElicitationAnswering)? = nil,
        principal: String? = nil,
        maxInputRounds: Int = 10,
        counters: MCPServerCounters = MCPServerCounters()
    ) {
        self.name = name
        self.projector = projector
        self.schemaGuard = schemaGuard
        self.elicitor = elicitor
        self.principal = principal
        self.maxInputRounds = maxInputRounds
        self.counters = counters
        for binding in servers {
            let server = binding.session.serverName
            guard bindings[server] == nil else { continue }
            bindings[server] = binding
            serverOrder.append(server)
            catalogs[server] = MCPCatalogFreshness()
        }
    }

    /// A `listChanged` notification from `server`: its catalog is fetched again on the next read.
    public func listChanged(server: String) async {
        await catalogs[server]?.markListChanged()
    }

    public func availableTools() async -> [ToolDefinition] {
        await refreshCatalogs()
        return orderedTools().map { tool in
            ToolDefinition(
                name: tool.descriptor.name,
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
        tools[definition.name]?.descriptor.annotations?.readOnlyHint == true ? .readOnly : .mutating
    }

    public func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        guard let tool = tools[definition.name], !tool.guarded.offeredToModel else { return [] }
        return [ToolCallers.tag([.tools])]
    }

    public func rawSchema(for definition: ToolDefinition) async -> JSON? {
        tools[definition.name]?.guarded.schema.json
    }

    public func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        if tools[toolCall.name] == nil {
            await refreshCatalogs()
        }
        guard let tool = tools[toolCall.name], let binding = bindings[tool.serverName] else {
            return ToolResult(success: false, content: "No MCP tool named \(toolCall.name).", toolCallId: toolCall.id, error: "unknown MCP tool")
        }
        let loop = MCPInputRequestLoop(
            maxRounds: maxInputRounds,
            negotiatedResultTypes: binding.negotiatedResultTypes,
            roots: binding.roots,
            elicitor: elicitor
        )
        let arguments = MCPValue(toolCall.arguments)
        let session = binding.session
        let toolName = tool.descriptor.name
        let mayResend = binding.resendPolicy.mayResend(toolName: toolName, annotations: tool.descriptor.annotations)
        let counters = counters
        let serverName = tool.serverName
        let send: MCPInputRequestLoop.Send = { responses, state in
            do {
                return try await session.callToolRaw(name: toolName, arguments: arguments, inputResponses: responses, requestState: state)
            } catch is MCPCallError where mayResend {
                await counters.recordOutcomeUnknown(server: serverName, resent: true)
                return try await session.callToolRaw(name: toolName, arguments: arguments, inputResponses: responses, requestState: state)
            }
        }
        let loopResult: MCPInputLoopResult
        do {
            loopResult = try await loop.run(serverName: tool.serverName, send: send)
        } catch is MCPCallError {
            await counters.recordOutcomeUnknown(server: tool.serverName, resent: false)
            return ToolResult(
                success: false,
                content: MCPCallResendPolicy.outcomeUnknownText,
                metadata: .object([MCPResultProjector.originKey: .string(MCPResultProjector.originValue),
                                   MCPResultProjector.serverKey: .string(tool.serverName)]),
                toolCallId: toolCall.id,
                error: MCPCallResendPolicy.outcomeUnknownText
            )
        }
        await counters.recordInputLoop(server: tool.serverName, rounds: loopResult.rounds, ending: loopResult.ending)
        switch loopResult {
        case .failed(let message, let ending, let rounds):
            return ToolResult(
                success: false,
                content: message,
                metadata: Self.details(server: tool.serverName, rounds: rounds, ending: ending, base: nil),
                toolCallId: toolCall.id,
                error: message
            )
        case .completed(let outcome, let rounds):
            let projection = projector.project(
                outcome,
                serverName: tool.serverName,
                resourceReaderToolName: binding.resourceReaderToolName,
                toolCallID: toolCall.id
            )
            await counters.recordProjection(server: tool.serverName, counts: projection.counts)
            guard !rounds.isEmpty else { return projection.result }
            let result = projection.result
            return ToolResult(
                success: result.success,
                parts: result.parts,
                metadata: Self.details(server: tool.serverName, rounds: rounds, ending: .complete, base: result.metadata),
                toolCallId: result.toolCallId,
                error: result.error
            )
        }
    }

    // MARK: - Catalog

    private func refreshCatalogs() async {
        for server in serverOrder {
            guard let binding = bindings[server], let freshness = catalogs[server] else { continue }
            guard await freshness.needsRefetch(principal: principal) else { continue }
            guard let catalog = try? await MCPToolCatalog.fetch(from: binding.session) else { continue }
            let outcome = await freshness.store(catalog, principal: principal)
            await counters.recordRefetch(server: server, ttlMs: outcome.ttlMs, offeredChanged: outcome.offeredChanged)
            guard outcome.offeredChanged || !tools.values.contains(where: { $0.serverName == server }) else { continue }
            await register(catalog.tools, server: server)
        }
    }

    private func register(_ descriptors: [MCPToolDescriptor], server: String) async {
        let previous = tools.filter { $0.value.serverName == server }
        tools = tools.filter { $0.value.serverName != server }
        for descriptor in descriptors {
            // The first server to offer a name keeps it.
            if let existing = tools[descriptor.name], existing.serverName != server { continue }
            let verdict = schemaGuard.check(descriptor.inputSchema)
            if let reason = verdict.demotionReason, previous[descriptor.name]?.guarded.demotionReason != reason {
                await counters.recordDemotion(server: server, tool: descriptor.name, reason: reason)
            }
            tools[descriptor.name] = RegisteredTool(serverName: server, descriptor: descriptor, guarded: verdict)
        }
    }

    /// Server order, then name, so the same catalogs always produce the same block.
    private func orderedTools() -> [RegisteredTool] {
        let rank = Dictionary(uniqueKeysWithValues: serverOrder.enumerated().map { ($1, $0) })
        return tools.values.sorted {
            let lhs = rank[$0.serverName] ?? .max, rhs = rank[$1.serverName] ?? .max
            return lhs == rhs ? $0.descriptor.name < $1.descriptor.name : lhs < rhs
        }
    }

    static func parameters(from schema: MCPValue) -> [ToolDefinition.Parameter] {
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
