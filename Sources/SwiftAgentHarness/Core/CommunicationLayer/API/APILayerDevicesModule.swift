import Foundation
import Vapor

/// The device service with what the API needs beside it.
struct DevicesAPIService: Sendable {
    let service: DeviceService
    let connections: DeviceConnections
    let openWork: @Sendable (_ deviceID: String) async throws -> DeviceOpenWork
}

/// Reads the device behind a request or a WebSocket upgrade.
enum APIDeviceAuthentication {
    /// `nil` when the request carries no device token. A token that no longer works throws, so a revoked or lapsed
    /// device hears about it instead of being treated as an anonymous caller.
    static func identity(
        from headers: HTTPHeaders,
        devices: @Sendable () async -> DeviceService?
    ) async throws -> DeviceSessionIdentity? {
        guard let token = APISessionAuthenticatedOwnerResolver.parseBearerToken(from: headers),
              DeviceService.isDeviceToken(token)
        else { return nil }
        guard let service = await devices() else { throw DeviceError.unavailable }
        return try await service.authenticate(token: token)
    }

    /// What a device without a token can call: presenting a code, and signing in with its key.
    static func isOpenToAnyone(method: HTTPMethod, path: String) -> Bool {
        guard method == .POST else { return false }
        return ["/api/devices/enroll", "/api/devices/pairings/claim", "/api/devices/sign-in", "/api/devices/sign-in/challenge"].contains(path)
    }

    /// Who opens a WebSocket, or the response that refuses it.
    static func webSocketCaller(
        _ req: Request,
        localCallers: LocalCallerGate,
        validator: (any APIAccessTokenValidating)?,
        devices: @Sendable () async -> DeviceService?
    ) async -> Result<DeviceSessionIdentity?, RefusedUpgrade> {
        do {
            if let device = try await identity(from: req.headers, devices: devices) { return .success(device) }
        } catch {
            return .failure(RefusedUpgrade(response: APILayerDevicesModule.response(for: error as? DeviceError ?? .unavailable)))
        }
        let account = APISessionAuthenticatedOwnerResolver.resolve(from: req.headers, validator: validator)
        if account == nil, !req.isInProcess, localCallers.standing(headers: req.headers, path: req.url.path) == nil {
            return .failure(RefusedUpgrade(response: missingCredential()))
        }
        return .success(nil)
    }

    struct RefusedUpgrade: Error {
        let response: Response
    }

    static func missingCredential() -> Response {
        APILayerDevicesModule.errorResponse(
            status: .unauthorized,
            code: "CredentialRequired",
            message: "This Gateway only answers signed-in devices and accounts"
        )
    }
}

/// The owner's devices: pairing a new one, signing in, and revoking.
///
/// - `POST /devices/enroll` enrolls the first device with the code the Gateway showed on its own machine, from there.
/// - `POST /devices/pairings` starts a pairing from a trusted device and returns its code.
/// - `POST /devices/pairings/claim` presents the code from the new device, with proof of its key.
/// - `GET /devices/pairings/{id}` shows the device that claimed it; `POST …/confirm` enrolls it; `DELETE` drops it.
/// - `POST /devices/sign-in/challenge`, then `POST /devices/sign-in`, trade a signature for a short-lived token.
/// - `GET /devices`, `PATCH /devices/{id}`, `DELETE /devices/{id}`, `GET /devices/{id}/work`, `GET /devices/{id}/health`.
/// - `DELETE /devices/sessions/{id}` ends one sign-in.
struct APILayerDevicesModule: APILayerRESTEndpointModule {
    let moduleName: String = "devices"

    private struct PairingResponse: Encodable {
        var pairingId: String
        var code: String
        var expiresAt: Date
    }

    private struct ClaimBody: Content {
        var code: String
        var name: String
        var `class`: DeviceClass
        var publicKey: DevicePublicKey
        var signature: String
    }

    private struct PendingResponse: Encodable {
        var pairingId: String
        /// Absent until a device has presented the code.
        var device: DeviceService.PairingClaim?
    }

    private struct ConfirmBody: Content {
        /// What the person saw on the new device's screen; the pairing is refused when it isn't this device.
        var fingerprint: String
        var grants: DeviceGrants?
    }

    private struct ChallengeBody: Content {
        var deviceId: String
    }

    private struct SignInBody: Content {
        var deviceId: String
        var challenge: String
        var signature: String
        /// The session to issue a fresh token for; absent to open a new one.
        var sessionId: String?
    }

    private struct DeviceResponse: Encodable {
        var device: DeviceRecord
        var presence: DevicePresence
        var sessions: [DeviceSessionRecord]
    }

