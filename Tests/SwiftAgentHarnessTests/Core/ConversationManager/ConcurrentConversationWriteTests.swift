import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Writers of one conversation don't undo each other")
struct ConcurrentConversationWriteTests {
    private static let rounds = 40

    private func boot() async throws -> (host: HarnessRuntimeSession, conversationID: UUID) {
        let host = try await RestartRecoveryStore().boot(createConversation: true)
        return (host.host, try await host.conversationID())
    }

    @Test("A tool loaded while messages are appended stays loaded")
    func loadDuringAppend() async throws {
        let (host, conversationID) = try await boot()
        let messaging = await host.conversationMessagingRuntimeService
        let orchestrator = await host.orchestratorRuntimeService
        for round in 0..<Self.rounds {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await messaging.appendMessagesToConversation(
                        [Message(id: UUID(), role: .user, content: "message \(round)")], conversationID: conversationID
                    )
                }
                group.addTask {
                    for _ in 0..<(round % 8) { await Task.yield() }
                    await orchestrator.persistLoadedDeferredTools(
                        ["tool_\(round)"], conversationID: conversationID, trigger: .directCall, queries: []
                    )
                }
            }
        }
        let metadata = await host.modelConversation(id: conversationID)?.metadata
        #expect(DeferredToolLoading.loadedToolNames(from: metadata) == Set((0..<Self.rounds).map { "tool_\($0)" }))
    }

    @Test("A direct call to an unloaded tool counts as a load: journaled, logged as a cache break, and in the loaded set")
    func directCallIsALoad() async throws {
        let store = try RestartRecoveryStore()
        let booted = try await store.boot(createConversation: true)
        let host = booted.host
        let conversationID = try await booted.conversationID()
        await host.orchestratorRuntimeService.persistLoadedDeferredTools(
            ["echo"], conversationID: conversationID, trigger: .directCall, queries: []
        )
        let metadata = await host.modelConversation(id: conversationID)?.metadata
        #expect(DeferredToolLoading.loadedToolNames(from: metadata) == ["echo"])
        #expect(await host.contextProjectionService.consumePendingCacheBreakEvents(conversationID: conversationID).contains(.deferredToolLoad))
    }

    @Test("A run's update from an older copy keeps what was written since, in memory and on disk")
    func staleRunUpdate() async throws {
        let store = try RestartRecoveryStore()
        let booted = try await store.boot(createConversation: true)
        let host = booted.host
        let conversationID = try await booted.conversationID()
        var copy = try #require(await host.modelConversation(id: conversationID))
        await host.orchestratorRuntimeService.persistLoadedDeferredTools(
            ["echo"], conversationID: conversationID, trigger: .directCall, queries: []
        )
        let message = Message(id: UUID(), role: .user, content: "newer")
        await host.conversationMessagingRuntimeService.appendMessagesToConversation([message], conversationID: conversationID)

        copy.state = .generating
        copy.agenticPhase = .executingTools
        await host.conversationMessagingRuntimeService.update(conversation: copy)

        let latest = try #require(await host.modelConversation(id: conversationID))
        #expect(latest.state == .generating)
        #expect(latest.agenticPhase == .executingTools)
        #expect(latest.messages.contains { $0.id == message.id })
        #expect(DeferredToolLoading.loadedToolNames(from: latest.metadata) == ["echo"])

        let restarted = try await store.boot()
        let reloaded = await restarted.host.modelConversation(id: conversationID)
        #expect(DeferredToolLoading.loadedToolNames(from: reloaded?.metadata) == ["echo"])
    }

    @Test("Tools loaded at the same time all stay loaded")
    func loadsAtOnce() async throws {
        let (host, conversationID) = try await boot()
        let orchestrator = await host.orchestratorRuntimeService
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<Self.rounds {
                group.addTask {
                    await orchestrator.persistLoadedDeferredTools(
                        ["tool_\(index)"], conversationID: conversationID, trigger: .search, queries: []
                    )
                }
            }
        }
        let metadata = await host.modelConversation(id: conversationID)?.metadata
        #expect(DeferredToolLoading.loadedToolNames(from: metadata) == Set((0..<Self.rounds).map { "tool_\($0)" }))
    }

    @Test("Messages appended at the same time are all in the conversation once their appends return")
    func appendsAtOnce() async throws {
        let (host, conversationID) = try await boot()
        let messaging = await host.conversationMessagingRuntimeService
        var missing = 0
        for round in 0..<Self.rounds {
            let ids = (0..<4).map { _ in UUID() }
            await withTaskGroup(of: Void.self) { group in
                for (offset, id) in ids.enumerated() {
                    group.addTask {
                        for _ in 0..<(round % 8 * offset) { await Task.yield() }
                        await messaging.appendMessagesToConversation(
                            [Message(id: id, role: .user, content: "message \(round).\(offset)")], conversationID: conversationID
                        )
                    }
                }
            }
            let present = Set(await host.modelConversation(id: conversationID)?.messages.map(\.id) ?? [])
            missing += Set(ids).subtracting(present).count
        }
        #expect(missing == 0)
    }
}
