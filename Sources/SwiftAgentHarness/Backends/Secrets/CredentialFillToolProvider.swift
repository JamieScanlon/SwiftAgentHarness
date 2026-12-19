import EasyJSON
import Foundation
import SwiftAgentKit

/// `fill_credential`: writes a stored login, card, address or one-time code into the page a computer-use session is
/// on. The model names the secret; it never sees or types the value.
struct CredentialFillToolProvider: ToolProvider, ToolDescriptorHinting {
    static let toolName = "fill_credential"

    let session: ComputerUseSession
    let service: SecretsService
    let runContext: @Sendable () async -> SecretRunContext?

    var name: String { "CredentialFill" }

    var descriptorHintsByToolName: [String: ToolDescriptorHints] {
        [Self.toolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly, policyTags: [ComputerUseToolProvider.boundsOwnRunTimeTag, RiskClass.write.policyTag])]
    }

    /// Programs processing fetched content can't drive fills.
    func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        [ToolCallers.tag([.model]), ComputerUseToolProvider.boundsOwnRunTimeTag, RiskClass.write.policyTag]
    }

    func availableTools() async -> [ToolDefinition] {
        [
            ToolDefinition(
                name: Self.toolName,
                description: "Fill a stored login, card, address or one-time code into the current page's fields. You never see or type the value. The harness reads the page's origin itself and fills only if the secret is bound to that exact origin; card fills ask the person first. Filling doesn't submit: click the submit button afterwards. Use secrets_list to find names. If the page can't be filled (no origin, unbound, no matching field), use computer_handoff so the person signs in. Never type a password with computer_type.",
                parameters: [
                    .init(name: "handle", description: "The secret's name, e.g. GITHUB_LOGIN or store:GITHUB_LOGIN.", type: "string", required: true),
                    .init(name: "include_identifier", description: "For a login, also fill the username or email field. Default true.", type: "boolean", required: false),
                ],
                type: .function
            ),
        ]
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        guard case .object(let arguments) = toolCall.arguments, case .string(let rawHandle)? = arguments["handle"] else {
            return Self.result(toolCall, success: false, text: "handle is required.", structured: .object(["status": .string("refused")]))
        }
        let name = rawHandle.hasPrefix("store:") ? String(rawHandle.dropFirst(6)) : rawHandle
        let includeIdentifier: Bool = if case .boolean(let flag)? = arguments["include_identifier"] { flag } else { true }
        guard let context = await runContext() else {
            return Self.result(toolCall, success: false, text: "Fills are only available inside a run.", structured: .object(["status": .string("refused")]))
        }
        let service = self.service
        let source = CredentialFillSource(
            meta: { name in try await service.snapshot(for: context).metas.first { $0.name == name } },
            resolve: { name in try await service.resolve(name, in: service.snapshot(for: context), capability: .fillPath) },
            register: { value, name in await service.registerFilledField(value, name: name, owner: context.owner) }
        )
        switch await session.fillCredential(name: name, includeIdentifier: includeIdentifier, source: source) {
        case .filled(let result):
            var text = "Filled \(result.filled) field\(result.filled == 1 ? "" : "s") on \(result.origin)."
            if result.visibleValues { text += " The values are in plain fields and will be visible in screenshots." }
            if result.captureSuspended { text += " Screenshots are paused until the form is submitted or the page changes." }
            text += " Nothing was submitted."
            return Self.result(toolCall, success: true, text: text, structured: .object([
                "status": .string("filled"),
                "filled": .integer(result.filled),
                "identifierFilled": .boolean(result.identifierFilled),
                "origin": .string(result.origin),
                "visibleValues": .boolean(result.visibleValues),
                "captureSuspended": .boolean(result.captureSuspended),
            ]))
        case .refused(let reason):
            return Self.result(toolCall, success: false, text: reason, structured: .object(["status": .string("refused"), "reason": .string(reason)]))
        }
    }

    private static func result(_ toolCall: ToolCall, success: Bool, text: String, structured: JSON) -> ToolResult {
        ToolResult(
            success: success,
            content: text,
            metadata: .object(["source": .string("secrets"), ToolResultChannels.structuredOutputKey: structured]),
            toolCallId: toolCall.id,
            error: success ? nil : text
        )
    }
}
