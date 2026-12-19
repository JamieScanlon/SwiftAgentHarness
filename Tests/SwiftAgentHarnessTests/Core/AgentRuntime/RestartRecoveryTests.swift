import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

/// An authority checker whose answer per principal the test sets.
final class ScriptedAuthorityChecker: RequesterAuthorityChecking {
    private let answers = Mutex<[String: RequesterAuthorityVerdict]>([:])
    private let fallback: RequesterAuthorityVerdict

    init(fallback: RequesterAuthorityVerdict = .holds(ownerVerdict: nil)) {
        self.fallback = fallback
    }

    func set(_ verdict: RequesterAuthorityVerdict, for principal: String) {
        answers.withLock { $0[principal] = verdict }
    }

    func check(_ capture: RequesterCapture, context: RequesterAuthorityContext) async -> RequesterAuthorityVerdict {
        answers.withLock { $0[capture.principal] } ?? fallback
    }
}

/// A clock tests move by hand.
final class RecoveryTestClock: Sendable {
    private let current = Mutex(Date())
    var now: Date { current.withLock { $0 } }
    func advance(by seconds: TimeInterval) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

private let alice = InputAdmissionHost.submitter("account-alice")
private let bob = InputAdmissionHost.submitter("account-bob")

@Suite("Restart recovery")
struct RestartRecoveryTests {
    /// Starts `work on it` for alice on a host whose model never returns, then reboots over the same store.
    private func crashMidRun(
        store: RestartRecoveryStore,
        firstPolicy: RestartRecoveryPolicy? = nil,
        metadata: JSON? = nil,
        queueFromBob: Bool = false,
        queueFromAlice: Bool = false
    ) async throws -> (conversationID: UUID, runID: UUID) {
        let first = try await store.boot(llm: RestartScriptedLLM(crashing: true), policy: firstPolicy, metadata: metadata, createConversation: true)
        let conversationID = try await first.conversationID()
        let outcome = try await first.append("work on it", conversationID: conversationID, from: alice)
        await first.awaitModelCall()
        if queueFromBob {
            _ = try await first.append("bob's question", conversationID: conversationID, from: bob)
        }
        if queueFromAlice {
            _ = try await first.runtime.appendInput(
                AppendInputCommand(
                    conversationID: conversationID,
                    text: "alice's later question",
                    delivery: .followup,
                    submitter: alice,
                    configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
                )
            )
        }
        return (conversationID, try #require(outcome.response.runId))
    }

    @Test("a crashed run is closed honestly and continued once under its requester, with the restart notice")
    func crashIsContinued() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store)

        let second = try await store.boot()
        await waitUntil(timeoutMS: 10_000) { await second.llm.answeredUserTexts.contains("work on it") }
        await second.awaitIdle(conversationID)

        let markers = await second.transcriptMarkers(conversationID)
        let orphaned = try #require(markers.first { $0.customType == "run_orphaned" })
        #expect(orphaned.runId == runID)
        #expect(orphaned.cause == "crash")
        #expect(orphaned.recovery?.action == .continued)
        let continued = try #require(markers.first { $0.customType == "run_continued" })
        #expect(continued.cause == "restart")
        #expect(continued.continuesRunId == runID)
        #expect(continued.requestedBy == "harness")
        #expect(continued.actingAs == "account-alice")
        #expect(!markers.contains { $0.customType == "run_cancelled" })

        let runs = await second.runs(conversationID)
        let interrupted = try #require(runs.first { $0.id == runID })
        #expect(interrupted.outcome == .errored)
        #expect(interrupted.errorDetails?.class == "run_orphaned")
        #expect(interrupted.recovery?.action == .continued)
        #expect(interrupted.recovery?.continuedRunId == continued.runId)
        #expect(interrupted.crashRestarts == 1)
        let continuation = try #require(runs.first { $0.id == continued.runId })
        #expect(continuation.openedBy == .continue)
        #expect(continuation.continueCause == .restart)
        #expect(continuation.outcome == .completed)

        let sent = try #require(await second.llm.requests.first)
        #expect(sent.contains { $0.role == .system && $0.content == RestartNotice.text })
        #expect(!sent.contains { $0.role == .user && $0.content == RestartNotice.text })
        // The continuation brings its own date, after the notice at its marker.
        let notice = try #require(sent.firstIndex { $0.content == RestartNotice.text })
        let dated = sent.indices.filter { sent[$0].content.hasPrefix("\(TurnContextCarrier.openingTag)\nToday is ") }
        #expect(dated.count == 2)
        #expect(dated.last == notice + 1)

