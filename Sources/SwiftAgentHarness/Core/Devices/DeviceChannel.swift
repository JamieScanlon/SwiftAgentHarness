import Foundation
import Synchronization

/// One display-host connection carried over a device's session, at either end of it. It ends with the session.
final class DeviceChannel: DisplayHostConnection {
    enum Outgoing: Sendable {
        case data(Data)
        case close
    }

    let id: String
    let peer = DisplayHostPeer()
    let inbound: AsyncThrowingStream<Data, any Error>
    private let sink: AsyncThrowingStream<Data, any Error>.Continuation
    private let isOpen = Mutex(true)
    private let transmit: @Sendable (Outgoing) async throws -> Void

    init(id: String, transmit: @escaping @Sendable (Outgoing) async throws -> Void) {
        self.id = id
        self.transmit = transmit
        (inbound, sink) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
    }

    func send(_ message: Data) async throws {
        guard message.count <= DisplayHostProtocol.maxMessageBytes else { throw DisplayHostError.frameTooLarge(message.count) }
        guard isOpen.withLock({ $0 }) else { throw DisplayHostError.connectionClosed }
        try await transmit(.data(message))
    }

    func close() async {
        if end() { try? await transmit(.close) }
    }

    func receive(_ message: Data) { sink.yield(message) }

    /// Ends this side without telling the other, which has closed or can't be reached. `false` when it already ended.
    @discardableResult
    func end() -> Bool {
        let wasOpen = isOpen.withLock { open in
            defer { open = false }
            return open
        }
        sink.finish()
        return wasOpen
    }
}
