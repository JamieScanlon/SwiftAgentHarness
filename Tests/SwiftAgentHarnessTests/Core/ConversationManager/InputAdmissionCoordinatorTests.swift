import EasyJSON
import Foundation
import Testing
@testable import SwiftAgentHarness

actor InputQueueEventRecorder {
    private(set) var events: [InputQueueEvent] = []

    func record(_ event: InputQueueEvent) {
        events.append(event)
    }

    func kinds() -> [InputQueueEvent.Kind] {
        events.map(\.kind)
    }
}

enum InputAdmissionTestSupport {
    static let alice = InputSubmitter(principal: "alice", inputTrustRaw: nil, senderIsOwner: nil, origin: .interactive)
    static let bob = InputSubmitter(principal: "bob", inputTrustRaw: nil, senderIsOwner: nil, origin: .interactive)
    static let owner = InputSubmitter(principal: "owner", inputTrustRaw: nil, senderIsOwner: true, origin: .interactive)

    static func request(
        conversationID: UUID,
        text: String = "hello",
        delivery: InputDelivery? = nil,
        submitter: InputSubmitter = alice,
        runOptions: PendingInputRunOptions? = nil,
        attachments: [PendingInputAttachment] = [],
        idempotencyKey: String? = nil,
        bodyDigest: String? = nil,
        policy: InputQueuePolicy = InputQueuePolicy(),
        isChannel: Bool = false,
        traits: InputAdmissionRunTraits = .permissive,
        inboundScreened: Bool = true
    ) -> InputAdmissionRequest {
        InputAdmissionRequest(
            conversationID: conversationID,
            content: PendingInputContent(text: text, attachments: attachments),
            requestedDelivery: delivery,
            submitter: submitter,
            runOptions: runOptions,
            turnProvenance: PendingInputTurnProvenance(),
            idempotencyKey: idempotencyKey,
            bodyDigest: bodyDigest,
            policy: policy,
            isChannelConversation: isChannel,
            startTraits: traits,
            unregisteredActiveRunID: nil,
            inboundScreened: inboundScreened
        )
    }

    /// Admits one input that starts a run and returns that run's id.
    static func startRun(
        _ coordinator: InputAdmissionCoordinator,
        conversationID: UUID,
        submitter: InputSubmitter = alice,
        traits: InputAdmissionRunTraits = .permissive
    ) async throws -> UUID {
        let decision = try await coordinator.admit(request(conversationID: conversationID, submitter: submitter, traits: traits))
        guard case .start(_, let runID, _) = decision else {
            Issue.record("expected a run start, got \(decision)")
            return UUID()
        }
        return runID
    }

    static func queued(_ decision: InputAdmissionDecision) -> PendingInput? {
        if case .queued(let input, _, _) = decision { return input }
        return nil
    }
}

@Suite("Input admission: modes and steer eligibility")
struct InputAdmissionModeTests {
    typealias S = InputAdmissionTestSupport

    @Test("With no run in flight, input starts a run and reserves it against concurrent input")
    func startsRunThenQueues() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        #expect(await coordinator.liveRun(conversationID: conversationID)?.runID == runID)

