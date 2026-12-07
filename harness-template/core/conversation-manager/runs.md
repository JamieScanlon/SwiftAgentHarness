# Runs — Recommended Architecture

## TL;DR

A **run** is one execution of the agent loop within a conversation: input arrives → assistant streams → tools dispatch → loop terminates. The Conversation Manager exposes run-oriented operations (`appendInput`, `cancelRun`, `getRun`, `listRuns`) but **runs are not a separately-stored entity** — they are a *derived view* over the `rawEvents` log that the [Conversation Manager](./README.md) already owns. This page nails down: the segmentation rule that derives runs from `rawEvents`, what happens to input that arrives while a run is in flight (steering), the `continue` input that resumes a failed run, the cross-layer cancellation contract, and the explicit decision to leave deliberate user-driven pause/resume out of scope.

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
- an `InputMessage` with `metadata.admission ∈ {start, followup}` and `trustClass ∈ {user, owner, channel-trusted, channel-untrusted, trigger}`, or
- a `custom` entry with `customType: "run_continued"`, written when a [`continue`](#continue-resuming-a-failed-run-without-new-input) input opens a run without new content.

Everything else with the same `runId` belongs to that run. That covers tool results feeding the next iteration, and **steered `InputMessage`s** (`metadata.admission: "steer"`), which join the live run instead of opening one (see [§ Input admission while a run is in flight](#input-admission-while-a-run-is-in-flight-steering)). Trust class alone never opens a run. A steered `user` message mid-run is part of the run it steered.

**Run ends:** the first of these, walking forward from the start:
- A terminal `AssistantMessage`: `finish_reason ∈ {stop, end_turn, max_tokens}` with no tool calls, where it is the run's **last** entry. A delivered steer can follow a no-tool-call assistant message in the same run, and then that message is not terminal (see [§ Steering boundaries](#steering-boundaries)).
- A `custom` entry with `customType: "run_cancelled"` — runtime persisted this on cancellation (see [Cancellation contract](#cancellation-contract))
- A `custom` entry with `customType: "run_errored"` — runtime persisted this on unrecoverable error
- A `custom` entry with `customType: "run_bounded"` — `maxIterations` cap, context-budget exhausted, or tool-system halt signal (see [agent-runtime § Stop conditions](../agent-runtime/#stop-conditions))

**Open run (the current head):** the tail of `rawEvents` past the last terminal entry, when `state.runStatus === "running"` or `"awaiting-approval"`.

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
4. **No trust escalation.** The steer's trust class is at least as trusted as the run's opening input, ordered `owner > user > channel-trusted > channel-untrusted`. A `delegate` run (a sub-agent's) is compared at the trust the parent delegated to it. `trigger` input never steers, so it needs no place in the order. A run's tool authority was resolved for its opener, and a less-trusted steer would inherit it. That's the injection path this rule closes. A more-trusted steer into a less-trusted run is fine, because it gains nothing.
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

**Delivery** means appending each drained steer to `rawEvents` as an `InputMessage` with `metadata.admission: "steer"`, `metadata.runId` set to the live run, and `metadata.inputId` linking it to its queue entry. Steers are appended in acceptance order, then the loop proceeds to the next model call. By default a boundary drains all pending steers (`inputQueuePolicy.steerDrain: "all"`). Corrections are cumulative context for the same task, and delivering them one per model call costs an extra round trip per message and delays the later ones. `"one-at-a-time"` is available for surfaces that render one answer per message.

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

#### Closing admission atomically

The race that loses input: a steer is accepted just as the runtime decides to stop, nobody drains it, and the run ends with it still queued as a steer for a run that no longer exists. The fix is one atomic operation. At the boundary where the runtime is about to stop, it calls `drainSteering(runId, closeIfEmpty: true)`. Under the conversation lock, the Manager either returns the pending steers, so the run continues and delivers them, or, if none are pending, marks the run's admission closed and returns nothing. A steer that arrives after that is ineligible by rule 1 and gets the fallback at admission. When the run is stopping for any other reason (iteration cap, halt, stop requested), the runtime calls `closeSteering(runId)`, which closes admission unconditionally and hands any pending steers to the [end-of-run disposition](#disposition-when-a-run-ends) in the same locked step. A steer is never accepted into a run that can no longer deliver it.

#### The pending-input queue

Queued input lives with the Manager, **durably in the catalog, not in `rawEvents`**. It can't go into `rawEvents` on arrival (that would break tool pairing), and it can't live only in memory, because then a crash loses input the user was told was accepted.

**Everything about the content is settled at admission. Only the append waits.** When an input is accepted:
- its attachments are written to the attachment store, and the queue entry references them by id
- inbound screening and guardrails run, so input that would be blocked is refused at admission rather than queued
- the content check in steer condition 5 runs

At delivery the Manager appends the `InputMessage` with those references, and the [attachment pipeline](../context-engine/attachment-inlining.md) treats it like any other input. Nothing gets uploaded or screened twice, and a blocked input never sits in the queue looking accepted.

```ts
type PendingInput = {
  inputId: string
  conversationId: string
  delivery: "steer" | "followup"
  targetRunId?: string           // steer: the run it was admitted against
  content: InputContent
  trustClass: TrustClass
  principal: string              // submitter identity, as tool policy sees it
  runOptions?: RunOptions        // followup only
  idempotencyKey?: string        // from the Idempotency-Key header, scoped to principal
  acceptedAt: number
  state: "queued" | "pinned" | "held"
  heldReason?: string            // when held: run_errored, restart, conversation_suspended, or the refusing gate
}
```

Admission publishes `input.queued {inputId, delivery, targetRunId?, position}`. From there, every accepted input reaches exactly one terminal disposition, and each one is published on the Comm Layer:

| Disposition | When | Event |
|---|---|---|
| **delivered** | Appended to `rawEvents`, as a steer at a boundary or as the opener of a followup run | `input.received` with `inputId` and `admission` |
| **withdrawn** | The submitter (or an owner) withdrew it before delivery. `pinned` inputs can't be withdrawn. | `input.withdrawn {reason: "client"}` |
| **returned** | The submitter cancelled the run it was queued against (see below) | `input.withdrawn {reason: "run_cancelled", content}` |

Two non-terminal transitions are also published: `input.converted` when an undelivered steer becomes a followup, and `input.held` when the queue is held.

The queue's size is conversation state, not an event stream. `conversation/{id}/state` carries `pendingInputs: { steer, followup, held }` counts, so a client can show a queue badge from the snapshot it already subscribes to without polling `GET /inputs`. Per [communication-layer § State vs events](../communication-layer/README.md#state-vs-events-reconcile-and-watch-on-every-resource-topic), the count is not also posted to the events topic.

**Capacity.** `inputQueuePolicy.maxPending` (default 20) bounds the queue per conversation. Past it, admission rejects with `409 InputQueueFull`. The queue never accepts input and then drops it. A channel surface that wants to summarize an overflowing burst does that before admission, so the summary is what gets admitted.

**Followup drain.** When a run ends with a disposition that starts followups, the Manager starts the next run from the head of the queue. **Starting a followup goes through every gate a fresh `appendInput` would**: conversation lifecycle state, budgets and cost ceilings, and lane admission. Being accepted earlier doesn't carry approval forward, because the conditions may have changed while the input waited. If a gate refuses, the followup is not started and not dropped: the queue is held with that gate's reason (`input.held`) and released like any held queue. The default is `inputQueuePolicy.followupDrain: "one-at-a-time"`, so each followup opens its own run and run boundaries match requests. `"all"` coalesces consecutive followups that share a principal and trust class into one run. Each stays its own `InputMessage` with its own provenance and is never concatenated into one text.

#### Disposition when a run ends

| Run outcome | Undelivered steers | Queued followups |
|---|---|---|
| `completed`, `bounded` | Converted to followups, ahead of existing followups (they were accepted earlier) | Start the next run |
| `cancelled` | The cancelling principal's own inputs are **returned**. Everyone else's are converted to followups. | The canceller's are returned. Others start the next run. |
| `errored` (including orphaned) | **Held** | **Held** |

The cancel rule follows from what a stop means: a stop withdraws the canceller's own queued work and nobody else's. Returned inputs carry their content in the `input.withdrawn` event, so an interactive surface can restore them to the composer. `cancelRun` accepts `pending: "keep"` to convert the canceller's own inputs to followups instead.

**When the conversation itself changes state**, the queue goes with it, whether or not a run is in flight:
- **Archived or deleted:** every pending input is withdrawn with `reason: "conversation_closed"`, and its content goes back to its submitter on the `input.withdrawn` event. There is no run left to deliver into.
- **Suspended:** every pending input is held with `heldReason: "conversation_suspended"`. Resuming the conversation doesn't release them on its own. They are released like any held queue.

Held inputs are not started automatically. A run that just failed is likely to fail again (provider outage, bad credentials), and a crash loop must not work through the queue one failure at a time. Held inputs are released by a [`continue`](#continue-resuming-a-failed-run-without-new-input), or by the next new input on the conversation. On a new input they drain first, in acceptance order (held steers as followups, since the run they targeted is gone), and the new input queues behind them.

### Continue: resuming a failed run without new input

A run that errored (provider outage, a crash that orphaned it) usually just needs to be tried again from where it stopped. Making the user type "continue" puts a fabricated instruction into the transcript that the model reads as content. A **`continue`** input resumes without that.

`continue` is an input kind on `appendInput` with no content. It is admitted only when no run is in flight. It **opens a new run** with a fresh run id, and that run's first entry is a `custom` marker instead of an `InputMessage`:

```json
{
  "type": "custom",
  "customType": "run_continued",
  "metadata": { "runId": "<new runId>", "continuesRunId": "<runId being resumed>", "requestedBy": "<principal>" }
}
```

The runtime is then invoked against the current head, which is the ordinary stateless replay from [agent-runtime § Resumption](../agent-runtime/README.md#resumption-stateless-replay-from-rawevents). Nothing new is needed in the runtime.

**Why a new run, not reopening the old one.** Terminal runs are immutable: their outcome, terminal reason, and cache validator are stable forever (see [§ Cache validators for derived run resources](#cache-validators-for-derived-run-resources)). Reopening an `errored` run would flip it back to `open` and break every client that cached it or filtered on it. The link lives on the new run (`openedBy: "continue"`, `continuesRunId`), and a chain of continues is a chain of links.

**What can be continued.** The conversation's latest run must have outcome `errored`, `cancelled`, or `bounded`. A `completed` run has nothing to continue and returns `409 NothingToContinue`. The exception is when held inputs exist, and then the `continue` releases them. A run in flight returns `409 RunInProgress`, because a continue is never a steer.

**Repair the head before the first model call, never re-dispatch.** A crash can leave an assistant message whose tool calls never got results. Each unpaired call gets a synthetic result with `metadata.outcome: "interrupted"`, saying the call did not complete and its effects are unknown, so the model should check state before retrying. The call is **not** run again: it may already have had side effects, which is the same rule as [agent-runtime § Resumption](../agent-runtime/README.md#resumption-stateless-replay-from-rawevents). Partially streamed assistant text was never appended, per [cancellation hygiene](../agent-runtime/README.md#cancellation-hygiene), so there's nothing to stitch. If, ignoring markers, the head is an assistant message with no tool calls, the model has nothing to answer. The continue then releases held inputs if there are any, and otherwise returns `NothingToContinue`.

**Held inputs.** Held steers are delivered at the continued run's first boundary, because they were meant for this work. Each one is first checked again against steer conditions 2–6 for the continued run, since the person sending `continue` may not be whoever sent it. A steer that fails the check becomes a followup. Held followups queue after the continued run.

**Authority.** The continued run inherits the trust class and principal of the original opener of the chain. A continue makes the agent act again with that authority, so only that principal or an owner may send it. A less-trusted caller gets `403`. Run options are inherited from the run being continued. The caller may override the model (switching models after a provider failure is the commonest reason to continue) and may narrow the tool whitelist, never widen it.

**Budget.** A continued run is a new run, so it gets a fresh iteration budget. Cost ceilings and conversation budgets apply as to any run.

**Who sends it.** A surface's Retry control, a person, or the Sub-Agent Pool's [opt-in auto-resume](../sub-agent-pool/README.md#orphan-recovery-after-gateway-restart). Never the runtime itself: the runtime does no implicit retry ([agent-runtime § Resumption](../agent-runtime/README.md#resumption-stateless-replay-from-rawevents)), and `continue` keeps it that way by making the retry an explicit, attributable input.

### Cancellation contract

Cancellation crosses three layers — Conversation Manager → Agent Runtime → (transitively) Tool System and Sub-Agent Pool. The contract that ties them together:

**1. Caller invokes `Manager.cancelRun(conversationId, runId)`.**
- Manager verifies the runId matches `state.currentRunId`. If not, returns `RunNotInFlight`.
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

- **Cancel during `awaiting-approval`.** The runtime is parked waiting on a permission decision. `cancelRun` resolves the pending decision as `denied-cancelled` (so any waiting tool dispatch returns a `cancelled` error), the runtime resumes briefly only to append the `run_cancelled` marker and return.
- **Cancel after model call completed but before tool dispatch.** The assistant message is fully formed; append it normally, then append the `run_cancelled` marker. Don't drop the assistant message — it's a real thing the model said, and `rawEvents` is the unedited record.
- **Cancel mid-tool-result trim.** The `ToolResultTrim` checkpoint write is not part of `rawEvents`; it's an Engine-owned `derivedEvents` entry. Cancel it normally; it can be rewritten on resume.
- **Double cancel.** Idempotent. Second `cancelRun` returns the existing cancelled state without re-firing the signal.
- **Cancel of a run that has already terminated.** Returns `RunAlreadyEnded(outcome)` — no-op, not an error.
- **Cancel propagation from parent.** If the parent conversation cancels and this conversation is a sub-agent run, the Sub-Agent Pool delivers the cancel here as a parent-initiated `cancelRun` with `reason: "parent-cancel"`.

The cancellation marker entry in `rawEvents` is what makes everything else derivable. Skipping it is the most common implementation bug; the run becomes indistinguishable from an open run whose process died.

### Resumption after restart

The Manager doesn't directly resume runs across process restarts — that's an [agent-runtime](../agent-runtime/#resumption-stateless-replay-from-rawevents) concern (the runtime is stateless and reentrant). What the Manager *does* do on startup:

1. Load each conversation's header from the catalog.
2. For any conversation with `state.runStatus ∈ {running, awaiting-approval, cancelling}` and no live runtime: this run was orphaned by the previous process death.
3. Append a `custom` entry of type `run_orphaned` to `rawEvents` with metadata `{runId, lastSeenAt, recoveredAt}`. This closes the run for derivation purposes: the run derives as `outcome: "errored"` with `errorDetails.class: "run_orphaned"` (and `terminalReason.category: "failure"`). The outcome enum deliberately has no `orphaned` value — adding one would break existing outcome filters; the errored-vs-orphaned distinction is carried by `errorDetails.class`.
4. Set `state.runStatus = "idle"`, clear `state.currentRunId`.
5. Mark the conversation's pending inputs `held` (they survived in the catalog) and publish `input.held`. Nothing starts on its own after a restart.
6. The conversation is now reachable in its prior state (history intact) but no run is in flight. The user (or the Sub-Agent Pool's auto-resume policy) decides what happens next: send a [`continue`](#continue-resuming-a-failed-run-without-new-input) to resume the orphaned work, or send new input.

This is the **conversation-level** orphan recovery contract. Sub-agent runs that were in flight when the process died have their own recovery flow — see [sub-agent-pool § Orphan recovery](../sub-agent-pool/#orphan-recovery-after-gateway-restart).

### Why deliberate pause/resume is out of scope

The OSS-harness corpus surveyed ships **zero** features for deliberate user-driven run-pause. What they ship instead, in order of universality:

| Feature | Universal? | Notes |
|---|---|---|
| Cancel / interrupt (Ctrl-C, abort signal cascade) | All six | Table stakes |
| Conversation-resume across processes | All six in some form | Reload state and continue from last terminal message |
| Permission-gate pause/resume (sub-agent waiting for approval) | Most production harnesses | Required for any approval-gated tool |
| Orphan / crash recovery for long-running children | Gateway-based harnesses | Synthetic resume message after gateway restart |
| Spawn-pause circuit breaker (block new spawns) | one harness alone | Operational tool |
| Deliberate user-driven run-pause | None | — |

The use cases people imagine for run-pause collapse into other features:

- "Save my work and come back later" → conversation persistence + suspend/resume (covered by `state.lifecycle = "suspended"` and reattach)
- "Stop this runaway thing" → `cancelRun` (covered)
- "Wait, change direction" → a steer, delivered at the next boundary without throwing away the run (covered by [§ Input admission while a run is in flight](#input-admission-while-a-run-is-in-flight-steering))
- "It failed, pick up where it left off" → a [`continue`](#continue-resuming-a-failed-run-without-new-input) input (covered)
- "Wait, let me approve this tool call" → permission gate (covered by `awaiting-approval`)
- "I want to inspect mid-run" → streaming visibility plus cancel-and-restart-from-`rawEvents` (covered)
- "Pause budget consumption while I think" → no real use case once the runtime is stateless and re-prompting is cheap

The implementation cost of deliberate pause is high relative to payoff: mid-stream pause means cancelling the in-flight model call (often impossible mid-generation), capturing partial assistant text and pending tool dispatches, releasing the transcript write lock, persisting enough state to reconstruct the run. Compare to the recommended path — `cancelRun` + later `appendInput`, or `continue` — which works because the runtime is largely deterministic over the same prefix and prompt-cache makes the second model call cheap.

If a real use case for deliberate pause materializes, the natural shape is: a `paused` value in `runStatus`; pause boundaries strictly between iterations (never mid-generation); a `run_paused` custom entry in `rawEvents` that resume reads and continues from. But none of that is built; treat it as future work and don't ship the API surface speculatively.

### Listing and pagination

`listRuns(conversationId, opts?)` walks `rawEvents` for the conversation, segments by the rule above, and returns runs newest-first by default. Options:

- `kinds?: ("live" | "trigger" | "channel" | "delegate")[]` — filter by the trust class of the opening InputMessage. A continue-opened run takes the kind of the run chain's original opener. Default: all kinds.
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
  trustClass?: TrustClass        // defaults to "user" for direct API callers; overridden by trigger / channel surfaces
  runOptions?: {
    model?: ModelQuery           // per-run model override; falls back to conversation routing
    maxIterations?: number       // per-run iteration cap; falls back to global config
    toolWhitelist?: string[]     // per-run tool restriction; intersected with conversation whitelist
  }                              // makes a steer ineligible; on "continue", may override model and narrow tools only
}
```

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

**Idempotency:** clients should send an `Idempotency-Key` header, and surfaces that retry on network failure must. The key is scoped to the submitting principal. A repeat with the same key and the same body returns the original response (`201` or `202`, with the same `inputId`) and changes nothing. That covers both cases: an input that already started a run, and one that is still queued or already delivered. The same key with a different body returns `422 IdempotencyKeyReused`. Keep keys for at least as long as the input is pending, plus a retention window (24 hours is a sensible floor). Without a key, a retried request after a lost response queues the same input twice. `continue` takes the same header, so a double-clicked Retry opens one run, not two.

**Preconditions:** in strict mode one of two forms is required. Absent → 428. Present and mismatched → 412 with the current value in the body.
- `If-Match: "msg-<lastMessageId>"` asserts the log tail. Use it when no run is in flight, including for `continue`. Mid-run the tail moves with every tool result, so this form will usually fail there.
- `If-Match: "run-<runId>"` asserts which run is in flight, the same synthetic identity token cancel uses. Use it to steer or queue against a specific run. It holds iff `state.currentRunId` equals `runId`. Whether the input then steers is still decided by eligibility.

**Error responses:**
- `409` — conversation is `archived`, `suspended`, or `deleted` (state incompatible with starting a run; not a precondition failure)
- `409 RunInProgress` — a run is in flight and the applied mode is `reject`, or a `continue` was sent mid-run. Body includes `activeRunId`.
- `409 RunNotInFlight` — `delivery: "steer"` with `steerFallback: "reject"` and no run in flight
- `409 InputQueueFull` — the pending queue is at `maxPending`
- `409 NothingToContinue` — `continue` with no continuable run and no held inputs (see [§ Continue](#continue-resuming-a-failed-run-without-new-input))
- `403` — `continue` from a principal that may not resume the run chain
- `422 IdempotencyKeyReused` — `Idempotency-Key` repeated with a different body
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

**Error responses:**
- `409 RunNotInFlight` — `runId` does not match `state.currentRunId`; no run is in flight with that id
- `409 RunAlreadyEnded` — run reached a terminal outcome before the cancel signal arrived; body includes `{ outcome: "completed" | "errored" | "bounded" }`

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
| `kinds` | `("live" \| "trigger" \| "channel" \| "delegate")[]` | all | Filter by trust class of the opening `InputMessage` |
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

### Treat each run as a separate conversation

Every `appendInput` creates a new conversation; the "session" is the chain of conversations linked by `parentId`.

**When this works:** for sharply transactional workloads where conversations are genuinely one-shot — a slash-command bot, a webhook responder. Each invocation is a new conversation; `listRuns(parentConversationId)` becomes "list children."

**Why not as default:** breaks the architecture's core commitment that the conversation is the unit of identity for the agent and that history is shared across runs. The conversation is *meant* to outlive runs; a chat conversation has dozens of runs and they share context. Don't shred that to make run derivation easier.

---

## Anti-patterns

- **Persisting runs to a separate table without treating it as a cache.** Two sources of truth that drift; pick one and make the other derivation. (Same anti-pattern as engine-artifact cache being treated as authoritative.)
- **Forgetting to append the cancellation marker.** Cancelled runs become indistinguishable from open runs whose process died. Derivation can't tell what happened. The marker is small, cheap, and load-bearing.
- **Inferring run boundaries from sequence-number gaps.** "If the timestamp jumps by 30 seconds, that's a new run." Brittle; breaks under cancellation, breaks under sub-agent latency, breaks under network jitter. Use explicit metadata (`runId`) on every entry.
- **Spec'ing `pauseRun` / `resumeRun` speculatively.** No OSS harness ships it; the use cases collapse into existing features. Adding the API surface invites callers to depend on it before the semantics are nailed down. Wait for a real use case.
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
- **Auto-starting queued input after a failure.** A provider outage turns the queue into a sequence of identical failures, and a crash loop works through it. Hold the queue until someone continues or sends new input.
- **Log-position proxies as cache validators for state that isn't purely log-derived.** `"msg-<lastMessageId>"` for `listRuns` assumes every representation change appends to the log. Orphan reconciliation and `state.runStatus` leaving the in-flight set break that assumption with no append. Hash the representation, or a change token covering *all* of its inputs — never a subset.

---
