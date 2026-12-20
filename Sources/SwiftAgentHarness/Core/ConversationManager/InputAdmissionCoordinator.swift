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
    /// Inbound guardrails already passed this content. Only screened input may queue; a start is screened by the runtime.
    var inboundScreened: Bool = false
    /// The operator resume scope in force at acceptance.
    var resumeScope: String?
}

/// What admission resolves once, when a run opens.
struct InputAdmissionRunTraits: Sendable, Equatable {
    var acceptsSteering: Bool
    var acceptsImages: Bool

    static let permissive = InputAdmissionRunTraits(acceptsSteering: true, acceptsImages: true)
}

enum InputAdmissionDecision: Sendable, Equatable {
    /// No run in flight: the caller starts one with this reserved run id, opening with an entry of `messageID`.
    case start(inputID: UUID, runID: UUID, messageID: UUID)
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

/// A request id remembered with the effect it produced.
struct RequestIdempotencyBinding: Sendable, Equatable {
    var key: String
    var principal: String
    var bodyDigest: String
}

/// Owns mid-run input admission for every conversation: the steer/followup/reject decision, the durable pending
/// queue, steering admission per live run, and what happens to undelivered input when a run ends.
///
/// Actor isolation is the conversation lock the admission contract relies on: admission, `drainSteering`, and the
/// end-of-run disposition never interleave for one conversation.
actor InputAdmissionCoordinator {
    struct LiveRun: Sendable, Equatable {
        var runID: UUID
        /// The submitter the run acts for: a continued run's chain opener, never who sent the `continue`.
        var opener: InputSubmitter
        var traits: InputAdmissionRunTraits
        var admissionOpen = true
        var cancelling = false
        /// The request id and response of the start this run was reserved for, until its in-flight record commits.
        /// A concurrent retry of the same request replays it instead of queueing a duplicate.
        var reservedRequest: (binding: RequestIdempotencyBinding, response: AppendInputResponseBody)?

        static func == (lhs: LiveRun, rhs: LiveRun) -> Bool {
            lhs.runID == rhs.runID && lhs.opener == rhs.opener && lhs.traits == rhs.traits
                && lhs.admissionOpen == rhs.admissionOpen && lhs.cancelling == rhs.cancelling
        }
    }

    static let idempotencyRetention: TimeInterval = 24 * 60 * 60

    private var store: any PendingInputQueueStoring
    private let now: @Sendable () -> Date
    private let logger: Logger?
    private let publisher: Mutex<@Sendable (InputQueueEvent) async -> Void>
    private var records: [UUID: PendingInputQueueRecord] = [:]
    private var liveRuns: [UUID: LiveRun] = [:]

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
        traits: InputAdmissionRunTraits
    ) {
        if var live = liveRuns[conversationID], live.runID == runID {
            live.traits = traits
            liveRuns[conversationID] = live
            return
        }
        liveRuns[conversationID] = LiveRun(runID: runID, opener: opener, traits: traits)
    }

