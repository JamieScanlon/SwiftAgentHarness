import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

struct AdmissionScriptedFailure: Error {}

/// Answers each user turn through the message tool, then stops. Turns whose text contains `hold` wait for `release()`;
/// turns containing `fail` throw, and turns containing `flaky` throw until `heal()`.
actor AdmissionScriptedLLM: LLMProtocol {
    private var released = false
    private var healed = false
    /// True while a `hold` turn is waiting inside the model call.
    private(set) var isHolding = false
    private(set) var answeredUserTexts: [String] = []

    nonisolated var currentState: LLMRuntimeState { .idle(.ready) }
    nonisolated var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    nonisolated func getModelName() -> String { "admission-model" }
    nonisolated func getCapabilities() -> [LLMCapability] { [.completion, .tools] }

    func release() { released = true }
    func heal() { healed = true }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        _ = config
        guard let last = messages.last(where: { $0.role != .system }), last.role == .user else {
            return MessageOutputTestSupport.emptyTurnStopLLMResponse()
        }
        if last.content.contains("hold") {
            isHolding = true
            defer { isHolding = false }
            while !released {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        if last.content.contains("fail") || (last.content.contains("flaky") && !healed) {
            throw AdmissionScriptedFailure()
        }
        answeredUserTexts.append(last.content)
        return MessageOutputTestSupport.messageToolLLMResponse(text: "answer: \(last.content)")
    }

    nonisolated func stream(
        _ messages: [Message],
        config: LLMRequestConfig
    ) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        scriptedCompleteStream { try await self.send(messages, config: config) }
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        _ = config
        throw LLMError.unsupportedCapability(.imageGeneration)
    }
}

/// One harness host with a scripted model, plus helpers to drive `appendInput` the way the REST route does.
struct InputAdmissionHost {
    let host: HarnessRuntimeSession
    let runtime: AgentRuntimeSessionService
    let llm: AdmissionScriptedLLM
    let conversationID: UUID
    let publisher: Section6ConversationEventCapture

    static func make(metadata: JSON? = nil, guardrails: GuardrailDecisionBattery? = nil) async throws -> InputAdmissionHost {
        let llm = AdmissionScriptedLLM()
        let host = HarnessRuntimeSession(
            container: try section6Container(),
            llmFactory: ScriptedLLMFactory(llm: llm),
            harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence(),
            decisionConsumers: DecisionConsumers(guardrails: guardrails)
        )
        let publisher = Section6ConversationEventCapture()
        await host.setConversationTopicPublisher(publisher)
        _ = try await host.createConversation(
            with: section6Model(),
            userSystemPrompt: "input-admission",
            topic: nil,
            description: nil,
            metadata: metadata,
            interactionMode: .chat
        )
        let conversationID = try #require(await host.currentConversationID)
        return InputAdmissionHost(
            host: host,
            runtime: await host.services.agentRuntimeSessionService,
            llm: llm,
            conversationID: conversationID,
            publisher: publisher
        )
    }

    static func submitter(_ principal: String, owner: Bool? = nil) -> InputSubmitter {
        InputSubmitter(principal: principal, inputTrustRaw: nil, senderIsOwner: owner, origin: .interactive)
    }

    func append(
        _ text: String,
        from submitter: InputSubmitter = InputAdmissionHost.submitter("alice"),
        delivery: InputDelivery? = nil,
        idempotencyKey: String? = nil,
        bodyDigest: String? = nil
    ) async throws -> AppendInputOutcome {
        let outcome = try await runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                text: text,
                delivery: delivery,
                submitter: submitter,
                idempotencyKey: idempotencyKey,
                bodyDigest: bodyDigest ?? text,
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        if let stream = outcome.stream {
            Task { for await _ in stream.partialContent {} }
        }
        return outcome
    }

    func continueRun(
        from submitter: InputSubmitter = InputAdmissionHost.submitter("alice"),
        runOptions: PendingInputRunOptions? = nil,
        idempotencyKey: String? = nil
    ) async throws -> AppendInputOutcome {
        let outcome = try await runtime.appendInput(
            AppendInputCommand(
                conversationID: conversationID,
                kind: .continue,
                text: "",
                runOptions: runOptions,
                submitter: submitter,
                idempotencyKey: idempotencyKey,
                bodyDigest: "continue",
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            )
        )
        if let stream = outcome.stream {
            Task { for await _ in stream.partialContent {} }
        }
        return outcome
    }

