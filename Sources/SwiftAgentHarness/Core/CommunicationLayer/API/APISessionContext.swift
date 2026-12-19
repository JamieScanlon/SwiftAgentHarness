import Foundation

/// Task-local client discriminator for REST/WebSocket handlers (see ``ClientSessionMiddleware``).
enum APISessionContext {
    /// When non-nil, restricts ``apiCurrentConversationID`` / implicit send routing to this client's selection ledger row.
    /// When nil (middleware absent), ``HarnessRuntimeSession`` uses ``ClientSessionKey.implicitSharedNamespace``.
    @TaskLocal public static var connectionNamespace: UUID?

    /// Multi-tenant authenticated principal for REST/WebSocket (see ``ClientSessionMiddleware`` and validated Bearer JWT on WS upgrade).
    /// When ``TenancyPolicySettings/requireAuthenticatedOwnerOnMutations`` is enabled, mutations require this to be non-nil.
    @TaskLocal public static var authenticatedOwnerAccountID: UUID?

    /// The enrolled device this request or connection signed in as.
    @TaskLocal public static var device: DeviceSessionIdentity?

    /// True while a Vapor REST handler is actively serving a request (suppresses nested embedded loopback).
    @TaskLocal public static var servingRESTRequest: Bool = false

    /// Who a decision on this request counts as: the authenticated account, or the host's own user when the API runs
    /// without accounts. `unverifiedLabel` is the name the client sent, if any.
    static func approvalDecider(
        unverifiedLabel: String? = nil,
        verification: ApprovingDevice.Verification? = nil
    ) -> ApprovalDeciderIdentity {
        ApprovalDeciderIdentity(
            principal: authenticatedOwnerAccountID.map(ApprovalPrincipal.account) ?? .host,
            unverifiedLabel: unverifiedLabel,
            device: device.map { ApprovingDevice(deviceId: $0.deviceId, verification: verification) }
        )
    }
}