        let recovered = await second.lifecycleEvents(conversationID, .runRecovered)
        #expect(recovered.count == 1)
        #expect(recovered.first?.recoveryAction == .continued)
        #expect(recovered.first?.continuedRunID == continued.runId)
        #expect(await second.admissionRecord(conversationID)?.inFlight == nil)
    }

    @Test("a graceful shutdown leaves no run_cancelled, and the next process continues the run as a shutdown")
    func gracefulShutdownIsContinued() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(createConversation: true)
        let conversationID = try await first.conversationID()
        let outcome = try await first.append("hold this work", conversationID: conversationID, from: alice)
        let runID = try #require(outcome.response.runId)
        await first.awaitModelCall()

        await first.host.shutdown()
        await #expect(throws: InputAdmissionError.shuttingDown(retryAfterSeconds: RestartRecoveryEnvironment.shutdownRetryAfterSeconds)) {
            try await first.append("too late", conversationID: conversationID)
        }
        #expect(!(await first.transcriptMarkers(conversationID)).contains { $0.customType == "run_cancelled" })
        let record = try #require(await first.admissionRecord(conversationID)?.inFlight)
        #expect(record.runId == runID)
        #expect(record.shutdown != nil)

        let llm = RestartScriptedLLM()
        await llm.release()
        let second = try await store.boot(llm: llm)
        await waitUntil(timeoutMS: 10_000) { await llm.answeredUserTexts.contains("hold this work") }
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.cause == "shutdown")
        #expect(orphaned.recovery?.action == .continued)
        await second.awaitIdle(conversationID)
        let runs = await second.runs(conversationID)
        #expect(runs.first { $0.id == runID }?.crashRestarts == 0)
    }

    @Test("with autoContinue off the run closes as manual and the queue is held")
    func autoContinueOffIsManual() async throws {
        let store = try RestartRecoveryStore()
        let metadata = JSON.object([RestartRecoveryPolicy.metadataKey: .object(["autoContinue": .boolean(false)])])
        let (conversationID, runID) = try await crashMidRun(store: store, metadata: metadata, queueFromBob: true)

        let second = try await store.boot()
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.runId == runID)
        #expect(orphaned.recovery?.action == .manual)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_continued" })
        let queue = await second.runtime.pendingInputsForAPI(conversationID: conversationID)
        #expect(queue.count == 1)
        #expect(queue.first?.heldReason == PendingInputHeldReason.restartManual)
        #expect(await second.llm.requestCount == 0)
    }

    @Test("a revoked requester is refused; their queued input is withdrawn and everyone else's runs")
    func revokedRequesterIsRefused() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store, queueFromBob: true, queueFromAlice: true)

        let checker = ScriptedAuthorityChecker()
        checker.set(.revoked(reason: "requester_revoked"), for: "account-alice")
        let second = try await store.boot(authority: checker)
        await waitUntil(timeoutMS: 10_000) { await second.llm.answeredUserTexts.contains("bob's question") }

        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.runId == runID)
        #expect(orphaned.recovery?.action == .refused)
        #expect(orphaned.recovery?.reason == "requester_revoked")
        let withdrawn = await second.lifecycleEvents(conversationID, .inputWithdrawn)
        #expect(withdrawn.contains { $0.reason == "requester_refused" && $0.inputContent?.text == "alice's later question" })
        #expect(!(await second.llm.answeredUserTexts).contains("work on it"))
        #expect(!(await second.llm.answeredUserTexts).contains("alice's later question"))
    }

    @Test("an unreachable authority defers recovery, then continues once the check completes")
    func unavailableAuthorityDefersThenContinues() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store)

        let checker = ScriptedAuthorityChecker()
        checker.set(.unavailable(reason: "directory_down"), for: "account-alice")
        let second = try await store.boot(authority: checker)

        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_orphaned" })
        let record = try #require(await second.admissionRecord(conversationID)?.inFlight)
        #expect(record.runId == runID)
        #expect(record.deferral?.reason == "directory_down")
        let conversation = try #require(await second.runtime.modelConversation(id: conversationID))
        #expect(conversation.resourceRunStatus == .recovering)
        let recovery = try #require(await second.runtime.runControlSnapshotForAPI(conversationID: conversationID).recovery)
        #expect(recovery.status == .deferred)
        #expect(recovery.reason == "directory_down")
        #expect(recovery.nextAttemptAt == record.deferral?.nextAttemptAt)
        let queued = try await second.append("new message", conversationID: conversationID, from: bob)
        #expect(queued.response.disposition == "followup")

        checker.set(.holds(ownerVerdict: nil), for: "account-alice")
        await second.runtime.retryDeferredRecovery(conversationID: conversationID)
        await waitUntil(timeoutMS: 10_000) { await second.llm.answeredUserTexts.contains("new message") }
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.recovery?.action == .continued)
        #expect(await second.llm.answeredUserTexts.first == "work on it")
        #expect(await second.runtime.runControlSnapshotForAPI(conversationID: conversationID).recovery == nil)
    }

    @Test("a run whose cancel was accepted before the crash is closed as cancelled, never continued")
    func cancellingRunIsFinishedNotContinued() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store)
        let catalog = CatalogPendingInputQueueStore(persistence: store.persistence)
        var record = try #require(try catalog.load(conversationID: conversationID))
        record.inFlight?.cancelling = InFlightRunRecord.Cancelling(at: Date(), by: "account-alice")
        try catalog.save(record)

        let second = try await store.boot()
        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_cancelled" && $0.runId == runID })
        #expect(!markers.contains { $0.customType == "run_continued" })
        #expect(await second.admissionRecord(conversationID)?.inFlight == nil)
        #expect(await second.llm.requestCount == 0)
    }

    @Test("a run whose recovery is deferred can be cancelled where it stands")
    func deferredRunCanBeCancelled() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store)
        let checker = ScriptedAuthorityChecker()
        checker.set(.unavailable(reason: "directory_down"), for: "account-alice")
        let second = try await store.boot(authority: checker)
        #expect(await second.admissionRecord(conversationID)?.inFlight?.deferral != nil)

        _ = try await second.runtime.cancelActiveRunForAPI(
            conversationID: conversationID,
            runID: runID,
            canceller: alice,
            pending: .keep
        )
        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.contains { $0.customType == "run_cancelled" && $0.runId == runID })
        #expect(await second.admissionRecord(conversationID)?.inFlight == nil)
        #expect(await second.runtime.inFlightRunID(conversationID: conversationID) == nil)

        checker.set(.holds(ownerVerdict: nil), for: "account-alice")
        await second.runtime.retryDeferredRecovery(conversationID: conversationID)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_continued" })
    }

    @Test("a deferral whose window runs out refuses with authority_unavailable")
    func deferralWindowExpires() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, _) = try await crashMidRun(store: store)

        let checker = ScriptedAuthorityChecker()
        checker.set(.unavailable(reason: "directory_down"), for: "account-alice")
        let clock = RecoveryTestClock()
        let second = try await store.boot(authority: checker)
        await second.runtime.deps.restartRecovery.setClock { clock.now }
        await second.runtime.retryDeferredRecovery(conversationID: conversationID)
        #expect(!(await second.transcriptMarkers(conversationID)).contains { $0.customType == "run_orphaned" })

        clock.advance(by: RestartRecoveryPolicy.defaultAuthorityRetryWindow + 1)
        await second.runtime.retryDeferredRecovery(conversationID: conversationID)
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.recovery?.action == .refused)
        #expect(orphaned.recovery?.reason == "authority_unavailable")
    }

    @Test("a run that keeps crashing stops at the restart limit and holds the queue")
    func crashLoopLimit() async throws {
        let store = try RestartRecoveryStore()
        let policy = RestartRecoveryPolicy(restartLimit: 2)
        let (conversationID, _) = try await crashMidRun(store: store, firstPolicy: policy)

        let second = try await store.boot(llm: RestartScriptedLLM(crashing: true), policy: policy)
        await second.awaitModelCall()
        _ = try await second.append("bob waits", conversationID: conversationID, from: bob)

        let third = try await store.boot(policy: policy)
        let orphans = await third.transcriptMarkers(conversationID).filter { $0.customType == "run_orphaned" }
        #expect(orphans.count == 2)
        #expect(orphans.first?.recovery?.action == .continued)
        #expect(orphans.last?.recovery?.action == .restartLimit)
        let queue = await third.runtime.pendingInputsForAPI(conversationID: conversationID)
        #expect(queue.first?.heldReason == PendingInputHeldReason.restartLimit)
        #expect(await third.llm.requestCount == 0)
        let limited = try #require(await third.runs(conversationID).first { $0.recovery?.action == .restartLimit })
        #expect(limited.crashRestarts == 2)
    }

    @Test("a run from another resume scope is not resumed, and its queue is withdrawn")
    func resumeScopeChanged() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, _) = try await crashMidRun(
            store: store,
            firstPolicy: RestartRecoveryPolicy(resumeScope: "deploy-1"),
            queueFromBob: true
        )

        let second = try await store.boot(policy: RestartRecoveryPolicy(resumeScope: "deploy-2"))
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.recovery?.action == .scopeChanged)
        #expect(await second.runtime.pendingInputsForAPI(conversationID: conversationID).isEmpty)
        let withdrawn = await second.lifecycleEvents(conversationID, .inputWithdrawn)
        #expect(withdrawn.contains { $0.reason == "restart_scope_changed" })
    }

    @Test("a trigger's run goes back to its trigger, and the queue drains as after a completed run")
    func triggerChainIsTriggerPolicy() async throws {
        let store = try RestartRecoveryStore()
        let first = try await store.boot(llm: RestartScriptedLLM(crashing: true), createConversation: true)
        let conversationID = try await first.conversationID()
        let trigger = InputSubmitter(
            principal: "local",
            inputTrustRaw: "user-deferred",
            senderIsOwner: nil,
            origin: .trigger,
            authSource: InputAuthSource(kind: .trigger, ref: "cron")
        )
        _ = try await first.append("work from the schedule", conversationID: conversationID, from: trigger, originSurface: "cron")
        await first.awaitModelCall()
        _ = try await first.append("bob's question", conversationID: conversationID, from: bob)

        let second = try await store.boot()
        await waitUntil(timeoutMS: 10_000) { await second.llm.answeredUserTexts.contains("bob's question") }
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.recovery?.action == .triggerPolicy)
        #expect(!(await second.llm.answeredUserTexts).contains("work from the schedule"))
    }

    @Test("a run with no in-flight record is refused, never continued under someone else")
    func missingCaptureIsRefused() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store)
        let catalog = CatalogPendingInputQueueStore(persistence: store.persistence)
        var record = try #require(try catalog.load(conversationID: conversationID))
        record.inFlight = nil
        try catalog.save(record)

        let second = try await store.boot()
        let orphaned = try #require(await second.transcriptMarkers(conversationID).first { $0.customType == "run_orphaned" })
        #expect(orphaned.runId == runID)
        #expect(orphaned.recovery?.action == .refused)
        #expect(orphaned.recovery?.reason == "no_requester_capture")
        #expect(await second.llm.requestCount == 0)
    }

    @Test("a restart in the middle of recovery finishes it without continuing the run twice")
    func recoveryIsIdempotent() async throws {
        let store = try RestartRecoveryStore()
        let (conversationID, runID) = try await crashMidRun(store: store)
        // The previous recovery wrote run_orphaned and died before writing the continuation.
        let half = try await store.boot(llm: RestartScriptedLLM(crashing: true), authority: ScriptedAuthorityChecker(fallback: .unavailable(reason: "x")))
        try await half.runtime.routingPersistRunLifecycleTranscriptMarker(
            conversationID: conversationID,
            payload: .orphaned(runId: runID, cause: .crash, lastSeenAt: Date(), recoveredAt: Date(), action: .continued, reason: nil)
        )

        let second = try await store.boot()
        await waitUntil(timeoutMS: 10_000) { await second.llm.answeredUserTexts.contains("work on it") }
        let markers = await second.transcriptMarkers(conversationID)
        #expect(markers.filter { $0.customType == "run_orphaned" }.count == 1)
        #expect(markers.filter { $0.customType == "run_continued" }.count == 1)
    }
}

