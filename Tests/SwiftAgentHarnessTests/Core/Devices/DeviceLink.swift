import EasyJSON
import Foundation
import Synchronization
@testable import SwiftAgentHarness

/// A connection between a device app and the Gateway that a test can cut, and that can lose what the device says.
final class DeviceLink: Sendable {
    private struct State {
        var isCut = false
        /// Frame kinds from the device that never arrive.
        var losing: Set<String> = []
        var toDevice: [DeviceServerFrame] = []
    }

    private let device: AsyncStream<String>.Continuation
    private let gateway: AsyncStream<DeviceClientFrame>.Continuation
    private let gatewayTask: Task<Void, Never>
    private let deviceTask: Task<Void, Never>

    init(
        _ host: DeviceHost,
        as identity: DeviceSessionIdentity,
        to connections: DeviceConnections,
        losing: Set<String> = []
    ) {
        let (deviceFrames, device) = AsyncStream.makeStream(of: String.self)
        let (gatewayFrames, gateway) = AsyncStream.makeStream(of: DeviceClientFrame.self)
        (self.device, self.gateway) = (device, gateway)
        let shared = SharedState(State(losing: losing))
        self.shared = shared
        let transport = DeviceTransport(
            send: { text in
                let open = shared.value.withLock { state in
                    if !state.isCut, let frame = DeviceServerFrame.decode(text) { state.toDevice.append(frame) }
                    return !state.isCut
                }
                guard open else { throw CancellationError() }
                device.yield(text)
            },
            close: { _ in
                device.finish()
                gateway.finish()
            }
        )
        gatewayTask = Task { await connections.serve(identity, over: transport, frames: gatewayFrames) }
        deviceTask = Task {
            await host.serve(send: { text in
                let arrives = shared.value.withLock { state in
                    !state.isCut && !state.losing.contains { text.contains("\"kind\":\"\($0)\"") }
                }
                if arrives, let frame = DeviceClientFrame.decode(Data(text.utf8)) { gateway.yield(frame) }
            }, frames: deviceFrames)
        }
    }

    private final class SharedState: Sendable {
        let value: Mutex<State>
        init(_ state: State) { value = Mutex(state) }
    }

    private let shared: SharedState

    /// What the Gateway has sent, topic messages left out.
    var sent: [DeviceServerFrame] { shared.value.withLock { $0.toDevice } }

    /// The network goes away. Returns when both ends have noticed.
    func cut() async {
        shared.value.withLock { $0.isCut = true }
        device.finish()
        gateway.finish()
        await gatewayTask.value
        await deviceTask.value
    }
}

/// A tool on a device that runs until the test lets it finish, and counts its runs.
actor DeviceWork {
    private(set) var started: [DeviceInvoke] = []
    private(set) var cancelled = 0
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var held: Bool

    /// Goes on until released, even once it is cancelled.
    private let isStubborn: Bool

    init(held: Bool = false, stubborn: Bool = false) {
        self.held = held
        isStubborn = stubborn
    }

    func run(_ call: DeviceInvoke) async throws -> DeviceCallResult {
        started.append(call)
        if held {
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter in
                    if Task.isCancelled, !isStubborn { waiter.resume() } else { waiters[call.callId] = waiter }
                }
            } onCancel: {
                Task { await self.wake(call.callId) }
            }
        }
        if Task.isCancelled {
            cancelled += 1
            throw CancellationError()
        }
        return DeviceCallResult(value: try JSON(encoding: DeviceToolReply("ran \(call.name)")))
    }

    func release() {
        held = false
        for waiter in waiters.values { waiter.resume() }
        waiters = [:]
    }

    private func wake(_ callId: String) {
        guard !isStubborn else { return }
        waiters.removeValue(forKey: callId)?.resume()
    }
}

/// A journal that survives the app it belongs to.
actor MemoryJournal: DeviceCallJournaling {
    struct Failure: Error {}
    private(set) var stored: [String: DeviceJournalEntry] = [:]
    private var failing = false
    func setFailing(_ failing: Bool) { self.failing = failing }
    func entries() throws -> [DeviceJournalEntry] { if failing { throw Failure() }; return Array(stored.values) }
    func record(_ entry: DeviceJournalEntry) throws { if failing { throw Failure() }; stored[entry.callId] = entry }
    func remove(_ callId: String) { stored[callId] = nil }
}

extension DeviceHost {
    init(offering tools: [DeviceToolOffering], journal: any DeviceCallJournaling = MemoryJournal(), work: DeviceWork) {
        self.init(capabilities: DeviceCapabilities(tools: tools), journal: journal) { try await work.run($0) }
    }
}
