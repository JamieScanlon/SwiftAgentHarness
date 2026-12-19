import EasyJSON
import Foundation
import Logging

/// Calls from the Gateway to devices: sends them over the device's own connection and matches the answers. It never
/// sends a call again by itself.
///
/// A device has one hosting connection at a time, the latest that offered something. Before that connection gets any
/// call, the device reports on every call the Gateway still waits for, so a call made before a drop and one made after
/// it never mix.
public actor DeviceCalls {
    /// The tool call a device call answers.
    struct Origin: Codable, Sendable, Equatable {
        var conversationID: UUID
        var runID: UUID
        var toolCallID: String
    }

    /// How a call ended, as far as anyone can know.
    enum Settlement: Codable, Sendable {
        case result(DeviceCallResult)
        /// The call never left the Gateway.
        case notDispatched
        /// The call was sent, and what came of it is unknown. The device may not even have got it: a missing receipt
        /// proves nothing, because receipts are lost with the connection too.
        case outcomeUnknown
        /// The device came back and has no trace of the call, so it can be made again if that is harmless.
        case notReceived
    }

    enum Progress: Sendable {
        case settled(Settlement)
        /// No answer yet: the connection dropped, or the caller's patience ran out.
        case pending(connected: Bool)
    }

    /// What a parked call needs to be picked up again by a later process.
    struct Checkpoint: Codable, Sendable, Equatable {
        static let key = "deviceCall"
        var callId: String
        var deviceId: String
        var origin: Origin
        /// What was called, in the device's own words.
        var name: String
        var grace: TimeInterval
    }

    static let signalPrefix = "device-result:"
    static func signalKey(_ callId: String) -> String { signalPrefix + callId }

    typealias Deliver = @Sendable (Origin, _ key: String, Settlement) async -> SignalDeliveryResult

    private struct Host {
        var connection: UUID
        var transport: DeviceTransport
        var ready = false
    }

    private struct Call {
        var deviceId: String
        /// Unknown for a call that an earlier process made.
        var kind: DeviceInvoke.Kind?
        var sentAt = Date()
        var origin: Origin?
        var grace: TimeInterval
        /// When the device's connection went away; `nil` while it is there.
        var droppedAt: Date?
        var connected: Bool {
            get { droppedAt == nil }
            set { droppedAt = newValue ? nil : droppedAt ?? Date() }
        }
        var settlement: Settlement?
        /// What to remember when the call ends as unknown. Absent for a call no conversation would hear about.
        var record: DeviceCallRecord?
        /// The call was given up as unknown while the device was away, so the device still has something to say.
        var awaitsReport = false
        var lateOutcome: DeviceLateOutcome?
        var waiter: CheckedContinuation<Void, Never>?
        var isParked = false
        var deliver: Deliver?
        var timer: Task<Void, Never>?
    }

    /// A call that a conversation was told is unknown, until the device has said what came of it.
    private struct Late {
        var record: DeviceCallRecord
        var outcome: DeviceLateOutcome?
        var isDelivering = false
        var tryAgain = false
    }

    /// Tells the conversation. `false` when this isn't the time for it.
    /// - Parameter runID: The run that is between two model calls right now; `nil` when no run may be in flight.
    typealias DeliverLate = @Sendable (DeviceCallRecord, DeviceLateOutcome, _ runID: UUID?) async -> Bool

    /// How long the Gateway remembers a call for a device that doesn't return.
    private static let lateRetention: TimeInterval = 30 * 24 * 60 * 60

    /// How long a call waits for a device that is connected but still reporting on earlier calls.
    private static let handshakePatience: TimeInterval = 10
    /// How long a call that said it would park may take to do so.
    private static let parkingPatience: TimeInterval = 60
    /// The device stops a call at its deadline and says so. This is the time it has to do that.
    private static let answerSlack: TimeInterval = 10
    private static let longWait: TimeInterval = 24 * 60 * 60

    private let awaitStartup: @Sendable () async -> Void
    private let now: @Sendable () -> Date
    private let logger: Logger?
    private let store: (any DeviceCallRecording)?
    /// Tells this process's records from those an earlier one left.
    private let process = UUID()
    nonisolated let onLateOutcome = LateBound<DeliverLate>()
    private var late: [String: Late] = [:]
    private var loading: Task<Bool, Never>?
    private var hosts: [String: Host] = [:]
    private var calls: [String: Call] = [:]
    private var health: [String: DeviceHealthTrack] = [:]
    /// Where the latest tool calls went, oldest first.
    private var placements: [(conversationID: UUID, toolCallID: String, deviceId: String)] = []
    private static let maxPlacements = 512
    private var readyWaiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]

    /// - Parameter awaitStartup: Returns once the calls an earlier process left parked are known here. Until then the
    ///   Gateway can't say which calls it waits for, and a device would forget the rest.
    /// - Parameter now: The clock for ``health(of:)``. Waiting always goes by the real one.
    /// - Parameter store: Where calls are remembered whose end the Gateway may never learn.
    init(
        store: (any DeviceCallRecording)? = nil,
        logger: Logger? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        awaitStartup: @escaping @Sendable () async -> Void = {}
    ) {
        self.store = store
        self.now = now
        self.logger = logger
        self.awaitStartup = awaitStartup
    }

    // MARK: - Calling

    /// Calls a device and waits until `deadline`. The caller handles a missing answer; nothing is retried or parked.
    public func invoke(_ deviceId: String, kind: DeviceInvoke.Kind, name: String, arguments: JSON, deadline: Date) async throws -> DeviceInvokeResult {
        let call = DeviceInvoke(callId: UUID().uuidString.lowercased(), kind: kind, name: name, arguments: arguments, deadline: deadline)
        guard await start(call, on: deviceId, origin: nil, grace: 0) else {
            return .hostUnavailable(callId: call.callId, lastSeenAt: nil)
        }
        let progress = try await wait(for: call.callId, patience: max(0, deadline.timeIntervalSinceNow))
        let settlement: Settlement = if case .settled(let settlement) = progress { settlement } else { conclude(call.callId) }
        await giveUp(call.callId)
        return switch settlement {
        case .result(let result): .result(callId: call.callId, result)
        case .notDispatched, .notReceived: .hostUnavailable(callId: call.callId, lastSeenAt: nil)
        case .outcomeUnknown: .interrupted(callId: call.callId)
        }
    }

    /// Sends a call and waits for its end, however long that takes: through drops of up to `grace`, until shortly after
    /// the call's deadline. Cancelling the task stops the call on the device.
    /// - Parameter conversationID: Who hears about it when the device can say only later what came of the call.
    /// - Parameter isWanted: Asked once the call is on its way, for a caller that may have changed its mind meanwhile.
    func complete(
        _ call: DeviceInvoke,
        on deviceId: String,
        grace: TimeInterval,
        conversationID: UUID? = nil,
        isWanted: @Sendable () async -> Bool = { true }
    ) async -> Settlement {
        guard await start(call, on: deviceId, origin: nil, grace: grace) else { return .notDispatched }
        if let conversationID { calls[call.callId]?.record = record(of: call, on: deviceId, conversationID: conversationID) }
        if await !isWanted() {
            await giveUp(call.callId)
            return .outcomeUnknown
        }
        let end = call.deadline?.addingTimeInterval(Self.answerSlack)
        while let state = calls[call.callId] {
            let until = [state.droppedAt?.addingTimeInterval(grace), end].compactMap(\.self).min()
            let patience = until?.timeIntervalSinceNow ?? Self.longWait
            guard patience > 0 else { break }
            guard let progress = try? await wait(for: call.callId, patience: patience, throughDrops: true) else { return .outcomeUnknown }
            if case .settled(let settlement) = progress {
                await giveUp(call.callId)
                return settlement
            }
        }
        // Gone when someone else gave it up, and then nobody knows what it did.
        let settlement = calls[call.callId] == nil ? .outcomeUnknown : conclude(call.callId)
        await giveUp(call.callId)
        return settlement
    }

    func isReachable(_ deviceId: String) -> Bool { hosts[deviceId] != nil }

    /// Sends a call. `false` when the device isn't there to take it or the write failed; nothing left the Gateway.
    func start(_ call: DeviceInvoke, on deviceId: String, origin: Origin?, grace: TimeInterval) async -> Bool {
        if let origin {
            if placements.count >= Self.maxPlacements { placements.removeFirst() }
            placements.append((origin.conversationID, origin.toolCallID, deviceId))
        }
        guard let host = await readyHost(deviceId) else {
            health[deviceId, default: .init()].ended(call.kind, as: .notDispatched, after: 0, at: now())
            return false
        }
        var state = Call(deviceId: deviceId, kind: call.kind, sentAt: now(), origin: origin, grace: grace)
        state.record = origin.map { record(of: call, on: deviceId, conversationID: $0.conversationID, toolCallID: $0.toolCallID) }
        calls[call.callId] = state
        // Before the call leaves, so a Gateway that dies meanwhile still asks the device about it.
        if let record = state.record { await save(record) }
        do {
            try await host.transport.send(DeviceServerFrame.invoke(call).json)
        } catch {
            logger?.debug("[Devices] sending a call failed: \(error)")
            _ = remove(call.callId)
            if state.record != nil { await forget(call.callId) }
            health[deviceId, default: .init()].ended(call.kind, as: .notDispatched, after: 0, at: now())
            return false
        }
        return true
    }

    private func record(of call: DeviceInvoke, on deviceId: String, conversationID: UUID, toolCallID: String? = nil) -> DeviceCallRecord {
        DeviceCallRecord(
            callId: call.callId, deviceId: deviceId, conversationID: conversationID, toolCallID: toolCallID,
            name: call.name, sentAt: now(), process: process
        )
    }

    /// Waits for the answer. Ends early when the connection drops, since the caller may have better things to do than
    /// hold on. Cancelling the task stops the call on the device.
    /// - Parameter throughDrops: Keep waiting while the device is away.
    func wait(for callId: String, patience: TimeInterval, throughDrops: Bool = false) async throws -> Progress {
        let timer = Task {
            try? await Task.sleep(for: .seconds(patience))
            guard !Task.isCancelled else { return }
            await self.wake(callId)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            guard !Task.isCancelled, let call = calls[callId], call.settlement == nil, call.connected || throughDrops else { return }
            await withCheckedContinuation { calls[callId]?.waiter = $0 }
        } onCancel: {
            Task { await self.wake(callId) }
        }
        if Task.isCancelled {
            await giveUp(callId)
            throw CancellationError()
        }
        guard let call = calls[callId] else { return .settled(.outcomeUnknown) }
        if let settlement = call.settlement { return .settled(settlement) }
        return .pending(connected: call.connected)
    }

    /// What to say about a call nobody will wait for any longer. The caller gives it up next.
    func conclude(_ callId: String) -> Settlement {
        guard let call = calls[callId] else { return .outcomeUnknown }
        if let settlement = call.settlement { return settlement }
        count(call, as: .outcomeUnknown)
        calls[callId]?.awaitsReport = !call.connected
        return .outcomeUnknown
    }

    /// Ends a call nobody waits for. The device stops it, now or when it comes back and doesn't find it listed. Only
    /// what was given up as unknown is still asked about.
    func giveUp(_ callId: String) async {
        guard let call = remove(callId) else { return }
        if call.awaitsReport, var record = call.record {
            record.wasReportedUnknown = true
            late[callId] = Late(record: record, outcome: call.lateOutcome)
            await save(record)
            await deliverLate(callId, runID: nil)
            return
        }
        // Forgotten here before the device may forget it, or it would later seem never to have arrived.
        if call.record != nil { await forget(callId) }
        await send(call.settlement == nil ? .cancel(callId: callId) : .settled(callIds: [callId]), to: call.deviceId)
    }

    // MARK: - Health

    /// How the device has done since this process started.
    func health(of deviceId: String) -> DeviceHealth {
        (health[deviceId] ?? .init()).health(of: deviceId, at: now())
    }

    private func count(_ call: Call, as settlement: Settlement) {
        guard let kind = call.kind else { return }
        let now = now()
        health[call.deviceId, default: .init()].ended(kind, as: settlement, after: now.timeIntervalSince(call.sentAt), at: now)
    }

    /// The device a recent tool call was sent to.
    func device(ofToolCall id: String, in conversationID: UUID) -> String? {
        placements.last { $0.conversationID == conversationID && $0.toolCallID == id }?.deviceId
    }

    // MARK: - Parking

    /// The caller is about to park the call. Returns what the park must remember.
    func prepareToPark(_ callId: String) -> Checkpoint? {
        guard let call = calls[callId], let origin = call.origin else { return nil }
        startTimer(callId, after: Self.parkingPatience) { calls in
            guard await calls.isWaitingForPark(callId) else { return }
            await calls.giveUp(callId)
        }
        return Checkpoint(callId: callId, deviceId: call.deviceId, origin: origin, name: call.record?.name ?? "", grace: call.grace)
    }

    private func isWaitingForPark(_ callId: String) -> Bool { calls[callId]?.isParked == false }

    /// The call's park is stored, here or by an earlier process. From now on its end is delivered to the park.
    func parked(_ checkpoint: Checkpoint, deliver: @escaping Deliver) async {
        let id = checkpoint.callId
        var call = calls[id] ?? {
            var call = Call(deviceId: checkpoint.deviceId, origin: checkpoint.origin, grace: checkpoint.grace)
            call.connected = false
            call.record = DeviceCallRecord(
                callId: id, deviceId: checkpoint.deviceId, conversationID: checkpoint.origin.conversationID,
                toolCallID: checkpoint.origin.toolCallID, name: checkpoint.name, sentAt: now(), process: process
            )
            return call
        }()
        late[id] = nil
        call.timer?.cancel()
        call.timer = nil
        call.isParked = true
        call.deliver = deliver
        calls[id] = call
        if call.settlement != nil {
            await deliverSettlement(id)
        } else if !call.connected {
            startGrace(id)
        }
    }

    private func startGrace(_ callId: String) {
        guard let call = calls[callId] else { return }
        startTimer(callId, after: call.grace) { await $0.graceEnded(callId) }
    }

    private func graceEnded(_ callId: String) async {
        guard let call = calls[callId], !call.connected, call.settlement == nil else { return }
        calls[callId]?.awaitsReport = true
        await settle(callId, as: .outcomeUnknown)
    }

    private func startTimer(_ callId: String, after delay: TimeInterval, _ body: @escaping @Sendable (DeviceCalls) async -> Void) {
        calls[callId]?.timer?.cancel()
        calls[callId]?.timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await body(self)
        }
    }

    /// The transcript has the result of this tool call, so every device call behind it may be forgotten.
    func committed(conversationID: UUID, toolCallID: String) async {
        let done = calls.filter { _, call in
            guard let origin = call.origin, origin.conversationID == conversationID else { return false }
            return origin.toolCallID == toolCallID || origin.toolCallID.hasPrefix(toolCallID + ".")
        }
        for id in done.keys { await giveUp(id) }
    }

    // MARK: - The device's side

    /// A connection offers to take calls. It gets none before it has reported on the open ones.
    func hostJoined(_ deviceId: String, connection: UUID, transport: DeviceTransport) async {
        if let previous = hosts[deviceId], previous.connection != connection { dropHost(deviceId) }
        hosts[deviceId] = Host(connection: connection, transport: transport)
        health[deviceId, default: .init()].joined(at: now())
        await awaitStartup()
        await loadRecords()
        guard hosts[deviceId]?.connection == connection else { return }
        let open = calls.filter { $0.value.deviceId == deviceId }.map(\.key) + late.filter { $0.value.record.deviceId == deviceId }.map(\.key)
        await send(.reconcile(callIds: open.sorted()), to: deviceId)
    }

    func hostLeft(_ deviceId: String, connection: UUID) {
        guard hosts[deviceId]?.connection == connection else { return }
        dropHost(deviceId)
    }

    /// The device can't come back, so waiting for it is pointless.
    func hostRemoved(_ deviceId: String) async {
        dropHost(deviceId)
        for (id, call) in calls where call.deviceId == deviceId && call.settlement == nil {
            await settle(id, as: .outcomeUnknown)
        }
        for (id, call) in calls where call.deviceId == deviceId { calls[id]?.awaitsReport = false }
        for (id, entry) in late where entry.record.deviceId == deviceId {
            late[id] = nil
            await forget(id)
        }
    }

    private func dropHost(_ deviceId: String) {
        if hosts.removeValue(forKey: deviceId) != nil { health[deviceId, default: .init()].left(at: now()) }
        releaseReadyWaiters(deviceId)
        for (id, call) in calls where call.deviceId == deviceId && call.connected {
            calls[id]?.connected = false
            if call.isParked, call.settlement == nil { startGrace(id) }
            wake(id)
        }
    }

    func reconciled(_ reports: [DeviceCallReport], from deviceId: String, connection: UUID) async {
        guard hosts[deviceId]?.connection == connection else { return }
        for report in reports {
            let id = report.callId
            guard let call = calls[id], !call.awaitsReport else {
                noteLate(report, from: deviceId)
                continue
            }
            guard call.deviceId == deviceId else { continue }
            switch report.state {
            case .completed:
                await settle(id, as: report.result.map(Settlement.result) ?? .outcomeUnknown)
            case .running:
                calls[id]?.connected = true
                calls[id]?.timer?.cancel()
            case .interrupted:
                await settle(id, as: .outcomeUnknown)
            case .unknown:
                await settle(id, as: .notReceived)
            }
        }
        guard hosts[deviceId]?.connection == connection else { return }
        hosts[deviceId]?.ready = true
        releaseReadyWaiters(deviceId)
        for report in reports where late[report.callId]?.record.deviceId == deviceId { await deliverLate(report.callId, runID: nil) }
    }

    func finished(_ callId: String, _ result: DeviceCallResult, from deviceId: String) async {
        if let call = calls[callId], call.deviceId == deviceId, !call.awaitsReport {
            await settle(callId, as: .result(result))
        } else if calls[callId]?.deviceId == deviceId || late[callId]?.record.deviceId == deviceId {
            noteLate(DeviceCallReport(callId: callId, state: .completed, result: result), from: deviceId)
            await deliverLate(callId, runID: nil)
        } else {
            await send(.settled(callIds: [callId]), to: deviceId)
        }
    }

    // MARK: - Reports that come late

    /// Has a conversation told what came of calls it was told are unknown.
    /// - Parameter runID: The run that is between two model calls right now; `nil` once no run is in flight.
    func deliverLateOutcomes(conversationID: UUID, runID: UUID?) async {
        for (id, entry) in late where entry.record.conversationID == conversationID { await deliverLate(id, runID: runID) }
    }

    private func noteLate(_ report: DeviceCallReport, from deviceId: String) {
        let id = report.callId
        let outcome: DeviceLateOutcome? = switch report.state {
        case .completed: report.result.map(DeviceLateOutcome.completed) ?? .stillUnknown
        case .unknown: .neverArrived
        case .interrupted: .stillUnknown
        // It says so when it is done.
        case .running: nil
        }
        guard let outcome else { return }
        if calls[id]?.deviceId == deviceId {
            calls[id]?.lateOutcome = outcome
        } else if late[id]?.record.deviceId == deviceId {
            late[id]?.outcome = outcome
        }
    }

    private func deliverLate(_ callId: String, runID: UUID?) async {
        guard late[callId]?.isDelivering == false else {
            late[callId]?.tryAgain = true
            return
        }
        guard let entry = late[callId], let outcome = entry.outcome else { return }
        if case .stillUnknown = outcome { return await dropLate(callId) }
        guard let deliver = onLateOutcome.value else { return }
        late[callId]?.isDelivering = true
        var isTold = false
        repeat {
            late[callId]?.tryAgain = false
            isTold = await deliver(entry.record, outcome, runID)
        } while !isTold && late[callId]?.tryAgain == true
        late[callId]?.isDelivering = false
        if isTold { await dropLate(callId) }
    }

    private func dropLate(_ callId: String) async {
        guard let entry = late.removeValue(forKey: callId) else { return }
        await forget(callId)
        await send(.settled(callIds: [callId]), to: entry.record.deviceId)
    }

    /// Takes over what an earlier process remembered. Calls it left parked are known by now, and need no reminder.
    private func loadRecords() async {
        guard let store else { return }
        let task = loading ?? Task {
            do {
                self.adopt(try await store.deviceCallRecords())
                return true
            } catch {
                self.logger?.warning("[Devices] calls from earlier could not be read: \(error)")
                return false
            }
        }
        loading = task
        if await !task.value, loading == task { loading = nil }
    }

    private func adopt(_ records: [DeviceCallRecord]) {
        for record in records where record.process != process && calls[record.callId] == nil && late[record.callId] == nil {
            if now().timeIntervalSince(record.sentAt) > Self.lateRetention {
                Task { await self.forget(record.callId) }
            } else {
                late[record.callId] = Late(record: record)
            }
        }
    }

    private func save(_ record: DeviceCallRecord) async {
        do { try await store?.saveDeviceCallRecord(record) } catch {
            logger?.warning("[Devices] a call could not be remembered: \(error)")
        }
    }

    private func forget(_ callId: String) async {
        do { try await store?.deleteDeviceCallRecord(callId) } catch {
            logger?.warning("[Devices] a call could not be forgotten: \(error)")
        }
    }

    // MARK: - Private

    /// The first answer counts.
    private func settle(_ callId: String, as settlement: Settlement) async {
        guard let call = calls[callId], call.settlement == nil else { return }
        count(call, as: settlement)
        calls[callId]?.settlement = settlement
        if calls[callId]?.isParked == true {
            await deliverSettlement(callId)
        } else {
            wake(callId)
        }
    }

    private func deliverSettlement(_ callId: String) async {
        guard let call = calls[callId], let settlement = call.settlement, let origin = call.origin, let deliver = call.deliver else { return }
        calls[callId]?.timer?.cancel()
        switch await deliver(origin, Self.signalKey(callId), settlement) {
        case .delivered, .duplicate: break
        case .closed, .forbidden, .notFound: await giveUp(callId)
        }
    }

    private func wake(_ callId: String) {
        guard let waiter = calls[callId]?.waiter else { return }
        calls[callId]?.waiter = nil
        waiter.resume()
    }

    private func remove(_ callId: String) -> Call? {
        wake(callId)
        guard let call = calls.removeValue(forKey: callId) else { return nil }
        call.timer?.cancel()
        return call
    }

    private func send(_ frame: DeviceServerFrame, to deviceId: String) async {
        do {
            try await hosts[deviceId]?.transport.send(frame.json)
        } catch {
            logger?.debug("[Devices] sending to a device failed: \(error)")
        }
    }

    private func readyHost(_ deviceId: String) async -> Host? {
        guard let host = hosts[deviceId] else { return nil }
        if host.ready { return host }
        let id = UUID()
        let timer = Task {
            try? await Task.sleep(for: .seconds(Self.handshakePatience))
            guard !Task.isCancelled else { return }
            self.releaseReadyWaiter(id, of: deviceId)
        }
        await withCheckedContinuation { readyWaiters[deviceId, default: [:]][id] = $0 }
        timer.cancel()
        guard let host = hosts[deviceId], host.ready else { return nil }
        return host
    }

    private func releaseReadyWaiter(_ id: UUID, of deviceId: String) {
        readyWaiters[deviceId]?.removeValue(forKey: id)?.resume()
    }

    private func releaseReadyWaiters(_ deviceId: String) {
        for waiter in (readyWaiters.removeValue(forKey: deviceId) ?? [:]).values { waiter.resume() }
    }

    #if DEBUG
    var openCallIDs: [String] { calls.keys.sorted() }
    var lateCallIDs: [String] { late.keys.sorted() }
    #endif
}

extension DeviceCalls.Checkpoint {
    var json: JSON { .object([Self.key: (try? JSON(encoding: self)) ?? .object([:])]) }

    /// Finds the checkpoint in a park, also where a program's park wraps the one of the call inside it.
    init?(in json: JSON?) {
        guard case .object(let fields)? = json else { return nil }
        if let value = fields[Self.key], let found = try? value.decoded(as: Self.self) {
            self = found
            return
        }
        for value in fields.values {
            if let found = Self(in: value) {
                self = found
                return
            }
        }
        return nil
    }
}

extension JSON {
    init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(value))
    }

    func decoded<Value: Decodable>(as type: Value.Type) throws -> Value {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}