        let second = try await coordinator.admit(S.request(conversationID: conversationID, text: "and also"))
        let input = try #require(S.queued(second))
        #expect(input.delivery == .steer)
        #expect(input.targetRunId == runID)
    }

    @Test("Reject refuses mid-run input with RunInProgress and queues nothing")
    func rejectMidRun() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: runID)) {
            _ = try await coordinator.admit(S.request(conversationID: conversationID, delivery: .reject))
        }
        #expect(await coordinator.pendingInputs(conversationID: conversationID).isEmpty)
    }

    @Test("A run another path started still counts as in flight")
    func unregisteredRunIsInFlight() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let foreignRun = UUID()
        var request = S.request(conversationID: conversationID, delivery: .reject)
        request.unregisteredActiveRunID = foreignRun
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: foreignRun)) {
            _ = try await coordinator.admit(request)
        }
        var steer = S.request(conversationID: conversationID, delivery: .steer)
        steer.unregisteredActiveRunID = foreignRun
        // Nothing is known about that run's opener, so the steer falls back.
        #expect(S.queued(try await coordinator.admit(steer))?.delivery == .followup)
    }

    @Test("Channel conversations default to followup; interactive ones to steer")
    func defaultsBySurface() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        let channel = try await coordinator.admit(S.request(conversationID: conversationID, isChannel: true))
        #expect(S.queued(channel)?.delivery == .followup)
        let interactive = try await coordinator.admit(S.request(conversationID: conversationID))
        #expect(S.queued(interactive)?.delivery == .steer)
    }

    @Test("A different principal's steer becomes their own followup unless collaboration is on")
    func differentPrincipal() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        let bob = try await coordinator.admit(S.request(conversationID: conversationID, delivery: .steer, submitter: S.bob))
        #expect(S.queued(bob)?.delivery == .followup)

        let collaborative = InputQueuePolicy(collaborativeSteering: true)
        let bobAgain = try await coordinator.admit(
            S.request(conversationID: conversationID, delivery: .steer, submitter: S.bob, policy: collaborative)
        )
        #expect(S.queued(bobAgain)?.delivery == .steer)
    }

    @Test("A less-trusted steer never inherits the run's authority")
    func noTrustEscalation() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID, submitter: S.owner)
        let collaborative = InputQueuePolicy(collaborativeSteering: true)
        let untrusted = InputSubmitter(principal: "stranger", inputTrustRaw: "unknown-party", senderIsOwner: false, origin: .channel)
        let decision = try await coordinator.admit(
            S.request(conversationID: conversationID, delivery: .steer, submitter: untrusted, policy: collaborative)
        )
        #expect(S.queued(decision)?.delivery == .followup)

        let user = try await coordinator.admit(
            S.request(conversationID: conversationID, delivery: .steer, submitter: S.bob, policy: collaborative)
        )
        #expect(S.queued(user)?.delivery == .followup)
    }

    @Test("Trigger input is always a followup, whatever it asks for")
    func triggerNeverSteers() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        let trigger = InputSubmitter(principal: "alice", inputTrustRaw: "automation", senderIsOwner: nil, origin: .trigger)
        let decision = try await coordinator.admit(S.request(conversationID: conversationID, delivery: .steer, submitter: trigger))
        #expect(S.queued(decision)?.delivery == .followup)
        let reject = try await coordinator.admit(S.request(conversationID: conversationID, delivery: .reject, submitter: trigger))
        #expect(S.queued(reject)?.delivery == .followup)
    }

    @Test("Run options, unsupported content, and non-steering modes make a steer ineligible")
    func otherIneligibility() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(
            coordinator,
            conversationID: conversationID,
            traits: InputAdmissionRunTraits(acceptsSteering: true, acceptsImages: false)
        )
        let withOptions = try await coordinator.admit(
            S.request(conversationID: conversationID, delivery: .steer, runOptions: PendingInputRunOptions(modelSlug: "other"))
        )
        #expect(S.queued(withOptions)?.delivery == .followup)
        #expect(S.queued(withOptions)?.runOptions?.modelSlug == "other")

        let withImage = try await coordinator.admit(
            S.request(conversationID: conversationID, delivery: .steer, attachments: [PendingInputAttachment(blobId: "b", name: "x.png")])
        )
        #expect(S.queued(withImage)?.delivery == .followup)

        let other = InputAdmissionCoordinator()
        let otherConversation = UUID()
        let runID = try await S.startRun(
            other,
            conversationID: otherConversation,
            traits: InputAdmissionRunTraits(acceptsSteering: false, acceptsImages: true)
        )
        #expect(S.queued(try await other.admit(S.request(conversationID: otherConversation, delivery: .steer)))?.delivery == .followup)
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: runID)) {
            _ = try await other.admit(
                S.request(conversationID: otherConversation, delivery: .steer, policy: InputQueuePolicy(steerFallback: .reject))
            )
        }
    }

    @Test("An explicit steer with no run in flight starts a run, or 409s when the fallback is reject")
    func steerWithNoRun() async throws {
        let coordinator = InputAdmissionCoordinator()
        let first = UUID()
        let decision = try await coordinator.admit(S.request(conversationID: first, delivery: .steer))
        guard case .start = decision else {
            Issue.record("expected start")
            return
        }
        await #expect(throws: InputAdmissionError.runNotInFlight) {
            _ = try await coordinator.admit(
                S.request(conversationID: UUID(), delivery: .steer, policy: InputQueuePolicy(steerFallback: .reject))
            )
        }
    }

    @Test("The queue rejects past maxPending and never drops accepted input")
    func capacity() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        let policy = InputQueuePolicy(maxPending: 2)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "1", policy: policy))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "2", policy: policy))
        await #expect(throws: InputAdmissionError.inputQueueFull(maxPending: 2)) {
            _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "3", policy: policy))
        }
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.content.text) == ["1", "2"])
    }

    @Test("Admission publishes input.queued with the queue position")
    func publishesQueued() async throws {
        let recorder = InputQueueEventRecorder()
        let coordinator = InputAdmissionCoordinator(publish: { await recorder.record($0) })
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, delivery: .followup))
        _ = try await coordinator.admit(S.request(conversationID: conversationID))
        let events = await recorder.events
        #expect(events.map(\.kind) == [.queued, .queued])
        // The steer delivers at the next boundary, so it is ahead of the earlier followup.
        #expect(events.map(\.position) == [0, 0])
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.delivery) == [.steer, .followup])
    }
}

@Suite("Input admission: steering boundaries")
struct InputAdmissionSteeringTests {
    typealias S = InputAdmissionTestSupport