    func latestRun() async -> ConversationRunInfo? {
        await runtime.listRunsForAPI(conversationID: conversationID, filter: ConversationRunListFilter(limit: 1)).runs.first
    }

    func messages() async -> [Message] {
        (try? await host.listMessages(conversationID: conversationID)) ?? []
    }

    func markers() async -> [RunLifecycleTranscriptMarkerPayload] {
        let entries = (try? await runtime.deps.persistenceDomain.readTranscriptEntries(conversationID: conversationID, request: .full)) ?? []
        return entries.sorted { $0.sequence < $1.sequence }.compactMap { entry in
            guard entry.type == .custom else { return nil }
            return try? RunLifecycleTranscriptMarkerPayload.decode(from: entry.payloadJSON)
        }
    }

    func pending() async -> [PendingInput] {
        await runtime.pendingInputsForAPI(conversationID: conversationID)
    }

    /// Waits until the run is inside its held model call, past the run-start steering boundary.
    func awaitModelCallInFlight(timeoutMS: Int = 10_000) async {
        await waitUntil(timeoutMS: timeoutMS) {
            await llm.isHolding
        }
    }

    func awaitIdle(timeoutMS: Int = 10_000) async {
        await waitUntil(timeoutMS: timeoutMS) {
            await runtime.inFlightRunID(conversationID: conversationID) == nil
        }
    }

    func inputEvents(_ name: RuntimeLifecycleEventName) async -> [RuntimeLifecycleEventPayload] {
        await publisher.runtimeLifecycleEvents(for: conversationID).filter { $0.name == name }
    }
}

@Suite("Input admission through the agent runtime")
struct AgentRuntimeInputAdmissionTests {
    @Test("input with no run in flight starts a run with a reserved id and anchors its message")
    func startsRunWhenIdle() async throws {
        let fixture = try await InputAdmissionHost.make()
        let outcome = try await fixture.append("hello")
        #expect(outcome.response.disposition == "started")
        let runID = try #require(outcome.response.runId)
        #expect(outcome.stream?.runID == runID)
        #expect(outcome.response.messageId == outcome.stream?.messageID)
        await fixture.awaitIdle()
        let received = await fixture.inputEvents(.inputReceived)
        #expect(received.contains { $0.inputID == outcome.response.inputId && $0.admission == .start && $0.runID == runID })
    }

    @Test("followup queued mid-run opens its own run after the live run completes")
    func followupDrainsAfterRun() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold the first")
        let firstRunID = try #require(first.response.runId)

