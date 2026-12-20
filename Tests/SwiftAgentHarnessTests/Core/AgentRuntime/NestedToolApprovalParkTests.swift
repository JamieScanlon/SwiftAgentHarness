import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private actor RunLog {
    private(set) var items: [String] = []
    func ran(_ item: String) { items.append(item) }
}

/// `fan_out` calls `guarded` for two items at once.
private struct FanOutTool: ToolProvider {
    static let outer = "fan_out"
    static let inner = "guarded"
    let log: RunLog

    var name: String { "fan-out" }

    func availableTools() async -> [ToolDefinition] {
        [
            ToolDefinition(name: Self.outer, description: "handles every item", parameters: [], type: .function),
            ToolDefinition(
                name: Self.inner,
                description: "handles one item",
                parameters: [ToolDefinition.Parameter(name: "item", description: "the item", type: "string", required: true)],
                type: .function
            ),
        ]
    }

    func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        if toolCall.name == Self.inner {
            guard case .object(let arguments) = toolCall.arguments, case .string(let item)? = arguments["item"] else {
                return ToolResult(success: false, content: "", toolCallId: toolCall.id, error: "no item")
            }
            await log.ran(item)
            return ToolResult(success: true, content: "handled \(item)", toolCallId: toolCall.id)
        }
        guard let dispatcher = NestedToolDispatcher.current else {
            return ToolResult(success: false, content: "", toolCallId: toolCall.id, error: "no dispatcher")
        }
        let parent = ToolCallParent(toolCallID: toolCall.id ?? "", toolName: Self.outer, callerKind: .tool)
        let lines = await withTaskGroup(of: String.self) { group in
            for item in ["a", "b"] {
                group.addTask {
                    let call = ToolCallRequest(id: nil, name: Self.inner, arguments: .object(["item": .string(item)]))
                    return switch await dispatcher.dispatch(call, parent: parent) {
                    case .completed(let result): result.content
                    case .refused(let reason): "\(item) refused: \(reason)"
                    case .approvalRequired: "\(item) needs approval"
                    case .parked: "\(item) parked"
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        return ToolResult(success: true, content: lines.sorted().joined(separator: "\n"), toolCallId: toolCall.id)
    }
}

@Suite("Nested approvals of a tool that calls tools")
struct NestedToolApprovalParkTests {
    private static func boot(_ store: RestartRecoveryStore, model: ApprovalScriptedLLM, log: RunLog, create: Bool = false) async throws -> RestartHost {
        try await store.boot(
            createConversation: create,
            toolPolicy: ToolPolicyConfiguration(approvalRequiredToolNames: [FanOutTool.inner], approvalTimeoutMilliseconds: 3_600_000),
            model: model,
            tools: [FanOutTool(log: log)]
        )
    }

    private static func parks(_ host: RestartHost, _ conversationID: UUID) async -> [ParkRecord] {
        await host.admissionRecord(conversationID)?.parks ?? []
    }

    private static func start(_ host: RestartHost) async throws -> (conversationID: UUID, runID: UUID) {
        let conversationID = try await host.conversationID()
        let runID = try #require(
            try await host.append("go", conversationID: conversationID, from: InputAdmissionHost.submitter("account-alice")).response.runId
        )
        await waitUntil(timeoutMS: 15_000) { await parks(host, conversationID).count == 2 }
        try #require(await parks(host, conversationID).count == 2)
        return (conversationID, runID)
    }

    private static func decide(
        _ host: RestartHost, _ conversationID: UUID, _ runID: UUID, item: String, _ status: ToolApprovalResolutionStatus = .approved
    ) async throws {
        try await host.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
            conversationID: conversationID, runID: runID, toolName: FanOutTool.inner, route: .user, status: status, source: "test",
            reason: nil, arguments: .object(["item": .string(item)])
        )
    }

    private static func item(of park: ParkRecord) -> String? {
        park.approval.map { $0.argumentsJSON.contains("\"a\"") ? "a" : "b" }
    }

    @Test("Two nested approvals at once are two waits of one parked call, and each ends with its own decision")
    func separateParks() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: FanOutTool.outer)
        let log = RunLog()
        let host = try await Self.boot(store, model: model, log: log, create: true)
        let (conversationID, runID) = try await Self.start(host)

        let parks = await Self.parks(host, conversationID)
        #expect(parks.allSatisfy { $0.toolCallIds == [model.toolCallID] && $0.kind == .approval })
        #expect(Set(parks.compactMap(\.nestedCallID)).count == 2)
        #expect(Set(parks.flatMap(\.wake.signals)).count == 2)
        let summaries = ParkSummary.summaries(of: parks)
        #expect(summaries.map(\.toolCallIds) == [[model.toolCallID]])
        #expect(summaries.first?.nested?.map(\.tool) == [FanOutTool.inner, FanOutTool.inner])

        try await Self.decide(host, conversationID, runID, item: "a")
        await waitUntil(timeoutMS: 10_000) { await log.items == ["a"] }
        #expect(await log.items == ["a"])
        #expect(await Self.parks(host, conversationID).map(Self.item) == ["b"])
        #expect((await host.runtime.modelConversation(id: conversationID))?.resourceRunStatus == .awaitingApproval)

        try await Self.decide(host, conversationID, runID, item: "b", .denied)
        await host.awaitIdle(conversationID)
        #expect(await log.items == ["a"])
        let result = try #require(await model.toolResults.first)
        #expect(result.contains("handled a") && result.contains("b refused"), "\(result)")
        #expect(await Self.parks(host, conversationID).isEmpty)
    }

    @Test("After a restart both are asked again; one decision runs the tool again, which waits for the other")
    func separateParksAcrossRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: FanOutTool.outer)
        let log = RunLog()
        let first = try await Self.boot(store, model: model, log: log, create: true)
        let (conversationID, runID) = try await Self.start(first)
        let stored = Set(await Self.parks(first, conversationID).compactMap(\.nestedCallID))

        let second = try await Self.boot(store, model: model, log: log)
        await waitUntil(timeoutMS: 10_000) { await second.lifecycleEvents(conversationID, .toolApprovalRequired).count == 2 }
        #expect(await second.lifecycleEvents(conversationID, .toolApprovalRequired).count == 2)

        try await Self.decide(second, conversationID, runID, item: "a")
        await waitUntil(timeoutMS: 15_000) {
            let parks = await Self.parks(second, conversationID)
            return parks.count == 1 && parks.allSatisfy { !stored.contains($0.nestedCallID ?? "") }
        }
        let remaining = await Self.parks(second, conversationID)
        #expect(remaining.map(Self.item) == ["b"])
        #expect(await model.toolResults.isEmpty)

        try await Self.decide(second, conversationID, runID, item: "b")
        await waitUntil(timeoutMS: 15_000) { await !model.toolResults.isEmpty }
        await second.awaitIdle(conversationID)
        #expect(await log.items.sorted() == ["a", "b"])
        let result = try #require(await model.toolResults.first)
        #expect(result.contains("handled a") && result.contains("handled b"), "\(result)")
        #expect(await Self.parks(second, conversationID).isEmpty)
        #expect(await second.runs(conversationID).count == 1)
    }
}