    @Test("drainSteering returns steers in acceptance order and removes them")
    func drainsInOrder() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "a"))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "b"))
        #expect(await coordinator.hasPendingSteer(conversationID: conversationID, runID: runID))
        let drained = await coordinator.drainSteering(conversationID: conversationID, runID: runID, closeIfEmpty: false)
        #expect(drained.map(\.content.text) == ["a", "b"])
        #expect(await coordinator.pendingInputs(conversationID: conversationID).isEmpty)
        #expect(!(await coordinator.hasPendingSteer(conversationID: conversationID, runID: runID)))
    }

    @Test("one-at-a-time drains a single steer per boundary")
    func drainsOneAtATime() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "a"))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "b"))
        let first = await coordinator.drainSteering(conversationID: conversationID, runID: runID, closeIfEmpty: false, drain: .oneAtATime)
        #expect(first.map(\.content.text) == ["a"])
        let second = await coordinator.drainSteering(conversationID: conversationID, runID: runID, closeIfEmpty: false, drain: .oneAtATime)
        #expect(second.map(\.content.text) == ["b"])
    }

    @Test("An empty drain with closeIfEmpty closes admission, so a late steer falls back")
    func closeIfEmptyIsAtomic() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        #expect(await coordinator.drainSteering(conversationID: conversationID, runID: runID, closeIfEmpty: true).isEmpty)
        #expect(await coordinator.liveRun(conversationID: conversationID)?.admissionOpen == false)
        let late = try await coordinator.admit(S.request(conversationID: conversationID, delivery: .steer))
        #expect(S.queued(late)?.delivery == .followup)
    }

    @Test("closeSteering closes admission and leaves pending steers for the end-of-run disposition")
    func closeSteering() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "late"))
        await coordinator.closeSteering(conversationID: conversationID, runID: runID)
        let next = try await coordinator.admit(S.request(conversationID: conversationID, text: "later", delivery: .steer))
        #expect(S.queued(next)?.delivery == .followup)
        #expect(await coordinator.counts(conversationID: conversationID) == PendingInputCounts(steer: 1, followup: 1))
    }

    @Test("A pinned steer can't be withdrawn")
    func pinnedCannotWithdraw() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        let steer = try #require(S.queued(try await coordinator.admit(S.request(conversationID: conversationID))))
        #expect(await coordinator.pinPendingSteers(conversationID: conversationID, runID: runID) == steer.inputId)
        await #expect(throws: InputAdmissionError.inputPinned(inputID: steer.inputId)) {
            _ = try await coordinator.withdraw(conversationID: conversationID, inputID: steer.inputId, requester: S.alice)
        }
        let drained = await coordinator.drainSteering(conversationID: conversationID, runID: runID, closeIfEmpty: true)
        #expect(drained.map(\.inputId) == [steer.inputId])
    }
}

@Suite("Input admission: end-of-run disposition")
struct InputAdmissionDispositionTests {
    typealias S = InputAdmissionTestSupport

