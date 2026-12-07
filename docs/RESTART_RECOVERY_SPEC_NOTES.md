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
| Approval waits stored as parks: `run_parked`, park record, `run.parked`; `run_woken` and `run.woken` on the decision | `AgentRuntimeSessionService+Parking`, `ParkRecord`, `InputAdmissionCoordinator.addPark` / `removeParks` |
| A pending approval survives a restart: the park is re-armed, the prompt is asked again, and the decision wakes the run under its requester (`wake_refused` when revoked) | `rearmParkedRun`, `wakeParkedRun` |
| A woken run settles the rest of its parked batch, with the usual steering checks | `TurnLoop.settleParkedBatch` |
| A steer from someone with approval authority supersedes a parked approval | `supersedeApprovalParkIfAuthorized` |
| Tool parks: a tool returns `ToolPark`; the call waits out its park between groups and runs again with `ToolParkWake.current` | `ToolPark`, `TurnLoop.settlingParks`, `parkToolCallAndWait` |
| Signals with per-key rules resolved on arrival, committed before the response; `delivered` / `duplicate` / `closed` / `not_found` | `signalRun`, `InputAdmissionCoordinator.deliverSignal`, `POST /conversations/{id}/runs/{runId}/signals/{key}`, `HarnessRuntimeSession.signalRun` |
| Tool parks survive a restart; `until` and deadline timers; cancel hooks on cancel, supersede and refused wakes | `rearmToolPark`, `armToolParkTimers`, `setToolParkCancelHook` |
| Deliberate pause: `pauseRun` / `resumeRun`, a self-park at the next steering boundary on the `resume` signal, `onPauseExpiry`, survives a restart; `POST /conversations/{id}/pause` and `/resume` | `AgentRuntimeSessionService+Pause`, `InputAdmissionCoordinator.requestPause` / `beginPause` / `resumePause`, `HarnessRuntimeSession.pauseRun` / `resumeRun` |
| `run.parked` carries a park summary (`park`); the state topic carries `recovery {status, reason, nextAttemptAt}` while recovery is deferred and `parks` while the run is parked | `ParkSummary`, `ConversationRecoveryState`, `runControlSnapshotForAPI`, `ConversationStateSnapshotBuilder` |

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

13. **In-process approval waits keep their runtime.** The spec has a parked run give up its runtime and lane
    slot. Swift stores the wait durably (marker and park record) but, while the process lives, the approval waiter
    keeps the runtime and its lane slot, and the decision resumes the same call. In-process sub-agent children are
    awaited by their parent's spawn tool, so releasing the runtime would need delegation parks first. Only after a
    restart does a park run without a runtime, and only then is its wake admitted like a continuation (requester
    checked again). An in-process wake doesn't re-check the requester.
14. **Who may supersede an approval park.** The spec says a principal with approval authority over the call. Swift
    takes that to be the conversation's owner or the run's requester. Delegated approval routes (a sub-agent's card
    shown on its root) aren't consulted.
15. **Approvals that aren't tool calls.** Exec and slash-command approvals still wait in memory only; a restart
    loses them as before.
16. **`stopOnApprovalRequest`.** Runtime policies that end the run on an approval request still end it; nothing is
    parked for them.
17. **A wake checked during shutdown stays parked.** If the authority check is still retrying when shutdown starts,
    the run stays parked and the next process re-arms it. The decision itself was held in memory, so the next
    process asks again.
18. **Refused-wake results.** The parked call gets a result that says it was cancelled and names `wake_refused`.
    It isn't tagged `interrupted`, since an approval-parked call never started.
19. **The batch doesn't settle before `run_parked`.** The spec settles the rest of the batch before the park is
    written. Swift's serial dispatch appends a batch's results only once the batch finishes, so a call that ran
    before the parked one holds its result in memory. If the process dies while parked, that result is lost: on
    wake the call gets an `interrupted` result and doesn't run again. Without a restart nothing is lost.
