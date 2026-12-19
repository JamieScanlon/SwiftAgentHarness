import Foundation

/// The machines whose models count as local, for roles bound to `local-only`. Say no to a machine here when someone
/// else runs it, such as a rented server the Gateway lives on.
public struct ModelLocalHosts: Sendable, Hashable {
    public enum Devices: Sendable, Hashable {
        case all
        case only(Set<String>)

        func contains(_ deviceID: String) -> Bool {
            switch self {
            case .all: true
            case .only(let ids): ids.contains(deviceID)
            }
        }
    }

    /// The machine the Gateway runs on, and servers it reaches without a vendor's key.
    public var gateway: Bool
    /// Enrolled devices.
    public var devices: Devices

    public init(gateway: Bool = true, devices: Devices = .all) {
        self.gateway = gateway
        self.devices = devices
    }

    /// Everything is the owner's own hardware.
    public static let ownHardware = Self()
}