    @Test("Completed: undelivered steers become followups ahead of existing ones, and the head starts the next run")
    func completedConvertsAndStarts() async throws {
        let recorder = InputQueueEventRecorder()
        let coordinator = InputAdmissionCoordinator(publish: { await recorder.record($0) })
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "followup", delivery: .followup))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "steer"))
        let next = try #require(await coordinator.runEnded(conversationID: conversationID, runID: runID, disposition: .completed))
        #expect(next.inputs.map(\.content.text) == ["steer"])
        #expect(await coordinator.liveRun(conversationID: conversationID)?.runID == next.runID)
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.content.text) == ["followup"])
        #expect(await recorder.kinds().contains(.converted))
    }

    @Test("Followup drain 'all' coalesces consecutive followups from the same principal and trust")
    func drainAllCoalesces() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "a1", delivery: .followup))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "a2", delivery: .followup))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "b1", delivery: .followup, submitter: S.bob))
        let next = try #require(
            await coordinator.runEnded(conversationID: conversationID, runID: runID, disposition: .bounded, followupDrain: .all)
        )
        #expect(next.inputs.map(\.content.text) == ["a1", "a2"])
    }

    @Test("Errored: everything is held and nothing starts; the next new input releases it first")
    func erroredHolds() async throws {
        let recorder = InputQueueEventRecorder()
        let coordinator = InputAdmissionCoordinator(publish: { await recorder.record($0) })
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "steer"))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "followup", delivery: .followup))
        #expect(await coordinator.runEnded(conversationID: conversationID, runID: runID, disposition: .errored) == nil)
        #expect(await coordinator.counts(conversationID: conversationID) == PendingInputCounts(held: 2))
        #expect(await coordinator.liveRun(conversationID: conversationID) == nil)
        #expect(await recorder.kinds().filter { $0 == .held }.count == 2)

        let fresh = try await coordinator.admit(S.request(conversationID: conversationID, text: "new", delivery: .reject))
        guard case .queued(let input, _, let startDrain) = fresh else {
            Issue.record("expected the new input to queue behind held input")
            return
        }
        #expect(input.delivery == .followup)
        #expect(startDrain)
        let next = try #require(await coordinator.reserveNextFollowupRun(conversationID: conversationID, drain: .oneAtATime))
        #expect(next.inputs.map(\.content.text) == ["steer"])
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.content.text) == ["followup", "new"])
    }

    @Test("Cancelled: the canceller's own inputs are returned, everyone else's become followups")
    func cancelReturnsOwn() async throws {
        let recorder = InputQueueEventRecorder()
        let coordinator = InputAdmissionCoordinator(publish: { await recorder.record($0) })
        let conversationID = UUID()
        let collaborative = InputQueuePolicy(collaborativeSteering: true)
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "mine", policy: collaborative))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "bob steer", submitter: S.bob, policy: collaborative))
        let returned = await coordinator.applyCancel(conversationID: conversationID, runID: runID, canceller: S.alice, pending: .return)
        #expect(returned.map(\.content.text) == ["mine"])
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.delivery) == [.followup])
        let withdrawn = await recorder.events.filter { $0.kind == .withdrawn }
        #expect(withdrawn.map(\.withdrawReason) == [.runCancelled])

        let next = try #require(
            await coordinator.runEnded(
                conversationID: conversationID,
                runID: runID,
                disposition: .cancelled(canceller: "alice", pending: .return)
            )
        )
        #expect(next.inputs.map(\.content.text) == ["bob steer"])
    }

    @Test("Cancel with pending: keep turns the canceller's own inputs into followups")
    func cancelKeep() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "mine"))
        let returned = await coordinator.applyCancel(conversationID: conversationID, runID: runID, canceller: S.alice, pending: .keep)
        #expect(returned.isEmpty)
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.delivery) == [.followup])
    }

    @Test("A gate that refuses a followup holds the queue instead of dropping the input")
    func refusedFollowupIsHeld() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "f", delivery: .followup))
        let next = try #require(await coordinator.runEnded(conversationID: conversationID, runID: runID, disposition: .completed))
        await coordinator.abandonReservation(conversationID: conversationID, runID: next.runID, returning: next.inputs, holdReason: "budget")
        let pending = await coordinator.pendingInputs(conversationID: conversationID)
        #expect(pending.map(\.content.text) == ["f"])
        #expect(pending.map(\.state) == [.held])
        #expect(pending.map(\.heldReason) == ["budget"])
        #expect(await coordinator.liveRun(conversationID: conversationID) == nil)
    }

    @Test("Continue re-checks held steers: passing ones target the new run, failing ones become followups")
    func continueReleasesHeld() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "keep"))
        _ = try await coordinator.admit(S.request(conversationID: conversationID, text: "drop"))
        _ = await coordinator.runEnded(conversationID: conversationID, runID: runID, disposition: .errored)
        let continued = try await coordinator.reserveContinue(
            conversationID: conversationID,
            chainOpener: S.alice,
            traits: .permissive,
            unregisteredActiveRunID: nil
        )
        await coordinator.releaseHeldIntoContinuedRun(conversationID: conversationID, runID: continued) { $0.content.text == "keep" }
        let drained = await coordinator.drainSteering(conversationID: conversationID, runID: continued, closeIfEmpty: false)
        #expect(drained.map(\.content.text) == ["keep"])
        #expect(await coordinator.pendingInputs(conversationID: conversationID).map(\.delivery) == [.followup])
    }

    @Test("Continue mid-run is RunInProgress")
    func continueMidRun() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = try await S.startRun(coordinator, conversationID: conversationID)
        await #expect(throws: InputAdmissionError.runInProgress(activeRunID: runID)) {
            _ = try await coordinator.reserveContinue(
                conversationID: conversationID,
                chainOpener: S.alice,
                traits: .permissive,
                unregisteredActiveRunID: nil
            )
        }
    }

    @Test("Archiving withdraws everything; suspending holds everything")
    func conversationLifecycle() async throws {
        let recorder = InputQueueEventRecorder()
        let coordinator = InputAdmissionCoordinator(publish: { await recorder.record($0) })
        let archived = UUID()
        _ = try await S.startRun(coordinator, conversationID: archived)
        _ = try await coordinator.admit(S.request(conversationID: archived))
        await coordinator.conversationClosed(conversationID: archived)
        #expect(await coordinator.pendingInputs(conversationID: archived).isEmpty)
        #expect(await recorder.events.last?.withdrawReason == .conversationClosed)

        let suspended = UUID()
        _ = try await S.startRun(coordinator, conversationID: suspended)
        _ = try await coordinator.admit(S.request(conversationID: suspended))
        await coordinator.conversationSuspended(conversationID: suspended)
        #expect(await coordinator.pendingInputs(conversationID: suspended).map(\.heldReason) == ["conversation_suspended"])
    }
}

@Suite("Input admission: withdraw, idempotency, durability")
struct InputAdmissionQueueTests {
    typealias S = InputAdmissionTestSupport

