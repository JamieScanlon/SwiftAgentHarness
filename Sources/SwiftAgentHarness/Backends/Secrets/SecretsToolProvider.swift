import EasyJSON
import Foundation
import SwiftAgentKit

/// `secrets_list`, `secrets_request` and `secrets_delete`. None takes or returns a value.
struct SecretsToolProvider: ToolProvider, ToolDescriptorHinting {
    static let listToolName = "secrets_list"
    static let requestToolName = "secrets_request"
    static let deleteToolName = "secrets_delete"
    /// Above this many destinations the result gives counts instead of the lists.
    static let maximumListedDestinations = 20

    let service: SecretsService
    /// The run behind the current tool call, or nil outside a run.
    let runContext: @Sendable () async -> SecretRunContext?

    var name: String { "Secrets" }

    var descriptorHintsByToolName: [String: ToolDescriptorHints] {
        [
            Self.listToolName: ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable),
            Self.requestToolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly),
            Self.deleteToolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly),
        ]
    }

    func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        switch definition.name {
        case Self.requestToolName:
            return [ToolCallers.tag([.model])]
        case Self.deleteToolName:
            return [ToolPolicyTag(rawValue: "requiresApproval"), ToolPolicyTag(rawValue: "human-only")]
        default:
            return []
        }
    }

    func availableTools() async -> [ToolDefinition] {
        var tools = [
            ToolDefinition(
                name: Self.listToolName,
                description: "List the stored secrets you can use: names, kinds, destination hosts and page origins, login identifiers, and when each last changed. Never returns a value. Check here before requesting a credential.",
                parameters: [],
                type: .function
            ),
            ToolDefinition(
                name: Self.deleteToolName,
                description: "Delete a stored secret by name. The person is always asked first. Deleted entries can be restored by an operator for 30 days.",
                parameters: [.init(name: "name", description: "The secret's name, as secrets_list shows it.", type: "string", required: true)],
                type: .function
            ),
        ]
        if !(ConversationScope.current?.isSubAgent ?? false) {
            tools.insert(
                ToolDefinition(
                    name: Self.requestToolName,
                    description: "Ask the person to enter a credential in a masked prompt. You never see the value. Use it only when the current task needs a credential that secrets_list doesn't show, for example after a 401 or on a sign-in page with no saved login. Propose an UPPER_SNAKE_CASE name, say why you need it, and propose exact destinations: hosts for HTTPS calls your commands make, origins for page sign-ins. The person can edit them. First check that something can use it: commands get a placeholder that the egress proxy swaps in for HTTPS requests to bound hosts, which doesn't cover SSH or sudo passwords. The call blocks until the person answers, skips or the timeout passes. Never ask for a credential in chat, and never put one into a command, argument, URL or message. When it is stored, retry in a new command, because processes already running don't get it.",
                    parameters: [
                        .init(name: "name", description: "UPPER_SNAKE_CASE name; also the environment variable commands read, e.g. STRIPE_API_KEY.", type: "string", required: true),
                        .init(name: "reason", description: "One sentence the person sees: what you'll use it for.", type: "string", required: true),
                        .init(name: "hosts", description: "Exact HTTPS hosts the credential may be sent to, e.g. [\"api.stripe.com\"]. No wildcards.", type: "array", required: false),
                        .init(name: "origins", description: "Exact page origins it may be filled into, e.g. [\"https://dashboard.stripe.com\"].", type: "array", required: false),
                        .init(name: "timeout_seconds", description: "How long to wait for an answer, 30–3600. Default 900.", type: "number", required: false),
                    ],
                    type: .function
                ),
                at: 1
            )
        }
        return tools
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        guard let context = await runContext() else {
            return Self.failure(toolCall, "Secrets are only available inside a run.")
        }
        switch toolCall.name {
        case Self.listToolName:
            return await list(toolCall, context: context)
        case Self.requestToolName:
            return await request(toolCall, context: context)
        case Self.deleteToolName:
            return await delete(toolCall, context: context)
        default:
            return Self.failure(toolCall, "Unknown secrets tool \(toolCall.name).")
        }
    }

    private func list(_ toolCall: ToolCall, context: SecretRunContext) async -> ToolResult {
        do {
            let metas = try await service.list(owner: context.owner)
            let entries: [JSON] = metas.map { meta in
                var object: [String: JSON] = [
                    "name": .string(meta.name),
                    "kind": .string(meta.kind.rawValue),
                    "hosts": .array(meta.bindings.hosts.map(JSON.string)),
                    "origins": .array(meta.bindings.origins.map(JSON.string)),
                    "version": .string(meta.version),
                    "updatedAt": .string(ISO8601DateFormatter().string(from: meta.updatedAt)),
                ]
                if let form = meta.form { object["form"] = .string(form.rawValue) }
                if let identifier = meta.loginIdentifier { object["loginIdentifier"] = .string(identifier) }
                if !meta.aliases.isEmpty { object["aliases"] = .array(meta.aliases.map(JSON.string)) }
                return .object(object)
            }
            return Self.success(toolCall, .object(["secrets": .array(entries)]), summary: metas.isEmpty ? "No secrets are stored." : "\(metas.count) secret(s): \(metas.map(\.name).joined(separator: ", ")).")
        } catch {
            return Self.failure(toolCall, String(describing: (error as? SecretStoreError) ?? .backendFailure))
        }
    }

    private func request(_ toolCall: ToolCall, context: SecretRunContext) async -> ToolResult {
        guard let name = Self.string(toolCall.arguments, "name"), let reason = Self.string(toolCall.arguments, "reason") else {
            return Self.failure(toolCall, "secrets_request needs a name and a reason.")
        }
        let outcome = await service.request(
            name: name,
            reason: reason,
            hosts: Self.strings(toolCall.arguments, "hosts"),
            origins: Self.strings(toolCall.arguments, "origins"),
            timeoutSeconds: Self.number(toolCall.arguments, "timeout_seconds"),
            context: context
        )
        switch outcome {
        case .stored(let ref, let hosts, let origins, let refreshFailure):
            var payload: [String: JSON] = [
                "status": .string("stored"),
                "ref": .object(["source": .string(ref.source), "provider": .string(ref.provider), "id": .string(ref.id)]),
            ]
            if let hosts, let origins {
                payload["currentPolicy"] = hosts.count + origins.count > Self.maximumListedDestinations
                    ? .object(["omitted": .object(["hostCount": .integer(hosts.count), "originCount": .integer(origins.count)])])
                    : .object(["hosts": .array(hosts.map(JSON.string)), "origins": .array(origins.map(JSON.string))])
            }
            var guidance = "Stored as \(ref.id). Retry in a new command; processes already running don't get it."
            if hosts == nil { guidance += " The current destinations couldn't be read, so don't claim any." }
            if let refreshFailure {
                payload["refreshFailure"] = .string(refreshFailure)
                guidance += " " + refreshFailure
            }
            payload["guidance"] = .string(guidance)
            return Self.success(toolCall, .object(payload), summary: guidance)
        case .noAnswer(let guidance):
            return Self.success(toolCall, .object(["status": .string("no_answer"), "guidance": .string(guidance)]), summary: guidance)
        case .cancelled(let guidance):
            return Self.success(toolCall, .object(["status": .string("cancelled"), "guidance": .string(guidance)]), summary: guidance)
        case .unavailable(let guidance):
            return Self.success(toolCall, .object(["status": .string("unavailable"), "guidance": .string(guidance)]), summary: guidance)
        }
    }

    private func delete(_ toolCall: ToolCall, context: SecretRunContext) async -> ToolResult {
        guard let name = Self.string(toolCall.arguments, "name") else { return Self.failure(toolCall, "secrets_delete needs a name.") }
        do {
            try await service.delete(name: name, owner: context.owner, by: SecretPrincipal(kind: .human, id: "approved:\(context.conversationID.uuidString)"))
            return Self.success(toolCall, .object(["status": .string("deleted"), "name": .string(name)]), summary: "Deleted \(name).")
        } catch {
            return Self.failure(toolCall, String(describing: (error as? SecretStoreError) ?? .backendFailure))
        }
    }

    private static func success(_ toolCall: ToolCall, _ structured: JSON, summary: String) -> ToolResult {
        ToolResult(success: true, content: summary, metadata: .object(["source": .string("secrets"), "structuredOutput": structured]), toolCallId: toolCall.id)
    }

    private static func failure(_ toolCall: ToolCall, _ message: String) -> ToolResult {
        ToolResult(success: false, content: "", metadata: .object(["source": .string("secrets")]), toolCallId: toolCall.id, error: message)
    }

    private static func string(_ arguments: JSON, _ key: String) -> String? {
        guard case .object(let object) = arguments, case .string(let value)? = object[key] else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func strings(_ arguments: JSON, _ key: String) -> [String] {
        guard case .object(let object) = arguments, case .array(let values)? = object[key] else { return [] }
        return values.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
    }

    private static func number(_ arguments: JSON, _ key: String) -> Double? {
        guard case .object(let object) = arguments else { return nil }
        switch object[key] {
        case .integer(let value)?: return Double(value)
        case .double(let value)?: return value
        default: return nil
        }
    }
}

/// Exec's view of the secrets backend: one grant per approved process, from the calling run's snapshot.
struct SecretsExecEgressProvisioner: ExecEgressProvisioning {
    let service: SecretsService
    let runContext: @Sendable () async -> SecretRunContext?

    func provision(_ request: ExecEgressRequest) async throws -> ExecEgressProvision? {
        guard let context = await runContext() else { return nil }
        return try await service.provisionExec(request, context: context)
    }
}