@Suite("Restart recovery: derived counts and the notice")
struct RestartRecoveryDerivationTests {
    private func marker(_ payload: RunLifecycleTranscriptMarkerPayload, sequence: Int) throws -> SessionTranscriptEntry {
        SessionTranscriptEntry(
            sequence: sequence,
            entryId: SessionEntryID(rawValue: String(format: "%08d", sequence)),
            parentEntryId: nil,
            type: .custom,
            harnessTypeRaw: payload.customType,
            timestamp: Date(timeIntervalSince1970: TimeInterval(sequence)),
            payloadJSON: try payload.encodedJSONString()
        )
    }

    private func message(
        _ message: Message,
        runID: UUID,
        sequence: Int,
        metadata: TranscriptEntryMetadata? = nil
    ) throws -> SessionTranscriptEntry {
        SessionTranscriptEntry(
            sequence: sequence,
            entryId: SessionEntryID(rawValue: String(format: "%08d", sequence)),
            parentEntryId: nil,
            type: .message,
            timestamp: Date(timeIntervalSince1970: TimeInterval(sequence)),
            payloadJSON: try MessageTranscriptPayloadCodec.encodePayloadJSON(
                from: message,
                transcriptRunID: runID,
                metadata: metadata
            )
        )
    }

    @Test("crashes inside the same tool call count toward the limit: recovery's interrupted results are not progress")
    func crashesInsideAToolCount() throws {
        let runs = (0..<5).map { _ in UUID() }
        let now = Date()
        var entries: [SessionTranscriptEntry] = []
        var sequence = 0
        func next() -> Int { sequence += 1; return sequence }
        for (index, runID) in runs.enumerated() {
            if index > 0 {
                entries.append(try marker(.restartContinued(runId: runID, continuesRunId: runs[index - 1], actingAs: "a"), sequence: next()))
            }
            let callID = "call-\(index)"
            entries.append(try message(
                Message(id: UUID(), role: .assistant, content: "", toolCalls: [ToolCall(name: "oom", arguments: .object([:]), id: callID)]),
                runID: runID,
                sequence: next()
            ))
            if index < runs.count - 1 {
                entries.append(try message(
                    Message(id: UUID(), role: .tool, content: "interrupted", toolCallId: callID),
                    runID: runID,
                    sequence: next(),
                    metadata: .interrupted
                ))
                entries.append(try marker(.orphaned(runId: runID, cause: .crash, lastSeenAt: now, recoveredAt: now, action: .continued, reason: nil), sequence: next()))
            }
        }
        let scan = TranscriptRecoveryScan(entries: entries)
        #expect(scan.crashRestarts(endingAt: runs[4], currentCause: .crash) == 5)

        // A batch that settled with real results is progress: the crashes before it stop counting, and only the
        // crash after it and the continuation's own count.
        let settled = UUID()
        entries.append(try message(Message(id: UUID(), role: .tool, content: "ok", toolCallId: "call-4"), runID: runs[4], sequence: next()))
        entries.append(try marker(.orphaned(runId: runs[4], cause: .crash, lastSeenAt: now, recoveredAt: now, action: .continued, reason: nil), sequence: next()))
        entries.append(try marker(.restartContinued(runId: settled, continuesRunId: runs[4], actingAs: "a"), sequence: next()))
        #expect(TranscriptRecoveryScan(entries: entries).crashRestarts(endingAt: settled, currentCause: .crash) == 2)
    }

