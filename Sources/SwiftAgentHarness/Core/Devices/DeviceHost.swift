import EasyJSON
import Foundation
import Logging

/// The device's side of hosted calls, for apps that run on the owner's devices.
///
/// Every call is written to the journal before it runs and again before its answer goes out. After a drop, or after the
/// app was killed, the journal tells the Gateway what became of each call, so nothing runs twice.
public actor DeviceHost {
    /// Runs one call. Cancelled when the Gateway no longer waits for it or its deadline passes.
    public typealias Handler = @Sendable (DeviceInvoke) async throws -> DeviceCallResult

    private struct Running {
        var task: Task<Void, Never>
        /// The Gateway said to forget the call, so it gets no answer.
        var forgotten = false
    }

    private let journal: any DeviceCallJournaling
    private let handler: Handler
    private let logger: Logger?
    private var capabilities: DeviceCapabilities
    private var running: [String: Running] = [:]
    private var outbox: AsyncStream<String>.Continuation?
    private var hasReported = false
    /// Counts connections, to tell the current one from those it replaced.
    private var serving = 0
    /// Events the Gateway hasn't answered yet, oldest first.
    private var events: [DeviceEvent] = []
    private let displays: [DisplayTargetID: DisplayHostServer]
    private var channels: [String: DeviceChannel] = [:]
    /// Why the Gateway last refused the offer.
    public private(set) var refusal: String?

    /// - Parameter displays: Screens this device offers for computer use, each with an id of its own. They are added to
    ///   what the device offers.
    public init(
        capabilities: DeviceCapabilities,
        journal: any DeviceCallJournaling,
        displays: [DisplayHostServer] = [],
        logger: Logger? = nil,
        handler: @escaping Handler
    ) {
        self.displays = Dictionary(displays.map { ($0.manifest.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.capabilities = Self.adding(displays, to: capabilities)
        self.journal = journal
        self.logger = logger
        self.handler = handler
    }

    /// Takes calls over one connection until `frames` ends. Frames meant for something else are ignored. Calls keep
    /// running between connections.
    public func serve(send: @escaping @Sendable (String) async throws -> Void, frames: AsyncStream<String>) async {
        let (queue, sink) = AsyncStream.makeStream(of: String.self)
        outbox?.finish()
        outbox = sink
        serving += 1
        let served = serving
        hasReported = false
        refusal = nil
        // One sender, so frames leave in the order they were decided on.
        let sender = Task {
            for await text in queue {
                do { try await send(text) } catch { return }
            }
        }
        endChannels()
        post(.host(capabilities))
        for event in events { post(.event(event)) }
        for await text in frames {
            if let frame = DeviceServerFrame.decode(text) { await receive(frame) }
        }
        sink.finish()
        sender.cancel()
        // A newer connection may have taken over, and its channels are its own.
        if served == serving { endChannels() }
    }

    private static func adding(_ displays: [DisplayHostServer], to capabilities: DeviceCapabilities) -> DeviceCapabilities {
        var capabilities = capabilities
        if !displays.isEmpty { capabilities.displays = displays.map(\.manifest) }
        return capabilities
    }

    /// Replaces what the device offers, now and on later connections.
    public func offer(_ capabilities: DeviceCapabilities) {
        self.capabilities = Self.adding(Array(displays.values), to: capabilities)
        post(.host(self.capabilities))
    }

    /// Tells the agent about something that happened here. Kept, for as long as this process runs, until the Gateway has
    /// answered.
    public func report(_ event: DeviceEvent) {
        if events.count >= Self.maxOpenEvents { events.removeFirst() }
        events.append(event)
        post(.event(event))
    }

    // MARK: - Displays

    private func open(_ id: String, display: String) {
        guard let server = displays[display], channels[id] == nil, let outbox else { return post(.channelClose(channelId: id)) }
        let channel = DeviceChannel(id: id) { outgoing in
            let frame: DeviceClientFrame = switch outgoing {
            case .data(let data): .channelData(channelId: id, data)
            case .close: .channelClose(channelId: id)
            }
            if case .terminated = outbox.yield(frame.json) { throw DisplayHostError.connectionClosed }
        }
        channels[id] = channel
        Task {
            await server.serve(channel)
            self.channels[id] = nil
        }
    }

    private func endChannels() {
        for channel in channels.values { channel.end() }
        channels = [:]
    }

    private static let maxOpenEvents = 256

    private func post(_ frame: DeviceClientFrame) { outbox?.yield(frame.json) }

    private func receive(_ frame: DeviceServerFrame) async {
        switch frame {
        case .closing, .approvals: break
        case .hostRefused(let reason): refusal = reason
        case .reconcile(let ids): await report(on: ids)
        case .invoke(let call): await take(call)
        case .cancel(let id): await forget(id)
        case .settled(let ids): for id in ids { await forget(id) }
        case .channelOpen(let id, let display): open(id, display: display)
        case .channelData(let id, let data): channels[id]?.receive(data)
        case .channelClose(let id): channels.removeValue(forKey: id)?.end()
        // An unanswered event is sent again with the next connection.
        case .eventOutcome(let id, let outcome): if outcome != .unavailable { events.removeAll { $0.eventId == id } }
        }
    }

    private func report(on ids: [String]) async {
        var reports: [DeviceCallReport] = []
        do {
            let entries = Dictionary(try await journal.entries().map { ($0.callId, $0) }, uniquingKeysWith: { $1 })
            for id in Set(entries.keys).union(running.keys).subtracting(ids) { await forget(id) }
            for id in ids {
                guard let entry = entries[id] else {
                    reports.append(.init(callId: id, state: .unknown))
                    continue
                }
                if let result = entry.result {
                    reports.append(.init(callId: id, state: .completed, result: result))
                } else {
                    reports.append(.init(callId: id, state: running[id] == nil ? .interrupted : .running))
                }
            }
        } catch {
            // Without the journal nothing can be ruled out, least of all that a call ran.
            logger?.error("[DeviceHost] the call journal could not be read: \(error)")
            reports = ids.map { .init(callId: $0, state: running[$0] == nil ? .interrupted : .running) }
        }
        hasReported = true
        post(.reconcile(reports))
    }

    private func take(_ call: DeviceInvoke) async {
        guard hasReported else {
            logger?.warning("[DeviceHost] ignoring a call that came before the calls from earlier connections were settled")
            return
        }
        let id = call.callId
        guard running[id] == nil else { return post(.received(callId: id)) }
        do {
            if let known = try await journal.entries().first(where: { $0.callId == id }) {
                let lost = DeviceCallResult(error: "This call started before the device's app restarted. It may have run.")
                return post(.result(callId: id, known.result ?? lost))
            }
            try await journal.record(DeviceJournalEntry(callId: id, receivedAt: Date()))
        } catch {
            logger?.error("[DeviceHost] a call could not be written to the journal: \(error)")
            return post(.result(callId: id, DeviceCallResult(error: "The device couldn't record this call, so it didn't run it.")))
        }
        post(.received(callId: id))
        let handler = handler
        let work = Task {
            do {
                return try await handler(call)
            } catch is CancellationError {
                return DeviceCallResult(error: "The call was stopped on the device before it finished.")
            } catch {
                return DeviceCallResult(error: "The device failed to run this call: \(error.localizedDescription)")
            }
        }
        let timer = call.deadline.map { deadline in
            Task {
                try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                work.cancel()
            }
        }
        running[id] = Running(task: Task {
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            timer?.cancel()
            await self.finish(id, result)
        })
    }

    private func finish(_ id: String, _ result: DeviceCallResult) async {
        guard running[id]?.forgotten == false else {
            running[id] = nil
            try? await journal.remove(id)
            return
        }
        do {
            try await journal.record(DeviceJournalEntry(callId: id, receivedAt: Date(), result: result))
        } catch {
            logger?.error("[DeviceHost] a result could not be written to the journal: \(error)")
        }
        let forgotten = running[id]?.forgotten ?? false
        running[id] = nil
        if forgotten {
            try? await journal.remove(id)
        } else {
            post(.result(callId: id, result))
        }
    }

    private func forget(_ id: String) async {
        if running[id] != nil {
            running[id]?.forgotten = true
            running[id]?.task.cancel()
        } else {
            try? await journal.remove(id)
        }
    }
}

public struct DeviceJournalEntry: Codable, Sendable {
    public var callId: String
    public var receivedAt: Date
    /// Absent until the call has finished.
    public var result: DeviceCallResult?

    public init(callId: String, receivedAt: Date, result: DeviceCallResult? = nil) {
        self.callId = callId
        self.receivedAt = receivedAt
        self.result = result
    }
}

/// Where a device keeps the calls it took. `record` must not return before the entry would survive a crash.
public protocol DeviceCallJournaling: Sendable {
    func entries() async throws -> [DeviceJournalEntry]
    func record(_ entry: DeviceJournalEntry) async throws
    func remove(_ callId: String) async throws
}

/// A journal with one file per call, in a folder only this app writes.
public actor DeviceCallFileJournal: DeviceCallJournaling {
    private let directory: URL
    private var known: [String: DeviceJournalEntry]?

    public init(directory: URL) { self.directory = directory }

    public func entries() throws -> [DeviceJournalEntry] { Array(try load().values) }

    public func record(_ entry: DeviceJournalEntry) throws {
        var entries = try load()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = url(for: entry.callId)
        let draft = url.appendingPathExtension("new")
        try JSONEncoder().encode(entry).write(to: draft)
        let handle = try FileHandle(forWritingTo: draft)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(draft.path, url.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // The rename itself has to survive too.
        let folder = open(directory.path, O_RDONLY)
        if folder >= 0 {
            fsync(folder)
            close(folder)
        }
        entries[entry.callId] = entry
        known = entries
    }

    public func remove(_ callId: String) throws {
        guard try load()[callId] != nil else { return }
        try FileManager.default.removeItem(at: url(for: callId))
        known?[callId] = nil
    }

    private func load() throws -> [String: DeviceJournalEntry] {
        if let known { return known }
        var entries: [String: DeviceJournalEntry] = [:]
        if FileManager.default.fileExists(atPath: directory.path) {
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.pathExtension == "json" {
                let entry = try JSONDecoder().decode(DeviceJournalEntry.self, from: Data(contentsOf: url))
                entries[entry.callId] = entry
            }
        }
        known = entries
        return entries
    }

    private func url(for callId: String) -> URL {
        directory.appendingPathComponent(Data(callId.utf8).base64URLEncodedString().suffix(200) + ".json")
    }
}
