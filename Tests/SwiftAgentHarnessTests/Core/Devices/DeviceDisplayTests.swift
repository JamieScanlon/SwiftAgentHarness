import Foundation
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: displays")
struct DeviceDisplayTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let connections: DeviceConnections
    private let registry: DisplayTargetRegistry
    private let principal = InputSubmitter.localPrincipal

    init() throws {
        connections = DeviceConnections(devices: service)
        registry = try DisplayTargetRegistry(sandboxBackendIDs: { [] })
        registry.deviceDisplays.install(DeviceDisplays(devices: service, connections: connections))
    }

    private func app(_ screen: FakeDisplayTarget) -> DeviceHost {
        DeviceHost(
            capabilities: DeviceCapabilities(), journal: MemoryJournal(), displays: [DisplayHostServer(target: screen, name: "app")]
        ) { _ in .init(error: "none") }
    }

    private func connect(_ app: DeviceHost, as identity: DeviceSessionIdentity) async -> DeviceLink {
        let link = DeviceLink(app, as: identity, to: connections)
        await waitUntil { await connections.hosts(display: "fake-host", deviceID: identity.deviceId) }
        return link
    }

    private func request(_ target: String = "device__studio_mac__fake-host", initiator: ComputerUseInitiator = .operator) -> LeaseRequest {
        LeaseRequest(
            target: target, agentID: "a", grants: [.app(bundleID: "com.apple.TextEdit", tier: .full)],
            budgets: ComputerUseBudgets(steps: 5, maxDuration: .seconds(60)), initiator: initiator, userPresent: true
        )
    }

    private func lease(_ request: LeaseRequest, principal: String? = nil) async throws -> ComputerUseLeaseGrant {
        try await registry.lease(request, purpose: nil, principal: principal ?? self.principal, answer: {
            ComputerUseGrantAnswer(grants: $0.review.grantable.map(\.grant))
        })
    }

    private func channelFrames(_ link: DeviceLink) -> [String] {
        link.sent.compactMap {
            switch $0 {
            case .channelOpen: "open"
            case .channelClose: "close"
            default: nil
            }
        }
    }

    @Test("A device's display is declared to its owner whether or not the device is connected, and to nobody else")
    func declared() async throws {
        let mac = try await service.enrolled().identity
        #expect(await registry.targets(principal: principal).isEmpty)
        try await service.publish(DeviceCapabilities(displays: [FakeDisplayTarget.hostManifest]), by: mac)
        let manifest = try #require(await registry.targets(principal: principal).first?.manifest)
        #expect(manifest.id == "device__studio_mac__fake-host" && manifest.label == "Fake host desktop on Studio Mac")
        #expect(manifest.isolation == .host && manifest.humanPresence == .shared)
        #expect(await registry.targets(principal: "account:someone-else").isEmpty)
        #expect(await registry.targets(principal: nil).isEmpty)
        #expect(await registry.manifests.isEmpty)
        await #expect(throws: ComputerUseLeaseDenial.unknownTarget(manifest.id)) { try await lease(request(), principal: "account:someone-else") }
        try await service.revokeDevice(mac.deviceId, principal: mac.principal)
        #expect(await registry.targets(principal: principal).isEmpty)
    }

    @Test("An offline device's display is refused before anyone is asked")
    func offline() async throws {
        let mac = try await service.enrolled().identity
        try await service.publish(DeviceCapabilities(displays: [FakeDisplayTarget.hostManifest]), by: mac)
        do {
            _ = try await registry.lease(request(), purpose: nil, principal: principal, answer: { _ in
                Issue.record("asked for grants")
                return nil
            })
            Issue.record("leased an offline display")
        } catch ComputerUseLeaseDenial.targetUnavailable(let reason) {
            #expect(reason.contains("Studio Mac can't be reached"))
        }
    }

    @Test("A lease works over the device's session and gives everything back at the end")
    func leased() async throws {
        let mac = try await service.enrolled().identity
        let screen = FakeDisplayTarget(manifest: FakeDisplayTarget.hostManifest)
        let link = await connect(app(screen), as: mac)
        let grant = try await lease(request())
        #expect(grant.lease.target == "device__studio_mac__fake-host")
        _ = try await grant.target.observe(grant.lease, ObserveRequest(modes: [.pixels], scope: .display(nil)))
        let outcomes = try await grant.target.act(grant.lease, ActionBatch([.wait(milliseconds: 1)]))
        #expect(outcomes.count == 1)
        #expect(await screen.observeCalls.count == 1)
        #expect(await screen.actCalls.count == 1)
        // The device holds one lease at a time.
        await #expect(throws: ComputerUseLeaseDenial.self) { try await lease(request()) }
        await grant.target.release(grant.lease, reason: .completed)
        #expect(await screen.releases == [.completed])
        await waitUntil { channelFrames(link).count { $0 == "open" } == channelFrames(link).count { $0 == "close" } }
        #expect(channelFrames(link).count { $0 == "open" } == channelFrames(link).count { $0 == "close" })
        await #expect(throws: DisplayTargetError.leaseNotHeld) { try await grant.target.describe(grant.lease) }
    }

    @Test("The device's own screen still needs the owner, present")
    func ownerOnly() async throws {
        let mac = try await service.enrolled().identity
        _ = await connect(app(FakeDisplayTarget(manifest: FakeDisplayTarget.hostManifest)), as: mac)
        for initiator in [ComputerUseInitiator.trigger, .nonOwner] {
            await #expect(throws: ComputerUseLeaseDenial.hostTargetRequiresPresentOperator) { try await lease(request(initiator: initiator)) }
        }
    }

    @Test("A lease outlives a short drop of the device's connection")
    func reattached() async throws {
        let mac = try await service.enrolled().identity
        let screen = FakeDisplayTarget(manifest: FakeDisplayTarget.hostManifest)
        let app = app(screen)
        let link = await connect(app, as: mac)
        let grant = try await lease(request())
        await link.cut()
        _ = await connect(app, as: mac)
        await waitUntil { (try? await grant.target.describe(grant.lease)) != nil }
        _ = try await grant.target.describe(grant.lease)
        #expect(await screen.releases.isEmpty)
        await grant.target.release(grant.lease, reason: .completed)
        #expect(await screen.releases == [.completed])
    }

    @Test("Revoking the device cuts the display off at once")
    func revoked() async throws {
        let mac = try await service.enrolled().identity
        let screen = FakeDisplayTarget(manifest: FakeDisplayTarget.hostManifest)
        let app = app(screen)
        _ = await connect(app, as: mac)
        _ = try await lease(request())
        try await service.revokeDevice(mac.deviceId, principal: mac.principal)
        await #expect(throws: (any Error).self) { try await connections.openDisplay("fake-host", deviceID: mac.deviceId) }
        await waitUntil(timeoutMS: 10_000) { await !screen.releases.isEmpty }
        #expect(await screen.releases == [.holderLost])
        withExtendedLifetime(app) {}
    }

    @Test("A display that isn't the one offered isn't used")
    func switched() async throws {
        let mac = try await service.enrolled().identity
        let screen = FakeDisplayTarget(manifest: FakeDisplayTarget.hostManifest)
        _ = await connect(app(screen), as: mac)
        var other = FakeDisplayTarget.hostManifest
        other.isolation = .vm
        other.humanPresence = .exclusive
        other.requires = []
        try await service.publish(DeviceCapabilities(displays: [other]), by: mac)
        await #expect(throws: ComputerUseLeaseDenial.self) { try await lease(request()) }
        #expect(await screen.releases.isEmpty)
    }

    @Test("Only the connection a channel belongs to can speak on it")
    func channelOwner() async throws {
        let mac = try await service.enrolled().identity
        let laptop = try await service.enrolled(name: "Laptop").identity
        let (transport, other) = (RecordingTransport(), RecordingTransport())
        let id = try #require(await connections.connect(mac, over: transport.transport))
        let stranger = try #require(await connections.connect(laptop, over: other.transport))
        await connections.receive(.host(DeviceCapabilities(displays: [FakeDisplayTarget.hostManifest])), from: id)
        let channel = try await connections.openDisplay("fake-host", deviceID: mac.deviceId)
        let opened = transport.sent.compactMap { text -> String? in
            if case .channelOpen(let id, _)? = DeviceServerFrame.decode(text) { id } else { nil }
        }
        let channelID = try #require(opened.first)
        await connections.receive(.channelData(channelId: channelID, Data("forged".utf8)), from: stranger)
        await connections.receive(.channelClose(channelId: channelID), from: stranger)
        await connections.receive(.channelData(channelId: channelID, Data("real".utf8)), from: id)
        var inbound = channel.inbound.makeAsyncIterator()
        #expect(try await inbound.next() == Data("real".utf8))
        await connections.disconnect(id)
        #expect(try await inbound.next() == nil)
        await #expect(throws: DisplayHostError.connectionClosed) { try await channel.send(Data()) }
    }
}
