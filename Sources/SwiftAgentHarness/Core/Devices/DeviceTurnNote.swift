import Foundation

/// What the model is told about the owner's devices at the start of a turn: which one the person is on, so a reply can
/// fit it, and which of those that host something can be reached, so the model doesn't plan around one that can't.
struct DeviceTurnNote: Sendable {
    struct Host: Sendable, Equatable {
        var name: String
        var presence: DevicePresence
        var lastSeenAt: Date?
    }

    var attended: AttentionPayload.Attended?
    /// The devices that offer the agent something.
    var hosts: [Host]
    var now: Date
    var timeZone: TimeZone = .current

    /// `nil` when there is nothing worth saying.
    var text: String? {
        var lines: [String] = []
        if let attended {
            let advice = attended.deviceClass.advice.map { " \($0)" } ?? ""
            lines.append("The person is using \(Self.plain(attended.name)) (\(attended.deviceClass.rawValue)).\(advice)")
        }
        if !hosts.isEmpty {
            let states = hosts.map { "\(Self.plain($0.name)) \(state(of: $0))" }.joined(separator: "; ")
            // "Since 21:10" says nothing to someone who doesn't know the time.
            let time = hosts.contains { $0.presence == .offline } ? " It is \(stamp(now)) now." : ""
            lines.append("Devices: \(states).\(time)")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func state(of host: Host) -> String {
        // An app in the background still takes calls.
        guard host.presence == .offline else { return "online" }
        return host.lastSeenAt.map { "offline since \(stamp($0))" } ?? "offline"
    }

    private func stamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func plain(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private extension DeviceClass {
    var advice: String? {
        switch self {
        case .watch: "Its screen is tiny, so answer in a sentence or two."
        case .phone: "Its screen is small, so keep the answer compact."
        default: nil
        }
    }
}

extension DeviceConnections {
    /// - Parameter includesAttention: Leave out for work whose words reach no person, such as a sub-agent's.
    func turnNote(principal: String, includesAttention: Bool, timeZone: TimeZone = .current) async -> String? {
        let hosts = await registry(principal: principal).devices.filter { $0.capabilities != nil }
        return DeviceTurnNote(
            attended: includesAttention ? await attendedDevice(principal: principal) : nil,
            hosts: hosts.map { .init(name: $0.name, presence: $0.presence, lastSeenAt: $0.lastSeenAt) },
            now: now(),
            timeZone: timeZone
        ).text
    }
}
