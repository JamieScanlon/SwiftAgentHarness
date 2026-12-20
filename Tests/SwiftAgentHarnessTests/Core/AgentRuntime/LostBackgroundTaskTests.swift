import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Lost background work after a restart")
struct LostBackgroundTaskTests {
    private func leaveBehind(_ conversationID: UUID, in store: RestartRecoveryStore) throws -> UUID {
        let record = BackgroundTaskRecord(
            taskID: UUID().uuidString, conversationID: conversationID, command: "make all", startedAt: Date(), processEpoch: "earlier"
        )
        try CatalogBackgroundTaskStore(persistence: store.persistence).save([record])
        return BackgroundTaskNotice.messageID(taskID: record.taskID)
    }

    private func notices(_ host: RestartHost, _ conversationID: UUID, _ id: UUID) async -> [Message] {
        await host.host.modelConversation(id: conversationID)?.messages.filter { $0.id == id } ?? []
    }

    @Test("a conversation whose run had finished is told once, and the next turn's model reads it")
    func idleConversation() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(createConversation: true)
        let id = try await first.conversationID()
        try await first.append("hello", conversationID: id)
        await first.awaitIdle(id)
        let notice = try leaveBehind(id, in: store)

        let second = try await store.boot()
        #expect(await notices(second, id, notice).count == 1)
        #expect(await notices(second, id, notice).first?.content.contains("`make all`") == true)
        #expect(try CatalogBackgroundTaskStore(persistence: store.persistence).load().isEmpty)
        try await second.append("and now", conversationID: id)
        await second.awaitIdle(id)
        #expect(await second.llm.requests.last?.contains { $0.content.contains("was lost when the harness restarted") } == true)

        let third = try await store.boot()
        #expect(await notices(third, id, notice).count == 1)
    }

    @Test("an interrupted run that continues hears of it before its first model call")
    func continuedRun() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(llm: RestartScriptedLLM(crashing: true), createConversation: true)
        let id = try await first.conversationID()
        try await first.append("work", conversationID: id)
        await first.awaitModelCall()
        let notice = try leaveBehind(id, in: store)

        let second = try await store.boot()
        await waitUntil(timeoutMS: 10_000) { await second.llm.requestCount >= 1 }
        #expect(await second.llm.requests.first?.contains { $0.content.contains("was lost when the harness restarted") } == true)
        await second.awaitIdle(id)
        #expect(await notices(second, id, notice).count == 1)
    }
}
