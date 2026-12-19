import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Approval waits as parks")
struct ApprovalParkTests {
    private static let toolName = ApprovalScriptedLLM.toolName

    private static func policy(timeout: Int? = 3_600_000) -> ToolPolicyConfiguration {
        ToolPolicyConfiguration(
            approvalRequiredToolNames: [toolName],
            approvalTimeoutMilliseconds: timeout
        )
    }

    private static func boot(
        _ store: RestartRecoveryStore,
        model: ApprovalScriptedLLM,
        authority: (any RequesterAuthorityChecking)? = nil,
        createConversation: Bool = false,
        parkPolicy: ParkPolicy? = nil,
        approvalTimeout: Int? = 3_600_000,
        automations: (any AutomationDefinitionLookup)? = nil
    ) async throws -> RestartHost {
        try await store.boot(
            authority: authority,
            createConversation: createConversation,
            toolPolicy: policy(timeout: approvalTimeout),
            model: model,
            parkPolicy: parkPolicy,
            automations: automations
        )
    }

    private static func approvalPrompts(_ host: RestartHost, _ conversationID: UUID) async -> [RuntimeLifecycleEventPayload] {
        await host.lifecycleEvents(conversationID, .toolApprovalRequired).filter { $0.toolName == toolName }
    }

    private static func resolve(
        _ host: RestartHost,
        _ conversationID: UUID,
        runID: UUID?,
        _ status: ToolApprovalResolutionStatus
    ) async throws {
        try await host.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
            conversationID: conversationID,
            runID: runID,
            toolName: toolName,
            route: .user,
            status: status,
            source: "test",
            reason: nil
        )
    }

    private static func toolResult(_ host: RestartHost, _ conversationID: UUID, callID: String) async throws -> Message? {
        try await host.host.listMessages(conversationID: conversationID).first { $0.role == .tool && $0.toolCallId == callID }
    }

    /// Parks an approval in a host that is then abandoned without a shutdown, as a crashed process is.
    private static func parkThenCrash(
        _ store: RestartRecoveryStore,
        model: ApprovalScriptedLLM,
        from submitter: InputSubmitter = InputAdmissionHost.submitter("account-alice"),
        approvalTimeout: Int? = 3_600_000,
        automations: (any AutomationDefinitionLookup)? = nil
    ) async throws -> (conversationID: UUID, runID: UUID) {
        let first = try await boot(
            store, model: model, createConversation: true, approvalTimeout: approvalTimeout, automations: automations
        )
        let conversationID = try await first.conversationID()
        let outcome = try await first.append("look it up", conversationID: conversationID, from: submitter)
        let runID = try #require(outcome.response.runId)
        await waitUntil(timeoutMS: 10_000) { !(await first.admissionRecord(conversationID)?.parks ?? []).isEmpty }
        return (conversationID, runID)
    }

    @Test("an approval wait is stored as a park, and the decision wakes it in the same run")
    func inProcessParkAndWake() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let host = try await Self.boot(store, model: model, createConversation: true)
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("look it up", conversationID: conversationID)
        let runID = try #require(outcome.response.runId)

        await waitUntil(timeoutMS: 10_000) { !(await host.admissionRecord(conversationID)?.parks ?? []).isEmpty }
        let park = try #require(await host.admissionRecord(conversationID)?.parks.first)
        #expect(park.runId == runID)
        #expect(park.kind == .approval)
        #expect(park.onInput == .supersede)
        #expect(park.toolCallIds == [model.toolCallID])
        #expect(park.wake.signals == [ParkRecord.approvalSignalKey(toolCallID: model.toolCallID)])
        #expect((await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" && $0.runId == runID })
        // The event follows the park record.
        await waitUntil(timeoutMS: 10_000) { !(await host.lifecycleEvents(conversationID, .runParked)).isEmpty }
        #expect((await host.lifecycleEvents(conversationID, .runParked)).count == 1)

        try await Self.resolve(host, conversationID, runID: runID, .approved)
        await host.awaitIdle(conversationID)

        let markers = await host.transcriptMarkers(conversationID)
        let woken = try #require(markers.first { $0.customType == "run_woken" })
        #expect(woken.runId == runID)
        #expect(woken.reason == ParkWakeReason.signal.rawValue)
        #expect((await host.admissionRecord(conversationID))?.parks.isEmpty ?? true)
        let result = try #require(try await Self.toolResult(host, conversationID, callID: model.toolCallID))
        #expect(!result.content.contains("denied"), "\(result.content)")
        #expect(await host.runs(conversationID).count == 1)
    }

    @Test("approving once runs one of two identical calls; the other is asked about itself")
    func allowOnceCoversOneOfTwins() async throws {
        let store = try RestartRecoveryStore()
        let twin = "call_twin_\(UUID().uuidString.prefix(8))"
        let model = ApprovalScriptedLLM(twinCallID: twin)
        let host = try await Self.boot(store, model: model, createConversation: true)
        let conversationID = try await host.conversationID()
        let runID = try #require(try await host.append("look it up twice", conversationID: conversationID).response.runId)

        await waitUntil(timeoutMS: 10_000) { (await Self.approvalPrompts(host, conversationID)).count == 1 }
        try await Self.resolve(host, conversationID, runID: runID, .approved)
        await waitUntil(timeoutMS: 10_000) { (await Self.approvalPrompts(host, conversationID)).count == 2 }
        let prompts = await Self.approvalPrompts(host, conversationID)
        #expect(Set(prompts.compactMap(\.toolCallID)) == [model.toolCallID, twin])

        try await Self.resolve(host, conversationID, runID: runID, .denied)
        await host.awaitIdle(conversationID)
        let first = try #require(try await Self.toolResult(host, conversationID, callID: model.toolCallID))
        let second = try #require(try await Self.toolResult(host, conversationID, callID: twin))
        #expect([first, second].filter { $0.content.contains("denied") }.count == 1)
        #expect((await Self.approvalPrompts(host, conversationID)).count == 2)
    }

    @Test("a steer from someone who couldn't approve the call waits behind it")
    func strangerSteerWaits() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let host = try await Self.boot(store, model: model, createConversation: true)
        let conversationID = try await host.conversationID()
        let runID = try #require(try await host.append("look it up", conversationID: conversationID).response.runId)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(host, conversationID)).isEmpty }
        _ = try await host.runtime.appendInput(AppendInputCommand(
            conversationID: conversationID, text: "never mind", delivery: .steer,
            submitter: InputAdmissionHost.submitter("account-bob"),
            configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
        ))
        #expect((await host.admissionRecord(conversationID))?.parks.count == 1)
        try await Self.resolve(host, conversationID, runID: runID, .approved)
        await host.awaitIdle(conversationID)
        let result = try #require(try await Self.toolResult(host, conversationID, callID: model.toolCallID))
        #expect(!result.content.localizedCaseInsensitiveContains("superseded"), "\(result.content)")
    }

    @Test("an approval pending across a restart is asked again, and approving it wakes the call")
    func approvalSurvivesRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)

        let second = try await Self.boot(store, model: model)
        let prompt = try #require(await Self.approvalPrompts(second, conversationID).first)
        #expect(prompt.runID == runID)
        #expect(prompt.toolCallID == model.toolCallID)
        #expect(await second.inFlightRunIDOnRuntime(conversationID) == runID)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_orphaned" })

        try await Self.resolve(second, conversationID, runID: runID, .approved)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)

        let result = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(!result.content.contains("denied"), "\(result.content)")
        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_woken" && $0.runId == runID })
        #expect(!markers.contains { $0.customType == "run_continued" })
        let record = try #require(await second.admissionRecord(conversationID))
        #expect(record.parks.isEmpty)
        #expect(record.inFlight == nil)
        let runs = await second.runs(conversationID)
        #expect(runs.count == 1)
        #expect(runs.first?.id == runID)
        #expect(!(await second.lifecycleEvents(conversationID, .runWoken)).isEmpty)
    }

    @Test("an automation's approval asked again after a restart keeps its scope line and mints a grant, not a rule")
    func automationApprovalSurvivesRestart() async throws {
        let nightly = AutomationReference(kind: .schedule, id: "nightly")
        let automations = StaticAutomationLookup(AutomationDefinition(
            reference: nightly, name: "nightly digest", generation: 0, prompt: "Run the digest", senderVerdict: "system"
        ))
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(
            store, model: model, from: AutomationRunTestSupport.submitter(automation: nightly), automations: automations
        )

        let second = try await Self.boot(store, model: model, automations: automations)
        let prompt = try #require(await Self.approvalPrompts(second, conversationID).first)
        let context = (prompt.approvalPresentation?.blocks ?? []).compactMap { block -> String? in
            if case .context(let line) = block { line } else { nil }
        }
        #expect(context.contains { $0.contains("nightly digest") }, "\(context)")

        try await second.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
            conversationID: conversationID, runID: runID, toolName: Self.toolName, route: .user,
            status: .approved, source: "test", reason: nil, durable: true
        )
        await second.awaitIdle(conversationID)
        let grant = try #require(await second.host.standingGrants().first)
        #expect(grant.automation == nightly)
        #expect(grant.mintingDecision.conversationID == conversationID)
    }

    @Test("a denial after a restart wakes the call with a denied result, and the run goes on")
    func denialAfterRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        try await Self.resolve(second, conversationID, runID: runID, .denied)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)

        let result = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(result.content.contains("denied"), "\(result.content)")
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == nil)
    }

    @Test("closing a parked run says what became of each call: lost ones interrupted, the parked one and those behind it cancelled")
    func cancelledBatchOutcomes() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(
            followerCallID: "call_follower_\(UUID().uuidString.prefix(8))",
            leaderCallID: "call_leader_\(UUID().uuidString.prefix(8))"
        )
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)
        let second = try await Self.boot(store, model: model)
        _ = try await second.runtime.cancelActiveRunForAPI(
            conversationID: conversationID, runID: runID, canceller: InputAdmissionHost.submitter("account-alice"), pending: .keep
        )
        await second.awaitIdle(conversationID)

        let leader = try #require(model.leaderCallID)
        let follower = try #require(model.followerCallID)
        #expect(await second.resultMetadata(conversationID, callID: leader) == .interrupted)
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == .cancelled(reason: "user_cancelled"))
        #expect(await second.resultMetadata(conversationID, callID: follower) == .cancelled(reason: "user_cancelled"))
    }

    @Test("a woken run settles the rest of the batch the call parked in, then the loop goes on")
    func wokenRunSettlesBatch() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(followerCallID: "call_follower_\(UUID().uuidString.prefix(8))")
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)
        let followerID = try #require(model.followerCallID)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        try await Self.resolve(second, conversationID, runID: runID, .approved)
        await waitUntil(timeoutMS: 10_000) { await model.followerResults.count == 1 }
        await second.awaitIdle(conversationID)

        let messages = try await second.host.listMessages(conversationID: conversationID)
        let batch = [model.toolCallID, followerID]
        let results = messages.filter { $0.role == .tool && batch.contains($0.toolCallId ?? "") }
        #expect(results.map(\.toolCallId) == batch)
        let follower = try #require(results.last)
        #expect(follower.content != TurnLoop.skippedForSteerText)
        #expect(!follower.content.contains("approval pending"), "\(follower.content)")
        #expect(await model.toolResults.count == 1)
        #expect(await second.runs(conversationID).count == 1)
    }

    @Test("a steer that supersedes a parked approval skips the rest of the batch")
    func supersedeSkipsBatchTail() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(followerCallID: "call_follower_\(UUID().uuidString.prefix(8))")
        let (conversationID, _) = try await Self.parkThenCrash(store, model: model)
        let followerID = try #require(model.followerCallID)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        _ = try await second.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "stop, do something else",
                delivery: .steer,
                submitter: InputAdmissionHost.submitter("account-alice"),
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        await waitUntil(timeoutMS: 10_000) {
            (try? await second.host.listMessages(conversationID: conversationID))?.contains { $0.toolCallId == followerID } ?? false
        }
        await second.awaitIdle(conversationID)

        let messages = try await second.host.listMessages(conversationID: conversationID)
        let follower = try #require(messages.first { $0.role == .tool && $0.toolCallId == followerID })
        #expect(follower.content == TurnLoop.skippedForSteerText)
        let followerIndex = try #require(messages.firstIndex { $0.toolCallId == followerID && $0.role == .tool })
        let steerIndex = try #require(messages.firstIndex { $0.role == .user && $0.content == "stop, do something else" })
        #expect(followerIndex < steerIndex)
        #expect(await model.followerResults.isEmpty)
    }

    @Test("a call that ran before the parked one in its batch is not run again after a restart")
    func earlierCallIsNotRerun() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(leaderCallID: "call_leader_\(UUID().uuidString.prefix(8))")
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)
        let leaderID = try #require(model.leaderCallID)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        try await Self.resolve(second, conversationID, runID: runID, .approved)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)

        let messages = try await second.host.listMessages(conversationID: conversationID)
        let leaderResults = messages.filter { $0.role == .tool && $0.toolCallId == leaderID }
        #expect(leaderResults.map(\.content) == [AgentRuntimeSessionService.interruptedToolResultText])
        let parked = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(!parked.content.contains("denied"), "\(parked.content)")
    }

    @Test("after a steer supersedes an approval, the same call made again is asked about again")
    func supersededCallIsAskedAgain() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(reissueCallID: "call_again_\(UUID().uuidString.prefix(8))")
        let reissueID = try #require(model.reissueCallID)
        let host = try await Self.boot(store, model: model, createConversation: true)
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("look it up", conversationID: conversationID)
        let runID = try #require(outcome.response.runId)
        await waitUntil(timeoutMS: 10_000) { !(await host.admissionRecord(conversationID)?.parks ?? []).isEmpty }

        _ = try await host.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "actually, look it up differently",
                delivery: .steer,
                submitter: InputAdmissionHost.submitter("account-alice"),
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        await waitUntil(timeoutMS: 10_000) {
            (await Self.approvalPrompts(host, conversationID)).contains { $0.toolCallID == reissueID }
        }
        #expect((await Self.approvalPrompts(host, conversationID)).contains { $0.toolCallID == reissueID })
        try await Self.resolve(host, conversationID, runID: runID, .approved)
        await waitUntil(timeoutMS: 10_000) { await model.reissueResults.count == 1 }
        await host.awaitIdle(conversationID)

        let first = try #require(try await Self.toolResult(host, conversationID, callID: model.toolCallID))
        #expect(first.content.localizedCaseInsensitiveContains("superseded"), "\(first.content)")
        let again = try #require(await model.reissueResults.first)
        #expect(!again.localizedCaseInsensitiveContains("superseded"), "\(again)")
        #expect(!again.contains("denied"), "\(again)")
    }

    @Test("a park past its deadline wakes with the call denied")
    func deadlineDeniesInProcess() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let host = try await Self.boot(
            store, model: model, createConversation: true, parkPolicy: ParkPolicy(maxParkDuration: 0.3), approvalTimeout: nil
        )
        let conversationID = try await host.conversationID()
        let outcome = try await host.append("look it up", conversationID: conversationID)
        let runID = try #require(outcome.response.runId)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        let woken = try #require((await host.transcriptMarkers(conversationID)).first { $0.customType == "run_woken" })
        #expect(woken.runId == runID)
        #expect(woken.reason == ParkWakeReason.deadline.rawValue)
        let result = try #require(try await Self.toolResult(host, conversationID, callID: model.toolCallID))
        #expect(result.content.contains("denied"), "\(result.content)")
    }

    @Test("an approval past its deadline resolves by the ask's timeout behavior", arguments: [false, true])
    func deadlineFollowsTimeoutBehavior(afterRestart: Bool) async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let policy = ToolPolicyConfiguration(
            approvalRequiredToolNames: [Self.toolName], approvalTimeoutMilliseconds: nil, approvalTimeoutBehavior: .autoApprove
        )
        let short = ParkPolicy(maxParkDuration: 0.3)
        let host: RestartHost
        let conversationID: UUID
        if afterRestart {
            (conversationID, _) = try await Self.parkThenCrash(store, model: model, approvalTimeout: nil)
            host = try await store.boot(toolPolicy: policy, model: model, parkPolicy: short)
        } else {
            host = try await store.boot(createConversation: true, toolPolicy: policy, model: model, parkPolicy: short)
            conversationID = try await host.conversationID()
            _ = try await host.append("look it up", conversationID: conversationID)
        }
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        let result = try #require(try await Self.toolResult(host, conversationID, callID: model.toolCallID))
        #expect(!result.content.localizedCaseInsensitiveContains("denied"), "\(result.content)")
        let woken = try #require((await host.transcriptMarkers(conversationID)).first { $0.customType == "run_woken" })
        #expect(woken.reason == ParkWakeReason.deadline.rawValue)
    }

    @Test("an approval key can't be signalled: decisions come through the approval path")
    func approvalKeyRefusesSignals() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let host = try await Self.boot(store, model: model, createConversation: true)
        let conversationID = try await host.conversationID()
        let runID = try #require(try await host.append("look it up", conversationID: conversationID).response.runId)
        await waitUntil(timeoutMS: 10_000) { !(await host.admissionRecord(conversationID)?.parks ?? []).isEmpty }
        let result = await host.host.signalRun(
            conversationID: conversationID,
            runID: runID,
            key: ParkRecord.approvalSignalKey(toolCallID: model.toolCallID),
            value: .string("approved"),
            sender: .submitter(InputAdmissionHost.submitter("account-alice"))
        )
        #expect(result == .forbidden)
        #expect((await host.admissionRecord(conversationID))?.parks.count == 1)
        try await Self.resolve(host, conversationID, runID: runID, .denied)
        await host.awaitIdle(conversationID)
    }

    @Test("a park left by an earlier process still ends by its deadline")
    func deadlineDeniesAfterRestart() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model, approvalTimeout: nil)

        let second = try await Self.boot(store, model: model, parkPolicy: ParkPolicy(maxParkDuration: 0.3), approvalTimeout: nil)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)

        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_woken" && $0.runId == runID && $0.reason == ParkWakeReason.deadline.rawValue })
        let result = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(result.content.contains("denied"), "\(result.content)")
        #expect((await second.admissionRecord(conversationID))?.inFlight == nil)
    }

    @Test("a wake whose requester was revoked closes the run without running the call")
    func wakeRefused() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)

        let authority = ScriptedAuthorityChecker(fallback: .revoked(reason: "key_revoked"))
        let second = try await Self.boot(store, model: model, authority: authority)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        try await Self.resolve(second, conversationID, runID: runID, .approved)
        await second.awaitIdle(conversationID)
        await waitUntil(timeoutMS: 10_000) {
            (await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_errored" }
        }

        let errored = try #require((await second.transcriptMarkers(conversationID)).first { $0.customType == "run_errored" })
        #expect(errored.runId == runID)
        #expect(errored.terminalReasonDetail == "wake_refused")
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == .cancelled(reason: "wake_refused"))
        let result = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(result.content.localizedCaseInsensitiveContains("cancelled"), "\(result.content)")
        #expect(await model.toolResults.isEmpty)
        let record = try #require(await second.admissionRecord(conversationID))
        #expect(record.parks.isEmpty)
        #expect(record.inFlight == nil)
    }

    @Test("input that arrives while a run is parked after a restart queues behind it")
    func inputWhileParkedQueues() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        let queued = try await second.append(
            "and another thing",
            conversationID: conversationID,
            from: InputAdmissionHost.submitter("account-bob")
        )
        #expect(queued.stream == nil)
        #expect(queued.response.runId == nil)
        let record = try #require(await second.admissionRecord(conversationID))
        #expect(record.inputs.map(\.content.text) == ["and another thing"])
        #expect(record.inFlight?.runId == runID)
    }

    @Test("a steer from someone who could approve the call supersedes the wait")
    func steerSupersedesApproval() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        _ = try await second.runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: "never mind, do something else",
                delivery: .steer,
                submitter: InputAdmissionHost.submitter("account-alice"),
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        await waitUntil(timeoutMS: 10_000) {
            (await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_woken" }
        }
        await second.awaitIdle(conversationID)

        let woken = try #require((await second.transcriptMarkers(conversationID)).first { $0.customType == "run_woken" })
        #expect(woken.runId == runID)
        #expect(woken.reason == ParkWakeReason.superseded.rawValue)
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == .supersededBySteer)
        let result = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(result.content.localizedCaseInsensitiveContains("superseded"), "\(result.content)")
        let messages = try await second.host.listMessages(conversationID: conversationID)
        #expect(messages.contains { $0.role == .user && $0.content == "never mind, do something else" })
    }

    @Test("a parked run can be cancelled after a restart; the call gets a cancelled result")
    func cancelWhileParked() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM()
        let (conversationID, runID) = try await Self.parkThenCrash(store, model: model)

        let second = try await Self.boot(store, model: model)
        await waitUntil(timeoutMS: 10_000) { !(await Self.approvalPrompts(second, conversationID)).isEmpty }
        _ = try await second.runtime.cancelActiveRunForAPI(
            conversationID: conversationID,
            runID: runID,
            canceller: InputAdmissionHost.submitter("account-alice"),
            pending: .keep
        )
        await second.awaitIdle(conversationID)

        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_cancelled" && $0.runId == runID })
        #expect(await second.resultMetadata(conversationID, callID: model.toolCallID) == .cancelled(reason: "user_cancelled"))
        let result = try #require(try await Self.toolResult(second, conversationID, callID: model.toolCallID))
        #expect(result.content.contains("cancelled"), "\(result.content)")
        let record = try #require(await second.admissionRecord(conversationID))
        #expect(record.parks.isEmpty)
        #expect(record.inFlight == nil)
        #expect(await model.toolResults.isEmpty)
    }
}

extension RestartHost {
    func inFlightRunIDOnRuntime(_ conversationID: UUID) async -> UUID? {
        await runtime.inFlightRunID(conversationID: conversationID)
    }
}
