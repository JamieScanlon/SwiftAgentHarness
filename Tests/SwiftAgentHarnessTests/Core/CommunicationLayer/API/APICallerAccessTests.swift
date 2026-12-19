import Foundation
import NIOCore
import Testing
import Vapor
@testable import SwiftAgentHarness

@Suite("APILayer: who may call")
struct APICallerAccessTests {
    private final class Models: APILayerModelManaging {
        func getAvailableModels() async -> [Model] { [] }
    }

    private let folder = FileManager.default.temporaryDirectory.appending(path: "callers-\(UUID().uuidString)")
    private let devices = DeviceService(store: TestDeviceStore())

    private func api() async -> APILayer {
        let api = APILayer(port: 0)
        let connections = DeviceConnections(devices: devices)
        await api.setChatGatewayServices(APILayerChatGatewayServices(
            conversation: ProtocolOnlyConversationGatewayStub(
                devices: DevicesAPIService(service: devices, connections: connections, openWork: { _ in DeviceOpenWork() })
            ),
            runtime: ProtocolOnlyRuntimeGatewayStub()
        ))
        await api.setModelProvider(Models())
        return api
    }

    private func status(_ api: APILayer, token: String? = nil) async throws -> Int? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(await api.listeningPort)/api/conversations")!)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
    }

    private func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test("Loopback addresses are told from those others can reach")
    func loopback() {
        for host in ["127.0.0.1", "127.8.8.8", "::1", "[::1]", "localhost", "LOCALHOST"] {
            #expect(APIListenAddress.isLoopback(host), "\(host)")
        }
        for host in ["0.0.0.0", "::", "192.168.1.4", "127.0.0.1.example.com", "localhost.example.com", ""] {
            #expect(!APIListenAddress.isLoopback(host), "\(host)")
        }
    }

    @Test("Nothing but signing in is accepted where other machines can reach the server")
    func networkListener() async throws {
        #expect(ServerConfig().localCallerAccess == .signInRequired)
        for access in [LocalCallerAccess.unauthenticated, .tokenFile(folder.appending(path: "token"))] {
            for host in ["0.0.0.0", "192.168.1.4"] {
                let api = await api()
                await api.applyServerConfig(ServerConfig(bindHost: host, localCallerAccess: access))
                await #expect(throws: APIError.localAccessOnNetworkListener(bindHost: host)) { try await api.start() }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test("A fresh server refuses callers without credentials, and shows the first device's code only in its file")
    func defaults() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "first-device")
        let api = await api()
        await api.setListener(bindHost: "127.0.0.1", firstDeviceEnrollment: .file(file))
        try await api.start()
        #expect(try await status(api) == 401)
        #expect(try mode(file) == 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        let code = try #require(text.firstMatch(of: /code: ([A-Z0-9]{8})/)?.1)
        let mac = TestDevice()
        _ = try await devices.enroll(
            code: String(code), name: "Mac", deviceClass: .desktop, publicKey: mac.publicKey,
            signature: mac.sign(.pairing(code: String(code), publicKey: mac.publicKey))
        )
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await api.stop()
    }

    @Test("The local token is in a file only its owner can read, is new at each start, and goes when the server stops")
    func tokenFile() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "token")
        var seen: Set<String> = []
        for _ in 0..<2 {
            let api = await api()
            await api.setListener(bindHost: "127.0.0.1", localCallerAccess: .tokenFile(file), firstDeviceEnrollment: .off)
            try await api.start()
            #expect(try mode(file) == 0o600)
            let token = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            for old in seen { #expect(try await status(api, token: old) == 401) }
            #expect(seen.insert(token).inserted)
            #expect(try await status(api, token: token) == 200)
            #expect(try await status(api) == 401)
            await api.stop()
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("The compatibility mode lets local callers in without credentials")
    func unauthenticated() async throws {
        let api = await api()
        await api.setListener(bindHost: "127.0.0.1", localCallerAccess: .unauthenticated, firstDeviceEnrollment: .off)
        try await api.start()
        #expect(try await status(api) == 200)
        await api.stop()
    }
}
