import Foundation
import Logging
import NIOCore
import NIOWebSocket
import Synchronization
import Testing
import Vapor
import VaporTesting
@testable import SwiftAgentHarness

@Suite("APILayer device routes")
struct APILayerDevicesRouteTests {
    private let clock = DeviceTestClock()
    private let service: DeviceService
    private let connections: DeviceConnections
    private let conversationID = UUID()

    init() {
        let clock = clock
        service = DeviceService(store: TestDeviceStore(), now: { clock.now })
        connections = DeviceConnections(devices: service, now: { clock.now })
    }

    private static let logger = Logger(label: "devices-routes-test")

    private func withRoutes(
        requiresCredential: Bool = false,
        localCallers: LocalCallerGate? = nil,
        runtime: any APILayerChatRuntimeManaging = ProtocolOnlyRuntimeGatewayStub(),
        onResolveToolApproval: @escaping @Sendable (String?, ApprovalDeciderIdentity?) throws -> Void = { _, _ in },
        _ body: @escaping @Sendable (Application) async throws -> Void
    ) async throws {
        let conversation = InputRouteSupport.conversation(id: conversationID, currentRunID: nil)
        let stub = ProtocolOnlyConversationGatewayStub(
            conversationsByID: [conversationID: conversation],
            devices: DevicesAPIService(service: service, connections: connections, openWork: { _ in DeviceOpenWork() }),
            onResolveToolApproval: onResolveToolApproval
        )
        let api = APILayer(port: 0)
        try await withApp { app async throws in
            await api.configureRoutesForTesting(
                app: app,
                conversation: stub,
                runtime: runtime,
                modelProvider: APILayerRESTStubModelProvider(models: [APILayerRESTRouteTestSupport.makeTestModel()]),
                localCallers: localCallers ?? (requiresCredential ? .refusingAll(logger: Self.logger) : nil)
            )
            try await body(app)
        }
    }

    private func call(
        _ app: Application, _ method: HTTPMethod, _ path: String, token: String? = nil, body: [String: Any]? = nil
    ) async throws -> (status: HTTPStatus, json: [String: Any]) {
        var headers = HTTPHeaders()
        if let token { headers.bearerAuthorization = BearerAuthorization(token: token) }
        var buffer = ByteBuffer()
        if let body {
            headers.contentType = .json
            buffer.writeData(try JSONSerialization.data(withJSONObject: body))
        }
        let response = try await app.testing().sendRequest(method, path, headers: headers, body: buffer)
        let json = try? JSONSerialization.jsonObject(with: Data(response.body.readableBytesView)) as? [String: Any]
        return (response.status, json ?? [:])
    }

