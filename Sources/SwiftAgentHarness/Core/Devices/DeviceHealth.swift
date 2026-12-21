import Foundation

/// How well a device has served the agent since this Gateway process started: how much of the time it took calls, and
/// how its calls went.
public struct DeviceHealth: Codable, Sendable, Equatable {
    /// How the calls of one kind ended.
    public struct Calls: Codable, Sendable, Equatable {
        public var kind: DeviceInvoke.Kind
        /// The device answered, with a value.
        public var answered = 0
        /// The device answered that the call failed.
        public var failed = 0
        /// The call never reached the device.
        public var unavailable = 0
        /// The call was sent, and the device never said what came of it.
        public var interrupted = 0
        /// From sending a call to its answer, over the latest answered ones. Absent when there are none.
        public var latencyMsP50: Double?
        public var latencyMsP95: Double?
    }

    public var deviceId: String
    /// When this Gateway first heard from the device or tried to call it; absent when it did neither.
    public var since: Date?
    /// Whether the device takes calls now.
    public var isReachable: Bool
    /// The share of the time since `since` in which the device took calls, from 0 to 1.
    public var availability: Double?
    /// How often it went away while it took calls.
    public var drops: Int
    /// One entry for each kind of call that was made.
    public var calls: [Calls]
}

/// Keeps count for one device.
struct DeviceHealthTrack: Sendable {
    /// Enough for a steady 95th percentile, and few enough that it follows a change.
    private static let maxSamples = 100

    private var since: Date?
    private var reachableSince: Date?
    private var reachableTime: TimeInterval = 0
    private var drops = 0
    private var calls: [DeviceInvoke.Kind: DeviceHealth.Calls] = [:]
    private var latencies: [DeviceInvoke.Kind: [TimeInterval]] = [:]

    mutating func joined(at now: Date) {
        since = since ?? now
        reachableSince = reachableSince ?? now
    }

    mutating func left(at now: Date) {
        guard let start = reachableSince else { return }
        reachableTime += max(0, now.timeIntervalSince(start))
        reachableSince = nil
        drops += 1
    }

    mutating func ended(_ kind: DeviceInvoke.Kind, as settlement: DeviceCalls.Settlement, after latency: TimeInterval, at now: Date) {
        since = since ?? now
        var count = calls[kind] ?? .init(kind: kind)
        switch settlement {
        case .result(let result):
            if result.error == nil { count.answered += 1 } else { count.failed += 1 }
            latencies[kind, default: []].append(max(0, latency))
            if latencies[kind, default: []].count > Self.maxSamples { latencies[kind]?.removeFirst() }
        case .notDispatched, .notReceived: count.unavailable += 1
        case .outcomeUnknown: count.interrupted += 1
        }
        calls[kind] = count
    }

    func health(of deviceId: String, at now: Date) -> DeviceHealth {
        let reachable = reachableTime + (reachableSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
        let observed = since.map { now.timeIntervalSince($0) } ?? 0
        return DeviceHealth(
            deviceId: deviceId,
            since: since,
            isReachable: reachableSince != nil,
            availability: since == nil ? nil : observed > 0 ? min(1, reachable / observed) : reachableSince == nil ? 0 : 1,
            drops: drops,
            calls: calls.values.sorted { $0.kind.rawValue < $1.kind.rawValue }.map { count in
                var count = count
                let sorted = (latencies[count.kind] ?? []).sorted()
                count.latencyMsP50 = Self.percentile(0.5, of: sorted)
                count.latencyMsP95 = Self.percentile(0.95, of: sorted)
                return count
            }
        )
    }

    /// Nearest rank, in milliseconds.
    private static func percentile(_ share: Double, of sorted: [TimeInterval]) -> Double? {
        guard !sorted.isEmpty else { return nil }
        return sorted[max(0, Int((share * Double(sorted.count)).rounded(.up)) - 1)] * 1000
    }
}
