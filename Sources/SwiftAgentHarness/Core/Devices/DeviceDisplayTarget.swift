import Foundation

/// A display a device offers, declared whether or not the device is connected.
struct DeviceHostedDisplay: Sendable {
    /// Its id among all display targets. The device knows it by the id in `offering`.
    var targetID: DisplayTargetID
    var device: DeviceRecord
    var offering: DisplayTargetManifest
}

/// Makes the displays of an owner's devices available as display targets.
struct DeviceDisplays: Sendable {
    let devices: DeviceService
    let connections: DeviceConnections
    var liveView: DisplayLiveViewServer?

    func hosted(principal: String) async -> [DeviceHostedDisplay] { await devices.hostedDisplays(principal: principal) }

    func target(_ display: DeviceHostedDisplay) -> DeviceDisplayTarget {
        DeviceDisplayTarget(display, connections: connections, liveView: liveView)
    }
}

/// A device's display, reached over the device's session. Every lease has a channel of its own, so one that ends or is
/// lost leaves the others alone.
actor DeviceDisplayTarget: DisplayTarget {
    nonisolated let manifest: DisplayTargetManifest
    private let display: DeviceHostedDisplay
    private let connections: DeviceConnections
    private let liveView: DisplayLiveViewServer?

    private struct Held {
        var remote: RemoteDisplayTarget
        var lease: Lease
        var isHolderAlive: @Sendable () async -> Bool
    }

    private var held: [UUID: Held] = [:]

    init(_ display: DeviceHostedDisplay, connections: DeviceConnections, liveView: DisplayLiveViewServer? = nil) {
        self.display = display
        self.connections = connections
        self.liveView = liveView
        manifest = Self.manifest(of: display)
    }

    static func manifest(of display: DeviceHostedDisplay) -> DisplayTargetManifest {
        var manifest = display.offering
        manifest.id = display.targetID
        manifest.label = "\(display.offering.label) on \(display.device.name)"
        return manifest
    }

    func unavailableReason() async -> String? {
        if await connections.hosts(display: display.offering.id, deviceID: display.device.deviceId) { return nil }
        let seen = await connections.lastSeen(display.device.deviceId).map { " It was last seen at \($0.ISO8601Format())." } ?? ""
        return "\(display.device.name) can't be reached.\(seen) Nothing else can stand in for its display."
    }

    private func channel() async throws -> any DisplayHostConnection {
        do {
            return try await connections.openDisplay(display.offering.id, deviceID: display.device.deviceId)
        } catch {
            throw DisplayTargetError.targetUnavailable(await unavailableReason() ?? "\(display.device.name) went away")
        }
    }

    /// The owner approves what the offer declares, so a display that turns out to be another one isn't used.
    private func checked(_ remote: RemoteDisplayTarget) async throws -> RemoteDisplayTarget {
        guard remote.manifest == display.offering else {
            await remote.close()
            throw DisplayTargetError.driverFailure("\(display.device.name) serves a different display than it offered")
        }
        return remote
    }

    /// Asks a lease's connection when there is one, else a connection for just this question.
    private func ask<Answer: Sendable>(_ question: @Sendable (RemoteDisplayTarget) async -> Answer) async -> Answer? {
        if let remote = held.values.first?.remote { return await question(remote) }
        guard let remote = try? await checked(.connect(over: channel())) else { return nil }
        let answer = await question(remote)
        await remote.close()
        return answer
    }

    func permissions() async -> PermissionSnapshot {
        await ask { await $0.permissions() } ?? PermissionSnapshot(states: [:])
    }

    func isLocked() async -> Bool { await ask { await $0.isLocked() } ?? false }

    func lease(_ request: LeaseRequest) async throws -> Lease {
        do {
            return try await leaseOnce(request)
        } catch DisplayTargetError.targetBusy(let holder) {
            // The device sees that holder's channel as alive, so only this side can tell that the holder has died.
            guard await releaseDeadHolders() else { throw DisplayTargetError.targetBusy(holder: holder) }
            return try await leaseOnce(request)
        }
    }

    private func leaseOnce(_ request: LeaseRequest) async throws -> Lease {
        var request = request
        request.target = display.offering.id
        let remote = try await checked(.connect(using: { try await self.channel() }, liveView: liveView))
        do {
            var lease = try await remote.lease(request)
            lease.target = manifest.id
            held[lease.id] = Held(remote: remote, lease: lease, isHolderAlive: request.isHolderAlive)
            return lease
        } catch {
            await remote.close()
            throw error
        }
    }

    private func releaseDeadHolders() async -> Bool {
        var released = false
        for holder in held.values {
            guard !(await holder.isHolderAlive()) else { continue }
            await release(holder.lease, reason: .holderLost)
            released = true
        }
        return released
    }

    func release(_ lease: Lease, reason: ReleaseReason) async {
        guard let remote = held.removeValue(forKey: lease.id)?.remote else { return }
        await remote.release(lease, reason: reason)
        await remote.close()
    }

    private func remote(_ lease: Lease) throws -> RemoteDisplayTarget {
        guard let remote = held[lease.id]?.remote else { throw DisplayTargetError.leaseNotHeld }
        return remote
    }

    func describe(_ lease: Lease) async throws -> TargetLayout { try await remote(lease).describe(lease) }
    func observe(_ lease: Lease, _ request: ObserveRequest) async throws -> DisplayObservation {
        try await remote(lease).observe(lease, request)
    }
    func act(_ lease: Lease, _ batch: ActionBatch) async throws -> [ActionOutcome] { try await remote(lease).act(lease, batch) }
    func takeover(_ lease: Lease, on: Bool) async throws { try await remote(lease).takeover(lease, on: on) }
    func downloads(_ lease: Lease) async -> [DisplayDownload] { await held[lease.id]?.remote.downloads(lease) ?? [] }
    func events(_ lease: Lease) async -> AsyncStream<DisplayTargetEvent> {
        await held[lease.id]?.remote.events(lease) ?? AsyncStream { $0.finish() }
    }

    func liveView(_ lease: Lease, role: DisplayLiveViewRole) async throws -> DisplayLiveView? {
        try await remote(lease).liveView(lease, role: role)
    }
    func endObservers(_ lease: Lease) async throws { try await remote(lease).endObservers(lease) }
    func liveViewers(_ lease: Lease) async throws -> Int { try await remote(lease).liveViewers(lease) }
    func liveConnections(_ lease: Lease) async throws -> [DisplayLiveViewConnection] { try await remote(lease).liveConnections(lease) }
    func revokeLiveView(_ lease: Lease, id: UUID) async throws -> Bool { try await remote(lease).revokeLiveView(lease, id: id) }
    func liveFrame(_ lease: Lease) async throws -> DisplayLiveViewFrame? { try await remote(lease).liveFrame(lease) }
    func liveInput(_ lease: Lease, _ input: DisplayLiveViewInput) async throws { try await remote(lease).liveInput(lease, input) }
}
