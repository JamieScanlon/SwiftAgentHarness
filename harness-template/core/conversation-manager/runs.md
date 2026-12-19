# Runs — Recommended Architecture

## TL;DR

A **run** is one execution of the agent loop within a conversation: input arrives → assistant streams → tools dispatch → loop terminates. The Conversation Manager exposes run-oriented operations (`appendInput`, `cancelRun`, `getRun`, `listRuns`) but **runs are not a separately-stored entity** — they are a *derived view* over the `rawEvents` log that the [Conversation Manager](./README.md) already owns. This page nails down: the segmentation rule that derives runs from `rawEvents`, what happens to input that arrives while a run is in flight (steering), the `continue` input that resumes a failed run, the cross-layer cancellation contract, what a process restart does to runs and queued input, and **parked runs**: waits that hold no process and survive a restart.

**Restart recovery in one paragraph.** Nothing is acknowledged until it is committed, so input that was accepted survives a restart, whether it was queued or had already opened a run. On startup each interrupted run is closed and then continued once, by the harness, with a content-less `continue`. The model gets a notice to inspect current state before repeating anything. That continuation runs under the **original requester's** authority, captured when the run opened and checked again at startup. If the check fails, the continuation is refused and the refusal is visible. The harness never falls back to the conversation owner. A **crash-loop limit** (default 5 consecutive crash restarts without progress) ends a run that keeps killing the process. Queued input drains behind the continuation, and every submission is deduplicated by its request id, across restarts too.

