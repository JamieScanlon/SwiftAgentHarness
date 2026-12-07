import Foundation
import Logging
import Synchronization

/// One `appendInput` request as admission sees it.
struct InputAdmissionRequest: Sendable {
    var conversationID: UUID
    var content: PendingInputContent
    /// The request's `delivery`, or `nil` to use the conversation's policy default.
    var requestedDelivery: InputDelivery?
    var submitter: InputSubmitter
    var runOptions: PendingInputRunOptions?
    var turnProvenance: PendingInputTurnProvenance
    var idempotencyKey: String?
    /// Digest of the request body, compared when an idempotency key repeats.
    var bodyDigest: String?
    var policy: InputQueuePolicy
    var isChannelConversation: Bool
    /// Run traits used if this input opens a run now.
    var startTraits: InputAdmissionRunTraits
    /// A run the runtime reports as streaming that admission has not registered (started by another path).
    var unregisteredActiveRunID: UUID?
    /// Inbound guardrails already passed this content. Only screened input may queue.
    var inboundScreened: Bool = false
}

/// What admission resolves once, when a run opens.
struct InputAdmissionRunTraits: Sendable, Equatable {
    var acceptsSteering: Bool
    var acceptsImages: Bool

    static let permissive = InputAdmissionRunTraits(acceptsSteering: true, acceptsImages: true)
}

enum InputAdmissionDecision: Sendable, Equatable {
    /// No run in flight: the caller starts one with this reserved run id.
    case start(inputID: UUID, runID: UUID)
    /// Queued. When `startDrain` is set no run is in flight and the caller must start the queue head.
    case queued(PendingInput, position: Int, startDrain: Bool)
    /// A repeat of an earlier request with the same idempotency key and body.
    case replay(AppendInputResponseBody)
    /// The input would queue but has not been screened. Nothing changed; screen it and admit again.
    case needsScreening
}

/// Queue transitions published on `conversation/{id}/events`.
struct InputQueueEvent: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable {
        case queued = "input.queued"
        case received = "input.received"
        case withdrawn = "input.withdrawn"
        case converted = "input.converted"
        case held = "input.held"
    }

    var kind: Kind
    var conversationID: UUID
    var input: PendingInput
    var position: Int?
    var admission: InputAdmissionKind?
    var runID: UUID?
    var withdrawReason: PendingInputWithdrawReason?
}

/// The followups a finished run hands to the next run, which the caller must start under `runID`.
struct FollowupRunStart: Sendable, Equatable {
    var runID: UUID
    var inputs: [PendingInput]
}

