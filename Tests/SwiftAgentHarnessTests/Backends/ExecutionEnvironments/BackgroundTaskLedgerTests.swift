import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

private final class MemoryTaskStore: BackgroundTaskStoring {
    private let rows = Mutex<[BackgroundTaskRecord]>([])
    private let broken = Mutex(false)
    struct Unreadable: Error {}

    func load() throws -> [BackgroundTaskRecord] {
        if broken.withLock({ $0 }) { throw Unreadable() }
        return rows.withLock { $0 }
    }
    func save(_ records: [BackgroundTaskRecord]) throws { rows.withLock { $0 = records } }
    func breakReads() { broken.withLock { $0 = true } }
    var records: [BackgroundTaskRecord] { rows.withLock { $0 } }
}

private actor Announcements {
    private(set) var told: [(taskID: String, outcome: BackgroundTaskOutcome, moment: BackgroundTaskAnnouncementMoment)] = []
    private var isBusy = false
    func setBusy(_ busy: Bool) { isBusy = busy }
    func tell(_ record: BackgroundTaskRecord, _ outcome: BackgroundTaskOutcome, _ moment: BackgroundTaskAnnouncementMoment) -> Bool {
        if isBusy, moment == .whenIdle { return false }
        told.append((record.taskID, outcome, moment))
        return true
    }
}

@Suite("Background task ledger")
struct BackgroundTaskLedgerTests {
    private let store = MemoryTaskStore()
    private let announcements = Announcements()
    private let registry = BashProcessRegistry()
    private let conversation = UUID()

    private func ledger(epoch: String = "one") -> BackgroundTaskLedger {
        let ledger = BackgroundTaskLedger(epoch: epoch, registry: registry) { [store] in store }
        ledger.announcer.install { [announcements] in await announcements.tell($0, $1, $2) }
        return ledger
    }

    private func start(_ script: String, in ledger: BackgroundTaskLedger) async throws -> String {
        let id = try await registry.register(
            sessionSlug: conversation.uuidString, argv: ["/bin/bash", "-c", script], env: [:], cwd: nil
        )
        await ledger.started(taskID: id, sessionKey: conversation.uuidString, command: script)
        return id
    }

    @Test("an exit is announced once, with its code, and its row goes away")
    func exit() async throws {
        let ledger = ledger()
        let id = try await start("read line; exit 3", in: ledger)
        #expect(store.records.map(\.taskID) == [id])
        try await registry.sendKeys(id: id, sessionSlug: conversation.uuidString, data: Data("\n".utf8))
        await waitUntil { await announcements.told.count == 1 }
        #expect(await announcements.told.first?.outcome == .exited(3))
        await waitUntil { store.records.isEmpty }
        #expect(store.records.isEmpty)
        await ledger.announce(conversationID: conversation, .whenIdle)
        #expect(await announcements.told.count == 1)
    }

    @Test("an exit during a run waits until the run is between two model calls")
    func busy() async throws {
        await announcements.setBusy(true)
        let ledger = ledger()
        let id = try await start("exit 0", in: ledger)
        await waitUntil { store.records.first?.outcome != nil }
        #expect(await announcements.told.isEmpty)
        let run = UUID()
        await ledger.announce(conversationID: UUID(), .betweenCalls(of: run))
        #expect(await announcements.told.isEmpty)
        await ledger.announce(conversationID: conversation, .betweenCalls(of: run))
        #expect(await announcements.told.map(\.taskID) == [id])
        #expect(store.records.isEmpty)
    }

    @Test("a command the model stopped or read to its end isn't announced, and no other conversation can settle it")
    func settled() async throws {
        let ledger = ledger()
        let id = try await start("sleep 30", in: ledger)
        await ledger.settled(taskID: id, sessionKey: UUID().uuidString)
        #expect(store.records.count == 1)
        await ledger.settled(taskID: id, sessionKey: conversation.uuidString)
        #expect(store.records.isEmpty)
        await registry.kill(id: id, sessionSlug: conversation.uuidString)
        await ledger.announce(conversationID: conversation, .whenIdle)
        #expect(await announcements.told.isEmpty)
    }