        let queued = try await fixture.append("second question", delivery: .followup)
        #expect(queued.response.disposition == "followup")
        #expect(queued.response.position == 0)
        #expect(queued.stream == nil)
        let pendingIDs: [UUID] = await fixture.pending().map { $0.inputId }
        #expect(pendingIDs == [queued.response.inputId])

        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("second question")
        }
        await fixture.awaitIdle()

        let pendingAfter = await fixture.pending()
        #expect(pendingAfter.isEmpty)
        let received = await fixture.inputEvents(.inputReceived)
        let followup = try #require(received.first { $0.inputID == queued.response.inputId })
        #expect(followup.admission == .followup)
        #expect(followup.runID != firstRunID)
        let messages = await fixture.messages()
        let userTexts: [String] = messages.filter { $0.role == .user }.map { $0.content }
        #expect(userTexts == ["hold the first", "second question"])
    }

    @Test("reject while a run is in flight refuses with the active run id and queues nothing")
    func rejectRefusesMidRun() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold please")
        let runID = try #require(first.response.runId)
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: runID)) {
            _ = try await fixture.append("nope", delivery: .reject)
        }
        #expect(await fixture.pending().isEmpty)
        await fixture.llm.release()
        await fixture.awaitIdle()
    }

    @Test("withdraw removes the submitter's queued input; another principal is refused")
    func withdrawRules() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold on")
        let queued = try await fixture.append("later", delivery: .followup)
        let inputID = queued.response.inputId

        await #expect(throws: InputAdmissionError.withdrawForbidden(inputID: inputID)) {
            _ = try await fixture.runtime.withdrawPendingInputForAPI(
                conversationID: fixture.conversationID,
                inputID: inputID,
                requester: InputAdmissionHost.submitter("mallory")
            )
        }
        let withdrawn = try await fixture.runtime.withdrawPendingInputForAPI(
            conversationID: fixture.conversationID,
            inputID: inputID,
            requester: InputAdmissionHost.submitter("alice")
        )
        #expect(withdrawn.content.text == "later")
        #expect(await fixture.pending().isEmpty)
        let withdrawnEvents = await fixture.inputEvents(.inputWithdrawn)
        #expect(withdrawnEvents.contains { $0.inputID == inputID && $0.reason == "client" })

        await fixture.llm.release()
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["hold on"])
    }

    @Test("cancel returns the canceller's queued input and still runs everyone else's followup")
    func cancelReturnsCancellersInputs() async throws {
        let fixture = try await InputAdmissionHost.make(
            metadata: JSON.object(["inputQueuePolicy": JSON.object(["collaborativeSteering": JSON.boolean(true)])])
        )
        let first = try await fixture.append("hold for cancel")
        let runID = try #require(first.response.runId)
        let mine = try await fixture.append("mine", delivery: .followup)
        let theirs = try await fixture.append("theirs", from: InputAdmissionHost.submitter("bob"), delivery: .followup)

        let returned = try await fixture.runtime.cancelActiveRunForAPI(
            conversationID: fixture.conversationID,
            runID: runID,
            canceller: InputAdmissionHost.submitter("alice"),
            pending: .return
        )
        #expect(returned == [mine.response.inputId])
        let withdrawn = await fixture.inputEvents(.inputWithdrawn)
        let returnedEvent = try #require(withdrawn.first { $0.inputID == mine.response.inputId })
        #expect(returnedEvent.reason == "run_cancelled")
        #expect(returnedEvent.inputContent?.text == "mine")

        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("theirs")
        }
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts.contains("mine") == false)
        #expect(await fixture.pending().isEmpty)
        _ = theirs
    }

    @Test("a repeated Idempotency-Key replays the original response; a different body is refused")
    func idempotentRetry() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold idem")
        let first = try await fixture.append("queued once", delivery: .followup, idempotencyKey: "k1", bodyDigest: "d1")
        let retry = try await fixture.append("queued once", delivery: .followup, idempotencyKey: "k1", bodyDigest: "d1")
        #expect(retry.response == first.response)
        #expect(await fixture.pending().count == 1)
        await #expect(throws: InputAdmissionError.idempotencyKeyReused) {
            _ = try await fixture.append("other body", delivery: .followup, idempotencyKey: "k1", bodyDigest: "d2")
        }
        await fixture.llm.release()
        await fixture.awaitIdle()
    }

    @Test("a started run's response replays for a retried key without opening a second run")
    func idempotentStartedReplay() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("one run", idempotencyKey: "start-key", bodyDigest: "same")
        await fixture.awaitIdle()
        let retry = try await fixture.append("one run", idempotencyKey: "start-key", bodyDigest: "same")
        #expect(retry.response == first.response)
        #expect(retry.stream == nil)
        #expect(await fixture.llm.answeredUserTexts == ["one run"])
    }

    @Test("followups queued behind an errored run are held, then released by the next new input")
    func erroredRunHoldsQueue() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold then fail")
        let queued = try await fixture.append("queued behind the error", delivery: .followup)
        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            let first = await fixture.pending().first
            return first?.state == PendingInputState.held
        }
        await fixture.awaitIdle()
        let pending = await fixture.pending()
        let heldIDs: [UUID] = pending.map { $0.inputId }
        #expect(heldIDs == [queued.response.inputId])
        #expect(pending.first?.state == PendingInputState.held)
        #expect(pending.first?.heldReason == PendingInputHeldReason.runErrored)
        #expect(await fixture.inputEvents(.inputHeld).contains { $0.inputID == queued.response.inputId })
        #expect(await fixture.llm.answeredUserTexts.isEmpty)

        let fresh = try await fixture.append("fresh input")
        #expect(fresh.response.disposition == "followup")
        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("fresh input")
        }
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["queued behind the error", "fresh input"])
        #expect(await fixture.pending().isEmpty)
    }

    @Test("archiving a conversation withdraws its queue with conversation_closed")
    func archiveWithdrawsQueue() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold archive")
        let queued = try await fixture.append("never delivered", delivery: .followup)
        let revision = try #require(await fixture.host.modelConversation(id: fixture.conversationID)).controlPlaneRevision
        try await (await fixture.host.conversationDomainServices).controlPlane.patchConversation(
            conversationID: fixture.conversationID,
            patch: ConversationPatch(expectedRevision: revision, lifecycle: .archived)
        )
        #expect(await fixture.pending().isEmpty)
        let withdrawn = await fixture.inputEvents(.inputWithdrawn)
        #expect(withdrawn.contains { $0.inputID == queued.response.inputId && $0.reason == "conversation_closed" })
        await fixture.llm.release()
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts.contains("never delivered") == false)
    }
}