    @Test("a continuation's budget subtracts only the interrupted run's own turns")
    func remainingBudgetAcrossRestarts() throws {
        let r1 = UUID(), r2 = UUID()
        let now = Date()
        func turn(_ runID: UUID, _ sequence: Int) throws -> SessionTranscriptEntry {
            try message(Message(id: UUID(), role: .assistant, content: "step"), runID: runID, sequence: sequence)
        }
        let entries = [
            try turn(r1, 1), try turn(r1, 2), try turn(r1, 3), try turn(r1, 4),
            try marker(.orphaned(runId: r1, cause: .crash, lastSeenAt: now, recoveredAt: now, action: .continued, reason: nil), sequence: 5),
            try marker(.restartContinued(runId: r2, continuesRunId: r1, actingAs: "a"), sequence: 6),
            try turn(r2, 7), try turn(r2, 8),
        ]
        let scan = TranscriptRecoveryScan(entries: entries)
        var options = PendingInputRunOptions()
        options.maxIterations = 10
        let first = InFlightRunRecord(runId: r1, processEpoch: "p1", requester: nil, openedBy: .input, runOptions: options)
        #expect(AgentRuntimeSessionService.remainingBudget(of: first, scan: scan)?.maxIterations == 6)
        options.maxIterations = 6
        let second = InFlightRunRecord(runId: r2, processEpoch: "p2", requester: nil, openedBy: .continue, runOptions: options)
        #expect(AgentRuntimeSessionService.remainingBudget(of: second, scan: scan)?.maxIterations == 4)
    }