    @Test("Only the submitter or an owner can withdraw")
    func withdrawAuthority() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        let input = try #require(S.queued(try await coordinator.admit(S.request(conversationID: conversationID, delivery: .followup))))
        await #expect(throws: InputAdmissionError.withdrawForbidden(inputID: input.inputId)) {
            _ = try await coordinator.withdraw(conversationID: conversationID, inputID: input.inputId, requester: S.bob)
        }
        let withdrawn = try await coordinator.withdraw(conversationID: conversationID, inputID: input.inputId, requester: S.owner)
        #expect(withdrawn.inputId == input.inputId)
        await #expect(throws: InputAdmissionError.inputNotFound(inputID: input.inputId)) {
            _ = try await coordinator.withdraw(conversationID: conversationID, inputID: input.inputId, requester: S.alice)
        }
    }

    @Test("A repeated Idempotency-Key replays the original response; a different body is IdempotencyKeyReused")
    func idempotency() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        _ = try await S.startRun(coordinator, conversationID: conversationID)
        let first = try await coordinator.admit(S.request(conversationID: conversationID, idempotencyKey: "k1", bodyDigest: "d1"))
        let input = try #require(S.queued(first))
        let replay = try await coordinator.admit(S.request(conversationID: conversationID, idempotencyKey: "k1", bodyDigest: "d1"))
        guard case .replay(let body) = replay else {
            Issue.record("expected a replay")
            return
        }
        #expect(body.inputId == input.inputId)
        #expect(body.disposition == "steer")
        #expect(await coordinator.pendingInputs(conversationID: conversationID).count == 1)
        await #expect(throws: InputAdmissionError.idempotencyKeyReused) {
            _ = try await coordinator.admit(S.request(conversationID: conversationID, idempotencyKey: "k1", bodyDigest: "d2"))
        }
        // Keys are scoped to the principal.
        let bob = try await coordinator.admit(
            S.request(conversationID: conversationID, delivery: .followup, submitter: S.bob, idempotencyKey: "k1", bodyDigest: "d2")
        )
        #expect(S.queued(bob) != nil)
    }

    @Test("Idempotency keys expire after the retention window once their input is gone")
    func idempotencyExpiry() async throws {
        let clock = TestClock()
        let coordinator = InputAdmissionCoordinator(now: { clock.now })
        let conversationID = UUID()
        await coordinator.recordIdempotentResponse(
            conversationID: conversationID,
            principal: "alice",
            key: "k",
            bodyDigest: "d",
            response: AppendInputResponseBody(.started(inputID: UUID(), runID: UUID(), messageID: UUID()))
        )
        #expect(try await coordinator.idempotentReplay(conversationID: conversationID, principal: "alice", key: "k", bodyDigest: "d") != nil)
        clock.advance(by: InputAdmissionCoordinator.idempotencyRetention + 1)
        #expect(try await coordinator.idempotentReplay(conversationID: conversationID, principal: "alice", key: "k", bodyDigest: "d") == nil)
    }

    @Test("The queue survives a new coordinator over the same store")
    func durable() async throws {
        let store = InMemoryPendingInputQueueStore()
        let conversationID = UUID()
        let first = InputAdmissionCoordinator(store: store)
        _ = try await S.startRun(first, conversationID: conversationID)
        _ = try await first.admit(S.request(conversationID: conversationID, text: "survives", delivery: .followup))

        let second = InputAdmissionCoordinator(store: store)
        #expect(await second.pendingInputs(conversationID: conversationID).map(\.content.text) == ["survives"])
    }

    @Test("An ended run's requester and options outlive the coordinator until a later run ends")
    func lastRunIsDurable() async throws {
        let store = InMemoryPendingInputQueueStore()
        let conversationID = UUID()
        let options = PendingInputRunOptions(modelSlug: "m-1", maxIterations: 4, toolWhitelist: ["read_file"])
        let first = InputAdmissionCoordinator(store: store)
        let runID = try await S.startRun(first, conversationID: conversationID)
        await first.recordRunOpening(
            conversationID: conversationID,
            inFlight: InFlightRunRecord(
                runId: runID, processEpoch: "e1", requester: RequesterCapture(submitter: S.bob), openedBy: .input, runOptions: options
            ),
            request: nil,
            response: nil
        )
        #expect(await first.lastRun(conversationID: conversationID, runID: runID) == nil)
        _ = await first.runEnded(conversationID: conversationID, runID: runID, disposition: .errored)

        let second = InputAdmissionCoordinator(store: store)
        let last = try #require(await second.lastRun(conversationID: conversationID, runID: runID))
        #expect(last.requester.principal == "bob")
        #expect(last.runOptions == options)
        #expect(await second.lastRun(conversationID: conversationID, runID: UUID()) == nil)
        #expect(await second.inFlightRecord(conversationID: conversationID) == nil)
    }

    @Test("A run that ended with no requester on record leaves none for a later continue")
    func uncapturedRunLeavesNoLastRun() async throws {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        for requester in [RequesterCapture(submitter: S.alice), nil] {
            let runID = try await S.startRun(coordinator, conversationID: conversationID)
            await coordinator.recordRunOpening(
                conversationID: conversationID,
                inFlight: InFlightRunRecord(runId: runID, processEpoch: "e1", requester: requester, openedBy: .input),
                request: nil,
                response: nil
            )
            _ = await coordinator.runEnded(conversationID: conversationID, runID: runID, disposition: .errored)
            #expect(await coordinator.lastRun(conversationID: conversationID, runID: runID)?.requester.principal == requester?.principal)
        }
    }

    @Test("A store written with run chains gives its newest chain as the last run")
    func legacyRunChainsDecode() throws {
        struct Legacy: Encodable {
            struct Chain: Encodable {
                var runId: UUID
                var chainOpener: InputSubmitter
                var runOptions: PendingInputRunOptions?
            }
            var conversationId = UUID()
            var runChains: [Chain]
        }
        let newest = UUID()
        let data = try JSONEncoder().encode(Legacy(runChains: [
            .init(runId: UUID(), chainOpener: S.alice),
            .init(runId: newest, chainOpener: S.bob, runOptions: PendingInputRunOptions(maxIterations: 3)),
        ]))
        let record = try JSONDecoder().decode(PendingInputQueueRecord.self, from: data)
        #expect(record.lastRun?.runId == newest)
        #expect(record.lastRun?.requester.principal == "bob")
        #expect(record.lastRun?.runOptions?.maxIterations == 3)
        #expect(try JSONDecoder().decode(PendingInputQueueRecord.self, from: JSONEncoder().encode(record)) == record)
    }

    @Test("The catalog store round-trips a record through state_meta")
    func catalogStoreRoundTrip() throws {
        let backing = StateMetaBacking()
        let store = CatalogPendingInputQueueStore(read: { backing.get($0) }, write: { backing.set($0, $1) })
        let conversationID = UUID()
        let input = PendingInput(
            conversationId: conversationID,
            delivery: .followup,
            content: PendingInputContent(text: "x"),
            submitter: S.alice
        )
        try store.save(PendingInputQueueRecord(conversationId: conversationID, inputs: [input]))
        #expect(try store.load(conversationID: conversationID)?.inputs == [input])
        #expect(backing.get(CatalogPendingInputQueueStore.key(for: conversationID)) != nil)
        #expect(try store.load(conversationID: UUID()) == nil)
    }
}