@Suite("Steering through the agent runtime")
struct AgentRuntimeSteeringTests {
    @Test("a steer sent mid-run is answered in the same run and counted on it")
    func steerAnsweredInSameRun() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold first")
        let runID = try #require(first.response.runId)
        await fixture.awaitModelCallInFlight()
        let steer = try await fixture.append("also second", delivery: .steer)
        #expect(steer.response.disposition == "steer")
        #expect(steer.response.targetRunId == runID)

        await fixture.llm.release()
        await fixture.awaitIdle()

        #expect(await fixture.llm.answeredUserTexts == ["hold first", "also second"])
        #expect(await fixture.pending().isEmpty)
        let received = await fixture.inputEvents(.inputReceived)
        #expect(received.contains { $0.inputID == steer.response.inputId && $0.admission == .steer && $0.runID == runID })
        let runs = await fixture.runtime.listRunsForAPI(conversationID: fixture.conversationID, filter: ConversationRunListFilter()).runs
        #expect(runs.map(\.id) == [runID])
        #expect(runs.first?.steeredInputCount == 1)
        #expect(runs.first?.outcome == .completed)
    }

    @Test("a steer from another principal falls back to a followup run")
    func foreignSteerFallsBackToFollowup() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold first")
        let runID = try #require(first.response.runId)
        let foreign = try await fixture.append("from bob", from: InputAdmissionHost.submitter("bob"), delivery: .steer)
        #expect(foreign.response.disposition == "followup")
        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("from bob")
        }
        await fixture.awaitIdle()
        let received = await fixture.inputEvents(.inputReceived)
        let delivery = try #require(received.first { $0.inputID == foreign.response.inputId })
        #expect(delivery.admission == .followup)
        #expect(delivery.runID != runID)
    }
}

@Suite("Inbound screening at admission")
struct AgentRuntimeAdmissionScreeningTests {
    /// Blocks inbound text containing `sk-live` on the `secrets` check; counts every screening call.
    static func secretsBattery(counter: CallCounter) -> GuardrailDecisionBattery {
        let provider = ConsumerFixtures.provider({ request in
            var text = ""
            if case .object(let state) = request.state, case .string(let value)? = state["text"] {
                text = value
            }
            return ["secrets": .yesNo(pYes: text.contains("sk-live") ? 0.99 : 0.01)]
        }, counter: counter)
        return GuardrailDecisionBattery(
            dispatcher: ConsumerFixtures.dispatcher(role: .guardrail, provider: provider),
            configuration: GuardrailConfiguration(
                inbound: [GuardrailCheck(id: "secrets", instructions: "Does the text contain a credential?")],
                outbound: [],
                policies: ["secrets": ConsumerFixtures.lowActs("secrets")]
            )
        )
    }

    @Test("input that would queue is refused at admission when a guardrail blocks it")
    func blockedInputIsRefusedNotQueued() async throws {
        let fixture = try await InputAdmissionHost.make(guardrails: Self.secretsBattery(counter: CallCounter()))
        _ = try await fixture.append("hold first")
        await fixture.awaitModelCallInFlight()

        for delivery in [InputDelivery.followup, .steer] {
            await #expect(throws: InputAdmissionError.inputBlocked(guardrailIDs: ["secrets"])) {
                _ = try await fixture.append("my key is sk-live-123", delivery: delivery)
            }
        }
        #expect(await fixture.pending().isEmpty)
        #expect(await fixture.inputEvents(.inputQueued).isEmpty)

