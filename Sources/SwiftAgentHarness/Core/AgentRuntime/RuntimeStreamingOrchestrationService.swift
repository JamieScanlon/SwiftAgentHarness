import EasyJSON
import Foundation
import SwiftAgentKit

/// Runtime-owned APILayer streaming boundary wired to agent runtime and replay services.
public final class RuntimeStreamingOrchestrationService: APILayerChatRuntimeManaging, Sendable {
    private let agentRuntime: any AgentRuntimeStreamingServicing & AgentRuntimeRunControlling
    private let conversationReplay: ConversationReplayService

    public convenience init(
        agentRuntimeSessionService: AgentRuntimeSessionService,
        conversationReplay: ConversationReplayService
    ) {
        self.init(
            agentRuntime: agentRuntimeSessionService,
            conversationReplay: conversationReplay
        )
    }

    init(
        agentRuntime: any AgentRuntimeStreamingServicing & AgentRuntimeRunControlling,
        conversationReplay: ConversationReplayService
    ) {
        self.agentRuntime = agentRuntime
        self.conversationReplay = conversationReplay
    }

    public func apiMessageStream(for conversationID: UUID?) async throws -> AsyncStream<[Message]> {
        try await agentRuntime.serviceRuntimeMessageStream(for: conversationID)
    }

    public func apiSendMessageAndStreamResponse(
        conversationID: UUID,
        _ text: String,
        images: [Message.Image],
        enableTools: Bool,
        enableAgents: Bool,
        expectedPreviousTailHarnessMessageID: UUID?,
        inputTrustRaw: String?,
        resolvedInputTrustClass: TrustPolicyClass? = nil,
        systemReminder: String?,
        originSurface: String? = nil,
        originSenderID: String? = nil,
        originSenderIsOwner: Bool? = nil
    ) async throws -> ChatStreamResponse {
        let configuration = MessageOutputTurnConfiguration.forAPISend(
            enableTools: enableTools,
            enableAgents: enableAgents,
            expectedPreviousTailHarnessMessageID: expectedPreviousTailHarnessMessageID,
            inputTrustRaw: inputTrustRaw,
            resolvedInputTrustClass: resolvedInputTrustClass,
            systemReminder: systemReminder,
            originSurface: originSurface,
            originSenderID: originSenderID,
            originSenderIsOwner: originSenderIsOwner
        )
        return try await agentRuntime.serviceRuntimeSendMessageAndStreamResponse(
            text,
            images: images,
            conversationID: conversationID,
            configuration: configuration
        )
    }

    public func apiRevertToUserMessageAndStreamResponse(
        conversationID: UUID,
        messageID: UUID,
        enableTools: Bool,
        enableAgents: Bool
    ) async throws -> ChatStreamResponse {
        try await agentRuntime.serviceRuntimeRevertToUserMessageAndStreamResponse(
            conversationID: conversationID,
            messageID: messageID,
            configuration: MessageOutputTurnConfiguration.forInteractiveSend(
                base: AgentRuntimeTurnConfiguration(enableTools: enableTools, enableAgents: enableAgents),
                originSurface: InteractiveSurfaceID.rest
            )
        )
    }

    public func apiSplitConversationAtUserMessage(
        conversationID: UUID,
        messageID: UUID,
        enableTools: Bool,
        enableAgents: Bool
    ) async throws -> ChatStreamResponse {
        try await agentRuntime.serviceRuntimeSplitConversationAtUserMessage(
            conversationID: conversationID,
            messageID: messageID,
            configuration: MessageOutputTurnConfiguration.forInteractiveSend(
                base: AgentRuntimeTurnConfiguration(enableTools: enableTools, enableAgents: enableAgents),
                originSurface: InteractiveSurfaceID.rest
            )
        )
    }

    public func apiCancelMessageStream() async {
        await agentRuntime.cancelMessageStreamForAPI()
    }

    public func apiSetOrchestrationStateTopicRefreshHandler(
        _ handler: @escaping @Sendable (UUID, ConversationOrchestrationState) async -> Void
    ) async {
        await agentRuntime.setOrchestrationStateTopicRefreshHandler(handler)
    }

    public func apiClearOrchestrationStateTopicRefreshHandler() async {
        await agentRuntime.clearOrchestrationStateTopicRefreshHandler()
    }

    public func apiStartConversationReplay(conversationID: UUID, enableTools: Bool, enableAgents: Bool) async throws {
        try await conversationReplay.serviceRuntimeStartConversationReplay(
            sourceConversationID: conversationID,
            configuration: .init(enableTools: enableTools, enableAgents: enableAgents)
        )
    }