**Parked runs in one paragraph.** A tool call that waits on the outside world (a CI webhook, a timer, a person's answer, its own sub-agents) returns a **park** instead of a result. The run moves to `parked` and holds no runtime, no model call and no execution slot. It wakes on a signal, a timer, child settlement or its deadline, and the tool runs again with its checkpoint to produce the real result. A restart leaves a parked run parked. Approval waits are parks, and a deliberate user pause is a park at the next steering boundary.

**Steering in one paragraph.** Input that arrives mid-run is admitted in one of three modes: **steer** it into the live run, queue it as a **followup** that opens the next run, or **reject** it. A steer is never appended on arrival. It waits for the next *steering boundary*, the point after a tool batch's results are in and before the next model call, and is appended there. The model's tool calls are a committed plan. The first group of a batch always runs, a running call is never interrupted, and a parallel group is never split. A pending steer skips only the sequential groups that have not started yet, and each skipped call gets a synthetic `skipped` result so every tool call still has its result. Every accepted input ends up delivered, withdrawn by the client, or returned on cancel. None is dropped silently.

The big architectural choice this page defends: **persisting runs as their own table is unnecessary.** `rawEvents` is the source of truth; what counts as "a run" is a function over that log. Anything that wants run-shaped data — UI listings, budget rollups, audit trails — derives it. The single counterexample is **scheduled-task / cron run history**, which has different semantics (delivery tracking) and lives in [persistence](../../backends/persistence/) under `cron/runs/<jobId>.jsonl`. Agent runs do not need that machinery.

---

## Why runs are derived, not stored

Three reasons the architecture commits to deriving:

1. **`rawEvents` is already the source of truth.** Per the README, raw messages are immutable, append-only, and never deleted. Run boundaries are entirely visible in that log: every entry carries its `runId`, the first entry of a run opens it (an `InputMessage`, or a `run_continued` marker for a [`continue`](#continue-resuming-a-failed-run-without-new-input)), and a terminal `AssistantMessage` (or a cancellation marker entry) closes it. Storing a separate `runs` row introduces a second source of truth that can drift.
2. **Run state is mostly transient.** The fields a run needs while in flight (`runStatus`, `currentRunId`, in-progress accumulator) live in memory and on the conversation header (`state.runStatus`, `state.currentRunId`). Once the run terminates, almost nothing about it is novel — the messages it produced, the tools it called, the cost it incurred are all already in `rawEvents` and in the catalog's per-message rollups.
3. **The OSS corpus mostly does this already.** Single-binary CLI implementations derive run history by reading the JSONL transcript; a `SessionManager` pattern exposes turn-shaped views over the same tree; tracking active runs in memory and persisting outcomes via the message log is also sound. Harnesses that persist runs separately via framework checkpoints or session lineage chains end up with two-source-of-truth bugs. Don't repeat that.

---

## Recommendation

### Runs as a derived view

The segmentation rule applied to `rawEvents` to produce run boundaries:

**Run starts:** the first entry carrying a new `runId` (see [§ Run id assignment](#run-id-assignment)). That is one of:
- an `InputMessage` with `metadata.admission ∈ {start, followup}`, whatever its `trust` level, or
- a `custom` entry with `customType: "run_continued"`, written when a [`continue`](#continue-resuming-a-failed-run-without-new-input) input opens a run without new content.

Everything else with the same `runId` belongs to that run. That covers tool results feeding the next iteration, and **steered `InputMessage`s** (`metadata.admission: "steer"`), which join the live run instead of opening one (see [§ Input admission while a run is in flight](#input-admission-while-a-run-is-in-flight-steering)). Trust class alone never opens a run. A steered `user` message mid-run is part of the run it steered.

**Run ends:** the first of these, walking forward from the start:
- A terminal `AssistantMessage`: `finish_reason ∈ {stop, end_turn, max_tokens}` with no tool calls, where it is the run's **last** entry. A delivered steer can follow a no-tool-call assistant message in the same run, and then that message is not terminal (see [§ Steering boundaries](#steering-boundaries)).
- A `custom` entry with `customType: "run_cancelled"` — runtime persisted this on cancellation (see [Cancellation contract](#cancellation-contract))
- A `custom` entry with `customType: "run_errored"` — runtime persisted this on unrecoverable error
- A `custom` entry with `customType: "run_bounded"` — `maxIterations` cap, context-budget exhausted, or tool-system halt signal (see [agent-runtime § Stop conditions](../agent-runtime/#stop-conditions))

**Open run (the current head):** the tail of `rawEvents` past the last terminal entry, when `state.runStatus` is `running`, `awaiting-approval`, `parked` or `recovering`. Parked and recovering runs are open: they haven't ended, they are only waiting (see [§ Parked runs](#parked-runs-durable-waits)).

### Run record shape (derived)

`getRun` and `listRuns` return:

```ts
type Run = {
  id: string                     // assigned at appendInput time, persisted in the opening InputMessage's metadata
  conversationId: string
  startedAt: number              // timestamp of the opening InputMessage
  endedAt: number | null         // timestamp of the terminal entry, or null if open
  outcome: "completed" | "cancelled" | "errored" | "bounded" | "open"
  iterationCount: number         // count of assistant turns in the segment
  toolCallCount: number
  tokens: TokenRollup            // sum across model calls in this segment
  cost: CostRollup
  firstMessageId: string         // boundary anchor — the opening entry's id (InputMessage, or run_continued marker)
  lastMessageId: string | null   // boundary anchor — the terminal entry.id; null if open
  openedBy: "input" | "continue" // how the run was opened
  continuesRunId?: string        // when openedBy === "continue": the run it resumed
  continueCause?: "request" | "restart"   // when openedBy === "continue": sent by a caller, or by restart recovery
  crashRestarts?: number         // consecutive crash restarts of this chain without progress (see § Crash-loop limit)
  park?: ParkSummary             // while outcome === "open" and the run is parked (see § Parked runs)
  recovery?: {                   // on a run closed by restart recovery (errorDetails.class === "run_orphaned");
                                 // an open run whose recovery is deferred shows {status: "deferred", reason, nextAttemptAt} instead
    action: "continued" | "refused" | "manual" | "trigger-policy" | "scope-changed" | "restart-limit"
    reason?: string              // e.g. "requester_revoked", "no_requester_capture"
    continuedRunId?: string      // when action === "continued"
  }
  steeredInputCount: number      // InputMessages delivered into this run as steers
  skippedToolCallCount: number   // tool calls closed with a synthetic `skipped` result
  cancellationReason?: string    // populated when outcome === "cancelled"
  errorDetails?: { class: string; message: string }   // when outcome === "errored"
  terminalReason?: {             // derived enrichment — see § Terminal reason (derived enrichment)
    category: "externalCancellation" | "naturalStop" | "boundedStop" | "failure"
    boundedReason?: string       // implementation-defined registry of guardrail names
    detail?: string              // human-readable sub-detail
  }
}
```

The fields are computed by walking the segment between `firstMessageId` and `lastMessageId`. For frequently-listed conversations, the catalog can cache a `runs_index` materialized from message metadata; the canonical answer is always the derivation.

### Terminal reason (derived enrichment)

`outcome` remains the canonical disposition used for segmentation and filtering; `terminalReason` enriches that disposition and must not independently change run boundaries. It is computed from the same transcript segment and terminal boundary as `outcome` — no separate storage, no second authority.

**Category is determined solely by the kind of the closing boundary:**

| Closing boundary | `terminalReason.category` |
|---|---|
| `run_cancelled` marker | `externalCancellation` |
| `run_bounded` marker | `boundedStop` |
| `run_errored` marker | `failure` |
| `run_orphaned` marker | `failure` |
| Terminal `AssistantMessage` | `naturalStop` |

Marker metadata (`reason`, structured terminal-reason fields) enriches the value but never re-categorizes it. A `run_cancelled` marker with `reason: "budget"` derives `externalCancellation`, not `boundedStop` — the marker kind, not the reason string, is authoritative. This keeps category derivation a pure function of the boundary kind, same as `outcome`.

**Coverage:** `terminalReason` MAY be absent on `outcome: "completed"` runs until natural-stop mapping is specified — in particular, whether a `finish_reason: max_tokens` closure is `naturalStop` or `boundedStop` is deliberately unresolved. Complete coverage of all terminal runs is the intended direction; implementations should not make the field's presence depend on the storage mechanism that closed the run beyond this documented carve-out.

**Legacy-marker fallbacks.** Markers written before the structured fields existed carry only `customType` and `reason`. Derivation maps them deterministically:

| Marker | Fallback |
|---|---|
| `run_cancelled` | `externalCancellation`; `detail` from `reason` when present |
| `run_bounded` | `boundedStop`; `reason` becomes `boundedReason` when it matches the implementation's registry, otherwise preserved as `detail` |
| `run_errored` | `failure`; `detail` from `reason`, else `"run_errored"` |
| `run_orphaned` | `failure`; `detail` from `reason`, else `"run_orphaned"` |

Every run a restart interrupted closes with a `run_orphaned` marker, including one the [crash-loop limit](#crash-loop-limit) stops. What recovery then did is in the marker's `recovery` metadata (`continued`, `refused`, `restart-limit`, …) and on the derived `Run.recovery`, not in a new marker kind or outcome value.

Structured terminal-reason decoding is best-effort enrichment: unknown or malformed fields never affect boundary or outcome derivation, and never make a run underivable.

**No `markerKind` on the public shape.** Marker kinds are persistence encoding, not public run state. The only information a `markerKind` field would add beyond `outcome` + `terminalReason.category` is the errored-vs-orphaned distinction, and that is already carried by `errorDetails.class` (see [§ Resumption after restart](#resumption-after-restart)). Exposing marker kinds would couple API clients to persistence event names and create ambiguity for terminal assistant closures, which have no marker.

### Run id assignment

A run id is assigned when `appendInput` opens a new run, persisted on the opening entry (e.g., `metadata.runId`). All entries appended during that run carry the same `runId` in their metadata, **including steered `InputMessage`s**, which take the live run's id at delivery time rather than a fresh one. This makes derivation a simple group-by over `rawEvents` rather than a sequence-number walk that has to interpret each entry's role.

A followup gets its run id when it *starts*, not when it is accepted. A queued input has no run yet (see [§ The pending-input queue](#the-pending-input-queue)).

The runtime never makes up a run id; the Manager assigns it. Sub-agent runs in nested conversations get their own run ids in the nested conversation's `rawEvents` — they don't share the parent's run id.

### Input admission while a run is in flight (steering)

One run per conversation is in flight at a time (the per-session lane in [parallel-execution § Run-level parallelism](../tool-system/parallel-execution.md#run-level-parallelism-lanes)). Input still arrives while it runs: a user correcting course, a second message typed before the first is answered, a channel reply, a trigger firing. Rejecting all of it is safe but hostile, because the user has to watch the run finish and retype. Appending it to `rawEvents` on arrival is worse, because it can land between a `tool_use` and its `tool_result` and break the pairing invariant that every provider enforces. This section is the admission contract that sits between those two.

#### Three admission modes

| Mode | Run in flight | No run in flight |
|---|---|---|
| **`steer`** | Queue the input for the live run. It is appended at the next [steering boundary](#steering-boundaries) and the model sees it before its next decision. | Not applicable: the steer is ineligible and `steerFallback` decides (`followup` starts a run now, `reject` returns `409 RunNotInFlight`). |
| **`followup`** | Queue the input. It opens a **new run** after the live one ends. | Start a run now. |
| **`reject`** | Refuse with `409 RunInProgress`. Nothing is queued. | Start a run now. |

"Start a run now" has one exception. When the conversation has **held** inputs from a failed run (see [§ Disposition when a run ends](#disposition-when-a-run-ends)), new input queues behind them as a followup, whatever mode it asked for, and the response is `202` with `disposition: "followup"`.

`reject` is the conservative floor and the right mode for single-client surfaces that block input while a run streams. It is also what a harness without a queue does implicitly. The other two are what make mid-run input useful.

Two modes the corpus also ships are deliberately not admission modes here:

- **Interrupt** (abort the live run and start the newest message) is `cancelRun` followed by `appendInput`. A client composes it from those two calls. It doesn't need a mode, and it throws away in-flight work, so it shouldn't be one key away.
- **Collect** (coalesce a burst of messages into one later turn) is a followup drain policy plus a surface-side debounce. See [§ The pending-input queue](#the-pending-input-queue) and [agent-orchestration § Inbound queue modes](../sub-agent-pool/agent-orchestration.md#inbound-queue-modes-channel-surfaces).

#### Choosing the mode

The mode comes from the request's `delivery` field. When that's absent, it comes from the conversation's `inputQueuePolicy.defaultDelivery`. The default depends on the surface that owns the conversation, which can set it explicitly:

- **Interactive conversations** (one person at a composer) default to `steer`. Mid-run input there is almost always a correction to the work in progress.
- **Channel conversations** default to `followup`. Several people can post into the same channel, and a new message is more often a new request than a correction to the current one. The same requester can still steer by asking for it explicitly, subject to the eligibility rules below.

Two origins override any request:

- **Trigger-origin input never steers.** A cron fire or webhook is its own unit of work, with its own provenance reminder and trust envelope ([triggers](../../surfaces/triggers/triggers.md)). Folding it into somebody else's run mixes provenance. It is always a `followup`.
- **Internal deliveries are not steering.** Background sub-agent completions and other harness-originated inputs follow their owning layer's delivery path ([agent-orchestration](../sub-agent-pool/agent-orchestration.md)). They are not admitted through this contract.

A requested steer is **eligible** only if every one of these holds. Otherwise it gets the conversation's `steerFallback`, which defaults to `followup`:

1. **A run is in flight and its admission is open.** The run is not `cancelling`, and the runtime has not closed admission at its final boundary (see [§ Closing admission atomically](#closing-admission-atomically)).
2. **The run accepts steering.** The active mode's runtime slice sets this as `runtime.acceptsSteering` (default `true`, see [modes](./modes.md)), resolved once when the run opens. A mode whose runs work to a fixed brief, such as a review mode, sets it to `false`. Harness-internal run kinds that take no user instructions at all, such as a manual compaction run, are always `false`, whatever the mode says.
3. **Same principal, unless collaboration is on.** The steer comes from the principal whose input opened the run, the same identity tool policy keys on. A different requester's input becomes their own followup run, because folding two people's requests into one run blurs whose instructions the agent is following. `inputQueuePolicy.collaborativeSteering: true` lets other principals steer too. For a sub-agent conversation, the parent that spawned it is the opener principal, so the parent can steer its own child (the `/subagents steer` control in [agent-orchestration](../sub-agent-pool/agent-orchestration.md)) and nobody else can, unless collaboration is on.
4. **No trust escalation.** The steer's [trust rank](#trust-rank-and-the-owner-verdict) is at least the rank of the run's opening input, ordered `owner > user > channel-trusted > channel-untrusted`. A `delegate` run (a sub-agent's) is compared at the rank the parent delegated to it. `trigger` input never steers, so it needs no place in the order. A run's tool authority was resolved for its opener, and a less-trusted steer would inherit it. That's the injection path this rule closes. A more-trusted steer into a less-trusted run is fine, because it gains nothing.
5. **The run can take the content.** Content that needs capabilities the run's resolved model lacks (an image into a text-only run, say) is ineligible.
6. **Nothing run-level changes.** A steer carries content only. Run-level policy (tool whitelist, mode, model, iteration cap) was resolved when the run opened and is never re-resolved mid-run. A steer request that carries `runOptions` is ineligible.

Queue capacity is checked separately. A full queue rejects the input whatever its mode or fallback (see [§ The pending-input queue](#the-pending-input-queue)).

Eligibility is decided **once, at admission**, and the response says which mode was applied. A client that asked for `steer` and got `followup` learns that from the `202` response, not later.

#### Steering boundaries

The runtime asks the Manager for pending steers at exactly three points:

1. **Run start**, before the first model call. This catches input that arrived between `appendInput` and the loop starting.
2. **After a tool batch settles**: every real and synthetic `tool_result` for the batch has been appended, and the stop checks and the next model call haven't happened yet.
3. **After a no-tool-call assistant turn**, before the natural-stop decision. If steers are pending, they're delivered and the loop continues instead of stopping. A message the user sent while the final answer was streaming gets answered in the same run. A delivered steer counts as progress for [stall accounting](../agent-runtime/README.md#termination-policy-and-stall-recovery), since it is new input, not a stall.

Nowhere else. In particular, never mid-stream, never between a `tool_use` and its `tool_result`, and never inside a parallel group.

**Delivery** means appending each drained steer to `rawEvents` as an `InputMessage` with `metadata.admission: "steer"`, `metadata.runId` set to the live run, and `metadata.inputId` linking it to its queue entry. Steers are appended in acceptance order, then the loop proceeds to the next model call. **A steer delivered after a restart, or after its run woke from a park, is checked again against its submitter's current authority first** (the same per-kind check as at [restart](#requester-authority-captured-at-open-checked-at-resume)). It may have waited hours, and wake admission re-checks only the run's requester. A steer whose submitter was revoked is withdrawn with `reason: "authority_revoked"` and its content goes back to the submitter. One whose check couldn't complete becomes a followup, and the followup rules apply. By default a boundary drains all pending steers (`inputQueuePolicy.steerDrain: "all"`). Corrections are cumulative context for the same task, and delivering them one per model call costs an extra round trip per message and delays the later ones. `"one-at-a-time"` is available for surfaces that render one answer per message.

**Deliver only if the loop will call the model again.** If the run is about to stop for another reason (iteration cap, halt signal or terminal tool, stop requested, error), the runtime does not append pending steers. Appending a message that will never be answered leaves the transcript ending on an unanswered user turn. Those steers take the [end-of-run disposition](#disposition-when-a-run-ends) instead.

#### Tool batches: a committed plan with a skippable tail

An assistant message's tool calls are the model's plan, and the harness doesn't cancel work it already started. The rules build on the order-preserving partition in [parallel-execution § Batch-level parallelism](../tool-system/parallel-execution.md#batch-level-parallelism-order-preserving-partition), where contiguous concurrency-safe calls form parallel groups and each unsafe call is a singleton serial group:

1. **The first group always runs.** There is no steering checkpoint before it. This is the progress guarantee: a stream of steers can't starve a run of tool execution, and every model turn executes at least the first step of its plan.
2. **A started call is never interrupted by a steer.** It runs to completion (or to its own timeout) and its real result is appended.
3. **A parallel group launches as a unit.** There is no checkpoint inside it, so a pending steer never skips part of a parallel group.
4. **Before each later group, the runtime checks for a pending eligible steer.** If one is waiting, every call in every remaining group is skipped. None executes, each gets a synthetic result, and the steer is delivered at the boundary right after.
5. **Each skipped call gets a synthetic result, in call order.** The result is a `tool_result` paired with the skipped call's id, with `metadata.outcome: "skipped"`, `metadata.reason: "steer"`, and the triggering `inputId`. Its content tells the model plainly that the call did not run and should be re-issued if still needed after reading the new message. It is not a tool failure. On the wire its provider error flag (e.g. `is_error`) is **false**, and the text carries the meaning. Marking it as an error would push models to retry or apologize for a failure that never happened. Inside the harness it raises no failure warnings, counts toward no error-rate accounting, and triggers no failure-driven retry.
6. **Events don't claim work that didn't happen.** A skipped call emits `tool.callCompleted` with `outcome: "skipped"` and no `tool.callStarted`, because it never started.
7. **The triggering steer is pinned.** Once a steer has caused a skip, its queue entry moves to `pinned` and can no longer be withdrawn. Skipped results are therefore always followed by the steer that caused them. Without the pin, a withdrawal between the skip and the boundary would leave the model looking at skipped calls with no explanation. If the run then stops before delivering it, the steer is converted to a followup and stays pinned, so it opens the next run. The one exception is a cancel by its own submitter (see [§ Cancellation contract](#cancellation-contract)).

Under the simpler dispatch policies in [parallel-execution § Alternatives](../tool-system/parallel-execution.md#alternatives), the same rules apply unchanged. Strictly sequential dispatch makes every call its own group, so a steer skips everything after the call in progress. Whole-batch parallel dispatch is one group, so a steer never skips anything and waits for the batch.

**A call parked on approval is not a started call.** The approval gate runs before execution. A steer from a principal who holds approval authority for that call is the user changing direction instead of answering the prompt. It resolves the pending approval as `superseded`, which is a denial: the call gets a denied result saying it was superseded by a newer message, the rest of the batch is skipped, and the steer is delivered. A steer from anyone without that authority waits for the decision like any other pending steer.

This is the one exception to rule 1. If the parked call is in the first group, superseding it means a first-group call never runs. That is deliberate: rule 1 exists so that steers can't starve a run, and a supersede can only come from someone who could have approved the call and chose to redirect instead. A denied call gets its denied result like any other, so every `tool_use` still has its result.

**Synthetic result outcomes.** Every result the harness writes in place of a tool's own carries `metadata.outcome` from one vocabulary, so the model and surfaces can tell what happened to the call:

| `outcome` | The call | Written when |
|---|---|---|
| `skipped` | never started | a steer skipped the rest of the batch (above) |
| `superseded` | never started | its approval was abandoned for a newer message; this is also a denial |
| `cancelled` | never started, or was a parked call whose `cancel` hook ran | the run was cancelled, or a wake was refused; `metadata.reason` says which |
| `interrupted` | started, with unknown effects | the process ended while it ran, or it was cut off before its park was stored |

Choose by what is known about the call's effects, not by which path wrote the result. A call the process lost while it ran is `interrupted`, even if a cancel was being finished at startup. A call parked on approval never started, so a refused wake gives it `cancelled`, never `interrupted`.

#### Closing admission atomically

The race that loses input: a steer is accepted just as the runtime decides to stop, nobody drains it, and the run ends with it still queued as a steer for a run that no longer exists. The fix is one atomic operation. At the boundary where the runtime is about to stop, it calls `drainSteering(runId, closeIfEmpty: true)`. Under the conversation lock, the Manager either returns the pending steers, so the run continues and delivers them, or, if none are pending, marks the run's admission closed and returns nothing. A steer that arrives after that is ineligible by rule 1 and gets the fallback at admission. When the run is stopping for any other reason (iteration cap, halt, stop requested), the runtime calls `closeSteering(runId)`, which closes admission unconditionally and hands any pending steers to the [end-of-run disposition](#disposition-when-a-run-ends) in the same locked step. A steer is never accepted into a run that can no longer deliver it.

#### The pending-input queue

Queued input lives with the Manager, **durably in the catalog, not in `rawEvents`**. It can't go into `rawEvents` on arrival (that would break tool pairing), and it can't live only in memory, because then a crash loses input the user was told was accepted.

**Everything about the content is settled at admission. Only the append waits.** When an input is accepted:
- its attachments are written to the attachment store, and the queue entry references them by id
- inbound screening and guardrails run, so input that would be blocked is refused at admission with `422 InputBlocked` rather than queued. Input that would start a run at once is screened at the same point, before anything is appended, and refused the same way. A blocked input is never written to `rawEvents`, whichever path it would have taken.
- the content check in steer condition 5 runs

At delivery the Manager appends the `InputMessage` with those references, and the [attachment pipeline](../context-engine/attachment-inlining.md) treats it like any other input. Nothing gets uploaded or screened twice, and a blocked input never sits in the queue looking accepted.

**Content verdicts aren't repeated at delivery.** Screening, guardrails and attachment upload judge the content, and the content doesn't change while it waits. Running a classifier again at delivery could block an input its submitter was told was accepted, for no reason they could act on. An operator who tightens a guardrail and wants queued input judged again holds or withdraws the queue; the harness doesn't screen again by itself. What is checked again at delivery is *state*: the run being delivered into (steer condition 5 depends on that run's model, so a steer moved to another run is checked again against it) and the gates in the followup drain below.

```ts
type PendingInput = {
  inputId: string
  conversationId: string
  delivery: "steer" | "followup"
  targetRunId?: string           // steer: the run it was admitted against
  content: InputContent
  trust?: TrustLevel             // as set by the surface or trigger adapter; absent for direct API callers
  principal: string              // submitter identity, as tool policy sees it
  requester: RequesterCapture    // the submitter's authority, captured at admission (see § Requester authority)
  runOptions?: RunOptions        // followup only
  requestId?: string             // the request id (Idempotency-Key header or body field), scoped to principal
  acceptedAt: number
  state: "queued" | "pinned" | "held"
  heldReason?: string            // when held: run_errored, conversation_suspended, restart_limit,
                                 // restart_manual, authority_unavailable, or the refusing gate
}
```

The queue entry is the input's only record until delivery, so it carries everything a later start needs: content references, the submitter's captured authority, and the request id. A restart reads all of it back from the catalog.

Admission publishes `input.queued {inputId, delivery, targetRunId?, position}`. From there, every accepted input reaches exactly one terminal disposition, and each one is published on the Comm Layer:

| Disposition | When | Event |
|---|---|---|
| **delivered** | Appended to `rawEvents`, as a steer at a boundary or as the opener of a followup run | `input.received` with `inputId` and `admission` |
| **withdrawn** | The submitter (or an owner) withdrew it before delivery. `pinned` inputs can't be withdrawn. | `input.withdrawn {reason: "client"}` |
| **returned** | The submitter cancelled the run it was queued against (see below) | `input.withdrawn {reason: "run_cancelled", content}` |

Two non-terminal transitions are also published: `input.converted` when an undelivered steer becomes a followup, and `input.held` when the queue is held.

The queue's size is conversation state, not an event stream. `conversation/{id}/state` carries `pendingInputs: { steer, followup, held }` counts, so a client can show a queue badge from the snapshot it already subscribes to without polling `GET /inputs`. Per [communication-layer § State vs events](../communication-layer/README.md#state-vs-events-reconcile-and-watch-on-every-resource-topic), the count is not also posted to the events topic.

**Capacity.** `inputQueuePolicy.maxPending` (default 20) bounds the queue per conversation. Past it, admission rejects with `409 InputQueueFull`. The queue never accepts input and then drops it. A channel surface that wants to summarize an overflowing burst does that before admission, so the summary is what gets admitted.

**Followup drain.** When a run ends with a disposition that starts followups, the Manager starts the next run from the head of the queue. **Starting a followup goes through every state gate a fresh `appendInput` would**: conversation lifecycle state, budgets and cost ceilings, lane admission, and the submitter's current authority (its captured `requester` is checked again, as at [restart](#requester-authority-captured-at-open-checked-at-resume)). Being accepted earlier doesn't carry approval forward, because the conditions may have changed while the input waited. Content gates (screening and guardrails) are not on this list: they were settled at admission, as above. If a gate refuses, the followup is not started and not dropped: the queue is held with that gate's reason (`input.held`) and released like any held queue. A followup whose submitter has definitely lost authority (revoked, removed) is the exception: it can never pass that gate, so holding it would block everyone queued behind it. It is withdrawn with `reason: "authority_revoked"`, its content goes back to the submitter, and the queue moves on. A check that couldn't complete because the authority service is unreachable is not a revocation. The queue is held with `authority_unavailable` and retried for the same `authorityRetryWindow` as at [restart](#requester-authority-captured-at-open-checked-at-resume). If the window runs out, that followup is withdrawn with `reason: "authority_unavailable"`, its content goes back to its submitter, and the queue moves on.

**Starting a followup is atomic with respect to recovery.** Removing the entry from the queue, appending its `InputMessage`, and recording the new run as in flight (see [§ Durable acceptance](#durable-acceptance-nothing-acknowledged-before-it-is-committed)) must look like one step to a restart. Where the queue, the in-flight record and the transcript share one store, use one transaction. Where the transcript is a separate log, write in this order: mark the run in flight with the entry's `inputId` (catalog), append the `InputMessage` carrying that `inputId` (transcript), then remove the entry (catalog). Recovery that finds an in-flight record whose `inputId` already appears in `rawEvents` treats the input as delivered and the entry as removed. If the `inputId` is not in `rawEvents`, the run never opened: recovery clears the in-flight record and the entry stays queued. A crash at any point leaves the input either queued or in a run that restart recovery continues, never neither and never both.

**Drain policy.** The default is `inputQueuePolicy.followupDrain: "one-at-a-time"`, so each followup opens its own run and run boundaries match requests. `"all"` coalesces consecutive followups that share a principal, a trust rank **and a grant** (`requester.authSource`) into one run. A run carries one requester capture, so it must not merge inputs that arrived under different grants. If it did, the run would act under one grant for both, and revoking the other grant would no longer stop its input. Each stays its own `InputMessage` with its own provenance and is never concatenated into one text.

#### Disposition when a run ends

| Run outcome | Undelivered steers | Queued followups |
|---|---|---|
| `completed`, `bounded` | Converted to followups, ahead of existing followups (they were accepted earlier) | Start the next run |
| `cancelled` | The cancelling principal's own inputs are **returned**. Everyone else's are converted to followups. | The canceller's are returned. Others start the next run. |
| `errored` | **Held** | **Held** |
| `errored` by restart (`run_orphaned`), continuation admitted | Re-checked and delivered into the continuation (see [§ Queued input after a restart](#queued-input-after-a-restart)) | Start after the continuation, in acceptance order |
| `errored` by restart, continuation refused (or a wake refused) | Refused requester's: **withdrawn**. Others': converted to followups | Refused requester's: **withdrawn**. Others' start the next run |
| `errored` by restart, `manual` or `restart-limit` | **Held** | **Held** |

The cancel rule follows from what a stop means: a stop withdraws the canceller's own queued work and nobody else's. Returned inputs carry their content in the `input.withdrawn` event, so an interactive surface can restore them to the composer. `cancelRun` accepts `pending: "keep"` to convert the canceller's own inputs to followups instead.

**When the conversation itself changes state**, the queue goes with it, whether or not a run is in flight:
- **Archived or deleted:** every pending input is withdrawn with `reason: "conversation_closed"`, and its content goes back to its submitter on the `input.withdrawn` event. There is no run left to deliver into.
- **Suspended:** every pending input is held with `heldReason: "conversation_suspended"`. Resuming the conversation doesn't release them on its own. They are released like any held queue.

Held inputs are not started automatically. A run that just failed is likely to fail again (provider outage, bad credentials), and a crash loop must not work through the queue one failure at a time. A restart is different: the process stopped, not the work, so an interrupted run whose continuation is admitted does not hold the queue. The [crash-loop limit](#crash-loop-limit) is what protects the queue from a run that keeps killing the process. Held inputs are released by a [`continue`](#continue-resuming-a-failed-run-without-new-input), or by the next new input on the conversation. On a new input they drain first, in acceptance order (held steers as followups, since the run they targeted is gone), and the new input queues behind them.

### Continue: resuming a failed run without new input

A run that errored (provider outage, a crash that orphaned it) usually just needs to be tried again from where it stopped. Making the user type "continue" puts a fabricated instruction into the transcript that the model reads as content. A **`continue`** input resumes without that.

`continue` is an input kind on `appendInput` with no content. It is admitted only when no run is in flight. It **opens a new run** with a fresh run id, and that run's first entry is a `custom` marker instead of an `InputMessage`:

```json
{
  "type": "custom",
  "customType": "run_continued",
  "metadata": {
    "runId": "<new runId>",
    "continuesRunId": "<runId being resumed>",
    "cause": "request",              // "request" (a caller sent it) or "restart" (restart recovery sent it)
    "requestedBy": "<principal>",    // the caller; for cause "restart", the harness
    "actingAs": "<principal>"        // whose authority the continued run carries (the chain's opener)
  }
}
```

The runtime is then invoked against the current head, which is the ordinary stateless replay from [agent-runtime § Resumption](../agent-runtime/README.md#resumption-stateless-replay-from-rawevents). Nothing new is needed in the runtime.

**The restart notice.** When `cause` is `restart`, the [Context Engine](../context-engine/) renders the marker as a short harness notice in the assembled view, at the position of the marker: the process restarted while this work was in progress, calls marked `interrupted` may or may not have taken effect, and the agent should inspect current state (files, external systems, its own sub-agents) before repeating anything, then continue the task. This is the "inspect current state and continue" instruction. It is authored by the harness, carries no user trust, and is never appended as an `InputMessage`, so the model can't mistake it for something a person typed and the transcript doesn't claim a person typed it. Chat surfaces hide it, as they hide other markers. A `continue` with cause `request` gets no notice: the person who sent it knows why.

**Why a new run, not reopening the old one.** Terminal runs are immutable: their outcome, terminal reason, and cache validator are stable forever (see [§ Cache validators for derived run resources](#cache-validators-for-derived-run-resources)). Reopening an `errored` run would flip it back to `open` and break every client that cached it or filtered on it. The link lives on the new run (`openedBy: "continue"`, `continuesRunId`), and a chain of continues is a chain of links.

**What can be continued.** The conversation's latest run must have outcome `errored`, `cancelled`, or `bounded`. A `completed` run has nothing to continue and returns `409 NothingToContinue`. The exception is when held inputs exist, and then the `continue` releases them. The [authority check](#requester-authority-captured-at-open-checked-at-resume) comes first: a `continue` that fails it is refused with `403` and releases nothing. A run in flight returns `409 RunInProgress`, because a continue is never a steer.

**Repair the head before the first model call, never re-dispatch.** A crash can leave an assistant message whose tool calls never got results. Each unpaired call gets a synthetic result with `metadata.outcome: "interrupted"`, saying the call did not complete and its effects are unknown, so the model should check state before retrying. The call is **not** run again: it may already have had side effects, which is the same rule as [agent-runtime § Resumption](../agent-runtime/README.md#resumption-stateless-replay-from-rawevents). Partially streamed assistant text was never appended, per [cancellation hygiene](../agent-runtime/README.md#cancellation-hygiene), so there's nothing to stitch. If, ignoring markers, the head is an assistant message with no tool calls, the model has nothing to answer. The continue then releases held inputs if there are any, and otherwise returns `NothingToContinue`.

**Held inputs.** Held steers are delivered at the continued run's first boundary, because they were meant for this work. Each one is first checked again against steer conditions 2–6 for the continued run, since the person sending `continue` may not be whoever sent it, and against its submitter's current authority, as for any [delayed delivery](#steering-boundaries). A steer that fails the check becomes a followup. Held followups queue after the continued run.

**Authority.** The continued run inherits the trust class, principal and [captured requester](#requester-authority-captured-at-open-checked-at-resume) of the original opener of the chain. A continue makes the agent act again with that authority, so the test is **identity, not rank**. Only the chain's opener principal, or an owner (a sender whose verdict re-resolves to `true` now), may send it. Anyone else gets `403`, including collaborators who may steer the run. Steering adds instructions to someone else's run. Continuing revives their authority. An owner who sends a continue does not substitute their own authority: the continued run still acts as the chain's opener, and the opener's captured authority is checked again exactly as at restart. If it no longer holds, the continue is refused with `403 RequesterNotAuthorized`, and the owner can send new input of their own instead. Restart recovery's continue is sent by the harness and passes the same check. Run options are inherited from the run being continued. The caller may override the model (switching models after a provider failure is the commonest reason to continue) and may narrow the tool whitelist, never widen it: a `toolWhitelist` is intersected with the inherited one, as for any run. The caller may also send `maxIterations`, which sizes the fresh budget a requested continue gets (see **Budget** below), within the operator's maximum like any run's cap. The harness never silently drops a run option a caller sent.

**Later continues check the opener, not the sender.** Every link in a chain acts as the chain's opener. So every authority test on a continued run uses the opener: who may continue it again, who may cancel or pause it, and the opener principal in steer condition 3. That is the `actingAs` of its `run_continued` marker, also carried on its in-flight record and then on `state.lastRun`. `requestedBy` records who asked, for audit and display, and grants nothing. If an owner continues someone else's run, the next continue still belongs to the original opener, or to an owner.

**An unknown opener refuses.** The opener of the latest run comes from `state.lastRun` (see [§ Durable acceptance](#durable-acceptance-nothing-acknowledged-before-it-is-committed)), which a conforming harness always has. If it's missing (a run from before this record existed, or a store migrated without it), there is no capture to check. A continue is then refused with `403 RequesterNotAuthorized` and `reason: "no_requester_capture"`, as restart recovery refuses a run with no capture. The harness never assumes the opener was the local caller or the owner. Held inputs stay held, and the next new input releases them. Anyone who still wants the work done sends new input under their own authority. Keep the latest run's capture durably, not in a bounded cache: a cache that forgets turns a routine Retry into this refusal.

**Budget.** A continue with cause `request` is a new attempt that a person chose, so it gets a fresh iteration budget: the caller's `maxIterations` if it sent one, otherwise the cap the continued run had. A continue with cause `restart` **inherits what is left of the chain's budget**: iterations are counted across every restart-caused link since the chain was last opened by input or by a requested continue. Graceful restarts aren't counted toward the crash-loop limit, so a fresh budget at every deploy would let a runaway run live forever. Cost ceilings and conversation budgets apply as to any run.

**Who sends it.** A surface's Retry control, a person, or [restart recovery](#restart-recovery) (which covers sub-agent conversations too, per [sub-agent-pool § Orphan recovery](../sub-agent-pool/README.md#orphan-recovery-after-gateway-restart)). Never the runtime itself: the runtime does no implicit retry ([agent-runtime § Resumption](../agent-runtime/README.md#resumption-stateless-replay-from-rawevents)), and `continue` keeps it that way by making the retry an explicit, attributable input.

### Cancellation contract

Cancellation crosses three layers — Conversation Manager → Agent Runtime → (transitively) Tool System and Sub-Agent Pool. The contract that ties them together:

**1. Caller invokes `Manager.cancelRun(conversationId, runId)`.**
- Manager verifies the runId matches `state.currentRunId`. If not, returns `RunNotInFlight`.
- Manager checks **cancel authority**. A run may be cancelled by the chain's opener principal, by an owner (verdict `true`, re-resolved now), and, for a sub-agent run, by the parent that spawned it (parent cancel). Anyone else gets `403`. `collaborativeSteering` does not widen this: it lets others redirect a run, not stop someone else's. In a shared channel, the owner is the stop button for a runaway run. Pause, resume and the `resume` signal use this same set, resolved when the call arrives.
- Manager flips `state.runStatus` from `running` (or `awaiting-approval`) to `cancelling` *(transient state, not in the public enum — internal to the Manager between cancel signal and runtime confirmation)*.
- Manager closes the run's steering admission, so later steers get their fallback, and applies the cancel row of [§ Disposition when a run ends](#disposition-when-a-run-ends) to the run's pending inputs. The canceller's own inputs are returned (or kept, with `pending: "keep"`), and everyone else's become followups. A `pinned` steer is returned too if the canceller sent it. The skipped results it left in the transcript are followed by the `run_cancelled` marker, which explains them.
- Manager fires the `AbortSignal` previously handed to the runtime.

**2. Runtime responds per [agent-runtime § Cancellation hygiene](../agent-runtime/#cancellation-hygiene):**
- Stop reading from the Pool's event stream; the Pool tears down the upstream model call.
- Discard partial assistant message accumulation — never append a half-streamed message.
- Cancel any in-flight tool calls (signal pass-through; force-kill after grace period if the tool doesn't honor it).
- For any in-flight sub-agent invocations, propagate cancel through the Sub-Agent Pool (see [sub-agent-pool § Cancellation propagation](../sub-agent-pool/#cancellation-propagation)).

**3. Runtime appends a cancellation marker to `rawEvents`** under the conversation's write lock:

```json
{
  "type": "custom",
  "customType": "run_cancelled",
  "id": "...",
  "parentId": "<last entry id>",
  "metadata": {
    "runId": "<runId>",
    "iteration": <int>,
    "reason": "<user-cancel | parent-cancel | deadline | budget | idle-timeout>",
    "cancelledAt": <ts>,
    "terminalReasonCategory": "externalCancellation",
    "terminalReasonBounded": null,
    "terminalReasonDetail": null
  }
}
```

This marker is what makes the run derivable as `outcome: "cancelled"`. Without it, derivation can't tell a cancelled run apart from an open one whose runtime crashed.

The three flat `terminalReason*` fields are the standardized marker-side encoding of the structured terminal reason (see [§ Terminal reason (derived enrichment)](#terminal-reason-derived-enrichment)) and apply equally to `run_errored`, `run_bounded`, and `run_orphaned` markers. All three fields are **optional**: transcripts written before this revision omit them and remain valid — derivation falls back to the legacy mapping. The marker-side encoding is deliberately flat (matching deployed persistence); the nested representation exists only on the derived `Run` resource.

**4. Runtime emits `turn.cancelled` on the Comm Layer event topic, then returns.**

**5. Manager observes the runtime return**, transitions `state.runStatus` from `cancelling` to `cancelled` (the public enum value), clears `state.currentRunId`, and publishes the state change.

**Edge cases:**

- **Cancel during `awaiting-approval`.** The call is parked on a permission decision. `cancelRun` resolves the pending decision as `denied-cancelled` (so the call gets a `cancelled` result), and the run closes with the `run_cancelled` marker. No runtime needs to be running for this: see the next case.
- **Cancel of a recovering run** (restart recovery deferred, see [§ Requester authority](#requester-authority-captured-at-open-checked-at-resume)). Same as a parked run: no runtime is involved. Unpaired calls get `interrupted` results, then `run_cancelled` is appended.
- **Cancel of a parked run.** There is no live runtime to signal. The Manager runs each parked call's `cancel` hook (see [§ Parked runs](#parked-runs-durable-waits)), appends a `cancelled` result for each parked call, then the `run_cancelled` marker, under the conversation lock. Later groups of the batch get no results: the run ends after the batch, and every `tool_use` that started has its result.
- **Process shutdown is not a cancel.** A graceful stop aborts running work but does not write `run_cancelled`, because nobody asked for the work to stop and it will be continued after the restart. See [§ Graceful shutdown](#graceful-shutdown).
- **Cancel after model call completed but before tool dispatch.** The assistant message is fully formed; append it normally, then append the `run_cancelled` marker. Don't drop the assistant message — it's a real thing the model said, and `rawEvents` is the unedited record.
- **Cancel mid-tool-result trim.** The `ToolResultTrim` checkpoint write is not part of `rawEvents`; it's an Engine-owned `derivedEvents` entry. Cancel it normally; it can be rewritten on resume.
- **Double cancel.** Idempotent. Second `cancelRun` returns the existing cancelled state without re-firing the signal.
- **Cancel of a run that has already terminated.** Returns `RunAlreadyEnded(outcome)` — no-op, not an error.
- **Cancel propagation from parent.** If the parent conversation cancels and this conversation is a sub-agent run, the Sub-Agent Pool delivers the cancel here as a parent-initiated `cancelRun` with `reason: "parent-cancel"`.

The cancellation marker entry in `rawEvents` is what makes everything else derivable. Skipping it is the most common implementation bug; the run becomes indistinguishable from an open run whose process died.

### Restart recovery

<a id="resumption-after-restart"></a>

A process restart is not a failure of the work that was in progress. The conversation, its transcript and its queue are durable, and the runtime is stateless, so almost everything needed to carry on is already on disk. A restart loses only the in-memory loop and whatever a running tool was doing at the time. Restart recovery closes the interrupted run honestly and continues it once, under the authority it was started with. It also stops a run that keeps killing the process.

#### Durable acceptance: nothing acknowledged before it is committed

Recovery can only resume what was written down. These rules make accepted input survive:

- **`appendInput` responds only after its effect is durable.** A `201` means the opening `InputMessage` is appended and the run is recorded as in flight. A `202` means the queue entry is committed. If the client never got a response, it retries with the same request id (see [§ Request ids](#request-ids-deduplicate-submissions-across-restarts)).
- **A run is recorded as in flight in the same step that opens it.** The in-flight record (below) is written together with the opening entry, by the same atomicity rule as a [followup start](#the-pending-input-queue). Hooks, attachment work and runtime start-up all come after that. An input that will start a run is never persisted in a form recovery can't find: either nothing was acknowledged, or the run is recorded.
- **Commands and triggers that open runs follow the same rule.** A slash command or a trigger fire that ends in a run records the run when it opens, not when the runtime first reports progress.

**The in-flight record.** While a run is open, the conversation header in the catalog carries:

```ts
state.inFlight?: {
  runId: string
  inputId?: string               // the queue entry that opened it, when it was a followup
  processEpoch: string           // the process lifetime that opened, last resumed, or last woke the run
  requester: RequesterCapture    // see § Requester authority
  openedBy: "input" | "continue"
  continueCause?: "request" | "restart"
  resumeScope?: string           // the operator token in force when the run opened (see § Resume scope)
  shutdown?: { at: number }      // set by a graceful shutdown; informational: whether the lifetime closed decides crash vs graceful
}
```

This is private harness state. It never goes into `rawEvents` or the assembled view, and it reaches the public run resource only through the derived fields in [§ Run record shape](#run-record-shape-derived). It is cleared when the run reaches a terminal entry, except for its `requester`, which moves to `state.lastRun: {runId, requester}` and stays there until the next run opens. A [`continue`](#continue-resuming-a-failed-run-without-new-input) can only target the conversation's latest run, so this one capture is all a later continue needs. It names the chain's opener, because a continued run's in-flight record carries the opener's capture, never the sender's. `state.lastRun` is private in the same way as the in-flight record.

**Process lifetimes.** Each process start writes a lifetime record (`processEpoch`, start time, version) to the catalog, and a clean shutdown closes it. If a predecessor's lifetime is still open at startup, that process ended unexpectedly. Recovery uses this to tell a **crash**, which counts toward the [crash-loop limit](#crash-loop-limit), from a **graceful restart**, which doesn't. It also stops an in-flight record that belongs to a sibling process still running against the same store from being taken for an orphan: only records whose `processEpoch` belongs to an ended lifetime are recovered. A host that runs several processes against one store needs this, and there an unclosed lifetime is not proof of death: the sibling may be alive on another machine. So each lifetime holds a **lease** that it renews by heartbeat. A lifetime counts as ended when it is closed, or when its lease has expired. A process that loses its lease stops admitting work and exits, so two processes never both think they own a run. Recovering a conversation re-stamps its in-flight record under the conversation lock, so if two survivors race to recover the same crashed sibling's runs, one wins and the other finds nothing to do. For a single-process host this costs one row.

#### Graceful shutdown

A planned stop (a deploy, an update, `SIGTERM`) does as little as it can and leaves the rest to startup:

1. **Fence admission.** New `appendInput`, signal, pause and resume calls get `503 ShuttingDown` with `Retry-After`, and the client (or the webhook sender) retries with the same request id against the next process. Timers and wake sources stop firing.
2. **Mark in-flight runs.** Set `state.inFlight.shutdown` on every running run. Parked runs need nothing, because they are already durable and hold no process.
3. **Abort running work** through the runtime's [cancellation hygiene](../agent-runtime/README.md#cancellation-hygiene). Partial streams are discarded, running tools and sub-agents are signalled, and anything still running after a short grace (a couple of seconds) is killed. **Do not write `run_cancelled`.** Nobody asked for this work to stop, and it will be continued.
4. **Drain accepted writes** (transcript appends, queue commits) within the shutdown deadline, then close the process lifetime.

Don't wait for runs to finish. A long model stream or tool call would hold up a deploy for minutes, and the restart continues the run anyway.

#### Startup: recovering each conversation

Recovery runs per conversation, before that conversation accepts new input. A sub-agent conversation is recovered **after** its parent, because its recovery action depends on whether the parent's chain is still recoverable ([sub-agent-pool § Orphan recovery](../sub-agent-pool/README.md#orphan-recovery-after-gateway-restart)). Input that arrives for a conversation still being recovered is accepted and queued behind the continuation, so nothing is refused for arriving early. Other conversations aren't held up.

For each conversation whose header has an in-flight record from an ended lifetime and no live owner:

1. **Run that never opened.** If the record names an `inputId` that is not in `rawEvents`, clear the record. The input is still queued. Nothing else to do.
2. **Parked run.** If `state.runStatus` is `parked` or `awaiting-approval`, leave it parked: re-arm its timers, re-publish any approval prompt, and update the record's `processEpoch`. Timers and deadlines that came due while the process was down fire now, through the ordinary wake admission. A run that was mid-wake when the process stopped (status back to `running`) is not a parked run. It is an interrupted run (step 4). A park whose wake source did not survive (a source that lived only in memory) is woken with reason `source_lost`, and its tool decides the result. Apart from that, no model request and no tool code runs at startup for a parked run.
3. **Run that was cancelling.** Finish the cancel: append `run_cancelled` with the original reason and apply the cancel disposition. The run is not continued.
4. **Interrupted run.** The run was running. Decide its recovery action (next section). Then, under the conversation lock:
   - give every tool call without a result an `interrupted` result. This is the repair a [`continue`](#continue-resuming-a-failed-run-without-new-input) would do. Doing it here means the interrupted run closes with every `tool_use` paired.
   - append `run_orphaned` with `{runId, lastSeenAt, recoveredAt, cause: "crash" | "shutdown", recovery: {action, reason?}}`. The run derives as `outcome: "errored"`, with `errorDetails.class: "run_orphaned"` and `terminalReason.category: "failure"`. The outcome enum deliberately has no `orphaned` value, because adding one would break existing outcome filters.
   - if the action is `continued`, append the `run_continued` marker (cause `restart`) in the same locked step, and write the continuation's in-flight record.
   - otherwise set `state.runStatus = "idle"`, clear the in-flight record, and apply [§ Queued input after a restart](#queued-input-after-a-restart).
5. **Report lost background work.** Background processes and jobs that the [execution environment](../../backends/execution-environments/README.md#long-running-processes-one-supervised-registry) started for this conversation, and that did not survive the process, are reported once through their ordinary completion notification, with outcome `lost`. This applies whatever the run's recovery action, and to runs that had already finished. Without it, a model holding a background task id waits forever for an exit that will never be announced.
6. **Publish** `run.recovered {runId, action, reason?, continuedRunId?}` and the state change. Start the continuation's runtime once lane admission allows. Continuations take a dedicated global `recovery` lane with bounded concurrency (see [parallel-execution § Run-level parallelism](../tool-system/parallel-execution.md#run-level-parallelism-lanes)). A host that restarts with hundreds of interrupted runs works through them steadily, and that backlog can't starve new interactive or scheduled runs. Per-conversation order is unchanged: each conversation's queue still waits behind its own continuation.

Each in-flight record is consumed once. A second restart in the middle of step 4 finds either the old record (nothing was written yet) or the continuation's record, never both. So an interrupted run can't be continued twice.

#### Which interrupted runs are continued

| Run chain opened by | Recovery action |
|---|---|
| A person or API client (`user`, `owner`), or a channel sender | `continued`, under the captured requester, if every check below passes |
| A trigger (a scheduled fire, a webhook) | `trigger-policy`. The run is closed and its trigger source decides what to do, by its own retry and catch-up rules ([scheduling](../../surfaces/triggers/scheduling.md#persistence-and-deterministic-restart)). Scheduled work keeps its trigger ownership. It is never turned into an operator's resume, and never continued with an operator's authority. |
| A sub-agent's parent (`delegate`) | Per [sub-agent-pool § Orphan recovery](../sub-agent-pool/README.md#orphan-recovery-after-gateway-restart). In-process children are continued under their parent's delegation. Remote children follow their transport adapter. |

A `continue` with cause `restart` belongs to the chain it continues, so a chain opened by a person stays a person's chain however many restarts it goes through.

A run gets `continued` only if all of these hold. They are checked in this order:

1. **Policy.** `restartRecovery.autoContinue` is on for the conversation. It defaults to `true`. A host that wants a person to review every restart sets it to `false`, and the action is `manual`.
2. **Scope.** The [resume scope](#resume-scope) matches.
3. **Crash loops.** The [crash-loop limit](#crash-loop-limit) has not been reached.
4. **Authority.** The [requester's authority](#requester-authority-captured-at-open-checked-at-resume) still holds.
5. **Gates.** The conversation is `active` (not suspended, archived or deleted), and the run passes the gates a fresh run would: budgets, cost ceilings, and a resolvable model.

A failed check is recorded on the `run_orphaned` marker as its action (`manual`, `scope-changed`, `restart-limit`, `refused`) and reason. A failed gate in check 5 is `refused`, with that gate's reason. Nobody has to guess why a run didn't resume: the surface shows the reason, and a person can still send a `continue` or new input.

#### Trust rank and the owner verdict

Admission and recovery compare inputs by **trust rank**: `owner > user > channel-trusted > channel-untrusted`. Rank is derived, never stored, and it is not the same thing as the `TrustLevel` an input carries ([triggers § trust levels](../../surfaces/triggers/triggers.md)). Two things decide it.

**Owner is a verdict, not a trust level.** An input ranks `owner` only when its sender verdict ([permissions § Sender identity](../tool-system/permissions.md#sender-identity-whose-turn-is-it)) is `true`. No trust level makes a sender an owner. A sender whose verdict is `false` or `null` ranks by trust level like anyone else.

**Otherwise the trust level maps to a rank:**

| Input's `TrustLevel` | Rank |
|---|---|
| `system`, `user-direct`, or absent (a direct API caller) | `user` |
| `known-party` | `channel-trusted` |
| `unknown-party`, or anything unrecognized | `channel-untrusted` |
| `user-deferred`, and any trigger-origin input | not ranked. This is trigger class: it never steers and is never compared. |

`system` ranks as `user`, not above it. Its origin doesn't give a harness-authored input owner powers. Anything unrecognized falls to the bottom, so a new trust level fails closed until it is mapped.

**The non-owner rank** is the rank computed from the trust level alone, ignoring the verdict. Use it where a change in ownership must not read as a change in trust. Restart recovery's access check is the case that matters. A demoted owner's continuation compares non-owner rank (`user` against `user`), so it passes. It then runs under the re-resolved verdict, which is no longer owner, so control-plane tools are denied. Comparing full rank would refuse that continuation outright. Copying the old verdict would let it keep owner powers. Neither is right.

**Delegates** take the rank the parent delegated, which is at most the parent chain's rank, and they inherit the parent chain's verdict.

#### Requester authority: captured at open, checked at resume

A continuation is the harness acting with nobody present, so the main security question is whose authority it carries. The answer: **exactly the authority of whoever asked for the work, as that authority stands now. If that authority no longer holds, the continuation doesn't run.**

**Capture at open.** Every input carries a `RequesterCapture`. It is recorded at admission (on the queue entry, or on the in-flight record when the input starts a run at once) and copied to the in-flight record when a queued input's run opens:

```ts
type RequesterCapture = {
  principal: string              // who, as tool policy sees it
  trustLevel: TrustLevel         // as carried by the input; rank is derived from it plus the verdict (§ Trust rank)
  originSurface: string          // interactive | channel:<kind> | trigger:<source> | delegate | embedded
  authSource: {                  // the grant the request arrived under: a handle, never a secret
    kind: "session" | "api-key" | "channel-binding" | "trigger" | "delegation" | "embedded"
    ref: string                  // e.g. API key id, channel binding id, trigger id; for a delegation, the parent
                                 // conversation and run *chain* (not run id: a restart gives the parent a new run id)
  }
  ownerVerdict: boolean | null   // the tool-policy sender verdict at admission; null = could not be resolved
}
```

Capturing at open, not at shutdown, is what lets a **crash** resume. If the capture were written only during graceful shutdown, no crash-interrupted run would have one.

**Check at resume.** Before a continuation is admitted, the Manager checks the capture against current state. The check has **three outcomes**. Keep them apart:

- **Holds:** continue. A re-resolved verdict of `null` counts as *holds*. It is a definite answer, "no owner claim", exactly as on the live path: the control-plane deny rung doesn't fire and the ordinary gates apply. An embedded host, or a channel with no owner mapping, gives `null` on every turn. Treating `null` as a failure would refuse every restart on exactly the hosts most likely to run unattended.
- **Revoked:** refuse. This is a definite no.
- **Couldn't complete:** the identity service or channel directory didn't answer. Defer (below), and refuse only if the deferral window runs out.

What is checked:

- **The principal** still exists and is not disabled. This doesn't apply to `embedded`, which has no principal store.
- **The grant behind `authSource`** has not been revoked. Each kind has its own revocation test:

  | `authSource.kind` | Revoked when |
  |---|---|
  | `session` | The account behind the session is disabled, or the session was explicitly revoked (signed out everywhere, device removed). A session token that simply expired has **not** been revoked: check the grant behind the credential, not whether the bearer token is fresh, so a token that lapses overnight doesn't strand every interrupted run. |
  | `api-key` | The key is revoked or deleted. |
  | `channel-binding` | The binding is removed, or no longer maps this sender to this principal. |
  | `trigger` | The trigger is deleted or disabled. Trigger runs aren't auto-continued anyway; this covers their queued followups. |
  | `delegation` | The parent's run chain was refused, cancelled, or closed with its conversation, or it is itself deferred. In the deferred case the child defers too (see below). |
  | `embedded` | The host's current configuration no longer allows embedded input for this conversation (for example, the conversation was detached from the host). The restarted host process *is* the authority. There is no separate grant to revoke. |

- **Access.** The principal still has access to this conversation, at the captured **[non-owner rank](#trust-rank-and-the-owner-verdict)** or better.
- **The sender verdict** is **resolved again** from the principal, and `ownerVerdict` is never copied forward. A demoted owner passes the access check and runs without owner powers. A delegation inherits the parent chain's re-resolved verdict, since the principal of a delegation is a conversation, not a person.

**"Unreachable" is not "revoked".** If the check can't complete, recovery is **deferred**, not refused. An outage must not permanently discard work that would have passed the check a minute later. A deferred run has a defined state:

- **Status.** The run stays **open**, with `state.runStatus = "recovering"`. Recovery hasn't written `run_orphaned` yet. Like a parked run, it holds no runtime and no lane slot. `getRun` shows it as `open`, with `recovery: {status: "deferred", reason, nextAttemptAt}`, and the same object is published on the conversation state.
- **Retry.** The check is retried with backoff for `restartRecovery.authorityRetryWindow` (default 10 minutes). If it holds, recovery carries on at startup step 4 with `continued`. If the window runs out, it carries on with `refused` and reason `authority_unavailable`.
- **Input.** Admission treats a recovering run as in flight. Steers wait and are delivered into the continuation if it is admitted. Followups queue.
- **Cancel** works without a runtime, as for a parked run. Unpaired calls get `interrupted` results, then `run_cancelled` is appended, then the cancel disposition applies.
- **Children** of a recovering parent defer with it, and they are decided after it.
- **Restart during the deferral.** The run is still recorded in flight under an ended lifetime, so startup simply makes the decision again.

A missing capture is not an outage. It refuses at once.



**Refuse, never substitute.** The continuation is refused when a check comes back *revoked*, when a deferral's window runs out, and when the run has no capture at all (it was opened before this revision, or by a path that didn't record one). The marker gets `recovery.action: "refused"` with a reason (`requester_revoked`, `access_removed`, `no_requester_capture`, `authority_unavailable`, …), and the refusal is visible in the conversation. The refusal is about one requester, so it doesn't hold anyone else's work (see [§ Queued input after a restart](#queued-input-after-a-restart)). The harness **never** falls back to the conversation owner, an operator, or the process's own identity. Restarting the process doesn't let a shared conversation's owner take over someone else's interrupted request, and a crash can't make a revoked grant usable again. Anyone who still wants the work done sends new input under their own authority.

This is the restart-time half of the [sender-identity rule](../tool-system/permissions.md#sender-identity-whose-turn-is-it) in tool permissions: tool policy keys on who sent the input, and a continuation is that sender's input, not the harness's. The continued run's tool policy is evaluated against the re-resolved verdict, exactly as if the opener had sent the continue themselves.

The live path and resume treat `null` the same way: it is a definite "no owner claim" in both. They differ on checks that can't be answered. On the live path every check completes, because the requester is present and authenticated on the request. At resume, a check that can't complete defers and then refuses, and a missing capture refuses at once, because no live requester is there to stand behind the work.

#### Crash-loop limit

Some work kills its process every time: a tool that runs out of memory, a parser that crashes on one file, a model output that hits a runtime bug. Without a bound, every restart continues that work, it crashes again, and the queue behind it never moves.

- **Only crashes count.** A crash interruption is one whose process lifetime ended unexpectedly. Graceful restarts don't count, so a nightly deploy doesn't end a long task on day five. They don't reset the count either: if they did, crash, deploy, crash would never reach the limit. Only progress, or a `continue` a person requested, resets it.
- **The count is per run chain, and it is derived.** `crashRestarts` is the number of consecutive crash interruptions of the chain **with no progress** between them, including the crash being recovered now. Progress means one full iteration completed in a continued run: a model turn appended **and** its whole tool batch settled, or a natural stop. Recovery's own entries (`interrupted` results, `run_orphaned`, `run_continued`) are not progress. Neither is a model turn on its own: if the model reissues the call that crashed and the process dies inside it, that crash counts. Because the count is derived from `rawEvents`, it survives the crash it is counting, and nothing has to be persisted before the work starts. Progress resets the count for crashes *after* it, not for the crash that interrupted the run that made it: progress, crash, continue, crash counts 2.
- **Every run that was in flight counts the crash.** The harness can't tell which run killed the process. A well-behaved run sharing the process with a crashing one makes progress between crashes, so its count resets.
- **At the limit.** When `crashRestarts` reaches `restartRecovery.restartLimit` (default **5**), the run is not continued. It closes with `recovery.action: "restart-limit"`, the queue is held with `restart_limit`, and an alert goes to [observability](../../cross-cutting/observability/). The alert names the tool calls that were in flight at each crash, since those are the usual suspects. A limit of `1` turns off automatic continuation after any crash; graceful restarts are still continued. A person can always send a `continue`. One with cause `request` resets the count, because a person chose to try again.
- **Sub-agents.** The limit applies per conversation, so a child conversation that crash-loops stops on its own, and its parent is woken with the failure.

#### Queued input after a restart

The pending queue lives in the catalog, so it survives untouched. What happens to it depends on the recovery action:

- **`continued`.** Steers that targeted the interrupted run are checked again against steer conditions 2–6 for the continuation, and against their submitter's current authority, and delivered at its first boundary, because they were meant for this work. A steer that fails the check becomes a followup. Followups start after the continuation, in acceptance order. Each one goes through every gate, including its own submitter's current authority. A queued input never runs under the interrupted run's requester, and the continuation never runs under a queued input's.
- **`trigger-policy`.** The trigger owns the retry, and the conversation hasn't failed, so the queue is treated as after a completed run: steers become followups, and followups start.
- **`refused`.** The refusal is about one requester, so it affects only that requester's inputs. This applies the [revoked-followup rule](#the-pending-input-queue) to the whole queue. The refused requester's own queued inputs are withdrawn with `reason: "requester_refused"`, and their content goes back to them. Everyone else's steers become followups, and the followups start, each through its own gates and its own submitter's current authority. If the queue were held instead, nobody could release it: everyone else gets `403` on `continue`, and an owner's `continue` is refused because the chain's authority is gone.
- **`manual`, `restart-limit`.** Held, with `restart_manual` or `restart_limit`. The problem here is the run or the conversation's policy, not one person's authority. The queue is released like any held queue: by a `continue` that passes the chain-authority check, or by the next new input.
- **`scope-changed`.** Withdrawn with `reason: "restart_scope_changed"`, and the content goes back to its submitters (see below).

A queue with no interrupted run (the conversation was idle, or its run was parked) is left as it is. Its entries start when they would have started anyway.

#### Resume scope

An operator sometimes stops work on purpose: a bad deploy that was doing damage, a rollback, a migration. Continuing everything on the next start would undo that decision. `restartRecovery.resumeScope` is an opaque token that the operator or supervisor sets, typically one per deployment. Every in-flight record and queue entry stores the token that was in force when it was created.

At startup, a run or queue entry is not resumed if its token differs from the current one, or if it has no token while one is set. The run closes with `recovery.action: "scope-changed"`. Queue entries are withdrawn with `reason: "restart_scope_changed"`, so their submitters see that their input did not run and why. Parked runs are judged the same way, and a parked run from another scope is cancelled. Without a configured token, every restart resumes as described above. Changing the token is how an operator says that stopping the work means it stays stopped.

#### Request ids: deduplicate submissions across restarts

A client that sent input just before a restart doesn't know whether it landed. Retrying blindly duplicates the input, and not retrying may lose it. So every submission carries a **request id**, and the Manager deduplicates on it.

- **Spelling.** On HTTP, the `Idempotency-Key` header or `requestId` in the body. If a request has both, they must match (`400` otherwise). In-process callers pass `requestId` on `appendInput`.
- **Surfaces derive their own.** Redelivery then dedupes without the client's help: channel adapters derive the id from the platform message id, webhook ingest from the delivery id, scheduled fires from `(triggerId, scheduledFireTime)`, and sub-agent spawns from the parent's `(runId, toolCallId)`.
- **Scope and durability.** The id is scoped to the submitting principal and the conversation. It is stored in the catalog in the same commit as the input's effect (the queue entry, or the opening entry and in-flight record), never only in memory. A key cache that a restart wipes dedupes nothing at exactly the moment it matters.
- **Checked first.** The lookup runs under the conversation lock, before any other admission step, so two concurrent retries can't both pass it.
- **Same answer every time.** A repeat with the same body returns the original response (the same `inputId`, the same `runId` if it started one, the same disposition), whatever has happened since: the input may have been delivered, completed or withdrawn. The same id with a different body is `422 IdempotencyKeyReused`. Keep ids at least as long as the input is pending, plus `requestIdRetention` (default 24 hours).
- **Not only messages.** `continue`, signals, pause and resume take request ids too. A Retry button double-clicked, or pressed once on each side of a restart, opens one run.

### Parked runs: durable waits

Some work waits on the outside world for minutes or hours: a CI run, a deployment, a person's approval or answer, a timer, the agent's own sub-agents. Holding a runtime, a stream and an execution slot for all that time is wasteful, and anything held in memory is lost on a restart. A **park** is how a run waits without holding anything.

#### What parks

A tool call parks by returning a park instead of a result:

```ts
type Park = {
  kind: "park"
  wake: {
    signals?: SignalKey[]                               // wake when any of these keys receives a value
    until?: number                                      // wake at this time: a sleep, or the deadline for the others
    children?: { on: string[]; policy: "any" | "all" }  // wake when owned child runs settle
  }
  checkpoint?: JsonValue           // what the tool needs when it runs again; small, a reference for anything large
  onInput?: "wait" | "supersede"   // what an eligible steer does while parked (default "wait"); see below
}
```

A park needs at least one wake source, and every park has a deadline: its `until`, or `parkPolicy.maxParkDuration` (default 24 hours) when the tool doesn't give one. A park with no way to wake is a hung run that holds the conversation hostage. A deadline taken from `maxParkDuration` follows the policy in force, not the one in force when the call parked: a re-armed park whose deadline came from the cap ends at `parkedAt + maxParkDuration` under the current policy, so shortening the cap applies to waits already open. An approval still pending at its deadline resolves by the ask's timeout behavior.

Three things park through this one mechanism:

- **Tools that wait** for a webhook result, a job, a timer, or their own child runs. A delegation tool can park on its children instead of holding the process while they work.
- **Approval waits.** The permission gate parks the call on an approval signal, and the ask's timeout is the deadline. Surfaces still see `awaiting-approval` as the `runStatus`. Underneath it is a park, so a pending approval survives a restart instead of being orphaned by it. See [tool permissions § Ask-machinery defaults](../tool-system/permissions.md#ask-machinery-defaults). Approval parks are always `onInput: "supersede"`, which is the existing [superseded-approval rule](#tool-batches-a-committed-plan-with-a-skippable-tail).
- **Deliberate pause** (below).

#### What a parked run holds

Nothing in memory. The batch settles everywhere else first: other calls in the parked call's parallel group run to completion, and later groups wait. Then:

1. The runtime appends a `custom` `run_parked` entry `{runId, toolCallIds, wake, parkedAt}`.
2. The Manager writes a **park record** to the catalog (the call's arguments, the wake sources, the deadline, the checkpoint, and the signal authorization *rules*) and sets `state.runStatus = "parked"`.
3. The runtime invocation returns.

**The park summary.** `run.parked` and the conversation state describe a park the same way:

```ts
type ParkSummary = {
  kind: "tool" | "approval" | "pause" | "children" | "device"
  toolCallIds: string[]        // the calls parked at this point; empty for a pause
  signals: SignalKey[]         // keys that can wake it, approval keys included, for display
  until?: number               // a timed wake (Unix ms)
  deadline: number             // when the park ends if nothing wakes it
}
```

The state topic carries `parks: ParkSummary[]`, since a parallel group can park several calls, each with its own wake. `run.parked` carries the summary of the park just written. Several calls that park at the same settle point may be written as one `run_parked` entry listing them all or as one entry each; readers take the union.

The run is still the conversation's one run in flight. It holds no runtime, no model call and no lane slot, so other conversations' runs get the capacity. The `run_parked` entry is not projected to the model. The `tool_use` stays without a result until the call wakes, and that's safe because no model call happens in the meantime. Compaction treats the unpaired call like any pair and never cuts inside it.

While a run is parked, no model or tool cost accrues and the idle timeout is suspended, because waiting is not hanging. An explicit run deadline still counts wall-clock time, because that's the bound the operator asked for.

#### Waking

A parked call wakes on whichever comes first:

- a signal on one of its keys,
- its `until` time,
- its children settling per its policy,
- its deadline,
- cancellation.

On any wake except cancellation, the Manager first **admits the wake like a continuation**. A wake may come hours after the run parked, perhaps after several restarts, and the run will act with nobody present. So the Manager checks the run's captured requester again ([§ Requester authority](#requester-authority-captured-at-open-checked-at-resume): re-resolved, deferred if the authority service is unreachable, refused if revoked), along with the conversation's lifecycle and the budgets and cost ceilings. If the wake is refused, the parked calls' `cancel` hooks run, each call gets a `cancelled` result naming the reason, and the run closes with `run_errored` (`errorDetails.class: "wake_refused"`). It never proceeds under anyone else's authority. The queue is handled as for a refused restart: the refused requester's own inputs are withdrawn, and everyone else's proceed. If the check couldn't complete, the run stays parked and the wake is retried within the same deferral window. If the wake is admitted, the Manager sets `state.runStatus = "running"`, stamps the in-flight record with the current `processEpoch`, takes a lane slot like a newly admitted run, appends `run_woken {runId, toolCallIds, reason}` and invokes the runtime against the head again. The runtime finds the parked call, reads the park record, and **runs the tool again** with the same arguments plus `wake: {reason, signal?, ended?}` and the checkpoint. That second execution returns the real result, or parks again on a new key. The result is appended as the call's `tool_result`. The batch's remaining groups then run, with the usual [steering checks](#tool-batches-a-committed-plan-with-a-skippable-tail) before each, and the loop continues.

Rules for tool authors, declared on the [registry entry](../tool-system/schema-and-registration.md):

- **Make external work idempotent before you park.** If the process crashes after the tool started external work but before the park was stored, the tool's first execution runs again only if it declares `replay: "safe"`, and the rerun must find the same external job. So memoize an idempotency key for that job before you start it. A tool that isn't replay-safe and is cut off before its park is stored gets an `interrupted` result, like any other call.
- **A stored park never reruns tool code on restart.** Only a wake does.
- **Provide `cancel`.** It runs when a parked call is cancelled (by `cancelRun`, a superseding steer, or an expiring pause) so the tool can stop its external work. It may run more than once, and it can't start new work.
- **Keep signals small.** Send a reference (a job id, a document id), not the payload.

#### Signals

A signal is a typed value delivered to a parked call from outside: a webhook's result, a person's answer, an approval decision.

- **Delivery.** `POST /conversations/{id}/runs/{runId}/signals/{key}`, or the in-process equivalent. Webhook ingest routes to it. Results: `delivered`, `duplicate` (the key already has a value, as on a webhook retry), `invalid` (fails the key's schema), `closed` (the call ended, was cancelled, or passed its deadline), and `not_found`. Senders treat `duplicate` and `closed` as final.
- **Authorization is per key, and resolved when the signal arrives.** A park declares who may signal each key as a **rule**, not a list frozen at park time. Examples: "principals with approval authority over call X", "the principals allowed to cancel this run" (for `resume`), "webhook route R" (authenticated by that route's own verification at arrival), or "this run's children". When a signal arrives, the Manager evaluates the rule against current state, with the sender verdict re-resolved. If someone loses approval authority during a 24-hour park, their approval is refused. A park that names specific principals still has each one re-checked, as for any requester. Anyone the rule doesn't admit is refused. The signal endpoint must not become an unauthenticated way to inject a tool result.
- **A key with no declared rule** may be signalled by those who may [cancel](#cancellation-contract) the run, resolved when the signal arrives. A tool that wants anyone else to signal (a webhook route, its children) declares a rule.
- **Approval keys take the approval path.** An approval decision carries things a signal doesn't: the answering device's grant check, a step-up proof, the [decision vocabulary](../../surfaces/interface/approval-ux.md#one-decision-vocabulary). So decisions arrive through the approval path ([approval UX § Core owns the lifecycle](../../surfaces/interface/approval-ux.md#core-owns-the-lifecycle-the-surface-owns-presentation--transport)), which delivers them to the park. The signal endpoint refuses an approval key with `403`.
- **Request ids.** A signal's request id is kept with the key's value for as long as the run is in flight. A retry of the request that delivered the value answers `delivered` again, and any other request for that key answers `duplicate`. Once the run has ended, its signal state is dropped, and every signal for it, a retry included, answers `409 SignalClosed`. Senders treat that as final either way.
- **Durable, and early is fine.** A delivered value is committed before the response. A value that arrives before the call parks on its key is kept, and the park wakes at once. Each key wakes one wait, so a second wait for the same kind of signal uses a new key.
- **Trust.** The tool decides how to turn a signal into a result. That result carries its source's trust class, like any tool result: a webhook's payload is external content.

#### Conversation lifecycle while parked

- **Archive or delete.** The parked run is cancelled with reason `conversation_closed`: the `cancel` hooks run, the calls get `cancelled` results, and `run_cancelled` closes the run. A parked run must not wake into a conversation that can no longer run turns.
- **Suspend.** Idle eviction is the common way a conversation gets suspended, and a parked conversation is idle by definition. So suspension unloads memory and nothing else: the park record stays armed, and a wake reattaches the conversation like any reattach and proceeds through wake admission.
- **Branch.** A branch taken at a point where a parked call has no result copies the `tool_use` without the park record. In the branch, that call is closed at once with an `interrupted` result, saying the wait belongs to the original conversation. The park itself stays with the original conversation.

#### Input while parked

Admission works as it does for any run in flight. Followups queue. A steer waits for the wake, just as it would behind a running call: the parked call has started, and its external work may already be under way.

A wait that lasts hours would leave the user unanswered that long, so a parked call can declare `onInput: "supersede"`. An eligible steer from a principal with approval authority over the call then supersedes the park: `cancel` runs, the call gets a `superseded` result telling the model the wait was abandoned for a newer message, the batch's later groups are skipped, and the steer is delivered. Tools whose waits are cheap to abandon (a timer, a poll) should declare `supersede`. Tools that started something that needs reconciling (a deploy) keep `wait`.

#### Deliberate pause

Once parks exist, a user-driven pause costs little. Offer it where a surface asks for it.

`pauseRun(conversationId, runId)` asks the run to park itself at its **next steering boundary**: never mid-stream, never between a `tool_use` and its result, never inside a parallel group. Calls already running finish first. The request sets `state.pauseRequested`, which the runtime checks at each boundary, the same way it checks for pending steers. At the boundary the runtime appends `run_parked` with `wake: {signals: ["resume"], until?}`, and the run is parked like any other. The park's deadline is `maxParkDuration`, so the pause's `until` and its deadline are two different wake reasons. `resumeRun` delivers the `resume` signal. The run carries on from that boundary: steers that arrived during the pause are delivered first, then the next model call is made. A resume that arrives before the boundary is reached just clears the request. So does the run ending before it reaches a boundary (a natural stop, a cancel): the pause request lapses with the run.

- **Who.** Anyone who may [cancel](#cancellation-contract) the run may pause and resume it: the chain's opener, an owner, or a sub-agent's parent. The `resume` signal's authorization rule is that same set, evaluated when the signal arrives.
- **A timed pause resumes.** `until` is when the caller wants work to carry on. When the park wakes at its `until` time, the run resumes exactly as if `resume` had arrived then, admitted like any wake. The caller chose that time, so this is a plan, not a forgotten pause, and `onPauseExpiry` doesn't apply. `until` is a Unix timestamp in milliseconds, like every timestamp in this API. It must be in the future and no later than `maxParkDuration` from the request, so a timed pause never runs into the cap. Anything else is refused with `400`.
- **Expiry.** A pause without `until` ends at its deadline, `maxParkDuration` after it parked. What happens then is `parkPolicy.onPauseExpiry`, either `"resume"` or `"cancel"`, and it defaults to `cancel`. A forgotten pause then frees the conversation instead of starting work again with nobody watching. Someone who wants a pause to end in a cancel at a set time cancels at that time instead.
- **Not suspend.** `state.lifecycle = "suspended"` blocks the whole conversation. A pause holds one run at a boundary, with its queue, iteration budget and cost rollup intact.
- **Restarts.** A paused run survives a restart, like any park.
- **During startup.** Pause and resume are answered from the durable records, not refused because startup hasn't reached the conversation yet. A run with an in-flight record is in flight. A pause of a run still being recovered is stored on its in-flight record. If a continuation is admitted, the request carries over to it, and the continuation parks at its first boundary (run start). If not, the request lapses with the run. A resume of a paused run that hasn't been re-armed yet commits the `resume` signal, and re-arming finds it and wakes the park at once, as for any [early signal](#signals). Only while the Manager can't read the conversation's records at all does it answer `503` with `Retry-After`, as during shutdown. `409 RunNotInFlight` always means that no in-flight record names the run.
- **Already parked.** Pausing a run that is parked on something else returns `409 RunParked`. It isn't using anything to pause.
- **Already paused.** Pausing a run that is already paused or pause-requested answers `202` again and changes nothing, `until` included. The response carries the `until` in force. To change when a timed pause resumes, resume it and pause again.

Pause covers what cancel-then-continue can't: the user keeps the same run (its id, budgets, rollups and queued steers) while reviewing something mid-task, or stops a long run spending overnight without losing its place.

### Listing and pagination

`listRuns(conversationId, opts?)` walks `rawEvents` for the conversation, segments by the rule above, and returns runs newest-first by default. Options:

- `kinds?: ("live" | "trigger" | "channel" | "delegate")[]` — filter by the **origin** of the chain's opening input, read from its requester capture's `originSurface`. This is not a trust level. `live` covers interactive, API and embedded input, `channel` covers channel senders, `trigger` covers scheduled, webhook and file-event fires, and `delegate` covers sub-agent runs. A continue-opened run takes the kind of the run chain's original opener. Default: all kinds.
- `outcomes?: ("completed" | "cancelled" | "errored" | "bounded" | "open")[]` — filter by terminal disposition.
- `since?: number` — runs that started after timestamp.
- `limit?: number` — default 50, paged via `cursor`.

For very long conversations, walking the full `rawEvents` log per `listRuns` call is wasteful. The catalog can maintain an optional materialized `runs_index(conversation_id, run_id, started_at, ended_at, outcome, first_message_id, last_message_id, ...)` populated by triggers on `messages` insert. This is a cache; the canonical answer is always derivation. If the cache and the derivation disagree, the derivation wins and the cache is rebuilt.

---

## External HTTP API

The Manager's run and input operations map to the following HTTP control-plane endpoints. Authoritative precondition semantics live in the [Communication Layer § Preconditions](../communication-layer/#http-control-plane-preconditions-and-concurrency). Live run progress (turn started / cancelled / completed) is streamed over the WebSocket data plane on `conversation/{id}/events` — these endpoints are for control and state retrieval, not for replacing the stream.

### `POST /conversations/{id}/messages` — appendInput

Appends input to a conversation. If no run is in progress it starts one. If a run is in progress it steers, queues, or rejects the input per [§ Input admission while a run is in flight](#input-admission-while-a-run-is-in-flight-steering). It also carries the content-less `continue` input. This is the primary entry point for all agent execution — direct user input, trigger-originated messages, and channel arrivals all flow through here.

**Request body:**

```ts
{
  kind?: "message" | "continue"  // default "message"; "continue" carries no content
  content?: InputContent         // text, image, or multi-part block; required for "message", forbidden for "continue"
  delivery?: "steer" | "followup" | "reject"   // used only if a run is in flight; default: conversation inputQueuePolicy
  trust?: TrustLevel             // set server-side by the surface or trigger adapter from how the input was authenticated; absent for direct API callers (ranks as `user`)
  requestId?: string             // body spelling of the Idempotency-Key header; must match it when both are sent
  runOptions?: {
    model?: ModelQuery           // per-run model override; falls back to conversation routing
    maxIterations?: number       // per-run iteration cap; falls back to global config
    toolWhitelist?: string[]     // per-run tool restriction; intersected with conversation whitelist
  }                              // makes a steer ineligible; on "continue": may override model, narrow tools,
                                 // and set the fresh iteration budget (see § Continue, Authority and Budget)
}
```

**A caller may lower its own trust, never raise it.** A caller relaying someone else's words may send a `trust` *lower* than its own (`user-deferred`, `known-party`, `unknown-party`), and the lower level is stored and ranked. A claim of more trust than the caller's own is ignored, and the caller's own level is stored. This mirrors the [sender verdict](../tool-system/permissions.md#sender-identity-whose-turn-is-it), which a client can lower but never raise. An unrecognized value ranks lowest, as in [§ Trust rank](#trust-rank-and-the-owner-verdict).

**Response — 201 Created** (the input started a run now):

```ts
{ disposition: "started"; inputId: string; runId: string; messageId: string }
```

`runId` is the id assigned to the run opened by this input — use it to call `cancelRun` or correlate data-plane events. `messageId` is the id of the opening entry appended to `rawEvents` (the `InputMessage`, or the `run_continued` marker for a continue) — use it to anchor a branch or a replay.

**Response — 202 Accepted** (the input was queued):

```ts
{
  disposition: "steer" | "followup"   // the mode actually applied, after eligibility and fallback
  inputId: string
  targetRunId?: string                 // steer: the live run it will be delivered into
  position: number                     // 0-based place in the conversation's pending queue
}
```

There is no `messageId` yet, because nothing has been appended. It arrives with `input.received` on the data plane when the input is delivered.

**Idempotency:** clients should send a request id (`Idempotency-Key` header or `requestId` field), and surfaces that retry on network failure or across a restart must. A repeat with the same id and the same body returns the original response (`201` or `202`, with the same `inputId`) and changes nothing, whether the input started a run, is still queued, or was delivered long ago. The full contract (scope, durability in the catalog, derived ids for channel, webhook and scheduled sources) is in [§ Request ids](#request-ids-deduplicate-submissions-across-restarts). Without an id, a request retried after a lost response queues the same input twice. `continue` takes one too, so a double-clicked Retry opens one run, not two.

**Preconditions:** in strict mode one of these forms is required. Absent → 428. Present and mismatched → 412 with the current value in the body.
- `If-Match: "msg-<lastMessageId>"` asserts the log tail. Use it when no run is in flight, including for `continue`. Mid-run the tail moves with every tool result, so this form will usually fail there.
- `If-Match: "run-<runId>"` asserts which run is in flight, the same synthetic identity token cancel uses. Use it to steer or queue against a specific run. It holds iff `state.currentRunId` equals `runId`. Whether the input then steers is still decided by eligibility.
- `If-Match: *` asserts nothing about the tail. Strict mode accepts it only together with a request id. It is for input composed without a live view of the conversation, such as a device's offline outbox ([placement § Surfaces through brief outages](../placement-and-devices.md#surfaces-through-brief-outages)). The input is appended after whatever was said meanwhile, and the request id keeps a retry from posting twice.

**Error responses:**
- `409` — conversation is `archived`, `suspended`, or `deleted` (state incompatible with starting a run; not a precondition failure)
- `409 RunInProgress` — a run is in flight and the applied mode is `reject`, or a `continue` was sent mid-run. Body includes `activeRunId`.
- `409 RunNotInFlight` — `delivery: "steer"` with `steerFallback: "reject"` and no run in flight
- `409 InputQueueFull` — the pending queue is at `maxPending`
- `422 InputBlocked` — inbound screening or a guardrail refused the input at admission (see [§ The pending-input queue](#the-pending-input-queue)). Nothing was queued or appended, whether the input would have queued or started a run. Body: `{ message: string; guardrailIds?: string[] }`. `message` is safe to show the sender. `guardrailIds` is returned only to an owner (verdict `true`): telling anyone else which check fired helps them word their way around it.
- `409 NothingToContinue` — `continue` with no continuable run and no held inputs (see [§ Continue](#continue-resuming-a-failed-run-without-new-input))
- `403` — `continue` from a principal that may not resume the run chain
- `403 RequesterNotAuthorized` — `continue` whose chain opener's captured authority no longer holds (see [§ Requester authority](#requester-authority-captured-at-open-checked-at-resume)), or whose opener isn't known (`reason: "no_requester_capture"`, see [§ Continue](#continue-resuming-a-failed-run-without-new-input)); the caller can send new input under their own authority instead
- `400 RequestIdMismatch` — `Idempotency-Key` header and `requestId` field both sent and different
- `422 IdempotencyKeyReused` — request id repeated with a different body
- `503 ShuttingDown` — the process is draining for a restart (see [§ Graceful shutdown](#graceful-shutdown)); retry with the same request id after `Retry-After`
- `412` — `If-Match` mismatch
- `428` — `If-Match` absent in strict mode

---

### `GET /conversations/{id}/inputs` — listPendingInputs

Returns the conversation's pending queue in delivery order: `{ inputs: PendingInput[] }`, with the shape from [§ The pending-input queue](#the-pending-input-queue). Serve it with `Cache-Control: no-cache` and a representation-hash ETag, by the same rule as run resources: queue state changes without any log append. Content is included only for entries the caller submitted, or when the caller is an owner. Other attached clients see that an input is queued, not what it says.

### `DELETE /conversations/{id}/inputs/{inputId}` — withdrawInput

Withdraws a `queued` or `held` input before delivery. Only the submitter or an owner may withdraw. Returns `200 { inputId, disposition: "withdrawn" }` and publishes `input.withdrawn {reason: "client"}`.

**Error responses:**
- `404` — no pending input with that id (already delivered, withdrawn, or never existed)
- `409 InputPinned` — the input has already caused tool calls to be skipped and will be delivered
- `403` — caller is neither the submitter nor an owner

---

### `POST /conversations/{id}/cancel` — cancelRun

Signals cancellation to the in-flight run. Initiates the three-layer cascade defined in [§ Cancellation contract](#cancellation-contract): Manager fires the AbortSignal → Runtime tears down the model call and in-flight tools → Sub-Agent Pool propagates cancel to any delegate runs.

**Request body:**

```ts
{
  runId: string
  pending?: "return" | "keep"    // caller's own queued inputs: return them (default) or keep as followups
}
```

**Response — 200 OK:**

```ts
{ runId: string; outcome: "cancelled"; returnedInputIds: string[] }
```

`returnedInputIds` lists the caller's queued inputs that were withdrawn by this cancel. Their content arrives on `input.withdrawn` events so the surface can restore it.

**Idempotency:** double-cancel is a no-op; the second call returns 200 with the same already-cancelled outcome. Cancel of a run that reached a terminal outcome returns 409 `RunAlreadyEnded` (not an error from the caller's perspective — the desired outcome exists).

**Preconditions:** `If-Match: "run-<runId>"` is recommended but not required (the body `runId` provides sufficient scoping). Including it makes the call atomic with respect to a specific run — useful when racing against natural run completion. This is a **synthetic identity token** the client constructs from the `runId` it already holds; it is *not* an ETag obtained from any `GET` response. `getRun` returns representation validators (see [§ Cache validators for derived run resources](#cache-validators-for-derived-run-resources)), which are never valid cancel preconditions — a client that replays a `getRun` ETag into cancel `If-Match` must receive `412`, and client documentation should say so. The server evaluates cancel `If-Match` against the `"run-<currentRunId>"` identity form only.

A parked or paused run is in flight and can be cancelled. The Manager runs the parked calls' `cancel` hooks and closes the run without a live runtime (see [§ Cancellation contract](#cancellation-contract)).

**Error responses:**
- `403` — the caller may not cancel this run (see [§ Cancellation contract](#cancellation-contract): opener, owner, or a sub-agent's parent)
- `409 RunNotInFlight` — `runId` does not match `state.currentRunId`; no run is in flight with that id
- `409 RunAlreadyEnded` — run reached a terminal outcome before the cancel signal arrived; body includes `{ outcome: "completed" | "errored" | "bounded" }`

---

### `POST /conversations/{id}/runs/{runId}/signals/{key}` — signalRun

Delivers a signal value to a parked call waiting on `key` (see [§ Signals](#signals)). Body: `{ value: JsonValue }`. Takes a request id.

**Response — 200 OK:** `{ result: "delivered" | "duplicate" }`. `duplicate` means the key already holds a value, and that answer is final, so a webhook retry gets the same result.

**Error responses:**
- `403` — the caller is not authorized to signal this key, or the key is an approval key (decisions use the approval path)
- `404` — no such run, or the run has no call that parked on or declared this key (`not_found`)
- `409 SignalClosed` — the call already ended, was cancelled, or passed its deadline, or the run has ended (`closed`; final)
- `422 SignalInvalid` — the value fails the key's schema

### `POST /conversations/{id}/pause` and `POST /conversations/{id}/resume` — pauseRun / resumeRun

Body: `{ runId: string; until?: number }`. `until` applies to pause only. It is a Unix timestamp in milliseconds, and the run resumes then (see [§ Deliberate pause](#deliberate-pause)). Both take a request id, and `If-Match: "run-<runId>"` is recommended, as for cancel. See [§ Deliberate pause](#deliberate-pause).

**Responses:**
- pause, `202 Accepted`: `{ runId, state: "pause-requested" }`. The run parks at its next steering boundary, and `run.parked` arrives on the data plane when it does.
- resume, `200 OK`: `{ runId, state: "running" }`. If the run had not yet reached its boundary, this clears the pause request. `200` means the `resume` signal is committed. The wake is still admitted like any wake, so a requester whose authority was revoked during the pause ends the run `wake_refused` after this answer.

**Error responses:**
- `409 RunNotInFlight`: no run with that id is in flight
- `409 RunParked`: pause of a run that is already parked on something else
- `409 RunNotPaused`: resume of a run that is neither paused nor pause-requested
- `400`: `until` is not in the future, or is later than `maxParkDuration` from now
- `403`: the caller may not cancel this run, and so may not pause or resume it
- `503` with `Retry-After`: the process is shutting down, or is starting and can't read this conversation's records yet; retry with the same request id

---

### Cache validators for derived run resources

`getRun` and `listRuns` support conditional `GET` (`If-None-Match` / `304`). One invariant governs the validator, and it is easy to get wrong:

**The ETag must change whenever *any* input to the representation changes — not merely when the resource's identity or log position changes.**

A derived `Run` record is *not* a pure function of `rawEvents`. Whether the head derives as `open` is gated on `state.runStatus` (see [§ Runs as a derived view](#runs-as-a-derived-view)), and orphan reconciliation can flip a run from `open` to `errored` before — or in a race with — the durable `run_orphaned` marker landing in the log (see [§ Resumption after restart](#resumption-after-restart)). The representation is a function of `(rawEvents, state.runStatus, state.currentRunId)`. A validator computed from a subset of those inputs will return `304` for a representation that has changed — a violation of HTTP validator semantics (RFC 9110 §8.8.3) that pins clients to stale state indefinitely.

Two validator schemes lead implementers into exactly that bug:

- **Identity tags** — `"run-<runId>"`. Constant for the life of the run, including across the `open → terminal` transition and every per-iteration mutation of the open record (rollups, counts, `lastMessageId`). A client that caches while the run is open receives `304` forever afterward: it polls a run the server knows is finished and never observes the terminal outcome.
- **Log-position proxies** — `"msg-<lastMessageId>"`. Sound only if every representation change appends to the log. It doesn't: `state.runStatus` leaving the in-flight set (crash reconciliation, orphan repair) changes the derived outcome of the head run with no log append.

**Recommended scheme: hash the representation.** Encode the response deterministically (stable key order, stable number and date encoding), hash the exact bytes to be served, and use that hash as a strong ETag. Return `304` only when the presented validator equals the current hash, and always serve the same bytes that were hashed. This is correct by construction — it cannot desynchronize from the representation, whatever inputs the derivation consults. Terminal runs are immutable, so their hashes are naturally stable: the cheap poll-for-completion pattern (`304` on every conditional `GET` after termination) is fully preserved.

The cost is that computing the validator requires deriving and encoding the record on every conditional `GET` — the O(1) "answer `304` without deriving" fast path is gone. If polling volume makes that matter, layer a server-side validator cache keyed on the complete input tuple (log head, `state.runStatus`, `state.currentRunId`), invalidated when any component changes. That recovers the fast path without weakening the validator, because the tuple covers every representation input — which is the invariant restated. A change-token scheme hashed from that same complete tuple is an acceptable alternative to full representation hashing; a token hashed from anything less is not.

Serve these endpoints with `Cache-Control: no-cache` so clients and intermediaries revalidate rather than trusting heuristic freshness — `no-cache` still permits `304` round-trips, which is the point.

This matches surveyed practice: where the OSS corpus does conditional polling of control-plane resources, the validator is a checksum of the payload and `304` means checksum match; live run state is otherwise served `no-cache`/`no-store` with progress delivered over the push data plane. No surveyed implementation validates a mutable resource with an identity tag.

Identity tokens still have a role — as *mutation preconditions*, where "am I still talking about the same run?" is exactly the question. Cancel's `If-Match: "run-<runId>"` (see [§ cancelRun](#post-conversationsidcancel--cancelrun)) is that case. Resource identity and representation revision are different concepts; a server must never accept one token family where the other is meant, or clients get permanent `412`s (representation hash sent as identity) or permanent `304`s (identity tag used as cache validator).

---

### `GET /conversations/{id}/runs/{runId}` — getRun

Returns the derived `Run` record for a single run. The record shape is defined in [§ Run record shape (derived)](#run-record-shape-derived).

**Response — 200 OK:** a `Run` object.

**Cache semantics:** `If-None-Match` / `304` supported, per [§ Cache validators for derived run resources](#cache-validators-for-derived-run-resources). The ETag is a strong validator hashed from the deterministically-encoded response body — never `"run-<runId>"`, which is an identity, not a revision. Distinct projections of the same run (e.g., a detail-level query parameter) hash to distinct validators because their bodies differ. While the run is open, any field change — outcome, rollups, counts, `lastMessageId`, error or cancellation details — produces a new validator and a `200`. Once the run reaches a terminal outcome the record is immutable and its hash is stable indefinitely, so clients polling for completion still get cheap `304`s without re-parsing unchanged bodies. Terminal-reason fields participate in the hashed representation like any other field: a change in terminal metadata alone produces a new validator, on both this endpoint and `listRuns`.

**Prefer the data plane for live progress.** `turn.started`, token deltas, `tool.callStarted`, and `turn.completed` all arrive on `conversation/{id}/events` with lower latency than polling this endpoint. Use `getRun` for reconnect scenarios — a client that drops its WebSocket mid-run and needs to recover the current run state without replaying all events — and for fetching completed run metadata after the fact.

**Error responses:**
- `404` — `runId` not found in `rawEvents` for this conversation

---

### `GET /conversations/{id}/runs` — listRuns

Returns a paged list of derived `Run` records for the conversation, newest-first by default.

**Query parameters** (all optional):

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `kinds` | `("live" \| "trigger" \| "channel" \| "delegate")[]` | all | Filter by origin of the chain's opening input (`requester.originSurface`; not a trust level); see [§ Listing and pagination](#listing-and-pagination) |
| `outcomes` | `("completed" \| "cancelled" \| "errored" \| "bounded" \| "open")[]` | all | Filter by terminal disposition |
| `since` | `number` | — | Unix timestamp (ms); return runs that started after this point |
| `limit` | `number` | 50 | Page size; capped at 200 |
| `cursor` | `string` | — | Opaque continuation cursor from a prior response |

**Response — 200 OK:**

```ts
{
  runs: Run[]
  cursor?: string    // present when more results exist; pass as `cursor` on the next request
  total?: number     // advisory count; may not be exact for large conversations; omit if expensive
}
```

**Cache semantics:** `If-None-Match` / `304` supported, per [§ Cache validators for derived run resources](#cache-validators-for-derived-run-resources). The ETag is hashed from the deterministically-encoded response for *this exact request* — filters, `cursor`, and `limit` included — not from the message-log position. The message-tail proxy (`"msg-<lastMessageId>"`) is unsound here: a listed run can change outcome with no log append (orphan reconciliation), and distinct filter/page bodies must not share a validator by accident. Determinism requirement: the serving path must produce identical bytes for identical inputs — if the advisory `total` cannot be computed deterministically, omit it from the response rather than letting it churn the validator.

**Performance:** if the catalog's optional `runs_index` materialization (see [§ Listing and pagination](#listing-and-pagination)) is present and current, it serves this endpoint directly. If absent or stale, derivation over `rawEvents` is the fallback. The response is identical either way; callers need not know which path was taken.

---

### Priority and phasing

`appendInput` (`POST /conversations/{id}/messages`) and `cancelRun` (`POST /conversations/{id}/cancel`) are on the critical path for every agent interaction — ship them as first-class control-plane endpoints in the initial API surface.

`getRun` (`GET /conversations/{id}/runs/{runId}`) should ship alongside them. Clients that drop their WebSocket connection mid-run need a recovery path that doesn't require replaying the full event log; this endpoint is that path.

`listRuns` (`GET /conversations/{id}/runs`) can follow once a consuming UI surface or audit requirement is driving the pagination and filter semantics. The derivation logic is shared with `getRun` and adds no new infrastructure; the deferral is about API surface management, not implementation cost.

Steering is phased by what it changes. `delivery: "reject"` is today's behavior, so a harness that ships nothing else is still correct. Next, `followup`, `continue`, and the pending-input queue with `withdrawInput` touch only admission and run start. `steer` comes last, because it is the only piece that reaches into the runtime loop: the boundaries, the tool-batch skip, and atomic admission close. `listPendingInputs` can ship with whichever surface first shows a queue.

Restart recovery and parking are phased the same way, cheapest and most protective first:

1. **Durable acceptance and request ids.** Acknowledge only after commit, record the run as in flight in the step that opens it, and keep request ids in the catalog. These close the windows where accepted input is lost or duplicated, and they need nothing else.
2. **Requester capture, restart continuation and the crash-loop limit**, together with process lifetimes and graceful shutdown. Ship the authority check and the limit in the same change as automatic continuation. A continuation without them is a privilege-escalation path and a crash loop. Until this phase ships, `restartRecovery.autoContinue: false` is the honest default: restart closes the run and waits for a person, as it did before.
3. **Approval waits as parks.** This is the first park and the most valuable one, because a pending approval stops being lost on restart.
4. **Tool parks and signals.** Ship these when a tool actually needs to wait on the outside world.
5. **Deliberate pause.** Ship it when a surface asks for it. By this point it is a thin layer over parks.

---

## Alternatives

### Persist runs as a separate table

A `runs` table in the catalog with a row per run — opened on `appendInput`, finalized on terminal entry.

**When this works:** when run-shaped queries dominate access patterns (regulatory audit logs, billing systems exporting per-run cost, training-data harvesting that batches by run). The catalog row gives O(1) access for those use cases.

**Why not as default:** introduces a second source of truth. If the catalog row updates fail after the message append succeeds (or vice versa), the run state in the table diverges from the message log. The reconciliation logic isn't free, and every consumer has to decide which source they trust. Derivation has none of that — there's one log and one rule.

If you do need a `runs_index`, treat it strictly as a derivation cache (rebuildable from `rawEvents`), not as the source of truth. That is the lesson from session lineage chains that used derivation caches as sources of truth.

### Persist runs as JSONL adjacent to the transcript

Mirror the cron pattern: `runs/<conversationId>.jsonl`, one append per run with start/end/outcome/cost.

**When this works:** if your transcript schema doesn't carry message metadata (no `runId` field, no entry types beyond `message`) and you can't add it. Then runs need their own log.

**Why not as default:** the architecture commits to per-message `metadata` and entry-type discrimination already (per [persistence § "Open-set entry types"](../../backends/persistence/#the-transcript-log-per-conversation)). Adding a parallel JSONL just to record run boundaries duplicates information that's already in `rawEvents`. Use the `custom` entry types (`run_cancelled`, `run_errored`, `run_bounded`, `run_orphaned`) instead.

### Interrupt instead of steer

When input arrives mid-run, cancel the run and start a new one from the newest message.

**When this works:** single-user surfaces where the newest message always supersedes the old request, and runs are short.

**Why not as default:** it throws away in-flight work, including tool calls that were moments from finishing, and it turns every clarification into a restart. It's still available: a client composes it from `cancelRun` + `appendInput`, and it should take a deliberate action (a stop button, or an explicit command), not be the default for a typed message.

### Steer and also keep as a followup

Deliver the input as a steer and also queue a copy as a followup, so it gets answered even if the steer is absorbed into the current task.

**Why not as default:** the same message is answered twice, and the second answer usually repeats the first. If a surface needs a guarantee that an input gets its own reply, `followup` gives that directly.

### Interrupt running tools for an urgent steer

Let a steer marked urgent cancel in-flight calls whose registry entry declares `interruptBehavior: cancel` ([schema-and-registration](../tool-system/schema-and-registration.md)). Each interrupted call records that the user interrupted it, and the steer is delivered at the boundary after.

**When this works:** long-running read-only tools (a slow search, a log tail) where waiting is the whole cost and cancelling is safe.

**Why not as default:** it breaks rule 2 of the committed plan, and its correctness depends on each tool honoring cancellation and reporting partial effects truthfully. Add it per tool when users actually wait on a slow interruptible call, never as a blanket behavior.

### Let the runtime own steering

When the agent runtime is an external process that schedules its own tool calls (an app-server, or a provider API with server-side mid-turn steering), the harness can't apply the batch rules itself. It forwards accepted steers to the runtime's own steer operation, batched in arrival order, and the runtime decides where they land.

**When this works:** whenever the runtime is not the harness's own loop. Admission, eligibility, the durable queue, the end-of-run dispositions, and `continue` stay with the Manager. Only boundary placement and skipping move.

**What to require of it:** delivery confirmation per input. A steer the runtime neither confirmed nor provably dropped must not be replayed as a followup, or it may be answered twice. Report it to the submitter as uncertain instead.

### Close interrupted runs and wait for a person

Recovery closes every interrupted run as orphaned, holds the queue, and does nothing else until someone sends `continue` or new input. This was this page's previous default.

**When this works:** hosts where every run is watched and a restart is rare, or while the requester-capture and crash-loop pieces aren't built yet (phase 2 above). Set `restartRecovery.autoContinue: false`.

**Why not as default:** a background task, a channel request or a long job stops at every deploy and stays stopped until someone notices. The requester has to come back and press Retry for work they already asked for. Nothing about the restart made the work less wanted.

### Yield: end the run and wake a successor

Instead of parking a call inside a run, the waiting tool returns at once ("waiting; you'll be woken"), the run ends naturally, and the harness registers a wake. When the children settle or the signal arrives, the harness opens a new run whose opening input carries the results.

**When this works:** an orchestrator waiting on several long sub-agents in a conversation people keep talking in. The conversation is idle while it waits, so new messages start their own runs at once and are not stuck behind a parked call. The successor run still needs the captured requester and the restart rules here.

**Why not as default:** the result of the wait doesn't land in the `tool_result` of the call that asked for it. The model has to connect a later input to an earlier call, and the transcript stops showing which call the result answered. Parks keep one call, one result. Where a conversation must stay interactive during long waits, prefer `onInput: "supersede"` on the park, or yield for that one tool.

### Snapshot the runtime and restore it

Persist the loop's in-memory state (the accumulator, pending dispatches, the position in the batch) and restore it after a restart.

**Why not:** the runtime is stateless by design, and everything it needs is already in `rawEvents`, the park records and the in-flight record. A snapshot is a second source of truth for the same facts, and it is exactly what drifts across a version upgrade. Continue from the log.

### Continue under the conversation owner when the requester can't be checked

When a capture is missing or can't be checked, run the continuation as the conversation's owner, who presumably wanted the work done.

**Why not:** it turns a restart into a privilege change. In a shared conversation the owner's authority is not the requester's, and a revoked requester's work would run anyway under someone else's name. Refusing visibly costs one message from whoever still wants the work done. See [§ Requester authority](#requester-authority-captured-at-open-checked-at-resume).

### Treat each run as a separate conversation

Every `appendInput` creates a new conversation; the "session" is the chain of conversations linked by `parentId`.

**When this works:** for sharply transactional workloads where conversations are genuinely one-shot — a slash-command bot, a webhook responder. Each invocation is a new conversation; `listRuns(parentConversationId)` becomes "list children."

**Why not as default:** breaks the architecture's core commitment that the conversation is the unit of identity for the agent and that history is shared across runs. The conversation is *meant* to outlive runs; a chat conversation has dozens of runs and they share context. Don't shred that to make run derivation easier.

---

## Anti-patterns

- **Persisting runs to a separate table without treating it as a cache.** Two sources of truth that drift; pick one and make the other derivation. (Same anti-pattern as engine-artifact cache being treated as authoritative.)
- **Forgetting to append the cancellation marker.** Cancelled runs become indistinguishable from open runs whose process died. Derivation can't tell what happened. The marker is small, cheap, and load-bearing.
- **Inferring run boundaries from sequence-number gaps.** "If the timestamp jumps by 30 seconds, that's a new run." Brittle; breaks under cancellation, breaks under sub-agent latency, breaks under network jitter. Use explicit metadata (`runId`) on every entry.
- **Cancellation that doesn't propagate.** Manager fires the signal, runtime stops, but in-flight sub-agents and tool calls keep running. Tool results land after the run is "cancelled," confusing derivation and burning budget. The contract is end-to-end; cancellation cascades down the tree.
- **Using `errored` for cancellation.** Cancellation is not an error — the user did exactly what they wanted. The `runStatus` enum has both for a reason; conflating them loses the user's intent.
- **Dropping a partially-streamed assistant message on cancel mid-stream.** Half-streamed messages should not be appended to `rawEvents` (per [agent-runtime § Cancellation hygiene](../agent-runtime/#cancellation-hygiene)). But: an assistant message that *fully streamed* before the cancel signal should be kept — the model said it, the rawEvents log records what happened, and discarding it makes the next replay non-deterministic.
- **`getRun` / `listRuns` reading from in-memory runtime state.** The runtime is stateless across invocations; in-memory state doesn't survive restart. Always derive from `rawEvents`. The runtime's in-memory accumulator is for the current iteration, not for run history.
- **Letting a `runs_index` cache become authoritative.** Treat it as rebuildable from `rawEvents` at all times. If the cache diverges (schema migration, partial write failure), trust the log and rebuild.
- **Identity ETags on mutable derived resources.** `"run-<runId>"` as a `getRun` cache validator is constant across the `open → terminal` transition; every client that cached the run while open gets `304` forever and never observes completion — it keeps polling a run the server knows is finished. Validators track representations, not identities; identity tokens belong only in mutation preconditions like cancel `If-Match`.
- **Appending mid-run input on arrival.** It lands wherever the log tail happens to be, often between a `tool_use` and its `tool_result`, and the next provider call fails pairing validation. Queue it and append at a steering boundary.
- **Skipping a tool call without a result.** Every `tool_use` needs a `tool_result`. A skipped call without its synthetic result is an orphan that providers reject and that compaction can't reason about.
- **Interrupting started work on a plain steer.** A running call stopped halfway may have half-applied its effects, and the model then sees a result for a call that neither happened nor didn't. Ordinary steering waits for running calls.
- **Splitting a parallel group.** Some calls of the group have started and others haven't, and the result depends on timing. Groups are atomic with respect to steering.
- **Accepting input and dropping it.** Queue overflow, a race with run end, a crash: each silently loses something the user was told was accepted. Reject at admission, close admission atomically, keep the queue durable, and give every input a terminal disposition.
- **Steering with less trust than the run.** A channel-untrusted message steered into an owner's run is read under the owner's tool authority. Eligibility compares trust before admitting a steer.
- **Typing "continue" as a user message.** It writes a fabricated instruction into `rawEvents` that the model reads as content, attributed to a user who never typed it. Use the content-less `continue` input.
- **Reopening a terminal run to continue it.** It flips a cached `errored` run back to `open` and breaks validators and outcome filters. A continue opens a new run linked by `continuesRunId`.
- **Re-dispatching unpaired tool calls on resume.** Their effects may already have happened. Close them with an `interrupted` result and let the model check state.
- **Auto-starting queued input after a failure.** A provider outage turns the queue into a sequence of identical failures. Hold the queue until someone continues or sends new input. A restart is not a failure: an interrupted run whose continuation is admitted doesn't hold the queue, and the crash-loop limit is the guard there.
- **Acknowledging input before it is committed.** A `201` or `202` sent before the queue entry or the in-flight record is durable promises something a crash can take back. Commit, then respond.
- **A gap between persisting an input and recording its run.** If an input is in the transcript but the run isn't recorded as in flight until hooks or runtime start-up finish, a crash in that window loses the turn silently. Record the run in the step that opens it.
- **Continuing a run under anyone but its requester.** Falling back to the owner, an operator or the process identity when the captured requester can't be checked turns a restart into a privilege change. Refuse visibly instead.
- **Capturing the requester only at shutdown.** Crashes never run shutdown, so every crash-interrupted run is left with no capture. Capture when the run opens.
- **Copying the owner verdict forward.** An owner demoted since the run opened is not an owner now. Resolve the sender verdict again at resume.
- **Counting graceful restarts toward the crash-loop limit,** or counting nothing at all. The first ends long tasks at the fifth deploy. The second lets a run that kills the process do it forever.
- **Treating any new model turn as progress.** A model that reissues the call that crashed makes a new turn every time. Progress is an iteration whose tool batch settled.
- **Continuing an interrupted run twice.** Two continuations of one run do the work twice. Consume the in-flight record in the same locked step that writes the continuation.
- **Request ids in memory only.** A dedupe cache that a restart wipes fails exactly when clients retry. Store ids with the input's effect.
- **Writing `run_cancelled` on a graceful shutdown.** It makes a restart look like a user's stop, and the work is never continued. Shutdown aborts work without closing runs.
- **Holding a runtime for a long wait.** A tool that blocks for an hour on a webhook holds a stream, a slot and in-memory state that the next restart throws away. Park it.
- **Rerunning tool code for a parked call on restart.** The park is stored. Only a wake runs the tool again.
- **Parks without a deadline.** A wake source that never fires holds the conversation forever. Every park gets `until` or `maxParkDuration`.
- **Unauthenticated signals.** A signal is a tool result arriving from outside. Each key declares who may send it.
- **Log-position proxies as cache validators for state that isn't purely log-derived.** `"msg-<lastMessageId>"` for `listRuns` assumes every representation change appends to the log. Orphan reconciliation and `state.runStatus` leaving the in-flight set break that assumption with no append. Hash the representation, or a change token covering *all* of its inputs — never a subset.

---