    @Test("a graceful shutdown waits for running work only as long as its grace")
    func shutdownGraceIsBounded() async {
        let latch = GraceTestLatch()
        // Ignores cancellation and never finishes until the latch opens, so only the grace can end the wait.
        let stubborn = Task<Void, Error> { await latch.wait() }
        let started = Date()
        await AgentRuntimeSessionService.awaitWithinGrace([stubborn], grace: .milliseconds(100))
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(await !latch.isOpen)
        await latch.open()
        _ = await stubborn.result
    }

    @Test("crash restarts count consecutive crashes; a graceful restart neither counts nor resets")
    func crashRestartCounting() throws {
        let r1 = UUID(), r2 = UUID(), r3 = UUID(), r4 = UUID()
        let now = Date()
        let entries = [
            try marker(.orphaned(runId: r1, cause: .crash, lastSeenAt: now, recoveredAt: now, action: .continued, reason: nil), sequence: 1),
            try marker(.restartContinued(runId: r2, continuesRunId: r1, actingAs: "a"), sequence: 2),
            try marker(.orphaned(runId: r2, cause: .shutdown, lastSeenAt: now, recoveredAt: now, action: .continued, reason: nil), sequence: 3),
            try marker(.restartContinued(runId: r3, continuesRunId: r2, actingAs: "a"), sequence: 4),
            try marker(.orphaned(runId: r3, cause: .crash, lastSeenAt: now, recoveredAt: now, action: .continued, reason: nil), sequence: 5),
            try marker(.continued(runId: r4, continuesRunId: r3, requestedBy: "a", actingAs: "a"), sequence: 6),
        ]
        let scan = TranscriptRecoveryScan(entries: entries)
        #expect(scan.crashRestarts(endingAt: r1) == 1)
        #expect(scan.crashRestarts(endingAt: r2) == 1)
        #expect(scan.crashRestarts(endingAt: r3) == 2)
        // A continue a person sent starts the count again.
        #expect(scan.crashRestarts(endingAt: r4, currentCause: .crash) == 1)
    }