@Suite("Input admission: policy and trust vocabulary")
struct InputAdmissionVocabularyTests {
    @Test("Trust ranks follow owner > user > channel-trusted > channel-untrusted; triggers have none")
    func trustRanks() {
        #expect(InputTrustRank.resolve(inputTrustRaw: nil, senderIsOwner: true, origin: .interactive) == .owner)
        #expect(InputTrustRank.resolve(inputTrustRaw: nil, senderIsOwner: nil, origin: .interactive) == .user)
        #expect(InputTrustRank.resolve(inputTrustRaw: "direct_user_entry", senderIsOwner: false, origin: .interactive) == .user)
        #expect(InputTrustRank.resolve(inputTrustRaw: "known-party", senderIsOwner: false, origin: .channel) == .channelTrusted)
        #expect(InputTrustRank.resolve(inputTrustRaw: "unknown-party", senderIsOwner: false, origin: .channel) == .channelUntrusted)
        #expect(InputTrustRank.resolve(inputTrustRaw: "something-else", senderIsOwner: nil, origin: .channel) == .channelUntrusted)
        #expect(InputTrustRank.resolve(inputTrustRaw: "automation", senderIsOwner: true, origin: .interactive) == nil)
        #expect(InputTrustRank.resolve(inputTrustRaw: "user-deferred", senderIsOwner: nil, origin: .interactive) == nil)
        #expect(InputTrustRank.resolve(inputTrustRaw: nil, senderIsOwner: true, origin: .trigger) == nil)
    }

    @Test("The queue policy reads conversation metadata and keeps defaults for what is missing")
    func policyFromMetadata() {
        let metadata = JSON.object([
            "inputQueuePolicy": .object([
                "defaultDelivery": .string("reject"),
                "steerFallback": .string("reject"),
                "collaborativeSteering": .boolean(true),
                "maxPending": .integer(5),
                "steerDrain": .string("one-at-a-time"),
                "followupDrain": .string("all"),
            ]),
        ])
        let policy = InputQueuePolicy.resolve(metadata: metadata)
        #expect(policy == InputQueuePolicy(
            defaultDelivery: .reject,
            steerFallback: .reject,
            collaborativeSteering: true,
            maxPending: 5,
            steerDrain: .oneAtATime,
            followupDrain: .all
        ))
        #expect(InputQueuePolicy.resolve(metadata: nil) == InputQueuePolicy())
        #expect(InputQueuePolicy().effectiveDefaultDelivery(isChannelConversation: true) == .followup)
        #expect(InputQueuePolicy().effectiveDefaultDelivery(isChannelConversation: false) == .steer)
    }

    @Test("Response bodies round-trip both dispositions")
    func responseBodies() {
        let started = AppendInputDisposition.started(inputID: UUID(), runID: UUID(), messageID: UUID())
        #expect(AppendInputResponseBody(started).appendInputDisposition == started)
        let queued = AppendInputDisposition.queued(delivery: .followup, inputID: UUID(), targetRunID: nil, position: 2)
        #expect(AppendInputResponseBody(queued).appendInputDisposition == queued)
    }
}