        await fixture.llm.release()
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["hold first"])
    }

    @Test("input that would start a run is refused before anything is written, and the conversation stays usable")
    func blockedStartIsRefused() async throws {
        let fixture = try await InputAdmissionHost.make(guardrails: Self.secretsBattery(counter: CallCounter()))
        let before = await fixture.messages().count
        await #expect(throws: InputAdmissionError.inputBlocked(guardrailIDs: ["secrets"])) {
            _ = try await fixture.append("my key is sk-live-123", idempotencyKey: "k1")
        }
        #expect(await fixture.messages().count == before)
        #expect(await fixture.latestRun() == nil)
        #expect(await fixture.runtime.inFlightRunID(conversationID: fixture.conversationID) == nil)
        #expect(await fixture.inputEvents(.inputReceived).isEmpty)

        let next = try await fixture.append("no secrets here")
        #expect(next.response.disposition == "started")
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["no secrets here"])
    }

    @Test("a queued followup is screened once, at admission, not again at delivery")
    func queuedInputIsScreenedOnce() async throws {
        let counter = CallCounter()
        let fixture = try await InputAdmissionHost.make(guardrails: Self.secretsBattery(counter: counter))
        _ = try await fixture.append("hold first")
        await fixture.awaitModelCallInFlight()
        #expect(await counter.count == 1)

        let followup = try await fixture.append("then second", delivery: .followup)
        #expect(followup.response.disposition == "followup")
        #expect(await counter.count == 2)

        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("then second")
        }
        await fixture.awaitIdle()
        #expect(await counter.count == 2)
    }
}

@Suite("Continued run options")
struct ContinuedRunOptionsTests {
    @Test("a continued run inherits the resumed run's options; the caller sets the model and cap and can only narrow tools")
    func inheritance() {
        let inherited = PendingInputRunOptions(modelSlug: "m-1", maxIterations: 4, toolWhitelist: ["read_file", "grep", "edit"])
        #expect(PendingInputRunOptions(continuing: inherited, override: nil) == inherited)
        #expect(
            PendingInputRunOptions(
                continuing: inherited,
                override: PendingInputRunOptions(modelSlug: "m-2", maxIterations: 99, toolWhitelist: ["edit", "read_file", "shell"])
            ) == PendingInputRunOptions(modelSlug: "m-2", maxIterations: 99, toolWhitelist: ["read_file", "edit"])
        )
        #expect(
            PendingInputRunOptions(continuing: nil, override: PendingInputRunOptions(maxIterations: 9, toolWhitelist: ["grep"]))
                == PendingInputRunOptions(maxIterations: 9, toolWhitelist: ["grep"])
        )
        #expect(PendingInputRunOptions(continuing: nil, override: nil) == nil)
    }

    @Test("the continued turn applies the resolved options with the chain opener's trust")
    func turnConfiguration() {
        let opener = InputSubmitter(principal: "sender:u-1", inputTrustRaw: "channel-trusted", senderIsOwner: false, origin: .channel)
        let configuration = AgentRuntimeSessionService.turnConfiguration(
            continuing: opener,
            runOptions: PendingInputRunOptions(modelSlug: "m-2", maxIterations: 4, toolWhitelist: ["read_file"]),
            request: AppendInputCommand(conversationID: UUID(), kind: .continue, text: "", submitter: opener)
        )
        #expect(configuration.turnModelSlug == "m-2")
        #expect(configuration.turnMaxIterations == 4)
        #expect(configuration.turnToolAllowlist == ["read_file"])
        #expect(configuration.originSenderID == "u-1")
        #expect(configuration.originSenderIsOwner == false)
    }
}

@Suite("Continue through the agent runtime")
struct AgentRuntimeContinueTests {
    @Test("continue resumes an errored run in a new linked run, then drains the held followups after it")
    func continueResumesErroredRun() async throws {
        let fixture = try await InputAdmissionHost.make()
        let first = try await fixture.append("hold flaky")
        let erroredRunID = try #require(first.response.runId)
        let queued = try await fixture.append("queued behind the error", delivery: .followup)
        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            await fixture.pending().first?.state == PendingInputState.held
        }
        await fixture.awaitIdle()
        #expect(await fixture.latestRun()?.outcome == .errored)

        await fixture.llm.heal()
        let resumed = try await fixture.continueRun()
        #expect(resumed.response.disposition == "started")
        let continuedRunID = try #require(resumed.response.runId)
        #expect(continuedRunID != erroredRunID)
        #expect(resumed.response.messageId == resumed.stream?.messageID)

