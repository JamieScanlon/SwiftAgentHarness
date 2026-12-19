import Foundation

/// What restart recovery reads from a conversation's `rawEvents`: which inputs were delivered, which runs opened,
/// how each run ended, and the restart history of each run chain.
struct TranscriptRecoveryScan: Sendable {
    /// Inputs whose `InputMessage` is in the transcript.
    private(set) var deliveredInputIDs: Set<UUID> = []
    /// Runs with at least one entry.
    private(set) var openedRunIDs: Set<UUID> = []
    /// Runs closed by a terminal entry, with the marker kind (`nil` for a natural stop).
    private(set) var terminalByRunID: [UUID: RunLifecycleTranscriptMarkerKind?] = [:]
    /// `run_orphaned` markers by run.
    private(set) var orphanedByRunID: [UUID: RunLifecycleTranscriptMarkerPayload] = [:]
    /// `run_continued` markers by the run they resumed.
    private(set) var continuationByContinuedRunID: [UUID: RunLifecycleTranscriptMarkerPayload] = [:]
    /// `run_continued` markers by the run they opened.
    private(set) var continuedMarkerByRunID: [UUID: RunLifecycleTranscriptMarkerPayload] = [:]
    /// Runs that made progress: a model turn whose tool batch settled, or a natural stop.
    private(set) var progressedRunIDs: Set<UUID> = []
    /// The last entry time per run.
    private(set) var lastEntryAtByRunID: [UUID: Date] = [:]
    /// Model turns appended per run.
    private(set) var assistantTurnsByRunID: [UUID: Int] = [:]

    init(entries: [SessionTranscriptEntry]) {
        var pendingCallsByRun: [UUID: Set<String>] = [:]
        var interruptedBatchRunIDs: Set<UUID> = []
        var lastRunID: UUID?
        for entry in entries.sorted(by: { $0.sequence < $1.sequence }) {
            if entry.type == .custom,
               let marker = try? RunLifecycleTranscriptMarkerPayload.decode(from: entry.payloadJSON),
               let kind = RunLifecycleTranscriptMarkerKind(rawValue: marker.customType) {
                openedRunIDs.insert(marker.runId)
                lastEntryAtByRunID[marker.runId] = entry.timestamp
                switch kind {
                case .run_continued:
                    continuedMarkerByRunID[marker.runId] = marker
                    if let resumed = marker.continuesRunId {
                        continuationByContinuedRunID[resumed] = marker
                    }
                    lastRunID = marker.runId
                case .run_orphaned:
                    orphanedByRunID[marker.runId] = marker
                    terminalByRunID[marker.runId] = .some(kind)
                case .run_cancelled, .run_errored, .run_bounded:
                    terminalByRunID[marker.runId] = .some(kind)
                case .run_parked, .run_woken:
                    lastRunID = marker.runId
                }
                continue
            }
            guard entry.type == .message || entry.type == .system,
                  let wire = try? MessageTranscriptPayloadCodec.decode(entry.payloadJSON)
            else { continue }
            if let inputID = wire.metadata?.inputId, wire.role == "user" {
                deliveredInputIDs.insert(inputID)
            }
            guard let runID = wire.transcriptRunID ?? lastRunID else { continue }
            lastRunID = runID
            openedRunIDs.insert(runID)
            lastEntryAtByRunID[runID] = entry.timestamp
            switch wire.role {
            case "assistant":
                assistantTurnsByRunID[runID, default: 0] += 1
                let calls = Set(wire.decodedToolCalls().compactMap(\.id))
                if wire.resolvedToolCallNames().isEmpty {
                    progressedRunIDs.insert(runID)
                    if wire.finishReason != nil {
                        terminalByRunID[runID] = .some(nil)
                    }
                } else {
                    pendingCallsByRun[runID] = calls
                }
            case "tool":
                guard let callID = wire.toolCallId, var pending = pendingCallsByRun[runID] else { break }
                pending.remove(callID)
                pendingCallsByRun[runID] = pending
                // Results written to close a stopped run end the batch without settling it: they are not progress.
                if let outcome = wire.metadata?.outcome, outcome == .interrupted || outcome == .cancelled {
                    interruptedBatchRunIDs.insert(runID)
                }
                if pending.isEmpty {
                    if !interruptedBatchRunIDs.contains(runID) {
                        progressedRunIDs.insert(runID)
                    }
                    interruptedBatchRunIDs.remove(runID)
                    pendingCallsByRun[runID] = nil
                }
            default:
                break
            }
        }
    }

    func isDelivered(_ inputID: UUID) -> Bool {
        deliveredInputIDs.contains(inputID)
    }

    /// Model turns `runID` itself spent.
    func assistantTurns(of runID: UUID) -> Int {
        assistantTurnsByRunID[runID] ?? 0
    }

    func hasOpened(_ runID: UUID) -> Bool {
        openedRunIDs.contains(runID)
    }

    /// How `runID` was interrupted, from its `run_orphaned` marker.
    func orphanCause(of runID: UUID) -> RunInterruptionCause? {
        orphanedByRunID[runID]?.cause.flatMap(RunInterruptionCause.init(rawValue:))
    }

    /// Consecutive crash interruptions of `runID`'s chain with no progress between them, ending at `runID`. Walks
    /// back through restart continuations; progress, or a `continue` a caller sent, ends the walk. A graceful
    /// interruption neither counts nor ends it. `currentCause` stands in for `runID`'s own marker while recovery is
    /// deciding it.
    func crashRestarts(endingAt runID: UUID, currentCause: RunInterruptionCause? = nil) -> Int {
        var count = (currentCause ?? orphanCause(of: runID)) == .crash ? 1 : 0
        var cursor = runID
        var seen: Set<UUID> = [runID]
        while !progressedRunIDs.contains(cursor),
              let marker = continuedMarkerByRunID[cursor],
              marker.cause == RunContinueCause.restart.rawValue,
              let previous = marker.continuesRunId,
              seen.insert(previous).inserted {
            if orphanCause(of: previous) == .crash {
                count += 1
            }
            cursor = previous
        }
        return count
    }
}