    /// Drops a reservation whose run never started. Inputs the caller had already taken off the queue go back in
    /// front, held under `holdReason`, so an accepted input is never lost to a refusing gate.
    func abandonReservation(conversationID: UUID, runID: UUID, returning inputs: [PendingInput] = [], holdReason: String? = nil) async {
        if liveRuns[conversationID]?.runID == runID {
            liveRuns[conversationID] = nil
        }
        var record = loadRecord(conversationID)
        var changed = false
        if record.inFlight?.runId == runID {
            record.inFlight = nil
            changed = true
        }
        // Entries the reservation marked stay where they were; anything the caller holds that left the queue goes
        // back in front.
        for index in record.inputs.indices where record.inputs[index].deliveringToRunId == runID {
            record.inputs[index].deliveringToRunId = nil
            changed = true
        }
        let present = Set(record.inputs.map(\.inputId))
        guard !inputs.isEmpty else {
            if changed { saveRecord(record) }
            return
        }
        let restored = inputs.filter { !present.contains($0.inputId) }.map { input -> PendingInput in
            var copy = input
            copy.deliveringToRunId = nil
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

    /// The requester and options of the run that ended last, when that run is `runID`. `nil` means nobody's authority
    /// is on record for it.
    func lastRun(conversationID: UUID, runID: UUID) -> LastRunRecord? {
        guard let last = loadRecord(conversationID).lastRun, last.runId == runID else { return nil }
        return last
    }

    /// Clears the in-flight record of a run closed outside ``runEnded(conversationID:runID:disposition:followupDrain:)``,
    /// keeping its requester for a later `continue`.
    func retireInFlight(conversationID: UUID, runID: UUID) {
        var record = loadRecord(conversationID)
        guard record.inFlight?.runId == runID else { return }
        record.retireInFlight(runID: runID)
        saveRecord(record)
    }

    // MARK: - Admission

    func admit(_ request: InputAdmissionRequest) async throws -> InputAdmissionDecision {
        let conversationID = request.conversationID
        var record = loadRecord(conversationID)
        if let replay = try idempotentReplay(request: request, record: &record) {
            return .replay(replay)
        }
        if let replay = try reservedReplay(
            conversationID: conversationID,
            principal: request.submitter.principal,
            key: request.idempotencyKey,
            bodyDigest: request.bodyDigest
        ) {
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
                let messageID = UUID()
                var live = LiveRun(
                    runID: runID,
                    opener: request.submitter,
                    traits: request.startTraits
                )
                if let key = request.idempotencyKey {
                    live.reservedRequest = (
                        RequestIdempotencyBinding(key: key, principal: request.submitter.principal, bodyDigest: request.bodyDigest ?? ""),
                        AppendInputResponseBody(.started(inputID: inputID, runID: runID, messageID: messageID))
                    )
                }
                liveRuns[conversationID] = live
                return .start(inputID: inputID, runID: runID, messageID: messageID)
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
    func reserveContinue(
        conversationID: UUID,
        chainOpener: InputSubmitter,
        traits: InputAdmissionRunTraits,
        unregisteredActiveRunID: UUID?,
        reservedRequest: (binding: RequestIdempotencyBinding, response: AppendInputResponseBody)? = nil,
        runID: UUID = UUID()
    ) throws -> UUID {
        if let activeRunID = liveRuns[conversationID]?.runID ?? unregisteredActiveRunID {
            throw InputAdmissionError.runInProgress(activeRunID: activeRunID)
        }
        var live = LiveRun(runID: runID, opener: chainOpener, traits: traits)
        live.reservedRequest = reservedRequest
        liveRuns[conversationID] = live
        return runID
    }

    func idempotentReplay(conversationID: UUID, principal: String, key: String?, bodyDigest: String?) throws -> AppendInputResponseBody? {
        guard let key else { return nil }
        var record = loadRecord(conversationID)
        purgeExpiredIdempotency(record: &record)
        guard let match = record.idempotency.first(where: { $0.key == key && $0.principal == principal }) else {
            return try reservedReplay(conversationID: conversationID, principal: principal, key: key, bodyDigest: bodyDigest)
        }
        guard match.bodyDigest == (bodyDigest ?? "") else {
            throw InputAdmissionError.idempotencyKeyReused
        }
        return match.response
    }

    /// The response a concurrent retry gets while the run its first attempt reserved is still opening.
    private func reservedReplay(conversationID: UUID, principal: String, key: String?, bodyDigest: String?) throws -> AppendInputResponseBody? {
        guard let key, let reserved = liveRuns[conversationID]?.reservedRequest,
              reserved.binding.key == key, reserved.binding.principal == principal
        else { return nil }
        guard reserved.binding.bodyDigest == (bodyDigest ?? "") else {
            throw InputAdmissionError.idempotencyKeyReused
        }
        return reserved.response
    }

    // MARK: - Durable run opening

    /// Records the run as in flight, with the request id that opened it, in one catalog write. Called right before
    /// the run's opening entry is appended to `rawEvents`.
    /// Reopening a run that is already in flight (a wake) keeps a pause asked for, and the pause and resume request
    /// ids taken, while it was being woken.
    func recordRunOpening(conversationID: UUID, inFlight: InFlightRunRecord, request: RequestIdempotencyBinding?, response: AppendInputResponseBody?) {
        var record = loadRecord(conversationID)
        var opening = inFlight
        if let stored = record.inFlight, stored.runId == inFlight.runId {
            opening.pauseRequested = stored.pauseRequested
            opening.controlRequests = stored.controlRequests
        }
        record.inFlight = opening
        if let request, let response {
            record.idempotency.removeAll { $0.key == request.key && $0.principal == request.principal }
            record.idempotency.append(
                PendingInputIdempotencyRecord(
                    key: request.key,
                    principal: request.principal,
                    bodyDigest: request.bodyDigest,
                    response: response,
                    expiresAt: now().addingTimeInterval(Self.idempotencyRetention)
                )
            )
        }
        saveRecord(record)
        if var live = liveRuns[conversationID], live.runID == inFlight.runId {
            live.reservedRequest = nil
            liveRuns[conversationID] = live
        }
    }

    /// Undoes ``recordRunOpening(conversationID:inFlight:request:response:)`` for a run whose opening entry was never
    /// written: the in-flight record and the request id it stored go, so a retry starts afresh.
    func clearRunOpening(conversationID: UUID, runID: UUID) {
        var record = loadRecord(conversationID)
        let hadRecord = record.inFlight?.runId == runID
        if hadRecord { record.inFlight = nil }
        let before = record.idempotency.count
        record.idempotency.removeAll { $0.response.runId == runID && $0.response.disposition == "started" }
        guard hadRecord || record.idempotency.count != before else { return }
        saveRecord(record)
    }

    /// Settles what an interrupted process left half done, against `rawEvents`: a queue entry whose `InputMessage`
    /// was written is delivered, one that was not stays queued, and an in-flight record whose run never wrote an
    /// entry is cleared. Returns the in-flight record that remains.
    func reconcileWithTranscript(conversationID: UUID, scan: TranscriptRecoveryScan) -> InFlightRunRecord? {
        var record = loadRecord(conversationID)
        let original = record
        record.inputs.removeAll { scan.isDelivered($0.inputId) }
        for index in record.inputs.indices where record.inputs[index].deliveringToRunId != nil {
            record.inputs[index].deliveringToRunId = nil
        }
        if let inFlight = record.inFlight {
            let opened = inFlight.inputId.map(scan.isDelivered) ?? scan.hasOpened(inFlight.runId)
            if !opened {
                record.inFlight = nil
            }
        }
        record.parks.removeAll { $0.runId != record.inFlight?.runId }
        record.signals.removeAll { $0.runId != record.inFlight?.runId }
        if record != original {
            saveRecord(record)
        }
        return record.inFlight
    }

    /// Graceful shutdown: notes on this process's in-flight record that the run was stopped on purpose, and closes
    /// admission into it.
    func markShutdown(conversationID: UUID, epoch: String, at date: Date) {
        if var live = liveRuns[conversationID] {
            live.admissionOpen = false
            liveRuns[conversationID] = live
        }
        var record = loadRecord(conversationID)
        guard var inFlight = record.inFlight, inFlight.processEpoch == epoch else { return }
        inFlight.shutdown = InFlightRunRecord.Shutdown(at: date)
        record.inFlight = inFlight
        saveRecord(record)
    }

    func inFlightRecord(conversationID: UUID) -> InFlightRunRecord? {
        loadRecord(conversationID).inFlight
    }

    /// The in-flight record of the run `runID`, in whichever conversation it runs.
    func inFlightRecord(runID: UUID) -> InFlightRunRecord? {
        records.values.lazy.compactMap(\.inFlight).first { $0.runId == runID }
    }

    /// Changes the in-flight record of `runID`. No-op when another run (or none) is recorded.
    func updateInFlight(conversationID: UUID, runID: UUID, _ mutate: (inout InFlightRunRecord) -> Void) {
        var record = loadRecord(conversationID)
        guard var inFlight = record.inFlight, inFlight.runId == runID else { return }
        mutate(&inFlight)
        record.inFlight = inFlight
        saveRecord(record)
    }

    /// Replaces the in-flight record of an interrupted run with its continuation's. A pause asked for and not yet
    /// reached carries over.
    func replaceInFlight(conversationID: UUID, with continuation: InFlightRunRecord) {
        var record = loadRecord(conversationID)
        var continuation = continuation
        if let stored = record.inFlight, [continuation.runId, continuation.continuesRunId].contains(stored.runId) {
            continuation.pauseRequested = stored.pauseRequested
        }
        guard record.inFlight != continuation else { return }
        record.inFlight = continuation
        saveRecord(record)
    }

    /// Whether the conversation's record can be read. One already loaded can.
    func canReadRecord(conversationID: UUID) -> Bool {
        _ = loadRecord(conversationID)
        return records[conversationID] != nil
    }

    /// Removes queue entries whose `InputMessage` is now in `rawEvents`.
    func confirmDelivered(conversationID: UUID, inputIDs: [UUID]) {
        guard !inputIDs.isEmpty else { return }
        var record = loadRecord(conversationID)
        let ids = Set(inputIDs)
        let before = record.inputs.count
        record.inputs.removeAll { ids.contains($0.inputId) }
        guard record.inputs.count != before else { return }
        saveRecord(record)
    }

    /// Queue entries marked as being delivered into `runID`.
    func inputsDelivering(conversationID: UUID, runID: UUID) -> [PendingInput] {
        loadRecord(conversationID).inputs.filter { $0.deliveringToRunId == runID }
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
        for index in taken {
            record.inputs[index].deliveringToRunId = runID
        }
        let steers = taken.map { record.inputs[$0] }
        saveRecord(record)
        return steers
    }

    /// Steers whose delivery failed go back to waiting, in their original place.
    func restoreUndeliveredSteers(conversationID: UUID, _ steers: [PendingInput]) {
        guard !steers.isEmpty else { return }
        var record = loadRecord(conversationID)
        let ids = Set(steers.map(\.inputId))
        let present = Set(record.inputs.map(\.inputId))
        for index in record.inputs.indices where ids.contains(record.inputs[index].inputId) {
            record.inputs[index].deliveringToRunId = nil
        }
        let missing = steers.filter { !present.contains($0.inputId) }.map { steer -> PendingInput in
            var copy = steer
            copy.deliveringToRunId = nil
            return copy
        }
        record.inputs.insert(contentsOf: missing, at: 0)
        saveRecord(record)
    }

    /// The steers waiting for `runID`'s next boundary.
    func pendingSteers(conversationID: UUID, runID: UUID) -> [PendingInput] {
        loadRecord(conversationID).inputs.filter { Self.isDeliverableSteer($0, runID: runID) }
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

    /// Whether a cancel was accepted for `runID`, in this process or one before it.
    func isCancelling(conversationID: UUID, runID: UUID) -> Bool {
        if let live = liveRuns[conversationID], live.runID == runID, live.cancelling { return true }
        let inFlight = loadRecord(conversationID).inFlight
        return inFlight?.runId == runID && inFlight?.cancelling != nil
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
        if record.inFlight?.runId == runID, record.inFlight?.cancelling == nil {
            record.inFlight?.cancelling = InFlightRunRecord.Cancelling(at: Date(), by: canceller?.principal)
        }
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
        var ended = loadRecord(conversationID)
        if ended.inFlight?.runId == runID || ended.parks.contains(where: { $0.runId == runID })
            || ended.signals.contains(where: { $0.runId == runID }) {
            ended.retireInFlight(runID: runID)
            ended.parks.removeAll { $0.runId == runID }
            ended.signals.removeAll { $0.runId == runID }
            saveRecord(ended)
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
        guard let headIndex = record.inputs.firstIndex(where: { $0.delivery == .followup && $0.deliveringToRunId == nil }) else { return nil }
        let head = record.inputs[headIndex]
        var batch = [head]
        if drain == .all {
            var index = headIndex + 1
            while index < record.inputs.count {
                let next = record.inputs[index]
                guard next.delivery == .followup,
                      next.deliveringToRunId == nil,
                      next.submitter.principal == head.submitter.principal,
                      next.submitter.inputTrustRaw == head.submitter.inputTrustRaw,
                      next.submitter.authSource == head.submitter.authSource,
                      next.runOptions == head.runOptions
                else { break }
                batch.append(next)
                index += 1
            }
        }
        let runID = UUID()
        let batchIDs = Set(batch.map(\.inputId))
        for index in record.inputs.indices where batchIDs.contains(record.inputs[index].inputId) {
            record.inputs[index].deliveringToRunId = runID
        }
        batch = batch.map { input in
            var copy = input
            copy.deliveringToRunId = runID
            return copy
        }
        saveRecord(record)
        liveRuns[conversationID] = LiveRun(
            runID: runID,
            opener: head.submitter,
            traits: .permissive
        )
        return FollowupRunStart(runID: runID, inputs: batch)
    }

    // MARK: - Holding and releasing

    func hold(conversationID: UUID, reason: String) async {
        var record = loadRecord(conversationID)
        var changed: [PendingInput] = []
        for index in record.inputs.indices where record.inputs[index].state != .held && record.inputs[index].deliveringToRunId == nil {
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

    // MARK: - Restart recovery

    /// Withdraws inputs stored under a resume scope other than `scope`: the operator stopped that work on purpose.
    func withdrawOutOfScope(conversationID: UUID, scope: String?) async {
        guard let scope else { return }
        var record = loadRecord(conversationID)
        let withdrawn = record.inputs.filter { $0.resumeScope != scope && $0.deliveringToRunId == nil }
        guard !withdrawn.isEmpty else { return }
        let ids = Set(withdrawn.map(\.inputId))
        record.inputs.removeAll { ids.contains($0.inputId) }
        saveRecord(record)
        for input in withdrawn {
            await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .restartScopeChanged))
        }
    }

    /// Restart recovery reserved a continuation of `interruptedRunID`: new input queues behind it, and steers meant
    /// for the interrupted run are checked again for the continuation. One that no longer qualifies becomes a
    /// followup.
    func reserveRestartContinuation(
        conversationID: UUID,
        interruptedRunID: UUID,
        runID: UUID,
        chainOpener: InputSubmitter,
        traits: InputAdmissionRunTraits,
        policy: InputQueuePolicy,
        recheck: @Sendable (PendingInput) -> Bool
    ) async {
        let live = LiveRun(runID: runID, opener: chainOpener, traits: traits)
        liveRuns[conversationID] = live
        var record = loadRecord(conversationID)
        var converted: [PendingInput] = []
        for index in record.inputs.indices
        where record.inputs[index].delivery == .steer && record.inputs[index].targetRunId == interruptedRunID {
            let input = record.inputs[index]
            let qualifies = Self.steerMeetsRunConditions(
                submitter: input.submitter,
                content: input.content,
                runOptions: input.runOptions,
                policy: policy,
                live: live
            ) && recheck(input)
            if qualifies {
                record.inputs[index].targetRunId = runID
            } else {
                record.inputs[index].delivery = .followup
                record.inputs[index].targetRunId = nil
                converted.append(record.inputs[index])
            }
        }
        saveRecord(record)
        for input in converted {
            await publish(InputQueueEvent(kind: .converted, conversationID: conversationID, input: input))
        }
    }

    // MARK: - Parks

    func parks(conversationID: UUID) -> [ParkRecord] {
        loadRecord(conversationID).parks
    }

    /// Stores a park for the run in flight. Ignored when `park.runId` is no longer that run.
    func addPark(conversationID: UUID, park: ParkRecord) {
        addParks(conversationID: conversationID, parks: [park])
    }

    /// Stores parks that begin together, in one write.
    func addParks(conversationID: UUID, parks: [ParkRecord]) {
        var record = loadRecord(conversationID)
        for park in parks where record.inFlight?.runId == park.runId {
            record.parks.removeAll { $0.runId == park.runId && $0.waitID != nil && $0.waitID == park.waitID }
            record.parks.append(park)
        }
        saveRecord(record)
    }

    enum PauseRequestOutcome: Sendable, Equatable {
        /// A pause is requested or in place, this one or an earlier one; `until` is the one in force.
        case accepted(until: Date?)
        case parked
        case invalidUntil
        case notInFlight
        /// The request id was taken by a resume.
        case requestIdReused
    }

    /// Records a pause for the run in flight, unless it is parked. A retry under the request id of an accepted pause
    /// is accepted again and changes nothing, whatever the time now. A new `until` must be after `request.at` and no
    /// later than `latestUntil`.
    func requestPause(
        conversationID: UUID,
        runID: UUID,
        request: PauseRequest,
        latestUntil: Date,
        requestId: String? = nil
    ) -> PauseRequestOutcome {
        var record = loadRecord(conversationID)
        guard var inFlight = record.inFlight, inFlight.runId == runID else { return .notInFlight }
        let parks = record.parks.filter { $0.runId == runID }
        let pausePark = parks.first { $0.kind == .pause }
        if let requestId, let prior = inFlight.controlRequest(requestId, principal: request.by) {
            guard prior.action == .pause else { return .requestIdReused }
            return .accepted(until: pausePark?.wake.until ?? inFlight.pauseRequested?.until)
        }
        if let until = request.until, until <= request.at || until > latestUntil { return .invalidUntil }
        let outcome: PauseRequestOutcome
        if let pausePark {
            outcome = .accepted(until: pausePark.wake.until)
        } else if !parks.isEmpty {
            return .parked
        } else {
            let pause = inFlight.pauseRequested ?? request
            inFlight.pauseRequested = pause
            outcome = .accepted(until: pause.until)
        }
        if let requestId {
            inFlight.controlRequests = (inFlight.controlRequests ?? []) + [RunControlRequestRecord(action: .pause, requestId: requestId, principal: request.by)]
        }
        record.inFlight = inFlight
        saveRecord(record)
        return outcome
    }

    enum ResumeOutcome: Sendable, Equatable {
        /// `resume` was committed to this pause park; the caller wakes it.
        case woke(ParkRecord)
        /// The run hadn't reached its boundary; the pause request is gone.
        case cleared
        /// The pause already has its `resume`, and its wake is under way.
        case alreadyResumed
        /// A retry under the request id of an accepted resume.
        case replayed
        case notPaused
        case notInFlight
        /// The request id was taken by a pause.
        case requestIdReused
    }

    /// Resumes the run in one step: commits `resume` to its pause park or clears a pause it hasn't reached.
    /// Either the boundary stores the park first and this commits to it, or this clears the request
    /// first and the boundary finds none; a resume is never lost between the two.
    func resumePause(
        conversationID: UUID,
        runID: UUID,
        requestId: String?,
        principal: String?,
        sentBy: ParkWaker? = nil
    ) -> ResumeOutcome {
        var record = loadRecord(conversationID)
        guard var inFlight = record.inFlight, inFlight.runId == runID else { return .notInFlight }
        if let requestId, let prior = inFlight.controlRequest(requestId, principal: principal) {
            return prior.action == .resume ? .replayed : .requestIdReused
        }
        let key = ParkRecord.resumeSignalKey
        let outcome: ResumeOutcome
        if let park = record.parks.first(where: { $0.runId == runID && $0.kind == .pause }) {
            if let stored = record.signals.first(where: { $0.runId == runID && $0.key == key }) {
                return stored.valueJSON == nil ? .notPaused : .alreadyResumed
            }
            record.signals.append(StoredSignal(runId: runID, key: key, valueJSON: "{}", at: now(), requestId: requestId, sentBy: sentBy))
            outcome = .woke(park)
        } else if inFlight.pauseRequested != nil {
            inFlight.pauseRequested = nil
            outcome = .cleared
        } else {
            return .notPaused
        }
        if let requestId {
            inFlight.controlRequests = (inFlight.controlRequests ?? []) + [RunControlRequestRecord(action: .resume, requestId: requestId, principal: principal)]
        }
        record.inFlight = inFlight
        saveRecord(record)
        return outcome
    }

    /// Takes the pause park stored at `parkedAt`, so an expiry acts only on the pause it was armed for. `false` when
    /// that pause already woke.
    func claimPausePark(conversationID: UUID, runID: UUID, parkedAt: Date) -> Bool {
        guard loadRecord(conversationID).parks.contains(where: { $0.runId == runID && $0.kind == .pause && $0.isParked(at: parkedAt) })
        else { return false }
        return !removeParks(conversationID: conversationID, runID: runID, kind: .pause).isEmpty
    }

    /// Clears a pause the run hasn't reached yet. `false` when none was pending.
    func clearPauseRequest(conversationID: UUID, runID: UUID) -> Bool {
        var record = loadRecord(conversationID)
        guard record.inFlight?.runId == runID, record.inFlight?.pauseRequested != nil else { return false }
        record.inFlight?.pauseRequested = nil
        saveRecord(record)
        return true
    }

    /// Takes the pause request and stores the pause park in one step, so a resume finds one or the other. `false`
    /// when the request was cleared first. The `resume` key opens afresh for this pause.
    func beginPause(conversationID: UUID, park: ParkRecord) -> Bool {
        var record = loadRecord(conversationID)
        guard record.inFlight?.runId == park.runId, record.inFlight?.pauseRequested != nil else { return false }
        record.inFlight?.pauseRequested = nil
        record.signals.removeAll { $0.runId == park.runId && park.wake.signals.contains($0.key) }
        record.parks.append(park)
        saveRecord(record)
        return true
    }

    /// Moves the deadline of a stored park, when re-arming it under the policy in force.
    func setDeadline(_ deadline: Date, of park: ParkRecord, conversationID: UUID) {
        var record = loadRecord(conversationID)
        guard let index = record.parks.firstIndex(where: {
            $0.runId == park.runId && $0.kind == park.kind && $0.waitID == park.waitID && $0.isParked(at: park.parkedAt)
        }), record.parks[index].deadline != deadline else { return }
        record.parks[index].deadline = deadline
        saveRecord(record)
    }

    /// Puts back a park a wake claimed but couldn't use: its keys that closed when it was claimed take signals again.
    func restorePark(conversationID: UUID, park: ParkRecord) {
        var record = loadRecord(conversationID)
        guard record.inFlight?.runId == park.runId else { return }
        record.signals.removeAll { $0.runId == park.runId && $0.valueJSON == nil && park.wake.signals.contains($0.key) }
        record.parks.removeAll { $0.runId == park.runId && $0.kind == park.kind && $0.waitID == park.waitID }
        record.parks.append(park)
        saveRecord(record)
    }

    /// Removes and returns the parks of `runID` that cover any of `toolCallIDs` (all of the run's when `nil`), and of
    /// `kind` when given. A park is consumed once: a second call for the same wake finds nothing.
    @discardableResult
    func removeParks(conversationID: UUID, runID: UUID, toolCallIDs: [String]? = nil, kind: ParkKind? = nil) -> [ParkRecord] {
        var record = loadRecord(conversationID)
        let matches: (ParkRecord) -> Bool = { park in
            park.runId == runID
                && (toolCallIDs.map { $0.contains(where: park.covers) } ?? true)
                && (kind.map { park.kind == $0 } ?? true)
        }
        let removed = record.parks.filter(matches)
        guard !removed.isEmpty else { return [] }
        record.parks.removeAll(where: matches)
        // A key whose wait is over takes no more signals: one that never got a value is closed.
        for key in removed.flatMap(\.wake.signals)
            where !record.signals.contains(where: { $0.runId == runID && $0.key == key && $0.isSettled }) {
            record.signals.append(StoredSignal(runId: runID, key: key, valueJSON: nil, at: now()))
        }
        saveRecord(record)
        return removed
    }

    /// The value committed for `key`, if any.
    func storedSignal(conversationID: UUID, runID: UUID, key: String) -> StoredSignal? {
        loadRecord(conversationID).signals.first { $0.runId == runID && $0.key == key && $0.isSettled }
    }

    /// The most values one sender can have waiting for keys no call of the run has waited on yet.
    static let maxEarlySignalsPerSender = 16

    enum EarlySignalOutcome: Sendable, Equatable {
        case answered(SignalDeliveryResult)
        /// A call waits on the key by now, or its wait is over: deliver as usual.
        case notEarly
    }

    /// Keeps a value that came before any call waits on its key. Durable before this returns.
    func keepEarlySignal(
        conversationID: UUID,
        runID: UUID,
        key: String,
        valueJSON: String,
        requestId: String?,
        sender: SignalSender
    ) -> EarlySignalOutcome {
        var record = loadRecord(conversationID)
        guard record.inFlight?.runId == runID,
              !record.parks.contains(where: { $0.runId == runID && $0.wake.signals.contains(key) }),
              !record.signals.contains(where: { $0.runId == runID && $0.key == key && $0.isSettled })
        else { return .notEarly }
        let own = record.signals.filter { $0.runId == runID && $0.earlySender?.isSame(as: sender) == true }
        if let kept = own.first(where: { $0.key == key }) {
            return .answered(requestId != nil && kept.requestId == requestId ? .delivered : .duplicate)
        }
        guard own.count < Self.maxEarlySignalsPerSender else { return .answered(.notFound) }
        record.signals.append(StoredSignal(
            runId: runID, key: key, valueJSON: valueJSON, at: now(), requestId: requestId, sentBy: sender.person, earlySender: sender
        ))
        saveRecord(record)
        return .answered(.delivered)
    }

    /// The values that came for `key` before a call waited on it, in order of arrival.
    func earlySignals(conversationID: UUID, runID: UUID, key: String) -> [StoredSignal] {
        loadRecord(conversationID).signals.filter { $0.runId == runID && $0.key == key && !$0.isSettled }
    }

    /// Commits the early value `admitted` to the park that now waits on `key`, and drops the rest. Without one, the
    /// key stays open. `false` when nothing was committed.
    @discardableResult
    func settleEarlySignals(conversationID: UUID, park: ParkRecord, key: String, admitted: StoredSignal?) -> Bool {
        var record = loadRecord(conversationID)
        record.signals.removeAll { $0.runId == park.runId && $0.key == key && !$0.isSettled }
        defer { saveRecord(record) }
        guard var signal = admitted,
              !record.signals.contains(where: { $0.runId == park.runId && $0.key == key }),
              record.parks.contains(where: { $0.runId == park.runId && $0.waitID == park.waitID && $0.wake.signals.contains(key) })
        else { return false }
        signal.earlySender = nil
        // A wait takes only values committed since it began.
        signal.at = max(now(), park.parkedAt)
        record.signals.append(signal)
        return true
    }

    /// Commits a signal value for a parked call. The value is durable before this returns. A key that already holds a
    /// value, or closed, keeps what it has.
    /// A retry under the request id that delivered the value is answered `delivered` again.
    func deliverSignal(
        conversationID: UUID,
        runID: UUID,
        key: String,
        valueJSON: String,
        requestId: String? = nil,
        sentBy: ParkWaker? = nil
    ) -> (result: SignalDeliveryResult, park: ParkRecord?) {
        var record = loadRecord(conversationID)
        if let stored = record.signals.first(where: { $0.runId == runID && $0.key == key && $0.isSettled }) {
            if stored.valueJSON == nil { return (.closed, nil) }
            if let requestId, stored.requestId == requestId { return (.delivered, nil) }
            return (.duplicate, nil)
        }
        guard record.inFlight?.runId == runID,
              let park = record.parks.first(where: { $0.runId == runID && $0.wake.signals.contains(key) })
        else { return (.notFound, nil) }
        record.signals.append(StoredSignal(
            runId: runID, key: key, valueJSON: valueJSON, at: now(), requestId: requestId, sentBy: sentBy
        ))
        saveRecord(record)
        return (.delivered, park)
    }

    /// Registers a parked run left by an earlier process as the conversation's run in flight: followups queue
    /// behind it, and steers wait for its wake.
    func holdParkedRun(conversationID: UUID, runID: UUID, chainOpener: InputSubmitter, traits: InputAdmissionRunTraits) {
        liveRuns[conversationID] = LiveRun(runID: runID, opener: chainOpener, traits: traits)
    }

    /// Restart recovery deferred `runID` while its requester's authority could not be checked: the run counts as in
    /// flight, so steers wait for it and followups queue.
    func holdForDeferredRecovery(conversationID: UUID, runID: UUID, chainOpener: InputSubmitter, traits: InputAdmissionRunTraits) {
        liveRuns[conversationID] = LiveRun(runID: runID, opener: chainOpener, traits: traits)
    }

    /// The queue disposition for an interrupted run that restart recovery did not continue. Returns the next
    /// followup to start, when the disposition lets the queue move.
    func applyRestartDisposition(
        conversationID: UUID,
        interruptedRunID: UUID,
        action: RunRecoveryAction,
        refusedPrincipal: String?,
        followupDrain: InputQueuePolicy.Drain
    ) async -> FollowupRunStart? {
        if liveRuns[conversationID]?.runID == interruptedRunID {
            liveRuns[conversationID] = nil
        }
        var record = loadRecord(conversationID)
        if record.inFlight?.runId == interruptedRunID || record.parks.contains(where: { $0.runId == interruptedRunID })
            || record.signals.contains(where: { $0.runId == interruptedRunID }) {
            record.retireInFlight(runID: interruptedRunID)
            record.parks.removeAll { $0.runId == interruptedRunID }
            record.signals.removeAll { $0.runId == interruptedRunID }
            saveRecord(record)
        }
        switch action {
        case .continued:
            return nil
        case .manual:
            await hold(conversationID: conversationID, reason: PendingInputHeldReason.restartManual)
            return nil
        case .restartLimit:
            await hold(conversationID: conversationID, reason: PendingInputHeldReason.restartLimit)
            return nil
        case .scopeChanged:
            let withdrawn = record.inputs.filter { $0.deliveringToRunId == nil }
            record.inputs.removeAll { $0.deliveringToRunId == nil }
            saveRecord(record)
            for input in withdrawn {
                await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .restartScopeChanged))
            }
            return nil
        case .refused:
            if let refusedPrincipal {
                let withdrawn = record.inputs.filter { $0.submitter.principal == refusedPrincipal && $0.deliveringToRunId == nil }
                let ids = Set(withdrawn.map(\.inputId))
                record.inputs.removeAll { ids.contains($0.inputId) }
                saveRecord(record)
                for input in withdrawn {
                    await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .requesterRefused))
                }
            }
        case .triggerPolicy:
            break
        }
        await convertUndeliveredSteers(conversationID: conversationID, runID: interruptedRunID, record: &record)
        return reserveNextFollowupRun(conversationID: conversationID, drain: followupDrain)
    }

    // MARK: - Withdraw, list, conversation lifecycle

    /// Withdraws inputs whose submitter's authority no longer holds, releasing the reservation they were taken for.
    func withdrawForAuthority(conversationID: UUID, runID: UUID, inputs: [PendingInput], reason: PendingInputWithdrawReason) async {
        if liveRuns[conversationID]?.runID == runID {
            liveRuns[conversationID] = nil
        }
        var record = loadRecord(conversationID)
        if record.inFlight?.runId == runID {
            record.inFlight = nil
        }
        let ids = Set(inputs.map(\.inputId))
        record.inputs.removeAll { ids.contains($0.inputId) }
        for index in record.inputs.indices where record.inputs[index].deliveringToRunId == runID {
            record.inputs[index].deliveringToRunId = nil
        }
        saveRecord(record)
        for input in inputs {
            await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: reason))
        }
    }

