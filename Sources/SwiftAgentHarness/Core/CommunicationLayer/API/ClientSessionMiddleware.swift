import Foundation
import Logging
import Vapor

private let clientSessionCookieName = "sah_client_session"
private let clientSessionHeaderName = "X-SAH-Client-Session"

/// Assigns ``APISessionContext/connectionNamespace`` for each `/api` request so implicit REST routes resolve the correct selection.
///
/// Priority: ``X-SAH-Client-Session`` header → ``sah_client_session`` cookie → mint a new UUID (Set-Cookie on response).
///
/// Browsers therefore isolate tabs **after** the first response carries distinct cookies per browser profile; clients needing
/// deterministic isolation without cookies should send ``X-SAH-Client-Session`` on every request (see docs / openapi).
struct ClientSessionMiddleware: AsyncMiddleware {
    private let logger: Logger
    private let accessTokenValidator: (any APIAccessTokenValidating)?
    private let localCallers: LocalCallerGate
    private let devices: @Sendable () async -> DeviceService?

    init(
        logger: Logger,
        accessTokenValidator: (any APIAccessTokenValidating)? = nil,
        localCallers: LocalCallerGate,
        devices: @escaping @Sendable () async -> DeviceService? = { nil }
    ) {
        self.logger = logger
        self.accessTokenValidator = accessTokenValidator
        self.localCallers = localCallers
        self.devices = devices
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let requestID = request.headers.first(name: "request-id")
            ?? request.headers.first(name: "x-request-id")
            ?? "unknown"
        logger.warning("ClientSessionMiddleware entered. method=\(request.method.rawValue) path=\(request.url.path) query=\(request.url.query ?? "") request-id=\(requestID)")
        let namespace: UUID
        if let raw = request.headers.first(name: clientSessionHeaderName)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = UUID(uuidString: raw) {
            namespace = parsed
        } else if let cookie = request.cookies[clientSessionCookieName],
                  let parsed = UUID(uuidString: cookie.string) {
            namespace = parsed
        } else {
            namespace = UUID()
        }

        let device: DeviceSessionIdentity?
        do {
            device = try await APIDeviceAuthentication.identity(from: request.headers, devices: devices)
        } catch let error as DeviceError {
            return APILayerDevicesModule.response(for: error)
        }
        let ownerUUID = device?.accountID ?? APISessionAuthenticatedOwnerResolver.resolve(
            from: request.headers,
            validator: accessTokenValidator
        )
        if device == nil, ownerUUID == nil, !request.isInProcess,
           !APIDeviceAuthentication.isOpenToAnyone(method: request.method, path: request.url.path) {
            switch localCallers.standing(headers: request.headers, path: request.url.path) {
            case .gatewayHost: request.isGatewayHost = true
            case .unauthenticated: break
            case nil: return APIDeviceAuthentication.missingCredential()
            }
        }

        let response = try await APISessionContext.$connectionNamespace.withValue(namespace) {
            try await APISessionContext.$authenticatedOwnerAccountID.withValue(ownerUUID) {
                try await APISessionContext.$device.withValue(device) {
                    try await next.respond(to: request)
                }
            }
        }

        let shouldAttachCookie =
            request.headers.first(name: clientSessionHeaderName) == nil
                && request.cookies[clientSessionCookieName] == nil

        if shouldAttachCookie {
            let copy = response
            copy.cookies[clientSessionCookieName] = HTTPCookies.Value(
                string: namespace.uuidString,
                expires: Date().addingTimeInterval(60 * 60 * 24 * 400),
                maxAge: nil,
                domain: nil,
                path: "/",
                isSecure: false,
                isHTTPOnly: true,
                sameSite: .lax
            )
            return copy
        }
        return response
    }
}