final class StateMetaBacking: @unchecked Sendable {
    // NSLock guards `values`; every access goes through `lock`.
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func get(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func set(_ key: String, _ value: String) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
    }
}

final class TestClock: @unchecked Sendable {
    // NSLock guards `current`; every access goes through `lock`.
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(interval)
    }
}

@Suite("Input admission: parks and signals")
struct InputAdmissionParkSignalTests {
    private static func park(runID: UUID, key: String) -> ParkRecord {
        ParkRecord(
            runId: runID,
            toolCallIds: ["call-1"],
            kind: .tool,
            wake: ParkWakeSources(signals: [key]),
            deadline: Date().addingTimeInterval(60),
            onInput: .wait,
            parkedAt: Date()
        )
    }

    private static func inFlight(_ runID: UUID) -> InFlightRunRecord {
        InFlightRunRecord(runId: runID, processEpoch: "epoch", requester: nil, openedBy: .input)
    }

    @Test("a park put back after a claimed wake failed takes signals on its keys again")
    func restoredParkReopensKeys() async {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = UUID()
        await coordinator.replaceInFlight(conversationID: conversationID, with: Self.inFlight(runID))
        let park = Self.park(runID: runID, key: "job")
        await coordinator.addPark(conversationID: conversationID, park: park)

        let claimed = await coordinator.removeParks(conversationID: conversationID, runID: runID, toolCallIDs: ["call-1"])
        #expect(claimed == [park])
        #expect(await coordinator.deliverSignal(conversationID: conversationID, runID: runID, key: "job", valueJSON: "1").result == .closed)

        await coordinator.restorePark(conversationID: conversationID, park: park)
        #expect(await coordinator.deliverSignal(conversationID: conversationID, runID: runID, key: "job", valueJSON: "1").result == .delivered)
    }

    @Test("a retry under the request id that delivered a value is answered delivered; another request is a duplicate")
    func signalRequestIDs() async {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = UUID()
        await coordinator.replaceInFlight(conversationID: conversationID, with: Self.inFlight(runID))
        await coordinator.addPark(conversationID: conversationID, park: Self.park(runID: runID, key: "job"))

        let deliver = { (requestID: String?) in
            await coordinator.deliverSignal(conversationID: conversationID, runID: runID, key: "job", valueJSON: "1", requestId: requestID).result
        }
        #expect(await deliver("r1") == .delivered)
        #expect(await deliver("r1") == .delivered)
        #expect(await deliver("r2") == .duplicate)
        #expect(await deliver(nil) == .duplicate)
    }

    @Test("a pause takes its request and its park together; a later pause opens the resume key afresh")
    func pauseRequestAndPark() async {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = UUID()
        await coordinator.replaceInFlight(conversationID: conversationID, with: Self.inFlight(runID))
        let pause = ParkRecord(
            runId: runID,
            toolCallIds: [],
            kind: .pause,
            wake: ParkWakeSources(signals: [ParkRecord.resumeSignalKey]),
            deadline: Date().addingTimeInterval(60),
            onInput: .wait,
            parkedAt: Date()
        )
        #expect(await coordinator.beginPause(conversationID: conversationID, park: pause) == false)

        for _ in 0..<2 {
            #expect(await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date()), latestUntil: .distantFuture) == .accepted(until: nil))
            #expect(await coordinator.beginPause(conversationID: conversationID, park: pause))
            #expect(await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date()), latestUntil: .distantFuture) == .accepted(until: nil))
            #expect(await coordinator.inFlightRecord(conversationID: conversationID)?.pauseRequested == nil)
            let resumed = await coordinator.deliverSignal(conversationID: conversationID, runID: runID, key: ParkRecord.resumeSignalKey, valueJSON: "{}")
            #expect(resumed.result == .delivered)
            #expect(await coordinator.removeParks(conversationID: conversationID, runID: runID, kind: .pause).count == 1)
        }
        #expect(await coordinator.requestPause(conversationID: conversationID, runID: UUID(), request: PauseRequest(at: Date()), latestUntil: .distantFuture) == .notInFlight)
        await coordinator.addPark(conversationID: conversationID, park: Self.park(runID: runID, key: "job"))
        #expect(await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date()), latestUntil: .distantFuture) == .parked)
    }