20. **Stored parks follow the policy in force.** A re-armed park ends at the earlier of its stored deadline and
    `parkedAt + maxParkDuration` under the current `ParkPolicy`. An approval still pending at the deadline is
    denied (source `park.deadline`) and the run wakes with reason `deadline`.
21. **No lane slot at wake.** If the run lane has no slot when an admitted wake starts the runtime, the park is put
    back and the wake is tried again every 2 seconds, rather than queuing for a slot.
22. **A wake settles its batch serially.** A batch with an approval-gated call is dispatched serially, so the woken
    run checks for steers before each later call, which matches a serial batch. The woken run's iteration budget is
    what remains of its `runOptions.maxIterations`, as for a continuation.
23. **Harness-made decisions are used once.** A denial the harness made for an approval it abandoned (superseded,
    cancelled, deadline) answers only the parked call. If the model makes the same call again in the run, a person
    is asked again. A person's own decision still answers identical calls for the rest of the run, as before.

24. **Tool parks keep their runtime too.** As with approvals (13), a tool park holds the run's runtime and lane
    slot while the process lives, and only a park re-armed after a restart is woken without one.
25. **How a tool parks and wakes.** A tool parks by returning a `ToolResult` that carries a `ToolPark`
    (`ToolPark.toolResult(toolCallId:)`), since SwiftAgentKit's tool protocol returns results only. When it runs
    again, the wake (`reason`, `signal`, checkpoint) is in the task-local `ToolParkWake.current` rather than added
    to its arguments, so the arguments still match the model's call.
26. **Default signal rule.** A key with no declared rule may be signalled by whoever may cancel the run: the run
    chain's requester or the conversation's owner. Approval keys (`approval:<call>`) can't be signalled through the
    signal endpoint; approval decisions keep their own endpoint.
27. **Signal request ids.** The request id is stored with the value it delivered, so a retry of that request is
    answered `delivered` again and any other is `duplicate`. Once the run ends its signals are dropped, so a retry
    after that gets `404`, not its first answer. `422 SignalInvalid` is never returned: keys have no schemas yet.
28. **Cancel hooks.** A tool's `cancel` hook is registered on the host (`setToolParkCancelHook(toolName:_:)`) rather
    than on the tool's registry entry, which SwiftAgentKit owns.
29. **Parks in a parallel group.** The group's other results are written before its parked calls wait, so they
    sit ahead of the parked calls' results in the log rather than in call order. Each parked call writes its own
    `run_parked` entry rather than one entry listing the group.
30. **In-process wakes are admitted too.** A wake of a run that still holds its runtime checks the requester again,
    like one that reopens the runtime. A refused one cancels the run's other parks and ends the run `run_errored`
    (`wake_refused`), but the queue then takes the ordinary errored disposition (held), not the refused-restart
    one.
31. **Loop failures are recorded.** A run the loop ends on a failure of its own (a tool timeout, a refused wake)
    now gets a `run_errored` entry carrying its terminal reason. Before, such a run had no closing entry and read
    back as `stale_running_reconciled`.

32. **Where a pause parks.** The loop checks for a pause at the top of each iteration: at run start and after each
    batch, before anything the next model call reads (the conversation, its tools, the runtime policy), so a run
    resumed hours later works from what is current then. It doesn't park between the groups of a batch. Steers
    pending at that point wait out the pause, as they do behind any park, and are delivered first on resume.
33. **Where the pause request lives.** `pauseRequested` is kept on the run's in-flight record in the admission
    catalog, not on the conversation's state, so it isn't shown on the conversation resource.
34. **Pausing a paused run** answers `202 pause-requested` again rather than an error; the spec names only a run
    parked on something else (`409 RunParked`).
35. **Resume answers before the wake.** `resume` returns `200 running` once the `resume` signal is committed. The
    wake is then admitted like any wake, so a requester whose authority was revoked meanwhile still ends the run
    `wake_refused` after that `200`.