        await waitUntil(timeoutMS: 10_000) {
            await fixture.llm.answeredUserTexts.contains("queued behind the error")
        }
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["hold flaky", "queued behind the error"])
        let userTexts: [String] = await fixture.messages().filter { $0.role == .user }.map { $0.content }
        #expect(userTexts == ["hold flaky", "queued behind the error"])
        // Every run brings its own date, the continued one included.
        #expect(await fixture.messages().count(where: { $0.content.hasPrefix("\(TurnContextCarrier.openingTag)\nToday is ") }) == 3)

        let runs = await fixture.runtime.listRunsForAPI(conversationID: fixture.conversationID, filter: ConversationRunListFilter()).runs
        let continued = try #require(runs.first { $0.id == continuedRunID })
        #expect(continued.openedBy == .continue)
        #expect(continued.continuesRunId == erroredRunID)
        #expect(continued.outcome == .completed)
        let original = try #require(runs.first { $0.id == erroredRunID })
        #expect(original.outcome == .errored)
        #expect(original.openedBy == .input)
        #expect(await fixture.pending().isEmpty)
    }

    @Test("only the chain's opener or an owner may continue it")
    func continueAuthority() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("flaky start")
        await fixture.awaitIdle()
        await #expect(throws: InputAdmissionError.continueForbidden) {
            _ = try await fixture.continueRun(from: InputAdmissionHost.submitter("bob"))
        }
        await fixture.llm.heal()
        let byOwner = try await fixture.continueRun(from: InputAdmissionHost.submitter("bob", owner: true))
        #expect(byOwner.response.disposition == "started")
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["flaky start"])
    }

    @Test("a run continued by an owner still belongs to its opener, on its marker and for the next continue")
    func continuedRunActsAsOpener() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("flaky start")
        await fixture.awaitIdle()
        let byOwner = try await fixture.continueRun(from: InputAdmissionHost.submitter("bob", owner: true))
        await fixture.awaitIdle()
        let continuedRunID = try #require(byOwner.response.runId)
        let last = await fixture.runtime.deps.inputAdmission.lastRun(conversationID: fixture.conversationID, runID: continuedRunID)
        #expect(last?.requester.principal == "alice")
        let marker = try #require(await fixture.markers().last { $0.customType == "run_continued" })
        #expect(marker.requestedBy == "bob")
        #expect(marker.actingAs == "alice")

        await #expect(throws: InputAdmissionError.continueForbidden) {
            _ = try await fixture.continueRun(from: InputAdmissionHost.submitter("bob"))
        }
        await fixture.llm.heal()
        #expect(try await fixture.continueRun().response.disposition == "started")
        await fixture.awaitIdle()
    }

    @Test("with no opener on record a continue is refused, for an owner too, and held inputs stay held")
    func continueWithoutCaptureRefuses() async throws {
        let fixture = try await InputAdmissionHost.make()
        let opened = try await fixture.append("hold flaky")
        _ = try await fixture.append("behind", delivery: .followup)
        await fixture.runtime.deps.inputAdmission.updateInFlight(
            conversationID: fixture.conversationID, runID: try #require(opened.response.runId)
        ) { $0.requester = nil }
        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) { await fixture.pending().first?.state == PendingInputState.held }
        await fixture.awaitIdle()

        for sender in [InputAdmissionHost.submitter("alice"), InputAdmissionHost.submitter("bob", owner: true)] {
            await #expect(throws: InputAdmissionError.requesterNotAuthorized(reason: "no_requester_capture")) {
                _ = try await fixture.continueRun(from: sender)
            }
        }
        #expect(await fixture.pending().map(\.state) == [.held])
    }

    @Test("the opener's authority is checked again: revoked refuses, unreachable asks for a retry, and neither opens a run")
    func continueRechecksOpener() async throws {
        let fixture = try await InputAdmissionHost.make()
        let checker = ScriptedAuthorityChecker()
        await fixture.host.setRequesterAuthorityChecker(checker)
        let errored = try await fixture.append("flaky start")
        await fixture.awaitIdle()
        let owner = InputAdmissionHost.submitter("bob", owner: true)

        checker.set(.revoked(reason: "grant_revoked"), for: "alice")
        await #expect(throws: InputAdmissionError.requesterNotAuthorized(reason: "grant_revoked")) {
            _ = try await fixture.continueRun(from: owner)
        }
        checker.set(.unavailable(reason: "offline"), for: "alice")
        await #expect(throws: InputAdmissionError.authorityUnavailable(retryAfterSeconds: 5)) {
            _ = try await fixture.continueRun(from: owner)
        }
        #expect(await fixture.latestRun()?.id == errored.response.runId)

        checker.set(.holds(ownerVerdict: false), for: "alice")
        await fixture.llm.heal()
        #expect(try await fixture.continueRun(from: owner).response.disposition == "started")
        await fixture.awaitIdle()
    }

    @Test("a stranger's continue after a completed run is forbidden and releases nothing")
    func strangerReleasesNothing() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold first")
        _ = try await fixture.append("waiting", delivery: .followup)
        await fixture.runtime.deps.inputAdmission.hold(conversationID: fixture.conversationID, reason: PendingInputHeldReason.restart)
        await fixture.llm.release()
        await fixture.awaitIdle()
        await #expect(throws: InputAdmissionError.continueForbidden) {
            _ = try await fixture.continueRun(from: InputAdmissionHost.submitter("bob"))
        }
        #expect(await fixture.pending().map(\.state) == [.held])
        await #expect(throws: InputAdmissionError.self) {
            _ = try await fixture.continueRun(runOptions: PendingInputRunOptions(maxIterations: 3))
        }
        #expect(await fixture.pending().map(\.state) == [.held])
    }

    @Test("continue refuses after a completed run and while a run is in flight")
    func continueRefusals() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("all good")
        await fixture.awaitIdle()
        await #expect(throws: InputAdmissionError.nothingToContinue) {
            _ = try await fixture.continueRun()
        }
        let live = try await fixture.append("hold now")
        let liveRunID = try #require(live.response.runId)
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: liveRunID)) {
            _ = try await fixture.continueRun()
        }
        await fixture.llm.release()
        await fixture.awaitIdle()
    }

    @Test("a held steer from the opener is delivered at the continued run's start")
    func heldSteerDeliveredAtContinuedRunStart() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold flaky work")
        await fixture.awaitModelCallInFlight()
        let steer = try await fixture.append("actually use v2", delivery: .steer)
        #expect(steer.response.disposition == "steer")
        await fixture.llm.release()
        await waitUntil(timeoutMS: 10_000) {
            await fixture.pending().first?.state == PendingInputState.held
        }
        await fixture.awaitIdle()

        await fixture.llm.heal()
        let resumed = try await fixture.continueRun()
        let continuedRunID = try #require(resumed.response.runId)
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["actually use v2"])
        #expect(await fixture.pending().isEmpty)
        let received = await fixture.inputEvents(.inputReceived)
        #expect(received.contains { $0.inputID == steer.response.inputId && $0.admission == .steer && $0.runID == continuedRunID })
    }

    @Test("with nothing to resume, continue releases held inputs")
    func continueReleasesHeldInputs() async throws {
        let fixture = try await InputAdmissionHost.make()
        _ = try await fixture.append("hold first")
        let waiting = try await fixture.append("waiting", delivery: .followup)
        await fixture.runtime.deps.inputAdmission.hold(conversationID: fixture.conversationID, reason: PendingInputHeldReason.restart)
        await fixture.llm.release()
        await fixture.awaitIdle()
        #expect(await fixture.latestRun()?.outcome == .completed)
        #expect(await fixture.pending().first?.state == PendingInputState.held)

        let released = try await fixture.continueRun()
        #expect(released.response.disposition == "started")
        #expect(released.response.inputId == waiting.response.inputId)
        await fixture.awaitIdle()
        #expect(await fixture.llm.answeredUserTexts == ["hold first", "waiting"])
    }

    @Test("unpaired tool calls at the head get interrupted results in call order; answered ones do not")
    func interruptedResultsForUnpairedCalls() {
        let assistant = Message(
            id: UUID(),
            role: .assistant,
            content: "",
            toolCalls: [
                ToolCall(name: "a", arguments: .object([:]), id: "call-a"),
                ToolCall(name: "b", arguments: .object([:]), id: "call-b"),
                ToolCall(name: "c", arguments: .object([:]), id: "call-c"),
            ]
        )
        let answered = Message(id: UUID(), role: .tool, content: "ok", toolCallId: "call-b")
        let results = AgentRuntimeSessionService.interruptedToolResults(for: [assistant, answered])
        #expect(results.map(\.toolCallId) == ["call-a", "call-c"])
        #expect(results.allSatisfy { $0.role == .tool && $0.content == AgentRuntimeSessionService.interruptedToolResultText })

        let finished = Message(id: UUID(), role: .assistant, content: "done")
        #expect(AgentRuntimeSessionService.headHasWorkToResume([assistant]))
        #expect(AgentRuntimeSessionService.headHasWorkToResume([finished]) == false)
        #expect(AgentRuntimeSessionService.headHasWorkToResume([finished, Message(id: UUID(), role: .user, content: "q")]))
    }
}