    /// Withdraws what a revoked grant left in the queue. Inputs a run has already taken are past withdrawing.
    func withdrawRevoked(conversationID: UUID, where isRevoked: @Sendable (InputAuthSource) -> Bool) async {
        var record = loadRecord(conversationID)
        let withdrawn = record.inputs.filter { input in
            guard input.state != .pinned, input.deliveringToRunId == nil, let source = input.submitter.authSource else { return false }
            return isRevoked(source)
        }
        guard !withdrawn.isEmpty else { return }
        let ids = Set(withdrawn.map(\.inputId))
        record.inputs.removeAll { ids.contains($0.inputId) }
        saveRecord(record)
        for input in withdrawn {
            await publish(InputQueueEvent(kind: .withdrawn, conversationID: conversationID, input: input, withdrawReason: .authorityRevoked))
        }
    }

    func withdraw(conversationID: UUID, inputID: UUID, requester: InputSubmitter) async throws -> PendingInput {
        var record = loadRecord(conversationID)
        guard let index = record.inputs.firstIndex(where: { $0.inputId == inputID }) else {
            throw InputAdmissionError.inputNotFound(inputID: inputID)
        }
        let input = record.inputs[index]
        guard requester.principal == input.submitter.principal || requester.isOwner else {
            throw InputAdmissionError.withdrawForbidden(inputID: inputID)
        }
        guard input.state != .pinned, input.deliveringToRunId == nil else {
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
            acceptedAt: now(),
            resumeScope: request.resumeScope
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
        input.delivery == .steer && input.targetRunId == runID && input.deliveringToRunId == nil
            && (input.state == .queued || input.state == .pinned)
    }

    /// Held inputs drain first, then steers (delivered at the next boundary), then followups, each in stored order.
    static func deliveryOrder(_ inputs: [PendingInput]) -> [PendingInput] {
        let inputs = inputs.filter { $0.deliveringToRunId == nil }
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
        do {
            let record = try store.load(conversationID: conversationID) ?? PendingInputQueueRecord(conversationId: conversationID)
            records[conversationID] = record
            return record
        } catch {
            // Not cached: the stored record may still be there, and the next read tries again.
            logger?.error("[InputAdmission] pending queue load failed conversationID=\(conversationID.uuidString): \(error)")
            return PendingInputQueueRecord(conversationId: conversationID)
        }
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