/// Owns mid-run input admission for every conversation: the steer/followup/reject decision, the durable pending
/// queue, steering admission per live run, and what happens to undelivered input when a run ends.
///
/// Actor isolation is the conversation lock the admission contract relies on: admission, `drainSteering`, and the
/// end-of-run disposition never interleave for one conversation.
actor InputAdmissionCoordinator {
    struct LiveRun: Sendable, Equatable {
        var runID: UUID
        var opener: InputSubmitter
        var traits: InputAdmissionRunTraits
        var admissionOpen = true
        var cancelling = false
        /// The submitter of the run chain's original opener, which `continue` authority keys on.
        var chainOpener: InputSubmitter
    }

    static let idempotencyRetention: TimeInterval = 24 * 60 * 60

    private var store: any PendingInputQueueStoring
    private let now: @Sendable () -> Date
    private let logger: Logger?
    private let publisher: Mutex<@Sendable (InputQueueEvent) async -> Void>
    private var records: [UUID: PendingInputQueueRecord] = [:]
    private var liveRuns: [UUID: LiveRun] = [:]
    /// Original opener per run id, kept after the run ends so a `continue` can find its chain's authority.
    private var chainsByRunID: [UUID: PendingInputRunChain] = [:]

    init(
        store: any PendingInputQueueStoring = InMemoryPendingInputQueueStore(),
        now: @escaping @Sendable () -> Date = { Date() },
        logger: Logger? = nil,
        publish: @escaping @Sendable (InputQueueEvent) async -> Void = { _ in }
    ) {
        self.store = store
        self.now = now
        self.logger = logger
        self.publisher = Mutex(publish)
    }

    /// Routes queue events to the Comm Layer. Installed once the runtime that publishes them exists.
    nonisolated func installPublisher(_ publish: @escaping @Sendable (InputQueueEvent) async -> Void) {
        publisher.withLock { $0 = publish }
    }

    private func publish(_ event: InputQueueEvent) async {
        let sink = publisher.withLock { $0 }
        await sink(event)
    }

    /// Switches to the durable store once the catalog is open. Cached records are dropped so the next access reads
    /// what the catalog holds; live runs are kept.
    func installStore(_ store: any PendingInputQueueStoring) {
        self.store = store
        records = [:]
    }

    // MARK: - Live runs

    func liveRun(conversationID: UUID) -> LiveRun? {
        liveRuns[conversationID]
    }

    /// Records the run that just opened. A reservation made by admission keeps its opener; a run started by any
    /// other path takes `opener` as given.
    func registerRun(
        conversationID: UUID,
        runID: UUID,
        opener: InputSubmitter,
        traits: InputAdmissionRunTraits,
        chainOpener: InputSubmitter? = nil
    ) {
        if var live = liveRuns[conversationID], live.runID == runID {
            live.traits = traits
            liveRuns[conversationID] = live
            return
        }
        let chain = chainOpener ?? opener
        liveRuns[conversationID] = LiveRun(runID: runID, opener: opener, traits: traits, chainOpener: chain)
        rememberChain(PendingInputRunChain(runId: runID, chainOpener: chain), conversationID: conversationID)
    }

    /// Drops a reservation whose run never started. Inputs the caller had already taken off the queue go back in
    /// front, held under `holdReason`, so an accepted input is never lost to a refusing gate.
    func abandonReservation(conversationID: UUID, runID: UUID, returning inputs: [PendingInput] = [], holdReason: String? = nil) async {
        if liveRuns[conversationID]?.runID == runID {
            liveRuns[conversationID] = nil
        }
        guard !inputs.isEmpty else { return }
        var record = loadRecord(conversationID)
        let restored = inputs.map { input -> PendingInput in
            var copy = input
            if let holdReason {
                copy.state = .held
                copy.heldReason = holdReason
            }
            return copy
        }
        record.inputs.insert(contentsOf: restored, at: 0)
        if let holdReason {
            for index in record.inputs.indices where record.inputs[index].state != .held {
                record.inputs[index].state = .held
                record.inputs[index].heldReason = holdReason
            }
        }
        saveRecord(record)
        if holdReason != nil {
            for input in record.inputs {
                await publish(InputQueueEvent(kind: .held, conversationID: conversationID, input: input))
            }
        }
    }

    /// `runID`'s chain opener and run options, from memory or the durable record.
    func runChain(conversationID: UUID, runID: UUID) -> PendingInputRunChain? {
        chainsByRunID[runID] ?? loadRecord(conversationID).runChains.last { $0.runId == runID }
    }

    /// The original opener of `runID`'s chain, from memory or the durable record.
    func chainOpener(conversationID: UUID, runID: UUID) -> InputSubmitter? {
        runChain(conversationID: conversationID, runID: runID)?.chainOpener
    }

    private func rememberChain(_ chain: PendingInputRunChain, conversationID: UUID) {
        chainsByRunID[chain.runId] = chain
        var record = loadRecord(conversationID)
        record.rememberRunChain(chain)
        saveRecord(record)
    }

    // MARK: - Admission

    func admit(_ request: InputAdmissionRequest) async throws -> InputAdmissionDecision {
        let conversationID = request.conversationID
        var record = loadRecord(conversationID)
        if let replay = try idempotentReplay(request: request, record: &record) {
            return .replay(replay)
        }

        let origin = request.submitter.origin
        let requested: InputDelivery = origin == .trigger
            ? .followup
            : (request.requestedDelivery ?? request.policy.effectiveDefaultDelivery(isChannelConversation: request.isChannelConversation))
        let explicitSteer = request.requestedDelivery == .steer && origin != .trigger

        let live = liveRuns[conversationID]
        let activeRunID = live?.runID ?? request.unregisteredActiveRunID

        guard let activeRunID else {
            let hasWaitingInputs = !record.inputs.isEmpty
            if !hasWaitingInputs {
                if requested == .steer, explicitSteer, request.policy.steerFallback == .reject {
                    throw InputAdmissionError.runNotInFlight
                }
                let inputID = UUID()
                let runID = UUID()
                liveRuns[conversationID] = LiveRun(
                    runID: runID,
                    opener: request.submitter,
                    traits: request.startTraits,
                    chainOpener: request.submitter
                )
                rememberChain(
                    PendingInputRunChain(runId: runID, chainOpener: request.submitter, runOptions: request.runOptions),
                    conversationID: conversationID
                )
                return .start(inputID: inputID, runID: runID)
            }
            // Held or still-waiting inputs drain first; the new input queues behind them whatever it asked for.
            try checkCapacity(record: record, policy: request.policy)
            guard request.inboundScreened else { return .needsScreening }
            let released = releaseHeldAsFollowups(record: &record)
            let input = makePendingInput(request: request, delivery: .followup, targetRunID: nil)
            record.inputs.append(input)
            rememberIdempotency(request: request, record: &record, response: queuedResponse(input, record: record))
            saveRecord(record)
            for converted in released {
                await publish(InputQueueEvent(kind: .converted, conversationID: conversationID, input: converted))
            }
            let position = Self.position(of: input.inputId, in: record)
            await publish(InputQueueEvent(kind: .queued, conversationID: conversationID, input: input, position: position))
            return .queued(input, position: position, startDrain: true)
        }

        let delivery: InputDelivery
        switch requested {
        case .reject:
            throw InputAdmissionError.runInProgress(activeRunID: activeRunID)
        case .followup:
            delivery = .followup
        case .steer:
            if let live, steerIsEligible(request: request, live: live) {
                delivery = .steer
            } else {
                switch request.policy.steerFallback {
                case .followup:
                    delivery = .followup
                case .reject:
                    throw InputAdmissionError.runInProgress(activeRunID: activeRunID)
                }
            }
        }

        try checkCapacity(record: record, policy: request.policy)
        guard request.inboundScreened else { return .needsScreening }
        let input = makePendingInput(
            request: request,
            delivery: delivery,
            targetRunID: delivery == .steer ? activeRunID : nil
        )
        record.inputs.append(input)
        rememberIdempotency(request: request, record: &record, response: queuedResponse(input, record: record))
        saveRecord(record)
        let position = Self.position(of: input.inputId, in: record)
        await publish(InputQueueEvent(kind: .queued, conversationID: conversationID, input: input, position: position, runID: input.targetRunId))
        return .queued(input, position: position, startDrain: false)
    }

    /// Reserves a run for a `continue`. Throws `RunInProgress` when a run is in flight; a continue is never a steer.
    /// `runOptions` are the continued run's effective options, which a later `continue` of it inherits.
    func reserveContinue(
        conversationID: UUID,
        chainOpener: InputSubmitter,
        runOptions: PendingInputRunOptions? = nil,
        traits: InputAdmissionRunTraits,
        unregisteredActiveRunID: UUID?
    ) throws -> UUID {
        if let activeRunID = liveRuns[conversationID]?.runID ?? unregisteredActiveRunID {
            throw InputAdmissionError.runInProgress(activeRunID: activeRunID)
        }
        let runID = UUID()
        liveRuns[conversationID] = LiveRun(runID: runID, opener: chainOpener, traits: traits, chainOpener: chainOpener)
        rememberChain(
            PendingInputRunChain(runId: runID, chainOpener: chainOpener, runOptions: runOptions),
            conversationID: conversationID
        )
        return runID
    }

    func idempotentReplay(conversationID: UUID, principal: String, key: String?, bodyDigest: String?) throws -> AppendInputResponseBody? {
        guard let key else { return nil }
        var record = loadRecord(conversationID)
        purgeExpiredIdempotency(record: &record)
        guard let match = record.idempotency.first(where: { $0.key == key && $0.principal == principal }) else {
            return nil
        }
        guard match.bodyDigest == (bodyDigest ?? "") else {
            throw InputAdmissionError.idempotencyKeyReused
        }
        return match.response
    }

    /// Remembers the response for a request that started a run, so a retry with the same key replays it.
    func recordIdempotentResponse(conversationID: UUID, principal: String, key: String?, bodyDigest: String?, response: AppendInputResponseBody) {
        guard let key else { return }
        var record = loadRecord(conversationID)
        record.idempotency.removeAll { $0.key == key && $0.principal == principal }
        record.idempotency.append(
            PendingInputIdempotencyRecord(
                key: key,
                principal: principal,
                bodyDigest: bodyDigest ?? "",
                response: response,
                expiresAt: now().addingTimeInterval(Self.idempotencyRetention)
            )
        )
        saveRecord(record)
    }

    // MARK: - Steering boundaries

    /// Pending steers for `runID`, removed from the queue in acceptance order. With `closeIfEmpty`, an empty result
    /// also closes the run's steering admission in the same step, so no steer is accepted into a stopping run.
    func drainSteering(conversationID: UUID, runID: UUID, closeIfEmpty: Bool, drain: InputQueuePolicy.Drain = .all) -> [PendingInput] {
        guard var live = liveRuns[conversationID], live.runID == runID else { return [] }
        var record = loadRecord(conversationID)
        let steerIndices = record.inputs.indices.filter { Self.isDeliverableSteer(record.inputs[$0], runID: runID) }
        guard !steerIndices.isEmpty else {
            if closeIfEmpty {
                live.admissionOpen = false
                liveRuns[conversationID] = live
            }
            return []
        }
        let taken = drain == .oneAtATime ? Array(steerIndices.prefix(1)) : steerIndices
        let steers = taken.map { record.inputs[$0] }
        let takenIDs = Set(steers.map(\.inputId))
        record.inputs.removeAll { takenIDs.contains($0.inputId) }
        saveRecord(record)
        return steers
    }

    /// Puts steers whose delivery failed back at the front of the queue, in their original order.
    func restoreUndeliveredSteers(conversationID: UUID, _ steers: [PendingInput]) {
        guard !steers.isEmpty else { return }
        var record = loadRecord(conversationID)
        record.inputs.insert(contentsOf: steers, at: 0)
        saveRecord(record)
    }

    func hasPendingSteer(conversationID: UUID, runID: UUID) -> Bool {
        loadRecord(conversationID).inputs.contains { Self.isDeliverableSteer($0, runID: runID) }
    }

    /// Pins every pending steer for `runID` because skipped tool calls now wait on them. Returns the first one's id.
    func pinPendingSteers(conversationID: UUID, runID: UUID) -> UUID? {
        var record = loadRecord(conversationID)
        var first: UUID?
        for index in record.inputs.indices where Self.isDeliverableSteer(record.inputs[index], runID: runID) {
            record.inputs[index].state = .pinned
            if first == nil { first = record.inputs[index].inputId }
        }
        saveRecord(record)
        return first
    }

    /// Closes steering admission unconditionally. Pending steers take the end-of-run disposition in `runEnded`.
    func closeSteering(conversationID: UUID, runID: UUID) {
        guard var live = liveRuns[conversationID], live.runID == runID else { return }
        live.admissionOpen = false
        liveRuns[conversationID] = live
    }

    // MARK: - Cancellation and run end

    /// Applies the cancel row of the disposition table when the cancel arrives: closes admission, returns the
    /// canceller's own inputs (or keeps them as followups), and converts everyone else's steers to followups.
    func applyCancel(conversationID: UUID, runID: UUID, canceller: InputSubmitter?, pending: CancelPendingInputs) async -> [PendingInput] {
        if var live = liveRuns[conversationID], live.runID == runID {
            live.cancelling = true
            live.admissionOpen = false
            liveRuns[conversationID] = live
        }
        var record = loadRecord(conversationID)
        var returned: [PendingInput] = []
        var converted: [PendingInput] = []
        var kept: [PendingInput] = []
        for input in record.inputs {
            let ownedByCanceller = canceller.map { $0.principal == input.submitter.principal } ?? false
            if ownedByCanceller, pending == .return, input.state != .held {
                returned.append(input)
                continue
            }
            if input.delivery == .steer, input.targetRunId == runID {
                var copy = input
                copy.delivery = .followup
                copy.targetRunId = nil
                converted.append(copy)
                kept.append(copy)
            } else {
                kept.append(input)
            }
        }
        record.inputs = Self.orderingConvertedSteersFirst(kept, converted: Set(converted.map(\.inputId)))
        saveRecord(record)
        for input in returned {
            await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .runCancelled))
        }
        for input in converted {
            await publish(InputQueueEvent(kind: .converted, conversationID: conversationID, input: input))
        }
        return returned
    }

    /// Applies the end-of-run disposition and, when the outcome starts followups, reserves the next run for the queue
    /// head. The caller starts that run, or calls `abandonReservation` with the inputs if a gate refuses.
    func runEnded(conversationID: UUID, runID: UUID, disposition: RunEndDisposition, followupDrain: InputQueuePolicy.Drain = .oneAtATime) async -> FollowupRunStart? {
        if liveRuns[conversationID]?.runID == runID {
            liveRuns[conversationID] = nil
        }
        switch disposition {
        case .errored:
            await hold(conversationID: conversationID, reason: PendingInputHeldReason.runErrored)
            return nil
        case .cancelled, .completed, .bounded:
            // A cancel that went through `applyCancel` already converted its steers; this catches the rest.
            var record = loadRecord(conversationID)
            await convertUndeliveredSteers(conversationID: conversationID, runID: runID, record: &record)
        }
        return reserveNextFollowupRun(conversationID: conversationID, drain: followupDrain)
    }

    /// Reserves a run for the queue head when nothing is in flight and nothing is held.
    func reserveNextFollowupRun(conversationID: UUID, drain: InputQueuePolicy.Drain) -> FollowupRunStart? {
        guard liveRuns[conversationID] == nil else { return nil }
        var record = loadRecord(conversationID)
        guard !record.inputs.contains(where: { $0.state == .held }) else { return nil }
        guard let headIndex = record.inputs.firstIndex(where: { $0.delivery == .followup }) else { return nil }
        let head = record.inputs[headIndex]
        var batch = [head]
        if drain == .all {
            var index = headIndex + 1
            while index < record.inputs.count {
                let next = record.inputs[index]
                guard next.delivery == .followup,
                      next.submitter.principal == head.submitter.principal,
                      next.submitter.inputTrustRaw == head.submitter.inputTrustRaw,
                      next.runOptions == head.runOptions
                else { break }
                batch.append(next)
                index += 1
            }
        }
        let batchIDs = Set(batch.map(\.inputId))
        record.inputs.removeAll { batchIDs.contains($0.inputId) }
        let runID = UUID()
        let chain = PendingInputRunChain(runId: runID, chainOpener: head.submitter, runOptions: head.runOptions)
        record.rememberRunChain(chain)
        saveRecord(record)
        liveRuns[conversationID] = LiveRun(
            runID: runID,
            opener: head.submitter,
            traits: .permissive,
            chainOpener: head.submitter
        )
        chainsByRunID[runID] = chain
        return FollowupRunStart(runID: runID, inputs: batch)
    }

    // MARK: - Holding and releasing

    func hold(conversationID: UUID, reason: String) async {
        var record = loadRecord(conversationID)
        var changed: [PendingInput] = []
        for index in record.inputs.indices where record.inputs[index].state != .held {
            record.inputs[index].state = .held
            record.inputs[index].heldReason = reason
            changed.append(record.inputs[index])
        }
        guard !changed.isEmpty else { return }
        saveRecord(record)
        for input in changed {
            await publish(InputQueueEvent(kind: .held, conversationID: conversationID, input: input))
        }
    }

    func hasHeldInputs(conversationID: UUID) -> Bool {
        loadRecord(conversationID).inputs.contains { $0.state == .held }
    }

    /// Releases held inputs into a continued run: held steers that still pass `recheck` target the new run and are
    /// delivered at its first boundary; the rest become followups that queue after it.
    func releaseHeldIntoContinuedRun(conversationID: UUID, runID: UUID, recheck: @Sendable (PendingInput) -> Bool) async {
        var record = loadRecord(conversationID)
        var converted: [PendingInput] = []
        for index in record.inputs.indices where record.inputs[index].state == .held {
            record.inputs[index].state = .queued
            record.inputs[index].heldReason = nil
            if record.inputs[index].delivery == .steer {
                if recheck(record.inputs[index]) {
                    record.inputs[index].targetRunId = runID
                } else {
                    record.inputs[index].delivery = .followup
                    record.inputs[index].targetRunId = nil
                    converted.append(record.inputs[index])
                }
            }
        }
        saveRecord(record)
        for input in converted {
            await publish(InputQueueEvent(kind: .converted, conversationID: conversationID, input: input))
        }
    }

    /// Releases held inputs into the continued run that `reserveContinue` registered, checking each held steer
    /// again against steer conditions 2–6 for that run.
    func releaseHeldIntoContinuedRun(conversationID: UUID, runID: UUID, policy: InputQueuePolicy) async {
        guard let live = liveRuns[conversationID], live.runID == runID else {
            await releaseHeld(conversationID: conversationID)
            return
        }
        await releaseHeldIntoContinuedRun(conversationID: conversationID, runID: runID) { input in
            Self.steerMeetsRunConditions(
                submitter: input.submitter,
                content: input.content,
                runOptions: input.runOptions,
                policy: policy,
                live: live
            )
        }
    }

    /// Releases held inputs as followups (held steers lose their dead target run). Used when new input arrives.
    func releaseHeld(conversationID: UUID) async {
        var record = loadRecord(conversationID)
        let converted = releaseHeldAsFollowups(record: &record)
        saveRecord(record)
        for input in converted {
            await publish(InputQueueEvent(kind: .converted, conversationID: conversationID, input: input))
        }
    }

    // MARK: - Withdraw, list, conversation lifecycle

    func withdraw(conversationID: UUID, inputID: UUID, requester: InputSubmitter) async throws -> PendingInput {
        var record = loadRecord(conversationID)
        guard let index = record.inputs.firstIndex(where: { $0.inputId == inputID }) else {
            throw InputAdmissionError.inputNotFound(inputID: inputID)
        }
        let input = record.inputs[index]
        guard requester.principal == input.submitter.principal || requester.isOwner else {
            throw InputAdmissionError.withdrawForbidden(inputID: inputID)
        }
        guard input.state != .pinned else {
            throw InputAdmissionError.inputPinned(inputID: inputID)
        }
        record.inputs.remove(at: index)
        saveRecord(record)
        await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .client))
        return input
    }

    /// The pending queue in delivery order.
    func pendingInputs(conversationID: UUID) -> [PendingInput] {
        Self.deliveryOrder(loadRecord(conversationID).inputs)
    }

    func counts(conversationID: UUID) -> PendingInputCounts {
        PendingInputCounts(queue: loadRecord(conversationID).inputs)
    }

    /// Archived or deleted: every pending input is withdrawn and its content goes back to its submitter.
    func conversationClosed(conversationID: UUID) async {
        var record = loadRecord(conversationID)
        let withdrawn = record.inputs
        guard !withdrawn.isEmpty else { return }
        record.inputs = []
        saveRecord(record)
        liveRuns[conversationID] = nil
        for input in withdrawn {
            await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .conversationClosed))
        }
    }

    /// Suspended: every pending input is held. Resuming does not release them on its own.
    func conversationSuspended(conversationID: UUID) async {
        await hold(conversationID: conversationID, reason: PendingInputHeldReason.conversationSuspended)
    }

    // MARK: - Delivery events

    func noteDelivered(_ input: PendingInput, admission: InputAdmissionKind, runID: UUID) async {
        await publish(InputQueueEvent(kind: .received, conversationID: input.conversationId, input: input, admission: admission, runID: runID))
    }

    // MARK: - Private

    private func steerIsEligible(request: InputAdmissionRequest, live: LiveRun) -> Bool {
        // 1. A run is in flight and its admission is open.
        guard live.admissionOpen, !live.cancelling else { return false }
        return Self.steerMeetsRunConditions(
            submitter: request.submitter,
            content: request.content,
            runOptions: request.runOptions,
            policy: request.policy,
            live: live
        )
    }

    /// Steer conditions 2–6: everything but the run being in flight with admission open.
    private static func steerMeetsRunConditions(
        submitter: InputSubmitter,
        content: PendingInputContent,
        runOptions: PendingInputRunOptions?,
        policy: InputQueuePolicy,
        live: LiveRun
    ) -> Bool {
        // 2. The run accepts steering.
        guard live.traits.acceptsSteering else { return false }
        // 3. Same principal, unless collaboration is on.
        if !policy.collaborativeSteering, submitter.principal != live.opener.principal {
            return false
        }
        // 4. No trust escalation. Trigger-class input never steers.
        guard let steerRank = submitter.trustRank else { return false }
        let openerRank = live.opener.trustRank ?? .channelUntrusted
        guard steerRank >= openerRank else { return false }
        // 5. The run can take the content.
        if !content.attachments.isEmpty, !live.traits.acceptsImages { return false }
        // 6. Nothing run-level changes.
        if let runOptions, !runOptions.isEmpty { return false }
        return true
    }

    private func checkCapacity(record: PendingInputQueueRecord, policy: InputQueuePolicy) throws {
        if record.inputs.count >= policy.maxPending {
            throw InputAdmissionError.inputQueueFull(maxPending: policy.maxPending)
        }
    }

    private func makePendingInput(request: InputAdmissionRequest, delivery: InputDelivery, targetRunID: UUID?) -> PendingInput {
        PendingInput(
            conversationId: request.conversationID,
            delivery: delivery,
            targetRunId: targetRunID,
            content: request.content,
            submitter: request.submitter,
            runOptions: delivery == .followup ? request.runOptions : nil,
            turnProvenance: request.turnProvenance,
            idempotencyKey: request.idempotencyKey,
            acceptedAt: now()
        )
    }

    private func queuedResponse(_ input: PendingInput, record: PendingInputQueueRecord) -> AppendInputResponseBody {
        var withInput = record
        if !withInput.inputs.contains(where: { $0.inputId == input.inputId }) {
            withInput.inputs.append(input)
        }
        return AppendInputResponseBody(
            .queued(
                delivery: input.delivery,
                inputID: input.inputId,
                targetRunID: input.targetRunId,
                position: Self.position(of: input.inputId, in: withInput)
            )
        )
    }

    private func idempotentReplay(request: InputAdmissionRequest, record: inout PendingInputQueueRecord) throws -> AppendInputResponseBody? {
        guard let key = request.idempotencyKey else { return nil }
        purgeExpiredIdempotency(record: &record)
        guard let match = record.idempotency.first(where: { $0.key == key && $0.principal == request.submitter.principal }) else {
            return nil
        }
        guard match.bodyDigest == (request.bodyDigest ?? "") else {
            throw InputAdmissionError.idempotencyKeyReused
        }
        return match.response
    }

    private func rememberIdempotency(request: InputAdmissionRequest, record: inout PendingInputQueueRecord, response: AppendInputResponseBody) {
        guard let key = request.idempotencyKey else { return }
        record.idempotency.removeAll { $0.key == key && $0.principal == request.submitter.principal }
        record.idempotency.append(
            PendingInputIdempotencyRecord(
                key: key,
                principal: request.submitter.principal,
                bodyDigest: request.bodyDigest ?? "",
                response: response,
                expiresAt: now().addingTimeInterval(Self.idempotencyRetention)
            )
        )
    }

    /// Keys stay for as long as their input is pending, plus the retention window.
    private func purgeExpiredIdempotency(record: inout PendingInputQueueRecord) {
        let pendingIDs = Set(record.inputs.map(\.inputId))
        let current = now()
        record.idempotency.removeAll { $0.expiresAt < current && !pendingIDs.contains($0.response.inputId) }
    }

    private func releaseHeldAsFollowups(record: inout PendingInputQueueRecord) -> [PendingInput] {
        var converted: [PendingInput] = []
        for index in record.inputs.indices where record.inputs[index].state == .held {
            record.inputs[index].state = .queued
            record.inputs[index].heldReason = nil
            if record.inputs[index].delivery == .steer {
                record.inputs[index].delivery = .followup
                record.inputs[index].targetRunId = nil
                converted.append(record.inputs[index])
            }
        }
        return converted
    }

    private func convertUndeliveredSteers(conversationID: UUID, runID: UUID, record: inout PendingInputQueueRecord) async {
        var converted: [PendingInput] = []
        for index in record.inputs.indices where record.inputs[index].delivery == .steer && record.inputs[index].targetRunId == runID {
            record.inputs[index].delivery = .followup
            record.inputs[index].targetRunId = nil
            converted.append(record.inputs[index])
        }
        guard !converted.isEmpty else { return }
        record.inputs = Self.orderingConvertedSteersFirst(record.inputs, converted: Set(converted.map(\.inputId)))
        saveRecord(record)
        for input in converted {
            await publish(InputQueueEvent(kind: .converted, conversationID: conversationID, input: input))
        }
    }

    /// Undelivered steers were accepted for the run that just ended, so they go ahead of existing followups.
    private static func orderingConvertedSteersFirst(_ inputs: [PendingInput], converted: Set<UUID>) -> [PendingInput] {
        let held = inputs.filter { $0.state == .held }
        let steers = inputs.filter { $0.state != .held && $0.delivery == .steer }
        let convertedSteers = inputs.filter { $0.state != .held && converted.contains($0.inputId) }
        let followups = inputs.filter { $0.state != .held && $0.delivery == .followup && !converted.contains($0.inputId) }
        return held + steers + convertedSteers + followups
    }

    private static func isDeliverableSteer(_ input: PendingInput, runID: UUID) -> Bool {
        input.delivery == .steer && input.targetRunId == runID && (input.state == .queued || input.state == .pinned)
    }

    /// Held inputs drain first, then steers (delivered at the next boundary), then followups, each in stored order.
    static func deliveryOrder(_ inputs: [PendingInput]) -> [PendingInput] {
        let held = inputs.filter { $0.state == .held }
        let steers = inputs.filter { $0.state != .held && $0.delivery == .steer }
        let followups = inputs.filter { $0.state != .held && $0.delivery == .followup }
        return held + steers + followups
    }

    static func position(of inputID: UUID, in record: PendingInputQueueRecord) -> Int {
        deliveryOrder(record.inputs).firstIndex { $0.inputId == inputID } ?? record.inputs.count
    }

    private func loadRecord(_ conversationID: UUID) -> PendingInputQueueRecord {
        if let cached = records[conversationID] { return cached }
        let loaded: PendingInputQueueRecord?
        do {
            loaded = try store.load(conversationID: conversationID)
        } catch {
            logger?.error("[InputAdmission] pending queue load failed conversationID=\(conversationID.uuidString): \(error)")
            loaded = nil
        }
        let record = loaded ?? PendingInputQueueRecord(conversationId: conversationID)
        records[conversationID] = record
        return record
    }

    private func saveRecord(_ record: PendingInputQueueRecord) {
        records[record.conversationId] = record
        do {
            try store.save(record)
        } catch {
            logger?.error("[InputAdmission] pending queue save failed conversationID=\(record.conversationId.uuidString): \(error)")
        }
    }
}