    @Test("a command stopped by anyone else is announced as stopped")
    func stopped() async throws {
        let ledger = ledger()
        let id = try await start("sleep 30", in: ledger)
        await registry.kill(id: id, sessionSlug: conversation.uuidString)
        await waitUntil { await announcements.told.count == 1 }
        #expect(await announcements.told.first?.outcome == .stopped)
    }

    private func row(_ id: String, epoch: String, group: LeftoverProcessGroup? = nil, outcome: BackgroundTaskOutcome? = nil) -> BackgroundTaskRecord {
        BackgroundTaskRecord(
            taskID: id, conversationID: conversation, command: "make", startedAt: Date(), processEpoch: epoch,
            processGroup: group, outcome: outcome
        )
    }

    @Test("the next process reports rows left behind as lost, but keeps an exit that was already known")
    func lost() async throws {
        try store.save([row("a", epoch: "one"), row("b", epoch: "one", outcome: .exited(0)), row("c", epoch: "two")])
        let ledger = ledger(epoch: "two")
        #expect(await ledger.takeOverLeftovers() == [conversation])
        await ledger.announce(conversationID: conversation, .beforeRunsStart)
        let told = await announcements.told
        #expect(Dictionary(uniqueKeysWithValues: told.map { ($0.taskID, $0.outcome) }) == ["a": .lost, "b": .exited(0)])
        #expect(store.records.map(\.taskID) == ["c"])
        #expect(await ledger.takeOverLeftovers().isEmpty)
    }

    @Test("earlier rows survive a failed read")
    func unreadable() async throws {
        try store.save([row("a", epoch: "one")])
        store.breakReads()
        let id = try await start("exit 0", in: ledger(epoch: "two"))
        #expect(!id.isEmpty)
        #expect(store.records.map(\.taskID) == ["a"])
    }

    #if os(macOS)
    private func isRunning(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    @Test("what still runs of a lost command is killed, with or without the process that led it")
    func killsLeftovers() async throws {
        let led = try ShellProcessRunner.startSupervised(argv: ["/bin/bash", "-c", "sleep 60 & wait"])
        let group = try #require(LeftoverProcessGroup(leader: led.pid))
        try store.save([row("a", epoch: "one", group: group)])
        _ = await ledger(epoch: "two").takeOverLeftovers()
        let result = try await led.wait(timeoutSeconds: 10)
        #expect(result.exitCode != 0)

        let orphaning = try ShellProcessRunner.startSupervised(
            argv: ["/bin/bash", "-c", "sleep 60 >/dev/null 2>&1 & echo $!; read line"], keepStdinOpen: true
        )
        await waitUntil { !orphaning.liveStdout.isEmpty }
        let child = try #require(Int32(String(decoding: orphaning.liveStdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let orphaned = try #require(LeftoverProcessGroup(leader: orphaning.pid))
        orphaning.sendKeys(Data("\n".utf8))
        _ = try await orphaning.wait(timeoutSeconds: 10)
        #expect(isRunning(child))
        #expect(orphaned.kill())
        await waitUntil { !isRunning(child) }
        #expect(!isRunning(child))
    }

    @Test("a group id that passed to another process is left alone")
    func reusedGroupID() async throws {
        let other = try ShellProcessRunner.startSupervised(argv: ["/bin/bash", "-c", "read line"], keepStdinOpen: true)
        var stale = try #require(LeftoverProcessGroup(leader: other.pid))
        stale.leaderStartedAt -= 1
        #expect(!stale.kill())
        #expect(isRunning(other.pid))
        other.sendKeys(Data("\n".utf8))
        #expect(try await other.wait(timeoutSeconds: 10).exitCode == 0)
    }
    #endif
}