    private struct ListResponse: Encodable {
        var devices: [DeviceResponse]
    }

    private struct UpdateBody: Content {
        var name: String?
        var grants: DeviceGrants?
    }

    func registerRoutes(on api: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        let devicesPath = api.grouped("devices")
        registerPairing(on: devicesPath, dependencies: dependencies)
        registerSignIn(on: devicesPath, dependencies: dependencies)

        devicesPath.get { req async -> Response in
            await Self.respond(dependencies) { devices in
                let principal = try Self.principal(of: req)
                var entries: [DeviceResponse] = []
                for device in try await devices.service.devices(principal: principal) {
                    entries.append(DeviceResponse(
                        device: device,
                        presence: await devices.connections.presence(of: device.deviceId),
                        sessions: try await devices.service.sessions(deviceID: device.deviceId)
                    ))
                }
                return Self.json(ListResponse(devices: entries))
            }
        }

        devicesPath.patch(":deviceId") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let body: UpdateBody = try Self.body(of: req)
                return Self.json(try await devices.service.updateDevice(
                    try Self.parameter("deviceId", of: req), name: body.name, grants: body.grants, by: try Self.authority(of: req)
                ))
            }
        }

        devicesPath.delete(":deviceId") { req async -> Response in
            await Self.respond(dependencies) { devices in
                try await devices.service.revokeDevice(try Self.parameter("deviceId", of: req), principal: try Self.managingPrincipal(of: req))
                return Response(status: .noContent)
            }
        }

        devicesPath.get(":deviceId", "work") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let id = try Self.parameter("deviceId", of: req)
                let principal = try Self.principal(of: req)
                guard try await devices.service.device(id)?.principal == principal else { throw DeviceError.unknownDevice }
                return Self.json(try await devices.openWork(id))
            }
        }

        devicesPath.get(":deviceId", "health") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let id = try Self.parameter("deviceId", of: req)
                guard try await devices.service.device(id)?.principal == (try Self.principal(of: req)) else { throw DeviceError.unknownDevice }
                return Self.json(await devices.connections.health(of: id))
            }
        }

        devicesPath.delete("sessions", ":sessionId") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let id = try Self.parameter("sessionId", of: req)
                // Any device may sign itself out.
                let principal = if let own = APISessionContext.device, own.sessionId == id {
                    own.principal
                } else {
                    try Self.managingPrincipal(of: req)
                }
                try await devices.service.revokeSession(id, principal: principal)
                return Response(status: .noContent)
            }
        }
    }

    private func registerPairing(on devicesPath: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        devicesPath.post("enroll") { req async -> Response in
            await Self.respond(dependencies) { devices in
                guard req.comesFromThisMachine else { throw DeviceError.notPermitted }
                let body: ClaimBody = try Self.body(of: req)
                return Self.json(try await devices.service.enroll(
                    code: body.code,
                    name: body.name,
                    deviceClass: body.class,
                    publicKey: body.publicKey,
                    signature: try Self.signature(body.signature)
                ), status: .created)
            }
        }

        devicesPath.post("pairings") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let pairing = try await devices.service.startPairing(by: try Self.authority(of: req))
                return Self.json(
                    PairingResponse(pairingId: pairing.pairingId, code: pairing.code, expiresAt: pairing.expiresAt),
                    status: .created
                )
            }
        }

        devicesPath.post("pairings", "claim") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let body: ClaimBody = try Self.body(of: req)
                return Self.json(try await devices.service.claimPairing(
                    code: body.code,
                    name: body.name,
                    deviceClass: body.class,
                    publicKey: body.publicKey,
                    signature: try Self.signature(body.signature)
                ), status: .accepted)
            }
        }

        devicesPath.get("pairings", ":pairingId") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let id = try Self.parameter("pairingId", of: req)
                let claim = try await devices.service.pairingClaim(id, by: try Self.authority(of: req))
                return Self.json(PendingResponse(pairingId: id, device: claim))
            }
        }

        devicesPath.post("pairings", ":pairingId", "confirm") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let body: ConfirmBody = try Self.body(of: req)
                let authority = try Self.authority(of: req)
                let id = try Self.parameter("pairingId", of: req)
                guard let claim = try await devices.service.pairingClaim(id, by: authority) else { throw DeviceError.pairingNotClaimed }
                guard claim.fingerprint == body.fingerprint else {
                    throw DeviceError.invalidRequest("The fingerprint is not that of the device waiting to be confirmed")
                }
                return Self.json(try await devices.service.confirmPairing(id, by: authority, grants: body.grants), status: .created)
            }
        }

        devicesPath.delete("pairings", ":pairingId") { req async -> Response in
            await Self.respond(dependencies) { devices in
                try await devices.service.cancelPairing(try Self.parameter("pairingId", of: req), by: try Self.authority(of: req))
                return Response(status: .noContent)
            }
        }
    }

    private func registerSignIn(on devicesPath: RoutesBuilder, dependencies: APILayerRouteDependencies) {
        devicesPath.post("sign-in", "challenge") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let body: ChallengeBody = try Self.body(of: req)
                return Self.json(await devices.service.signInChallenge(deviceID: body.deviceId))
            }
        }

        devicesPath.post("sign-in") { req async -> Response in
            await Self.respond(dependencies) { devices in
                let body: SignInBody = try Self.body(of: req)
                return Self.json(try await devices.service.signIn(
                    deviceID: body.deviceId,
                    challenge: body.challenge,
                    signature: try Self.signature(body.signature),
                    sessionID: body.sessionId
                ))
            }
        }
    }

    // MARK: - Who is asking

    /// Whose devices the caller may see. An anonymous caller has none, even on a Gateway that lets one chat.
    private static func principal(of req: Request) throws -> String {
        if let device = APISessionContext.device { return device.principal }
        if let account = APISessionContext.authenticatedOwnerAccountID { return "account:\(account.uuidString.lowercased())" }
        guard req.isGatewayHost else { throw DeviceError.notPermitted }
        return InputSubmitter.localPrincipal
    }

    /// Who may cut a device off. An account token may, so a lost phone doesn't need a second trusted device.
    private static func managingPrincipal(of req: Request) throws -> String {
        if APISessionContext.device?.grants.surfaceOnly == true { throw DeviceError.notPermitted }
        return try principal(of: req)
    }

    /// Who may enroll or change a device: a trusted device, or the owner at the Gateway's machine. Never an account
    /// token alone, or a leaked one could leave a permanent device behind.
    private static func authority(of req: Request) throws -> DeviceService.Authority {
        if let device = APISessionContext.device { return .device(device) }
        guard req.isGatewayHost else { throw DeviceError.notPermitted }
        return .host(principal: try principal(of: req))
    }

    // MARK: - Requests and responses

    private static func body<Body: Content>(of req: Request) throws -> Body {
        do {
            return try req.content.decode(Body.self)
        } catch {
            throw DeviceError.invalidRequest("The request body is missing a field or has one of the wrong type")
        }
    }

    private static func parameter(_ name: String, of req: Request) throws -> String {
        guard let value = req.parameters.get(name) else { throw DeviceError.invalidRequest("\(name) is missing") }
        return value
    }

    private static func signature(_ text: String) throws -> Data {
        guard let data = Data(base64URL: text) else { throw DeviceError.invalidRequest("signature must be base64url") }
        return data
    }

    private static func respond(
        _ dependencies: APILayerRouteDependencies,
        _ body: (DevicesAPIService) async throws -> Response
    ) async -> Response {
        guard let devices = await dependencies.conversation.apiDevices() else {
            return errorResponse(status: .notFound, code: "DevicesUnavailable", message: "Devices are not available on this host")
        }
        do {
            return try await body(devices)
        } catch let error as DeviceError {
            return response(for: error)
        } catch {
            dependencies.logger.error("[APILayer] devices request failed: \(error)")
            return response(for: .unavailable)
        }
    }

    static func response(for error: DeviceError) -> Response {
        let status: HTTPStatus = switch error {
        case .invalidRequest: .badRequest
        case .proofRejected, .tokenExpired, .revoked: .unauthorized
        case .unknownDevice, .unknownSession, .pairingNotFound: .notFound
        case .pairingNotClaimed, .alreadyEnrolled: .conflict
        case .tooManyAttempts: .tooManyRequests
        case .grantsTooBroad, .notPermitted, .enrollmentClosed, .verificationRequired, .mayNotHost: .forbidden
        case .unavailable: .serviceUnavailable
        }
        var nonce: String?
        if case .verificationRequired(let fresh) = error { nonce = fresh }
        return errorResponse(status: status, code: error.code, message: error.message, nonce: nonce)
    }

    static func errorResponse(status: HTTPStatus, code: String, message: String, nonce: String? = nil) -> Response {
        struct Body: Encodable {
            var type = "error"
            var code: String
            var message: String
            /// For an approval that needs the person to verify themselves: what the device signs with its answer.
            var nonce: String?
        }
        return json(Body(code: code, message: message, nonce: nonce), status: status)
    }

    private static func json(_ value: some Encodable, status: HTTPStatus = .ok) -> Response {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return Response(status: .internalServerError) }
        return Response(status: status, headers: ["Content-Type": "application/json"], body: .init(data: data))
    }
}