    private static func pausePark(_ runID: UUID) -> ParkRecord {
        ParkRecord(
            runId: runID,
            toolCallIds: [],
            kind: .pause,
            wake: ParkWakeSources(signals: [ParkRecord.resumeSignalKey]),
            deadline: Date().addingTimeInterval(60),
            onInput: .wait,
            parkedAt: Date()
        )
    }

    @Test("a resume clears a pending request or commits to the pause park in one step, whichever it finds")
    func resumeFindsRequestOrPark() async {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = UUID()
        await coordinator.replaceInFlight(conversationID: conversationID, with: Self.inFlight(runID))
        let resume = { (requestId: String?, clearing: Bool) in
            await coordinator.resumePause(conversationID: conversationID, runID: runID, requestId: requestId, principal: "alice", clearingRequest: clearing)
        }

        #expect(await resume(nil, true) == .notPaused)
        _ = await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date()), latestUntil: .distantFuture)
        #expect(await resume(nil, false) == .notPaused)
        #expect(await coordinator.inFlightRecord(conversationID: conversationID)?.pauseRequested != nil)
        #expect(await resume(nil, true) == .cleared)
        #expect(await coordinator.inFlightRecord(conversationID: conversationID)?.pauseRequested == nil)

        _ = await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date()), latestUntil: .distantFuture)
        let park = Self.pausePark(runID)
        #expect(await coordinator.beginPause(conversationID: conversationID, park: park))
        #expect(await resume("r1", true) == .woke(park))
        #expect(await coordinator.storedSignal(conversationID: conversationID, runID: runID, key: ParkRecord.resumeSignalKey)?.requestId == "r1")
        #expect(await resume("r2", true) == .alreadyResumed)
        #expect(await resume("r1", true) == .replayed)

        // A later pause doesn't take a retry of the resume that ended the first one.
        await coordinator.removeParks(conversationID: conversationID, runID: runID, kind: .pause)
        _ = await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date()), latestUntil: .distantFuture)
        #expect(await coordinator.beginPause(conversationID: conversationID, park: Self.pausePark(runID)))
        #expect(await resume("r1", true) == .replayed)
        #expect(await coordinator.parks(conversationID: conversationID).contains { $0.kind == .pause })

        #expect(await coordinator.resumePause(conversationID: conversationID, runID: UUID(), requestId: nil, principal: nil, clearingRequest: true) == .notInFlight)
    }

    @Test("a pause retried under its request id does nothing again, and an id can't be both a pause and a resume")
    func pauseRequestIDs() async {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = UUID()
        await coordinator.replaceInFlight(conversationID: conversationID, with: Self.inFlight(runID))
        let pause = { (requestId: String?) in
            await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date(), by: "alice"), latestUntil: .distantFuture, requestId: requestId)
        }

        #expect(await pause("p1") == .accepted(until: nil))
        #expect(await coordinator.resumePause(conversationID: conversationID, runID: runID, requestId: "r1", principal: "alice", clearingRequest: true) == .cleared)
        #expect(await pause("p1") == .accepted(until: nil))
        #expect(await coordinator.inFlightRecord(conversationID: conversationID)?.pauseRequested == nil)
        #expect(await pause("r1") == .requestIdReused)
        #expect(await coordinator.resumePause(conversationID: conversationID, runID: runID, requestId: "p1", principal: "alice", clearingRequest: true) == .requestIdReused)
        // Ids are scoped to their sender.
        #expect(await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date(), by: "bob"), latestUntil: .distantFuture, requestId: "p1") == .accepted(until: nil))
        #expect(await coordinator.inFlightRecord(conversationID: conversationID)?.pauseRequested?.by == "bob")
    }

    @Test("reopening a woken run keeps a pause requested while it was being woken")
    func openingKeepsPauseRequest() async {
        let coordinator = InputAdmissionCoordinator()
        let conversationID = UUID()
        let runID = UUID()
        let snapshot = Self.inFlight(runID)
        await coordinator.replaceInFlight(conversationID: conversationID, with: snapshot)
        _ = await coordinator.requestPause(conversationID: conversationID, runID: runID, request: PauseRequest(at: Date(), by: "alice"), latestUntil: .distantFuture, requestId: "p1")

        await coordinator.recordRunOpening(conversationID: conversationID, inFlight: snapshot, request: nil, response: nil)
        let reopened = await coordinator.inFlightRecord(conversationID: conversationID)
        #expect(reopened?.pauseRequested?.by == "alice")
        #expect(reopened?.controlRequests?.map(\.requestId) == ["p1"])

        // A different run opening starts clean.
        await coordinator.recordRunOpening(conversationID: conversationID, inFlight: Self.inFlight(UUID()), request: nil, response: nil)
        #expect(await coordinator.inFlightRecord(conversationID: conversationID)?.pauseRequested == nil)
    }
}
