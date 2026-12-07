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

    init(entries: [SessionTranscriptEntry]) {
        var pendingCallsByRun: [UUID: Set<String>] = [:]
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
                if pending.isEmpty {
                    progressedRunIDs.insert(runID)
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

    func hasOpened(_ runID: UUID) -> Bool {
        openedRunIDs.contains(runID)
    }

    /// Crash restarts already spent on `runID`'s chain since the last progress or caller-sent `continue`: walk
    /// back through restart continuations, counting each crash-caused orphan of a run that made no progress.
    func crashRestarts(endingAt runID: UUID) -> Int {
        var count = 0
        var cursor: UUID? = runID
        var seen: Set<UUID> = []
        while let current = cursor, seen.insert(current).inserted {
            if progressedRunIDs.contains(current) { break }
            if orphanedByRunID[current]?.cause == RunInterruptionCause.crash.rawValue, current != runID {
                count += 1
            }
            guard let marker = continuedMarkerByRunID[current],
                  marker.cause == RunContinueCause.restart.rawValue
            else { break }
            cursor = marker.continuesRunId
        }
        return count
    }
}