    @Test("Pairing, confirming and signing in over the API")
    func pairAndSignIn() async throws {
        let mac = try await service.enrolled()
        let phone = TestDevice()
        try await withRoutes(requiresCredential: true) { app async throws in
            let pairing = try await call(app, .POST, "/api/devices/pairings", token: mac.token)
            #expect(pairing.status == .created)
            let id = try #require(pairing.json["pairingId"] as? String)
            let code = try #require(pairing.json["code"] as? String)
            #expect(try await call(app, .GET, "/api/devices/pairings/\(id)", token: mac.token).json["device"] == nil)

            let claim = try await call(app, .POST, "/api/devices/pairings/claim", body: [
                "code": code, "name": "Phone", "class": "phone", "publicKey": phone.publicKey.text,
                "signature": phone.sign(.pairing(code: code, publicKey: phone.publicKey)).base64URLEncodedString(),
            ])
            #expect(claim.status == .accepted)
            let deviceID = try #require(claim.json["deviceId"] as? String)

            let wrong = try await call(app, .POST, "/api/devices/pairings/\(id)/confirm", token: mac.token, body: ["fingerprint": "0000"])
            #expect(wrong.status == .badRequest)
            let confirmed = try await call(
                app, .POST, "/api/devices/pairings/\(id)/confirm", token: mac.token, body: ["fingerprint": phone.publicKey.fingerprint]
            )
            #expect(confirmed.status == .created)
            #expect(confirmed.json["class"] as? String == "phone")

            let challenge = try #require(
                try await call(app, .POST, "/api/devices/sign-in/challenge", body: ["deviceId": deviceID]).json["challenge"] as? String
            )
            let signIn = try await call(app, .POST, "/api/devices/sign-in", body: [
                "deviceId": deviceID, "challenge": challenge,
                "signature": phone.sign(.signIn(deviceID: deviceID, challenge: challenge)).base64URLEncodedString(),
            ])
            #expect(signIn.status == .ok)
            let token = try #require(signIn.json["token"] as? String)
            let listed = try await call(app, .GET, "/api/devices", token: token)
            #expect((listed.json["devices"] as? [[String: Any]])?.count == 2)
        }
    }

    @Test("Nobody without a trusted device can enroll, change or revoke one")
    func anonymousIsRefused() async throws {
        let mac = try await service.enrolled()
        let watch = try await service.enrolled(name: "Watch", deviceClass: .watch)
        let id = mac.identity.deviceId
        try await withRoutes { app async throws in
            for token in [nil, watch.token] {
                #expect(try await call(app, .POST, "/api/devices/pairings", token: token).status == .forbidden)
                #expect(try await call(app, .PATCH, "/api/devices/\(id)", token: token, body: ["name": "Mine"]).status == .forbidden)
                #expect(try await call(app, .DELETE, "/api/devices/\(id)", token: token).status == .forbidden)
            }
            #expect(try await call(app, .GET, "/api/devices").status == .forbidden)
            #expect(try await call(app, .DELETE, "/api/devices/sessions/\(watch.identity.sessionId)", token: watch.token).status == .noContent)
        }
    }

    @Test("A revoked or lapsed token is refused by name everywhere, never treated as anonymous")
    func deadTokens() async throws {
        let mac = try await service.enrolled()
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        try await withRoutes { app async throws in
            #expect(try await call(app, .GET, "/api/conversations", token: phone.token).status == .ok)
            #expect(try await call(app, .DELETE, "/api/devices/\(phone.identity.deviceId)", token: mac.token).status == .noContent)
            #expect(try await call(app, .GET, "/api/conversations", token: phone.token).status == .unauthorized)
            clock.advance(by: 901)
            let lapsed = try await call(app, .GET, "/api/conversations", token: mac.token)
            #expect(lapsed.status == .unauthorized)
            #expect(lapsed.json["code"] as? String == "DeviceTokenExpired")
        }
    }

    @Test("A Gateway that requires a credential turns away a caller that dropped its token, but not its own process")
    func requiredCredential() async throws {
        let mac = try await service.enrolled()
        try await withRoutes(requiresCredential: true) { app async throws in
            let bare = try await call(app, .GET, "/api/conversations")
            #expect(bare.status == .unauthorized)
            #expect(bare.json["code"] as? String == "CredentialRequired")
            #expect(try await call(app, .GET, "/api/devices").status == .unauthorized)
            #expect(try await call(app, .GET, "/api/conversations", token: mac.token).status == .ok)
            let own = try await EmbeddedHarnessInProcessHTTP.perform(
                app: app, method: .GET, path: "/api/conversations", headers: HTTPHeaders(), body: ByteBuffer()
            )
            #expect(own.status == .ok)
        }
    }

    @Test("The local token makes its caller the owner at the Gateway; a wrong one, or none, is turned away")
    func localToken() async throws {
        let token = LocalCallerGate.mintToken()
        try await withRoutes(localCallers: .requiring(token: token, logger: Self.logger)) { app async throws in
            for wrong in [nil, "sahl_made-up", "other"] {
                #expect(try await call(app, .GET, "/api/devices", token: wrong).status == .unauthorized)
            }
            #expect(try await call(app, .GET, "/api/devices", token: token).status == .ok)
            #expect(try await call(app, .POST, "/api/devices/pairings", token: token).status == .created)
            #expect(try await call(app, .GET, "/api/conversations", token: token).status == .ok)
        }
    }

    @Test("Where local callers need no credentials, they still own no devices, and a token that ended doesn't count as none")
    func unauthenticatedLocalCallers() async throws {
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        try await service.revokeDevice(phone.identity.deviceId, principal: InputSubmitter.localPrincipal)
        try await withRoutes(localCallers: .admittingAll(logger: Self.logger)) { app async throws in
            #expect(try await call(app, .GET, "/api/conversations").status == .ok)
            #expect(try await call(app, .GET, "/api/devices").status == .forbidden)
            for token in [phone.token, "sahl_old"] {
                #expect(try await call(app, .GET, "/api/conversations", token: token).status == .unauthorized)
            }
        }
    }

    @Test("The first device enrolls from the Gateway's own machine only")
    func firstDevice() async throws {
        let code = try await service.startEnrollment().code
        let mac = TestDevice()
        let body = try JSONSerialization.data(withJSONObject: [
            "code": code, "name": "Mac", "class": "desktop", "publicKey": mac.publicKey.text,
            "signature": mac.sign(.pairing(code: code, publicKey: mac.publicKey)).base64URLEncodedString(),
        ])
        try await withRoutes(requiresCredential: true) { app async throws in
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            func enroll(forwardedFor client: String? = nil) async throws -> Int? {
                var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/devices/enroll")!)
                (request.httpMethod, request.httpBody) = ("POST", body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if let client { request.setValue(client, forHTTPHeaderField: "X-Forwarded-For") }
                return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
            }
            do {
                // Neither a caller with no address nor one that a proxy speaks for.
                let unknown = try await app.testing().sendRequest(
                    .POST, "/api/devices/enroll", headers: ["Content-Type": "application/json"], body: ByteBuffer(data: body)
                )
                #expect(unknown.status == .forbidden)
                #expect(try await enroll(forwardedFor: "203.0.113.9") == 403)
                #expect(try await service.devices().isEmpty)
                #expect(try await enroll() == 201)
                #expect(try await service.devices().map(\.publicKey) == [mac.publicKey])
                #expect(try await enroll() == 403, "closed behind it")
            } catch {
                await app.server.shutdown()
                throw error
            }
            await app.server.shutdown()
        }
    }

    @Test("A message from a device is the owner's, and records the session it came through")
    func messageProvenance() async throws {
        let mac = try await service.enrolled()
        let runtime = InputRouteRuntimeStub { _ in
            AppendInputOutcome(response: AppendInputResponseBody(.started(inputID: UUID(), runID: UUID(), messageID: UUID())))
        }
        let path = "/api/conversations/\(conversationID.uuidString)/messages"
        try await withRoutes(runtime: runtime) { app async throws in
            #expect(try await call(app, .POST, path, token: mac.token, body: ["message": "hi"]).status == .created)
        }
        let submitter = try #require(await runtime.recorder.commands.first).submitter
        #expect(submitter.authSource == .deviceSession(mac.identity.sessionId))
        #expect(submitter.inputTrustRaw == TrustLevel.userDirect.rawValue)
        #expect(submitter.senderIsOwner == true)
        #expect(submitter.principal == InputSubmitter.localPrincipal)
    }

    /// A WebSocket client that keeps what it receives.
    private final class SocketClient: Sendable {
        private let received = Mutex<[String]>([])
        private let socket = Mutex<WebSocket?>(nil)
        var messages: [String] { received.withLock { $0 } }
        var closeCode: WebSocketErrorCode? { socket.withLock { $0?.closeCode } }
        var isClosed: Bool { socket.withLock { $0?.isClosed ?? false } }

        func connect(port: Int, token: String?) async throws {
            var headers = HTTPHeaders()
            if let token { headers.bearerAuthorization = BearerAuthorization(token: token) }
            try await WebSocket.connect(to: "ws://127.0.0.1:\(port)/ws", headers: headers) { [self] ws in
                ws.onText { _, text in self.received.withLock { $0.append(text) } }
                socket.withLock { $0 = ws }
            }
            // The connection can be up before the handler has run.
            await waitUntil { self.socket.withLock { $0 } != nil }
        }

        func close() async { try? await socket.withLock { $0 }?.close() }

        func send(_ text: String) async throws {
            let ws = try #require(socket.withLock { $0 })
            try await ws.send(text)
        }
    }

    @Test("A device's health is its owner's to see")
    func health() async throws {
        let mac = try await service.enrolled()
        let id = mac.identity.deviceId
        try await withRoutes { app async throws in
            let health = try await call(app, .GET, "/api/devices/\(id)/health", token: mac.token)
            #expect(health.status == .ok)
            #expect(health.json["isReachable"] as? Bool == false && health.json["drops"] as? Int == 0)
            #expect((health.json["calls"] as? [Any])?.isEmpty == true)
            #expect(try await call(app, .GET, "/api/devices/dev_none/health", token: mac.token).status == .notFound)
            #expect(try await call(app, .GET, "/api/devices/\(id)/health").status == .forbidden)
        }
    }

    @Test("The outbox's requests are what the API takes, with strict preconditions on")
    func outbox() async throws {
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        let runID = UUID()
        let runtime = InputRouteRuntimeStub { _ in
            AppendInputOutcome(response: AppendInputResponseBody(.started(inputID: UUID(), runID: runID, messageID: UUID())))
        }
        let card = "tool|\(conversationID.uuidString)|\(UUID().uuidString)|bash|abc123|user"
        let answered = Mutex<[String?]>([])
        try await withRoutes(runtime: runtime, onResolveToolApproval: { id, _ in answered.withLock { $0.append(id) } }) { app async throws in
            let folder = FileManager.default.temporaryDirectory.appending(path: "outbox-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let outbox = DeviceOutbox(store: DeviceOutboxFileStore(url: folder.appending(path: "o.json"))) { request in
                var headers = HTTPHeaders(request.headers.map { ($0.key, $0.value) })
                headers.bearerAuthorization = BearerAuthorization(token: phone.token)
                let response = try await app.testing().sendRequest(
                    HTTPMethod(rawValue: request.method), request.path, headers: headers, body: ByteBuffer(data: request.body)
                )
                return DeviceResponse(status: Int(response.status.code), body: Data(response.body.readableBytesView))
            }
            let item = try await outbox.add(.message(.init(conversationId: conversationID, text: "hi", delivery: .followup)))
            try await outbox.add(.answer(.init(approvalId: card, decision: .deny)))
            try await outbox.flush()
            #expect(try await outbox.items().map(\.state) == [.settled(.delivered(approved: false))])
            let command = try #require(await runtime.recorder.commands.first)
            #expect(command.text == "hi" && command.idempotencyKey == item.id && command.delivery == .followup)
            #expect(command.expectedRunID == nil && command.configuration.expectedPreviousTailHarnessMessageID == nil)
        }
        #expect(answered.withLock { $0 } == [card])
    }

    @Test("A device answers a tool approval by the id on its card, and hears what became of its answer")
    func answersApproval() async throws {
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        let id = "tool|\(conversationID.uuidString)|\(UUID().uuidString)|bash|abc123|user"
        let path = "/api/approvals/" + id.replacingOccurrences(of: "|", with: "%7C")
        let seen = Mutex<[(String?, ApprovalDeciderIdentity?)]>([])
        let failure = Mutex<(any Error)?>(nil)
        try await withRoutes(onResolveToolApproval: { approvalID, decidedBy in
            seen.withLock { $0.append((approvalID, decidedBy)) }
            if let error = failure.withLock({ $0 }) { throw error }
        }) { app async throws in
            let body: [String: Any] = ["decision": "allowOnce", "verification": ["signature": "c2ln", "nonce": "n1", "signedAt": 1_800_000_000]]
            let delivered = try await call(app, .POST, path, token: phone.token, body: body)
            #expect(delivered.status == .ok)
            #expect(delivered.json["result"] as? String == "delivered" && delivered.json["status"] as? String == "approved")
            let (approvalID, decider) = try #require(seen.withLock { $0.first })
            #expect(approvalID == id)
            #expect(decider?.device == ApprovingDevice(
                deviceId: phone.identity.deviceId, verification: .init(signature: "c2ln", nonce: "n1", signedAt: 1_800_000_000)
            ))

            failure.withLock { $0 = ToolApprovalResolutionError.alreadyAnswered(.denied) }
            let late = try await call(app, .POST, path, token: phone.token, body: body)
            #expect(late.status == .ok)
            #expect(late.json["result"] as? String == "duplicate" && late.json["status"] as? String == "denied")

            let refusals: [(any Error, HTTPStatus, String)] = [
                (ToolApprovalResolutionError.closed(toolName: "bash"), .conflict, "ApprovalClosed"),
                (ToolApprovalResolutionError.notAuthorized(toolName: "bash"), .forbidden, "ApprovalNotPermitted"),
                (DeviceError.notPermitted, .forbidden, "DeviceNotPermitted"),
                (DeviceError.verificationRequired(nonce: "n2"), .forbidden, "DeviceVerificationRequired"),
                (DeviceError.revoked, .unauthorized, "DeviceRevoked"),
            ]
            for (error, status, code) in refusals {
                failure.withLock { $0 = error }
                for (path, body) in [
                    (path, ["decision": "allowOnce"]),
                    ("/api/conversations/\(conversationID.uuidString)/tool-approvals", ["toolName": "bash", "status": "approved"]),
                ] {
                    let refused = try await call(app, .POST, path, token: phone.token, body: body)
                    #expect(refused.status == status, "\(path)")
                    #expect(refused.json["code"] as? String == code)
                    #expect(refused.json["nonce"] as? String == (code == "DeviceVerificationRequired" ? "n2" : nil))
                }
            }
        }
    }

    @Test("Leaving the sandbox takes a device that may approve that much, over every route")
    func execApprovals() async throws {
        let mac = try await service.enrolled(grants: .unrestricted)
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        try await withRoutes { app async throws in
            for route in ["approvals", "exec-approvals"] {
                let id = "exec-\(UUID().uuidString)"
                await ExecApprovalStore.shared.registerPending(
                    id: id, command: "make-\(id)", scope: ExecApprovalScope(conversationID: conversationID, ownerAccountID: nil)
                )
                let refused = try await call(app, .POST, "/api/\(route)/\(id)", token: phone.token, body: ["approved": true])
                #expect(refused.status == .forbidden)
                #expect(refused.json["code"] as? String == "DeviceNotPermitted")
                #expect(await ExecApprovalStore.shared.pendingScope(id: id) != nil, "still open for a device that may")
                #expect(try await call(app, .POST, "/api/\(route)/\(id)", token: mac.token, body: ["approved": true]).status == .ok)
                #expect(await ExecApprovalStore.shared.pendingScope(id: id) == nil)
            }
        }
    }

    @Test("Over a real WebSocket: a dead token is refused, presence follows the connection, revocation closes it")
    func webSocket() async throws {
        let mac = try await service.enrolled()
        let phone = try await service.enrolled(name: "Phone", deviceClass: .phone)
        try await withRoutes(requiresCredential: true) { app async throws in
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            do {
                for token in [nil, "sahd_made-up"] {
                    await #expect(throws: (any Error).self) { try await SocketClient().connect(port: port, token: token) }
                }
                let (watcher, client) = (SocketClient(), SocketClient())
                try await watcher.connect(port: port, token: mac.token)
                try await watcher.send(#"{"kind":"subscribe","topic":"devices/registry"}"#)
                try await client.connect(port: port, token: phone.token)
                await waitUntil(timeoutMS: 10_000) {
                    await connections.presence(of: phone.identity.deviceId) == .online
                }
                try await client.send(#"{"kind":"device_state","foreground":false}"#)
                await waitUntil(timeoutMS: 10_000) {
                    watcher.messages.contains { $0.contains("devices") && $0.contains("backgrounded") }
                }
                #expect(watcher.messages.contains { $0.contains("backgrounded") })

                try await service.revokeDevice(phone.identity.deviceId, principal: InputSubmitter.localPrincipal)
                await waitUntil(timeoutMS: 10_000) { client.isClosed }
                #expect(client.messages.contains(#"{"kind":"closing","reason":"revoked"}"#))
                #expect(client.isClosed)
                #expect(!watcher.isClosed)
                // The server waits for open sockets when it stops.
                await watcher.close()
            } catch {
                await app.server.shutdown()
                throw error
            }
            await app.server.shutdown()
        }
    }
}