36. **Pause and resume request ids.** Both are kept on the run's in-flight record, scoped to the sender, for as long
    as the run is in flight. A retry gets the original answer and changes nothing: a retried pause doesn't pause
    the run again after a resume, and a retried resume doesn't resume a later pause. The same id used for a pause
    and then a resume is `422` (`idempotency_key_reused`). After the run ends, a retry gets `409 RunNotInFlight`,
    as signals get `404` (27).
37. **Resume and the boundary don't race.** Clearing a pause that hasn't been reached and committing `resume` to a
    stored pause happen in one admission step (`resumePause`), and the boundary takes the request and stores the
    park in one step (`beginPause`). Whichever comes first, the other sees it, so a resume is never answered
    `409 RunNotPaused` while the run parks.
38. **A pause in the past.** A pause whose `until` is not in the future is refused with `400`, since it would expire
    (and, by default, cancel the run) at once. That's also what a caller who sent seconds instead of milliseconds
    gets.
39. **Expiry acts on its own pause only.** An expiry ends the pause it was armed for (matched by `parkedAt`) and
    does nothing once the process is shutting down; the next process re-arms the park. A cancelling expiry takes
    the park first, so a resume that lands after it is answered `409 RunNotPaused` rather than having its run
    cancelled.
40. **A pause asked for during a wake is kept.** Reopening a woken run keeps a `pauseRequested` (and request ids)
    written while the wake was being admitted, so the run pauses at its next boundary.
41. **A second pause doesn't change `until`.** A pause sent while one is requested or in place answers `202` and
    keeps the first one's `until`. The spec doesn't say whether a later `until` should replace it.
42. **Park summaries.** `run.parked` and the state topic carry `{kind, toolCallIds, signals, until?, deadline}`.
    The state topic lists every park the run holds (`parks`), since a parallel group can park several calls; the
    spec speaks of "a park summary".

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
5. **Archive or delete while parked.** The spec cancels a parked run with reason `conversation_closed`. Swift
   doesn't hook archive or delete yet. A wake into an archived conversation is refused (`run_errored`,
   `wake_refused`), which ends the run but under the wrong marker.
6. **Superseded results carry no outcome tag.** The transcript outcome vocabulary has `skipped` and `interrupted`
   only. A superseded approval's result is a plain denied result whose text says it was superseded.
7. **Children wakes.** `wake.children` (a delegation tool parking on its child runs) isn't implemented; in-process
   sub-agent children are still awaited by the spawn tool.
8. **`replay: "safe"`.** Tools can't declare replay safety yet, so a call cut off by a crash before its park was
   stored always gets an `interrupted` result, never a rerun.
9. **Early signals.** A signal for a key no stored park declares is `not_found`; values that arrive before the
   call parks aren't kept.
10. **Branching at a parked call.** A branch taken where a parked call has no result isn't closed with an
    `interrupted` result yet.
11. **Idle timeout and run deadline while parked.** Parks don't yet suspend the idle timeout, and an explicit run
    deadline isn't checked against a parked run's wall-clock time.
12. **Key reuse within a run.** Signal keys are scoped to the run. A tool that parks again on a key that already
    took a value or closed waits until its deadline, and senders get `duplicate` or `closed`.
13. **A sub-agent's parent.** The default signal rule (cancel authority) doesn't yet admit the parent run of a
    sub-agent; nor do pause and resume. A paused local delegate is also still subject to the pool's idle timeout
    (see 11).
14. **Units of a pause's `until`.** The pause body types `until` as a number without units. Swift reads it as Unix
    time in milliseconds.
15. **Expiry at `until`.** The spec says a pause ends at its `until` or at `maxParkDuration`, and that
    `onPauseExpiry` decides what happens on expiry. Swift applies `onPauseExpiry` at both, so with the default
    (`cancel`) a pause with an `until` cancels the run at that time rather than resuming it. If `until` is meant as
    "resume at", the spec should say so.
16. **Pause and resume during startup.** Before startup re-arms a paused run, pause and resume answer
    `409 RunNotInFlight`; the spec doesn't say whether that window should be `503` with `Retry-After`.