    @Test("the restart notice renders at a restart continuation's marker, and never for a requested continue")
    func noticeRendersForRestartOnly() throws {
        let restart = try marker(.restartContinued(runId: UUID(), continuesRunId: UUID(), actingAs: "a"), sequence: 1)
        let requested = try marker(.continued(runId: UUID(), continuesRunId: UUID(), requestedBy: "a", actingAs: "a"), sequence: 2)
        let notice = try #require(RestartNotice.message(for: restart))
        #expect(notice.role == .system)
        #expect(HarnessInjectedMessageMetadata.isHarnessInjected(notice))
        #expect(RestartNotice.message(for: requested) == nil)
    }

    @Test("a delegation holds only while its parent chain does")
    func delegationAuthority() async {
        let capture = RequesterCapture(
            principal: "conversation:p",
            trustLevel: nil,
            originSurface: "delegate",
            authSource: InputAuthSource(kind: .delegation, ref: "p"),
            ownerVerdict: nil,
            origin: .interactive
        )
        let checker = DefaultRequesterAuthorityChecker()
        func context(_ state: DelegationChainState?) -> RequesterAuthorityContext {
            RequesterAuthorityContext(conversationID: UUID(), ownerAccountID: nil, lifecycle: .active, parentChainState: state)
        }
        #expect(await checker.check(capture, context: context(.active)) == .holds(ownerVerdict: nil))
        #expect(await checker.check(capture, context: context(.deferred)) == .unavailable(reason: "parent_recovery_deferred"))
        #expect(await checker.check(capture, context: context(.ended(reason: "parent_cancelled"))) == .revoked(reason: "delegation_parent_cancelled"))
    }

    @Test("the owner verdict is resolved again from the principal, never copied forward")
    func ownerVerdictReResolved() {
        let owner = UUID()
        #expect(DefaultRequesterAuthorityChecker.resolvedOwnerVerdict(principal: "account:\(owner.uuidString)", ownerAccountID: owner) == true)
        #expect(DefaultRequesterAuthorityChecker.resolvedOwnerVerdict(principal: "account:\(UUID().uuidString)", ownerAccountID: owner) == false)
        #expect(DefaultRequesterAuthorityChecker.resolvedOwnerVerdict(principal: "sender:x", ownerAccountID: owner) == nil)
    }
}

private actor GraceTestLatch {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}
