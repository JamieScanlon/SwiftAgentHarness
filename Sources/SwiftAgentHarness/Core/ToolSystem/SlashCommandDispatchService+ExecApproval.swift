import Foundation

extension SlashCommandDispatchService {
    func runSlashApproveCommand(conversationID: UUID, args: String) async throws -> ChatStreamResponse {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try await deliverSyntheticSlashAssistantResponse(
                conversationID: conversationID,
                content: "Usage: /approve <approval-id> [always]"
            )
        }
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let approvalID = String(parts[0])
        // Accept the unified `allow-always` aliases (`always`, `durable`, ...).
        let durable = parts.count > 1 && ApprovalDecision.fromToken(String(parts[1])) == .allowAlways
        if let refusal = await refusalForCurrentDevice(approvalID: approvalID, approved: true) {
            return try await deliverSyntheticSlashAssistantResponse(conversationID: conversationID, content: refusal)
        }
        let resolverContext = await execApprovalResolverContext(conversationID: conversationID)
        let store = ExecApprovalStore.shared
        guard let resolution = await HarnessEmbeddedMutation.resolveExecApproval(
            approvalID: approvalID,
            approved: true,
            durable: durable,
            reason: nil,
            fallback: {
                await store.resolve(
                    id: approvalID,
                    scope: resolverContext.scope,
                    strictTenancy: resolverContext.strictTenancy,
                    ownerScope: resolverContext.ownerScope,
                    approved: true,
                    durable: durable
                )
            }
        ) else {
            return try await deliverSyntheticSlashAssistantResponse(
                conversationID: conversationID,
                content: "No pending exec approval found for id \(approvalID)."
            )
        }
        let message: String
        switch resolution {
        case .approved(let isDurable):
            message = isDurable
                ? "Exec approval \(approvalID) granted (always)."
                : "Exec approval \(approvalID) granted."
        case .denied(let reason):
            message = "Exec approval \(approvalID) denied: \(reason)"
        }
        return try await deliverSyntheticSlashAssistantResponse(
            conversationID: conversationID,
            content: message
        )
    }

    func runSlashDenyCommand(conversationID: UUID, args: String) async throws -> ChatStreamResponse {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return try await deliverSyntheticSlashAssistantResponse(
                conversationID: conversationID,
                content: "Usage: /deny <approval-id> [reason]"
            )
        }
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let approvalID = String(parts[0])
        let reason = parts.count > 1
            ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            : "denied via slash command"
        if let refusal = await refusalForCurrentDevice(approvalID: approvalID, approved: false) {
            return try await deliverSyntheticSlashAssistantResponse(conversationID: conversationID, content: refusal)
        }
        let resolverContext = await execApprovalResolverContext(conversationID: conversationID)
        let store = ExecApprovalStore.shared
        guard let resolution = await HarnessEmbeddedMutation.resolveExecApproval(
            approvalID: approvalID,
            approved: false,
            durable: false,
            reason: reason,
            fallback: {
                await store.resolve(
                    id: approvalID,
                    scope: resolverContext.scope,
                    strictTenancy: resolverContext.strictTenancy,
                    ownerScope: resolverContext.ownerScope,
                    approved: false,
                    reason: reason
                )
            }
        ) else {
            return try await deliverSyntheticSlashAssistantResponse(
                conversationID: conversationID,
                content: "No pending exec approval found for id \(approvalID)."
            )
        }
        let message: String
        switch resolution {
        case .denied(let denyReason):
            message = "Exec approval \(approvalID) denied: \(denyReason)"
        case .approved:
            message = "Exec approval \(approvalID) was already approved."
        }
        return try await deliverSyntheticSlashAssistantResponse(
            conversationID: conversationID,
            content: message
        )
    }

    /// Why the device the command came from may not decide; `nil` when it may. These approvals all leave the sandbox.
    private func refusalForCurrentDevice(approvalID: String, approved: Bool) async -> String? {
        guard let device = APISessionContext.device else { return nil }
        do {
            try await deps.devices.authorizeDecision(
                by: ApprovingDevice(deviceId: device.deviceId), over: .elevated, approvalID: approvalID, approved: approved
            )
            return nil
        } catch {
            return "Approval \(approvalID) is still open. This device can't decide it: \((error as? DeviceError)?.message ?? "its record couldn't be read")."
        }
    }

    /// Scope / tenancy / owner triple a surface needs to call
    /// ``ExecApprovalInbound/resolve(approvalID:actionID:scope:strictTenancy:ownerScope:store:reason:)``.
    /// Internal rather than private so in-process surfaces can resolve a decision without
    /// reimplementing tenancy resolution.
    func execApprovalResolverContext(conversationID: UUID) async -> (
        scope: ExecApprovalScope,
        strictTenancy: Bool,
        ownerScope: UUID?
    ) {
        let conversation = await deps.persistenceDomain.modelConversation(id: conversationID)
        let strictTenancy = tenancyPolicy.requireAuthenticatedOwnerOnMutations
        let ownerScope = ToolConversationAccessPolicy.resolveOwnerScope(
            strictTenancy: strictTenancy,
            authenticatedOwnerAccountID: APISessionContext.authenticatedOwnerAccountID,
            callerConversation: conversation,
            registryOwnerAccountID: nil
        )
        return (
            scope: ExecApprovalScope(
                conversationID: conversationID,
                ownerAccountID: conversation?.ownerAccountID
            ),
            strictTenancy: strictTenancy,
            ownerScope: ownerScope
        )
    }
}