    public func apiStopConversationReplay(conversationID: UUID) async {
        await conversationReplay.stopConversationReplay(conversationID: conversationID)
    }

    public func apiIsConversationReplayActive(conversationID: UUID) async -> Bool {
        await conversationReplay.isConversationReplayActive(conversationID: conversationID)
    }

    public func apiRequestTurnLoopStop(conversationID: UUID) async {
        await agentRuntime.requestTurnLoopStop(conversationID: conversationID)
    }

    public func apiAppendInput(_ command: AppendInputCommand) async throws -> AppendInputOutcome {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else {
            throw APILayerConversationAPIError.unsupported
        }
        let base = command.configuration
        var resolved = command
        resolved.configuration = MessageOutputTurnConfiguration.forAPISend(
            enableTools: base.enableTools,
            enableAgents: base.enableAgents,
            expectedPreviousTailHarnessMessageID: base.expectedPreviousTailHarnessMessageID,
            inputTrustRaw: base.inputTrustRaw,
            resolvedInputTrustClass: base.resolvedInputTrustClass,
            systemReminder: base.ephemeralSystemReminder,
            originSurface: base.originSurface,
            originSenderID: base.originSenderID,
            originSenderIsOwner: base.originSenderIsOwner
        )
        return try await admission.appendInput(resolved)
    }

    public func apiListPendingInputs(conversationID: UUID) async -> [PendingInput] {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { return [] }
        return await admission.pendingInputsForAPI(conversationID: conversationID)
    }

    public func apiWithdrawPendingInput(conversationID: UUID, inputID: UUID, requester: InputSubmitter) async throws -> PendingInput {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else {
            throw InputAdmissionError.inputNotFound(inputID: inputID)
        }
        return try await admission.withdrawPendingInputForAPI(conversationID: conversationID, inputID: inputID, requester: requester)
    }

    public func apiCancelRun(
        conversationID: UUID,
        runID: UUID,
        canceller: InputSubmitter?,
        pending: CancelPendingInputs
    ) async throws -> [UUID] {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else {
            try await apiCancelRun(conversationID: conversationID, runID: runID)
            return []
        }
        return try await admission.cancelActiveRunForAPI(
            conversationID: conversationID,
            runID: runID,
            canceller: canceller,
            pending: pending
        )
    }

    public func apiSignalRun(conversationID: UUID, runID: UUID, key: String, value: JSON, sender: SignalSender, requestId: String?) async -> SignalDeliveryResult {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { return .notFound }
        return await admission.signalRun(conversationID: conversationID, runID: runID, key: key, value: value, sender: sender, requestId: requestId)
    }

    public func apiPendingElicitations(conversationID: UUID) async -> [ElicitationCard] {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { return [] }
        return await admission.pendingElicitations(conversationID: conversationID)
    }

    public func apiPauseRun(conversationID: UUID, runID: UUID, until: Date?, requester: InputSubmitter, requestId: String?) async throws -> RunControlResponse {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { throw RunControlError.runNotInFlight }
        return try await admission.pauseRun(conversationID: conversationID, runID: runID, until: until, requester: requester, requestId: requestId)
    }

    public func apiResumeRun(conversationID: UUID, runID: UUID, requester: InputSubmitter, requestId: String?) async throws -> RunControlState {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { throw RunControlError.runNotInFlight }
        return try await admission.resumeRun(conversationID: conversationID, runID: runID, requester: requester, requestId: requestId)
    }

    public func apiRunRecordsRetryAfterSeconds(conversationID: UUID) async -> Int? {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { return nil }
        return await admission.runRecordsRetryAfterSeconds(conversationID: conversationID)
    }

    public func apiRunControlSnapshot(conversationID: UUID) async -> RunControlSnapshot {
        guard let admission = agentRuntime as? any AgentRuntimeInputAdmissionServicing else { return .empty }
        return await admission.runControlSnapshotForAPI(conversationID: conversationID)
    }

    public func apiCancelRun(conversationID: UUID, runID: UUID) async throws {
        try await agentRuntime.cancelActiveRunForAPI(conversationID: conversationID, runID: runID)
    }

    public func apiListConversationRuns(conversationID: UUID, filter: ConversationRunListFilter) async -> ConversationRunListResponse {
        await agentRuntime.listRunsForAPI(conversationID: conversationID, filter: filter)
    }

    public func apiGetConversationRun(conversationID: UUID, runID: UUID, includeProjectionDetail: Bool) async -> ConversationRunInfo? {
        await agentRuntime.getRunForAPI(
            conversationID: conversationID,
            runID: runID,
            includeProjectionDetail: includeProjectionDetail
        )
    }
}
