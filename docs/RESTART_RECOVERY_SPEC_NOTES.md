# Restart recovery and parked runs: spec notes

This covers restart recovery and parked runs, which close gap G2. The spec is
`harness-template/core/conversation-manager/runs.md` (§ Restart recovery, § Parked runs, and the `continue`,
cancellation and endpoint edits that go with them), plus the tool-permissions, agent-runtime, sub-agent-pool,
persistence, communication-layer and triggers sections it links to. This document lists two things for review:
where the Swift implementation knowingly departs from the spec, and gaps in the spec itself that came up while
implementing it.

## What landed

| Area | Where |
|---|---|
| In-flight record written in the step that opens a run, with the requester capture and the request id | `AgentRuntimeSessionService.openRunAndStream` (`DurableRunOpening`), `InputAdmissionCoordinator.recordRunOpening` |
| Request ids on direct starts, followups, `continue` and trigger fires; `requestId` body field; `400 RequestIdMismatch` | `APIInputAdmissionHTTP`, `HarnessTrigger.derivedRequestID` |
| Process lifetimes (crash vs graceful) | `ProcessLifetimeRegistry`, `CatalogProcessLifetimeStore` |
| Graceful shutdown: `503 ShuttingDown` fence, `shutdown` stamp, abort without `run_cancelled`, bounded grace, lifetime close | `prepareGracefulShutdown`, `ConversationStartupService.shutdown` |
| Startup recovery per conversation, parents before children; `interrupted` results; `run_orphaned{cause, lastSeenAt, recoveredAt, recovery}`; `run_continued{cause: restart, actingAs}`; `run.recovered` | `AgentRuntimeSessionService+RestartRecovery` |
| Decision order trigger → `autoContinue` → resume scope → crash-loop limit → authority → gates | `decideRecovery` |
| Authority re-check, owner verdict re-resolved, deferral with backoff inside a 10-minute window | `RequesterAuthorityChecking`, `deferRecovery`, `retryDeferredRecovery` |
| Crash-loop limit derived from `rawEvents` | `TranscriptRecoveryScan.crashRestarts` |
| Queue dispositions per recovery action | `InputAdmissionCoordinator.applyRestartDisposition`, `reserveRestartContinuation` |
| Restart notice rendered by the Context Engine at the `run_continued{cause: restart}` position | `RestartNotice`, `SessionTranscriptContextProjector`, `ConversationTranscriptLineage.activeLineageEntriesWithRestartMarkers` |
| `recovery` lane | `RecoveryLane` |
| A cancel accepted before the process went away is finished at startup, never resumed | `InFlightRunRecord.cancelling`, `finishCancelAfterRestart` |
| Cancel of a run with no runtime (deferred, waiting for the lane) | `cancelRunWithoutRuntime` |
| Sub-agent children continued under the delegation; the chain follows the delegating parent run through its continuations | `defaultInFlightRecord`, `delegationChainState`, `SubAgentSpawnService.publishOrphanedSubAgentNotificationsAfterStartup` |
| Run fields `continueCause`, `crashRestarts`, `recovery`; `runStatus` `recovering` / `parked` | `TranscriptRunDerivation`, `ConversationResourceRunStatus` |

## Deliberate departures from the spec

1. **Where the in-flight record lives.** The spec puts it on the conversation header. Swift keeps it in the
   admission catalog record (`PendingInputQueueRecord`, catalog `state_meta`), next to the pending queue and the
   request ids. That makes a followup start (queue entry, in-flight record, request id) one write, which is the
   property the spec asks the header for.
2. **No lease.** The host is single-process, so startup recovery doesn't take a lease on the in-flight record. A
   record whose `processEpoch` is the current process's is never treated as an orphan.
3. **The default authority checker holds.** Swift has no API-key or session revocation store yet. The default
   `RequesterAuthorityChecking` re-resolves the owner verdict and checks conversation lifecycle and delegation
   chains; hosts with a real directory install their own checker through
   `HarnessRuntimeSession.setRequesterAuthorityChecker(_:)`.
4. **Gates check lifecycle only.** Before `run.recovered{continued}` is published, recovery checks the
   conversation lifecycle. Budgets, cost ceilings and model availability are checked when the continuation opens;
   a failure there closes the continuation with `run_errored` (`continuation_start_failed`) and holds the queue.
5. **Iteration budget.** A continuation inherits the remaining budget only when the run had
   `runOptions.maxIterations`. Otherwise it gets the configured default, as any run does.
6. **The notice in the registry projection.** The restart notice renders in the session-tree projection (the
   default). The legacy registry projection, used when `useSessionTreeProjection` is off, doesn't render it.
7. **Graceful restarts and the crash-loop count.** A graceful restart neither counts toward nor resets
   `crashRestarts`. The spec says graceful restarts don't count; it doesn't say whether they reset, and resetting
   would let a crash-shutdown-crash pattern evade the limit.
8. **Crash-loop alert content.** At the limit Swift logs an error naming the tool calls in flight in the last
   assistant turn. The spec asks for an alert naming the suspect calls across the chain; only the current turn's are
   listed.
9. **A crash-loop count includes the progressed run's own crash.** Progress resets the count, but the crash that
   interrupted the run that made progress still counts. For example: progress, crash, continue, crash is 2, not 1.
10. **Recovery lane and sub-agent children.** A child's restart continuation runs on the sub-agent lane like any
    child run, not on the `recovery` lane. A continued parent may be waiting on its child, so queuing the child
    behind other continuations can deadlock with a small lane.
11. **Startup ordering.** Continuations and followups that recovery reserves wait for startup to finish
    (`StartupGate`), so they never race the projection rebuild. `run.recovered` is published during startup, so it
    reaches only publishers bound before `resetConversationsFromCatalog`.
12. **Cancelled tool results after a restart.** When a cancel is finished at startup, or a run without a runtime is
    cancelled, the unpaired calls get a result saying the run was cancelled, tagged `outcome: interrupted` because
    their effects are unknown.

## Gaps and open questions in the spec

1. **In-process child completion after a restart.** The sub-agent pool spec says a continued child's completion
   is delivered to the parent exactly once through the async completion path. Swift's blocking delegation awaits the
   child's stream in memory, so after a restart a continued child's completion isn't routed back to the parent. It
   appears in the child's transcript only.
2. **Lost background work.** Background processes started by tools (`BashProcessRegistry`) live in memory only.
   The spec asks the restart notice to mention lost background work; Swift's notice is the generic text.
3. **Spawn-derived request ids.** Child runs open directly rather than through admission, so `(parentRunId,
   toolCallId)` request ids aren't derived for them.
4. **Trigger loopback digest.** The trigger loopback fallback uses the derived request id as its body digest, so a
   re-fire with different text under the same id replays instead of conflicting.
