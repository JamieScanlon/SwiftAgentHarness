# Where SwiftAgentHarness departs from the harness spec

**Date Created:** 2026-12-17
**Date Updated:** 2026-12-18
**Classification:** Permanent (kept current: an entry is removed once the code or the spec closes it)

The spec is the locked `harness-template` folder. This is the one place that records where the implementation
differs from it, for review by the spec team and by anyone implementing against the spec. Each area has up to three
lists:

- **Departures:** deliberate choices that differ from what the spec asks, and why.
- **Gaps:** what the spec asks that isn't implemented yet.
- **Questions for the spec:** places where the spec is silent, ambiguous or inconsistent, and what the harness does
  meanwhile.

Spec pages are named relative to `harness-template/`. Numbered lists are numbered within their own list.

**Contents**

- [Agent Runtime](#agent-runtime)
- [Runs: steering and `continue`](#runs-steering-and-continue)
- [Runs: restart recovery, parks and pause](#runs-restart-recovery-parks-and-pause)
- [Planning](#planning)
- [Tool System: callers, deferred tools and result channels](#tool-system-callers-deferred-tools-and-result-channels)
- [Tool System: code mode](#tool-system-code-mode)
- [Tool System: automated approvals](#tool-system-automated-approvals)
- [Context Engine: cache-aware operations](#context-engine-cache-aware-operations)
- [Decision models](#decision-models)
- [Secrets](#secrets)
- [MCP client](#mcp-client)
- [Triggers](#triggers)
- [Placement and devices](#placement-and-devices)

## Agent Runtime

Spec: `core/agent-runtime/`.

### Departures

- **Two iteration budgets.** SwiftAgentKit's configuration still has its own step budget
  (`maxAgenticStepsPerUpdate`) beside the runtime's (`maxTurnLoopContinuationRounds`). `TurnLoop` owns the budget
  that counts; the orchestrator's inner steps aren't used for tool execution on the agent-loop path.

## Runs: steering and `continue`

Spec: `core/conversation-manager/runs.md`, with the agent-runtime, tool-system, communication-layer, modes and
sub-agent-pool sections it links to.

### Departures

1. **`run_continued` payload layout.** The spec nests `runId`, `continuesRunId` and `requestedBy` under
   `metadata`. Swift writes them flat on the marker payload, beside `customType`, like the other run lifecycle
   markers (`run_cancelled`, `run_errored`, …). The marker also carries its own `id`, which becomes the run's
   `firstMessageId` and the `messageId` in the `201` response. Custom transcript rows don't otherwise expose an id
   that clients can anchor on.

2. **Approval supersede isn't implemented.** The spec lets a steer from a principal with approval authority
   resolve a call parked on approval as `superseded`. Swift has no in-loop parked-approval state for the steering
   path. An exec approval waits inside the tool's own execution, so from the loop's point of view that call has
   already started. Under `runtime.stopOnApprovalRequest` the run ends instead of parking. Either way, a steer
   waits for the decision, which is what the spec prescribes for a steer from someone without approval authority.

3. **No sub-agent auto-resume.** The sub-agent pool spec says auto-resume sends `continue`. Swift has no
   auto-resume, so nothing sends one. `Sources/SwiftAgentHarness/Core/SubAgentPool/README.md` notes the contract for when it lands.

4. **Steer condition 5 (content check) doesn't consult the model.** `InputAdmissionRunTraits.acceptsImages` is
   always `true`. The harness has no admission-time capability probe for the run's model, so an image steer is
   not refused there. Image handling falls back to the attachment pipeline at delivery.

5. **A body may lower trust.** The spec never reads trust from a request body. Swift ignores any claim of more trust,
   but honours `inputTrust` when it lowers the caller's own (`user-deferred`, `known-party`, `unknown-party`), so a
   client that relays someone else's words can say so. `InputTrustRank.resolve` ranks the stored level as the spec
   does, and an unrecognized value ranks lowest.

6. **Principal.** A principal is `account:<uuid>` for an authenticated owner account, `sender:<id>` for a
   channel sender named by an in-process channel dispatch, and otherwise the local caller (`local`).

7. **Wire field names.** The request body keeps the existing `ChatRequest` names: `message` (the spec's `content`).
   `GET /inputs` reports `trust`, absent for a direct API caller. `runOptions.model` is a model slug.

8. **Unknown chain opener.** A run's chain opener is remembered in memory and in the durable queue record (the
   last 16 runs per conversation). If it's unknown, for example for a run from before this feature or one that
   has aged out, `continue` treats the local principal as the opener. Only the local caller or an owner can then
   continue that run.

9. **`continue` ignores `runOptions.maxIterations`.** The spec lets the caller override the model and narrow the
   tool whitelist, and says run options are otherwise inherited. Swift inherits the resumed run's
   `maxIterations` and silently drops a caller-supplied one rather than rejecting the request.

### Questions for the spec

1. **No error code for a blocked input at admission.** runs.md says inbound screening runs at admission "so input
   that would be blocked is refused at admission rather than queued". The error list for `POST /messages`
   defines no code for that refusal. Swift returns **`422 InputBlocked`** with `guardrailIds`. Input that would
   start a run immediately is still screened at run start and answered with the blocked-guardrail reply, as
   before, because that path already never saves the message. The spec should name the code and say whether the
   start path should use it too.

2. **Unknown chain opener.** The authority rule ("only that principal or an owner") doesn't say what happens when
   the chain's original opener can't be determined. Swift's answer is departure 8.

3. **`requestedBy` vs the opener's principal.** `run_continued.requestedBy` records who sent the `continue`. The
   continued run acts as the chain opener. The spec doesn't say which principal later `continue`s of the
   continued run should check against. Swift keeps the original chain opener through the whole chain.

4. **Iteration cap on `continue`.** The spec lists what a caller may override (the model) and narrow (tools), but
   doesn't say whether a `continue` carrying `maxIterations` is rejected or ignored. Swift ignores it (departure 9).

5. **Screening twice.** "Nothing gets uploaded or screened twice" conflicts with the followup drain rule that
   "starting a followup goes through every gate a fresh `appendInput` would". Swift reads gates as lifecycle,
   budgets and lane admission, and doesn't re-run inbound guardrails on a queued input at delivery. The spec
   should list which gates the drain re-runs.

## Runs: restart recovery, parks and pause

Spec: `core/conversation-manager/runs.md` (§ Restart recovery, § Parked runs, and the `continue`, cancellation and
endpoint edits that go with them), with the tool-permissions, agent-runtime, sub-agent-pool, persistence,
communication-layer and triggers sections it links to.

### Departures

1. **Where the in-flight record lives.** The spec puts it on the conversation header. Swift keeps it in the
   admission catalog record (`PendingInputQueueRecord`, catalog `state_meta`), next to the pending queue and the
   request ids. That makes a followup start (queue entry, in-flight record, request id) one write, which is the
   property the spec asks the header for.
2. **No lease.** The host is single-process, so startup recovery doesn't take a lease on the in-flight record. A
   record whose `processEpoch` is the current process's is never treated as an orphan.
3. **API keys and channel bindings have no revocation store.** Device sessions are checked against their records. For
   the other credentials the default `RequesterAuthorityChecking` re-resolves the owner verdict and checks conversation
   lifecycle and delegation chains; hosts with a real directory install their own checker through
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

### Gaps and questions for the spec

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
    (see gap 11).
14. **Units of a pause's `until`.** The pause body types `until` as a number without units. Swift reads it as Unix
    time in milliseconds.
15. **Expiry at `until`.** The spec says a pause ends at its `until` or at `maxParkDuration`, and that
    `onPauseExpiry` decides what happens on expiry. Swift applies `onPauseExpiry` at both, so with the default
    (`cancel`) a pause with an `until` cancels the run at that time rather than resuming it. If `until` is meant as
    "resume at", the spec should say so.
16. **Pause and resume during startup.** Before startup re-arms a paused run, pause and resume answer
    `409 RunNotInFlight`; the spec doesn't say whether that window should be `503` with `Retry-After`.

## Planning

Spec: `core/conversation-manager/planning.md`.

### Gaps

- **Plan artifact recovery tiers aren't implemented** (lifecycle invariant 4). The plan's source of truth is the local
  `~/.swiftAgentHarness/conversations/<id>/plan.md`. Journal snapshots, exit-tool recovery and restoring the plan
  from a compaction attachment wait until a remote or ephemeral execution backend exists, since only such a backend
  can lose the local file.

## Tool System: callers, deferred tools and result channels

Spec: `core/tool-system/schema-and-registration.md` § Callers, `deferred-tools.md`, and the three-channel rule in
`result-formatting.md`.

### Departures and gaps

1. **No native provider deferral.** The spec maps `loading: deferred` onto a provider's own deferred-loading field
   where one exists. SwiftAgentKit's request models have no such field, so Swift always uses the harness path: the
   tool stays out of the offered list until loaded. This needs a SwiftAgentKit change first.
2. **No plugin source.** The default "MCP and non-core plugin tools are deferred" has nothing to apply to on the
   plugin side: Swift has no plugin tool source. Only MCP tools default to deferred.
3. **Operator selectors and tool families aren't implemented.** Operators can pin a tool with
   `loading:eager`, but there are no include/exclude selectors and no family grouping.
4. **Validation errors don't carry the schema.** The spec has argument-validation failures echo the expected
   signature. Swift returns SwiftAgentKit's validation text unchanged.
5. **Fixed directory budget.** The directory budget is 8,000 characters and doesn't scale with the context window.
   The spec gives the tiers but no sizing rule.
6. **No-match replies list connected sources only.** The spec also lists configured-but-disconnected servers and
   their descriptions. The harness doesn't keep MCP server descriptions, and disconnected servers have no
   registered tools to count.
7. **A fork's loaded set comes from the journal.** The spec says the loaded set follows branching. Swift rebuilds
   it at the fork point from `deferred_tools_loaded` events instead of copying the parent's current set. A
   conversation whose loads predate those events falls back to the copied set.
8. **`details` is not a separate channel.** Display data stays in `ToolResult.metadata` beside `structuredOutput`.
   Surfaces already read metadata; programs read only `structuredOutput`.
9. **Pin budget.** The spec names a shared byte budget for pinned deferred-source tools but no number. Swift uses
    8 KB of definition JSON, allocated max-min fair across sources. Pins that don't fit stay deferred and are logged
    once.

### Questions for the spec

- `deferred-tools.md` says a load takes effect on the next step. It doesn't say whether a direct call to an unloaded
  tool should count as a load for cache-break accounting. Swift counts it, because the next request's tool list
  changes the same way.
- The spec's no-match reply lists sources "with counts", but doesn't say whether pinned tools from a source count.
  Swift counts only tools still loadable.

## Tool System: code mode

Spec: `core/tool-system/code-mode.md`.

### Departures and gaps

1. **The deadline counts active time only.** Time a program spends parked doesn't count against `timeout_ms`; the
   journal carries the active milliseconds across attempts. See the question below.
2. **One parked call suspends the program.** When a nested call parks, the executor suspends the outer call on that
   park alone. If two concurrent nested calls park, the second is re-dispatched when the program resumes and parks
   again then.
3. **Concurrent nested approvals share one durable park.** A nested approval parks the run under the outer call's
   id. Two nested approvals waiting at once under one `code` call share that id, so the first decision's wake
   removes both parks. The second wait still finishes in-process, but it wouldn't survive a restart.
4. **Journals live with the conversation's engine artifacts.** They work on every persistence backend and are
   deleted with the conversation. Evicting a conversation's engine artifacts through the API also drops the journals
   of parked programs. A resume whose journal is gone fails with a journal error rather than running the program
   again.
5. **Memory cap.** WasmKit's resource limiter is SPI-only, so the hard memory ceiling is the module's linked
   `--max-memory` (256 MiB), with QuickJS's own allocator limit (64 MiB by default) enforced inside it.
6. **`interruptBehavior: cancel` isn't modeled.** A pending steer never aborts a running program; the program's
   deadline bounds the wait, as for any `code` entry without that declaration.
7. **Divergent replays don't abort leftover nested calls.** A refused replay ends the outer call with an error, but
   nothing aborts nested calls an earlier attempt left running in another process.
8. **Nested-call records have no usage.** Records carry parent id, arguments, outcome and duration. Per-call usage
   isn't collected. The receipt is the outer result's `codeMode.nestedCalls` metadata plus the lifecycle events.
9. **Discovery gaps.** `listTools(namespace)` returns signature lines without namespace instructions, and
   `searchTools` doesn't list configured-but-disconnected sources. Swift keeps neither MCP server instructions nor
   disconnected servers' descriptions.
10. **Discovery functions return promises.** `listTools`, `searchTools`, `describeTool`, `store` and `load` are
    awaited like tool calls, which keeps one calling convention in the prelude.
11. **No freeform grammar input.** The program is always sent as a JSON string; SwiftAgentKit has no
    grammar-constrained tool input.
12. **No native provider binding.** The provider-run variant (allowed-callers on client tools) isn't implemented.
    The harness executor is the only path.
13. **Activation is per harness and per model.** `AgentHarnessConfiguration.codeMode` forces code mode on or off,
    with per-model overrides. There is no per-agent-profile override yet.
14. **Paths without nested approvals or events.** Batched model dispatch and the re-dispatch after a `code` call's
    own approval build nested dispatchers without the approval handler or observer. Nested approvals there fail as
    "needs approval", and nested calls emit no events. `code` is serial-only, so batching never carries it.
15. **JSON `null` in schema validation.** EasyJSON has no null case, so `JSONSchemaValidator` doesn't check
    `"type": "null"`. Program values travel as JSON text, so a program's own `null`s survive.
16. **Output budget in bytes.** `max_output_tokens` becomes a spill threshold at four bytes per token.

### Questions for the spec

- **Does parked time count against a program's deadline?** The divergence rules list "the deadline passed" as a
  reason to refuse replay, which reads as wall-clock time from the first start. A program parked on a human
  approval would then often expire while waiting. Swift counts active time only.
- **How should two nested parks under one outer call be represented?** The runs spec parks a run per tool call id,
  and the outer `code` call is the only id the provider knows.
- **What should the receipt contain once the program finishes?** The spec says records are summarized to a receipt
  but doesn't give the receipt's fields or say where it is stored relative to the outer result.
- **Should a failure to start the engine withdraw code mode for the rest of the turn?** Swift reports the failure as
  the `code` call's error and keeps offering `code`. The spec forbids a silent fallback but doesn't say whether an
  announced fallback to the full catalog is allowed.

## Tool System: automated approvals

Spec: `core/tool-system/automated-approvals.md`, `permissions.md`, `surfaces/interface/approval-ux.md`,
`surfaces/triggers/scheduling.md`, `backends/providers/decision-models.md` and `core/model-pool/model-classes.md`.

### Departures

- **No `mode` provenance source.** The harness has no permissive bypass mode: `approvalPolicy .never` only stops
  adding approval requirements, it never lets a flagged call through. The spec now lists the row only for harnesses
  that have such a mode. If one lands here, add the case between `allow-always-rule` and `timeout-behavior`.
- **Only automations are known to be unattended.** `ToolApprovalWaitRequest.canAskPerson` becomes `false` on an
  automation's run whose owner has no approval surface. For every other run, a headless API run included, the harness
  can't tell, so it assumes a person is reachable and lets the ask's timeout decide, as the spec allows.
- **Elevated tools are human-only, with no opt-in.** The previous `allowElevatedTools` opt-in is gone: the spec
  lists sandbox escape and elevation among the human-only classes.
- **Durable reviewer state is the host's choice of store.** The streak, recent denials and denied operations live
  behind `ApprovalReviewerStateStoring`. The gate defaults to `InMemoryApprovalReviewerStateStore` so tests and
  embedded hosts share no files. The spec asks a host whose pending approvals survive a restart to persist this state
  with them; such a host must pass `FileApprovalReviewerStateStore()` (JSON per conversation under
  `~/.swiftAgentHarness/approvals/reviewer`).
- **Standing grants are in memory unless the host says otherwise.** The spec now allows a grant ledger of its own.
  `StandingGrantLedger` keeps it over `StandingGrantStoring`; a host that wants grants to outlive the process passes
  `FileStandingGrantStore` (`~/.swiftAgentHarness/approvals/standing-grants.json`).
- **The ledger has no slash command.** The spec wants it reachable from the surface, the CLI and the API. The API has
  it, and a CLI host can bind the same `HarnessRuntimeSession` methods. There is deliberately no slash command: a
  schedule's own prompt text could otherwise approve its own denied operations.
- **Lost authority needs the host's checker.** A grant is invalidated when its maker loses approval authority over the
  automation. The harness checks at every use, but only a host that installs a requester-authority checker can report
  that a user or an API key has lost it. Without one, authority counts as still held.
- **Keeping cards out of the announce channel is the host's routing decision.** `AutomationApprovalRouting` answers
  whether an automation's owner can be reached, as the spec's routing seam does. Where the card then appears is up to
  the host.

### Gaps

- **Delegate tool calls skip the dispatch preflight, except for agents on devices.** Sub-agent spawn and delegate
  calls are routed to the sub-agent pool rather than through `AgentLoopPortAdapters.preflightOutcome`. For A2A and ACP
  delegates that a model calls, nothing asks the user first: the pool launches them as already permitted, although
  their `permissionPolicy` is `ask-user`. They also get no provenance note and aren't reviewer-eligible. Agents on the
  owner's devices do pass the preflight, so they are asked about like any other call.
- **Some human-only names are placeholders.** `ApprovalHumanOnlyClasses.builtInToolNames` includes permission-settings
  and card tool names that no bundled tool uses. A tool that does that work under another name must carry the
  `human-only` registry tag. `fill_credential` isn't in the class, because it also fills logins; its card fills always
  ask a person from inside the session, where no reviewer or grant applies.
- **No executable content hash.** The spec allows a mutable file operand in a grant when its content is hashed.
  The harness doesn't hash operands, so interpreters running files and executables outside the system bin
  directories are never grantable.
- **Automation definitions carry no working directory or tool restrictions.** Scheduled tasks and webhook routes
  have no such fields today, so the generation doesn't cover them and the scope line has no "in `<dir>`" part.
- **Generated Python bindings weren't regenerated.** `openapi/openapi.yaml` documents the ledger, overrule and
  elicitation routes and the new answer fields; `openapi/scripts/generate-python-bindings.sh` needs running in an environment
  with the generator installed.

## Context Engine: cache-aware operations

Spec: `core/context-engine/cache-aware-operations.md`, with the matching edits to `compaction.md`,
`system-prompt-composition.md`, the Model Pool and the provider README.

### Departures

- **Anthropic's `persistent` cache-control type predates this update.** The harness kept it for the long tier, so
  the "pin the top-level setting at the lowest level" guidance applies to effort only.
- **Runtime bindings key on the model protocol.** Cache capabilities are looked up by `modelProtocol` and endpoint
  model id, not a separately configured provider id. Two providers that share a protocol share a catalog row.
- **The per-turn thinking override is invisible to the series.** Effort comes from the settings default, the mode
  and the conversation's routing preferences. A turn-level thinking override doesn't reach the engine, so it is not
  recorded in the history.
- **First-call notes are now persisted carriers.** The trigger reminder, `[Active Memory Recall]` and
  `[Skill Shortlist]` used to be prepended ephemerally at index 0 on the first model call. They now go into one
  stored `<turn-context>` carrier after the user message, so later calls in the run replay the same bytes.
- **The tool-surface signal is coarse.** Code mode on or off, and whether the deferred-tool directory is present,
  define the tool surface for rebuild detection. Individual tool changes go through pin-and-gate instead.
- **Continuation has no production adapter yet.** `ContinuationEncodingLLM` and `ContinuationEncodingAdapter` are in
  place, cover streaming and full replies, and are gated to the provider's own endpoint, but no bundled adapter
  conforms.
- **Only the compaction summary shares the cache.** The pre-compaction memory flush and the "give the final answer"
  request still go through their existing paths, and no memory flush follows a precomputed summary.

### Gaps

- **No surface warns before an effort change that breaks the cache.** The engine logs it, but the UI doesn't yet
  get a pre-change warning.
- **No encoding has been measured.** Every bundled model has the conservative row (`note`, `pin`, `break`, tool choice
  inside the cache key). Promoting one needs measured cache reads on that model and endpoint.
- **Reinjected skills and files break the prefix once.** After a compaction they appear only on the request that
  commits it, so the next request misses the cache from that point.
- **Calls aren't checked against the pinned tool definition.** The harness has no argument validation at all, so a call
  shaped for a pinned definition that has since changed reaches the tool as it is.
- **Continuation state, the cache-sharing book and held summaries aren't persisted.** Losing them costs one full
  request or one cold summary, as the spec allows.
- **Archive doesn't release provider session state.** Only deletion calls `releaseSession`; the harness has no
  archive operation that reaches the runtime.

## Decision models

Spec: `backends/providers/decision-models.md` and `core/model-pool/model-classes.md`. Behavior chosen where the spec
is silent or ambiguous, and gaps worth revisiting. How to set decision models up is in `docs/DECISION_MODELS.md`.

### Wire and codecs

| Topic | Behavior |
|---|---|
| Image assets | The spec's `ImageAsset { mediaType, blobRef }` is carried as inline bytes (`data: Data`), because the decide path has no blob-store resolver. Switch to `blobRef` once one exists. |
| `parts` image encoding | Multipart with a JSON part named `request` plus one part per asset key. The spec doesn't fix the vendor layout. |
| `images-array` encoding | `images` is ordered by sorted asset key. State strings exactly equal to an asset key are rewritten to that integer index. |
| Decide bindings' `ModelProtocol` | Decide-only bindings carry the placeholder `.openAIAPI`. Nothing reads it, because non-`generate` rows are filtered out of every chat path (`ModelQuery`, slug index, `getAvailableModels`, `resolve`). |
| Logprobs emulation rung | SwiftAgentKit has no logprobs API. The codec sends `logprobs` / `top_logprobs` in `additionalParameters` and reads `modelMetadata.top_logprobs`. No adapter fills that in today, so the rung is chosen only when a `generate` profile declares a `logprobs` feature. Otherwise the schema rung is used. |
| 413 shrink retry | Image assets are re-encoded at half size, never below the binding's image window, and retried once. Assets are never dropped, because a gating question would lose its evidence. |
| Endpoint paths | `serverURL` is the API root. A URL ending in the surface's endpoint path is trimmed at config time, and `DecisionEndpoint.url` leaves a base that already ends in the path unchanged. Both the decide call and the `v1/models` warm-up use it. |

### Selection, policy, and cost

| Topic | Behavior |
|---|---|
| Stage-2 failure in a cascade | The call fails conservatively with `onError`. The stage-1 answer is kept on `DecisionOutcome.firstStage`, for audit only. |
| Fallback with no `compatGroup` | A tuned role whose primary has no `compatGroup` has no legal fallback. |
| Fallback on `auth-error` | Not a decide fallback trigger. This follows the spec's list. The `generate` path (`ProviderFailoverBridge`) does rotate on `auth-error`, so the two paths differ. |
| `.unavailable` deferral | Also matches any uncalibrated result. |
| Language strengths | A ranking preference (strong +, weak −, unlisted −), not a hard filter. Emulation is never chosen implicitly. |
| Unknown cost | Unknown projections pass the role's `maxUSDPerCall`, and `BudgetAccounting.authorize` receives `nil`, so the budget policy's `projectedCostFallback` decides. |
| Emulation cost | Emulated calls settle input tokens plus output tokens at the chat model's output price (`DecisionCostEstimator.settleEmulated`). Cost is unknown when the chat model has no output price. |
| Echoed aliases | A response whose `model` is an alias is treated as untuned. A name counts as an alias when declared, when configured with `aliasOf`, or when it matches `*-latest` / `*-preview`. A versioned id that ends in `-preview` would be misread; pin a different name if that comes up. |

### Use cases

| Topic | Behavior |
|---|---|
| Gatekeeper option vs. bands | Policy bands for a choice question don't name the option, so a confident concern would also land in the act band. The gate therefore requires `clear` as well as `act`, and evaluates concerns against the separate `denyPolicy`. A per-option axis in `DecisionPolicy` (`on: "p(option)"`) would close this gap. |
| Gatekeeper "user's messages" | Only user messages whose trust resolves to `trusted` (`system`, `user-direct`, `known-party`). Unstamped messages count as low trust unless `includeUnstampedUserMessages` is set. Harness-injected messages, automation messages, assistant text, and tool outputs are always excluded. On an automation's run, the automation's own prompt is sent as `automation_prompt` instead. |
| Gatekeeper wire contract | `approvalResolutionKind` and `approvalSource` gain `classifier`, and the lifecycle `source` is `runtime.approvalClassifier`. |
| Model routing scope | Only the per-turn `main` model and `decide` rank stages are routed. `compactor`, `background-small`, and `subagent` aren't resolved through role bindings in this codebase. Cache warmth is approximated by "has history on the current model", because the Pool has no per-model cache telemetry. |
| Route receipt schema | `openapi/schemas/ws/route-receipt-wire.schema.json`. The generated Python enum was updated by hand. The bundled TUI doesn't render receipts yet. |
| Other contracts | `embed`, `rerank`, `render`, `transcribe`, `session`, and `parse` have profile types and well-known roles but no slots, codecs, or job/session state machines. They are out of scope for this work. |

## Secrets

Spec: `backends/secrets/README.md` and `egress-proxy.md`, with the matching edits to `permissions.md` (Secrets and
fills), `execution-environments/README.md`, `computer-use/README.md` and the provider README.

### Departures

- **Only the local backend is `proxied`.** On macOS the local sandbox gets the proxy through its seatbelt profile.
  Docker, SSH, docker-browser and OpenShell report `direct`, because there's no bridge yet that carries the proxy
  into a container or a remote host. Protected entries are withheld on those backends, and the command result says so.
- **Seatbelt paths are canonicalized with `realpath(3)`**, since `/var` is a symlink the seatbelt doesn't follow.
- **Plain HTTP is forwarded only to a literal loopback address.** Every other destination must use CONNECT.
  Placeholders never travel unencrypted off the machine.
- **Compressed chunked request bodies are buffered whole**, within the body limit, so they can be decoded,
  substituted and re-encoded. Identity chunked bodies stream through the substituter. Unknown content encodings to a
  bound host are refused.
- **The in-memory store is the default.** `ConversationRuntimeDependencies` builds `SecretsService` over
  `InMemorySecretStore`. `EncryptedFileSecretStore` exists, keyed from the keychain or a `0600` file, but no host
  installs it yet, so entries don't survive a restart.
- **Operator traffic settings are API-only.** The allowlist and bypass list are set with
  `SecretsService.configureEgress`. There's no settings-file entry yet.
- **A masked field the page uncovers is blacked out, and a frame that can't be checked is dropped.** The managed browser
  obscures filled card and address fields in the page and checks them around every capture. A live view can therefore
  skip frames on a page that keeps changing its fields.
- **Focus moving away mid-fill isn't a refusal.** The spec lists it as one. Values are written directly into the field
  rather than typed, so focus doesn't affect where they go, and the fill still confirms the page kept them.
- **Only an identifier is ever typed.** An identifier the page discards is typed as trusted input instead, as the spec
  allows. A password or card value the page discards is a refusal.
- **Provider references resolve at catalog reset, not at an activation hook.** The harness has no separate
  activation phase, so `resetConversationsFromCatalog` resolves auth-profile references before restoring
  conversations, under the local owner scope. There is no per-tenant activation.

### Gaps

- **No placeholder through the model-call chain.** Provider credentials resolved from references are handed to
  SwiftAgentKit's adapters as values at construction. Carrying a process-local placeholder to a guarded HTTP client
  needs a client hook in SwiftAgentKit.
- **Redaction covers tool results only.** The `secret-redaction` middleware scrubs content, error and structured
  output. Events, logs, compaction inputs and memory writes aren't scrubbed against the registry yet.
- **Code-mode interpreters get no placeholders.** Ambient interpreters run without secrets rather than with
  placeholders.
- **No job-scoped grants.** Grants are per process. A background process keeps its grant until it exits or is
  killed. Ending the run doesn't revoke it.
- **Nothing outlives the harness.** The proxy and its CA stop with the harness, and processes that should outlive
  it aren't supported.
- **No request signing by the proxy.** Only placeholder substitution is supported, not schemes such as SigV4 that
  sign the request with the secret.
- **Sub-agent exec runtimes have no egress provisioner.** Commands run by sub-agents through
  `SubAgentHarnessACPClientDelegateFactory` get no placeholders.
- **Only the managed browser fills.** Native-app fills (`SecretBindings.apps`) are in the policy and the session,
  but no desktop target adopts `CredentialFillingTarget` yet, so fills there are refused in favor of a handoff. No
  target suspends capture instead of masking.
- **`ModelManager`'s discovery store doesn't see references.** Model discovery builds its own `AuthProfileStore`, so a
  provider whose only key is a reference isn't discovered, though calls through the factory resolve it.
- **No doctor command for plaintext residue.** Nothing yet finds keys left in config files after moving to
  references.

## MCP client

Spec: `cross-cutting/extensibility/mcp-client.md`, with `README.md`, `core/tool-system/result-formatting.md` and
`schema-and-registration.md`. The code is in `Sources/SwiftAgentHarness/Cross-Cutting/Extensibility/MCP/`.

### Departures

- **SwiftAgentKit's types at the seam.** The harness uses the Kit's `JSONValue`, era, catalog and content types, and
  its era detection. EasyJSON can't represent `null`, so values are converted at the Tool System boundary, where a
  null member is left out.
- **Refusing a request ends the call.** A modern server's `inputRequests` have no refusal, so a request for sampling,
  or for a method the client doesn't know, fails the call with a fixed text. A link that is neither `https` nor
  `http` on this machine is answered as cancelled.
- **Elicitation is offered to modern servers only.** A modern server's call ends while a person answers, so the wait
  can be parked and survive a restart. A legacy server asks inside an open call, which can't be parked, so the
  capability isn't declared to it. One that asks anyway is refused, and its call goes on.
- **A reopened subscription reads the tool list again.** A change announced while the subscription was down never
  arrives, so the harness doesn't wait for the next `ttlMs` to find it.
- **Lost servers are connected again when they are needed.** The spec asks only that a reconnect never repeats a call.
  - A call to a server whose connection is gone connects it first, so nothing is sent twice. Its known tools stay
    declared meanwhile.
  - A server that couldn't be reached at startup has no tools to call. It is tried again in the background when the
    tool list is read, which doesn't wait for it.
  - A legacy server that forgot the session, as after a restart, answers `404`, and SwiftAgentKit ends the connection.
    It is connected again, and the model is told the call may not have run and to call again if it still needs to.
  - Failed attempts are spaced out, from one second up to a minute. A server that needs a person to sign in is left
    alone until somebody connects it.
- **A read-only claim needs trust.** Being read-only can skip an approval, so a tool's own `readOnlyHint` counts only
  on a server whose annotations the operator trusts (`MCPCallResendPolicy.trustsAnnotations`).
- **Tool names are always prefixed.** Every MCP tool is registered as `mcp__<server>__<tool>`, at most 64 characters.
  A pair whose names don't fit that shape gets a sanitized name ending in a short hash of the originals, so nothing
  is dropped and no two tools share a name. Permission rules and mode tool lists that name MCP tools must use the
  prefixed names.
- **Credentials are never asked for through elicitation.** The harness refuses the elicitation and points the model at
  the masked credential request. It doesn't offer the optional `secret-input` rendering. Whether a field asks for a
  credential is judged from its name, title, description and format and the message around it, so an unusual wording
  can slip through, and a harmless field can be refused.
- **A question that can't be encrypted isn't asked.** The park's checkpoint, card and answer are sealed with a key
  from the keychain, or a `0600` file where there is none. Without a usable key the call fails instead of waiting. If
  the key is lost while a call waits, the call ends with a text saying the wait was lost.
- **Audio is marked by default.** Spilling audio to the results directory is an option (`spillAudio`), off by
  default. Binary resources are saved to the conversation's results directory.

### Gaps

- **A sign-in can still open on a reconnect** when the host passes its own `MCPOAuthHandler` or its own `MCPManager`:
  SwiftAgentKit runs the sign-in inside the reconnect. Such a host can pass `MCPOAuthHandler(allowsNewSignIn: false)`
  to never start one, or check `MCPServerConnections.isReconnectingOnItsOwn` in its own callback receiver. Without a
  handler, no browser opens.
- **A change during a reopening can be missed.** SwiftAgentKit reports a reopened subscription when it asks for it, not
  when the server confirms it. A change between the two shows up after `ttlMs`.
- **Resources can't be read by the model.** No harness tool reads MCP resources, so a resource link in a result names
  no tool that could open it.
- **A host's own manager can't ask people** unless the host declared elicitation on its clients before connecting
  them. `MCPServerConnections.connect(configFileURL:)` does that by itself.
- **Counters aren't published.** `MCPServerCounters` keeps per-server snapshots and logs era verdicts and demotions.
  It isn't wired to the lifecycle event stream or a REST route.

### Questions for the spec

- **What does a `200` with a JSON-RPC error mean during era detection?** The spec's table sends only a `400` without a
  modern error on to `initialize`. Some legacy HTTP servers answer an unknown method with status `200` and "method not
  found" in the body. SwiftAgentKit treats that as a refusal and tries `initialize`, so such servers connect. The
  table should say so, or say that they need `protocol: legacy`.
- **How does a client refuse an input request on the modern era?** The spec asks for sampling to be refused, and the
  protocol has no such answer. The harness ends the call.

## Triggers

Spec: `surfaces/triggers/`.

### Departures

- **`events/` serves two roles.** `file-event-triggers.md` keeps the event *queue* and the *configuration store*
  strictly separate. We keep both in `events/`, discriminated by `FileEventPayload.type`: `immediate` is a queue
  event, `periodic` / `one-shot` are registrations. The registration half now goes through
  `TriggerRegistrationService`, so those rows get creator stamping and an audit trail and are visible to
  `schedule_list` — previously they were written straight to the store with no creator and were both invisible and
  undeletable from the tools.

### Gaps

- `timezone` is decoded on file-event payloads but neither stored on `ScheduledTask` nor honored by `CronSchedule`.
- Session-scoped rows die with the process but are not dropped on conversation reset (no lifecycle hook is wired).
- `schedule_update`'s approval gate is a hard refusal rather than an approval prompt, pending the phase-3 tool
  consolidation.

## Placement and devices

Spec: `core/placement-and-devices.md`, `core/communication-layer/README.md`.

### Departures

1. **The Gateway's device id.** The machine running the Gateway is always the device `gateway`. It isn't enrolled and
   has no key. The spec doesn't say what a workspace on the Gateway's own disk names.
2. **`DeviceRecord.principal`.** A device record carries the principal it signs in as. The spec puts the principal only
   on the session, which leaves nothing to say whose device it is before the first sign-in.
3. **Two key types.** `publicKey` is `ed25519:…` or `p256:…`, because a Secure Enclave only holds P-256 keys.
4. **Tokens don't survive a Gateway restart.** Sessions are stored and tokens aren't, so after a restart a device signs
   in again with its key. A lapsed token answers `DeviceTokenExpired`; only a revoked one answers `DeviceRevoked`.
5. **A Gateway still answers callers without a credential by default.** `requireCredentialOnEveryRequest` turns that
   off. Existing local clients have no device key, so turning it on for everyone would lock them out. Until it is on,
   a revoked device can still reach the API as an anonymous caller if it can reach the port.
6. **Who manages devices.** Enrolling and changing grants needs a trusted device or the Gateway's own process; an
   account token alone isn't enough. Listing and revoking work with an account token, so a lost phone can be cut off
   from anywhere.
7. **Presence is new here.** The spec derives device presence from an existing client-presence map. Swift had none, so
   the map of live connections in `DeviceConnections` is that map. A WebSocket ping every 30 seconds takes the place of
   a TTL. Connections without a device session aren't in it.
8. **State topics don't replay.** `devices/registry` and `attention` answer a subscribe with the current value whatever
   `since` says. Only the latest value matters.
9. **Closing a socket cancels the run only for callers without a device.** The older behaviour stays for clients that
   don't sign in with a device key. A device's connection can drop and come back while its runs carry on.
10. **Device call ids.** The spec uses the `tool_use` id. Some models reuse those within a conversation, so Swift's id is
    `conversation/run/tool_use id/random`. It stays the same across reconnects and restarts.
11. **Offers travel over the socket.** The spec publishes the capability manifest through an ordinary RPC. Swift sends it
    in the `device_host` frame, checked against the same session and grants, because the offer and "this connection
    takes calls" belong together. A device has one hosting connection; the latest wins.
12. **A long device call parks even while its device stays connected,** shortly before the tool-call time limit would end
    it. The spec parks only on a drop.
13. **A Gateway crash during an unparked device call** gives the model `interrupted`, like any other call that was
    running. The device stops and forgets that call at the next `reconcile`, because nothing waits for it any more.

14. **Workspaces outside a device's offer are refused.** A device offers folders, and a conversation's workspace has to be
    one of them or inside one. The device checks again on every call.
15. **Elevated commands go to one chosen machine.** `toolPolicy.elevated.path` is `gateway` (the default) or
    `device:<id>`, for all sandbox backends together; the spec allows a choice per backend. The device must offer to run
    commands. A command the sandbox denied isn't sent to another machine by itself: the model has to ask for that. In a
    device's workspace there is no elevation unless a path to a device is set.
16. **A risk class is worked out when the tool doesn't give one.** A read-only tool is `read`, file edits are `write`, an
    elevated call is `elevated`, and everything else is `execute`.
17. **Approval ids are the harness's own.** An id names the conversation, run, tool, arguments and route, so it stays the
    same across devices and restarts. The same call asked about twice in one run has one id.
18. **What an answer covers.** Rules and standing grants for file and shell tools hold only for the machine they were
    given for. Rules given before devices existed hold for the Gateway.
19. **Slash commands can't carry a verification,** so a device that has to verify the person first is refused there and
    has to answer from its card.
20. **Trust of device events.** An event from an enrolled device is `known-party`, or `unknown-party` when the device says
    the text comes from a stranger. Like a scheduled trigger's text, it isn't the owner's own words, so it never counts as
    `user-direct`. Devices that may only show things can't send events.
21. **Display hosts still get the old initiator names.** A lease's initiator is `{trust, ownerVerdict}` here, and travels
    to a display host as `operator`, `non-owner` or `trigger`, because hosts already in use know only those.
22. **Displays use channels, not calls.** The spec sends display actions to a device as `invoke` requests. Swift opens a
    channel on the same connection and speaks the display-host protocol over it, as with any other display host. Display
    actions therefore aren't in the device's call journal. A lease survives a short drop; a batch that was running when
    the connection dropped fails, without saying how far it got, and isn't sent again.
23. **Agents on devices don't report progress.** The device answers once, with the final report, so an agent on a device
    has no idle timeout. The host grace (ten minutes) and the offering's own timeout bound it. The call isn't a park: a
    Gateway restart ends it as `interrupted`.
24. **Models on devices don't stream.** The whole answer arrives at once. A model is offered only while its device is
    connected, unlike a tool, because the spec has models follow presence.
25. **A conversation on a device's model is never moved to another model.** When the device is away the call fails, rather
    than falling back to a vendor's model, which would send a private conversation somewhere its owner didn't choose.
    For the same reason a device's copy of a model isn't merged with a vendor's copy.
26. **Which hosts are local.** `ModelManager(localHosts:)` says whether the Gateway's own models, and which devices' models,
    satisfy `local-only`. By default all do. A model on a host that isn't local has no locality, so a role that asks for
    one refuses it.
27. **What counts as news.** A notification goes out for the end of a run that a trigger or a finished background task
    started, and when a run carries on after waiting at least a minute for something other than a person or a dropped
    device. The end of a run the owner started by hand isn't announced. Notifications aren't stored: with no device
    connected they go to the host's push hook, and without a hook they are lost.
28. **Device health is counted in memory.** Availability, drops and latency start afresh with each Gateway process.
29. **Events without a device.** `deviceId` is missing from an event about a device tool that the device no longer
    offers, because only the offer ties the tool's name to a device. Everything else names a device or `gateway`.
30. **The outbox doesn't send in strict order.** Answers to approvals go ahead of messages, because a message may wait for
    the run an answer unblocks. Messages of one conversation keep their order; a busy conversation doesn't hold up others.
    A message goes out with `If-Match: *`, so it is added after whatever was said since, and its request id keeps it
    from being posted twice.
31. **A device keeps the last full state of a conversation, not its events.** It resumes from the last transcript
    sequence it saw. Progress of a running turn isn't kept.

### Gaps

1. **No compaction hooks.** The spec adds the workspace to `before_compaction` and `after_compaction`. Swift has no plugin
   hook system for them to run in.
2. **No `sessionPatch`.** The spec renames its `permissionMode` to `mode`. Swift's slash commands have no such field.
3. **Remotes that name a disk path, and shallow clones,** don't identify a project, because neither says the same thing on
   another machine. Such a checkout gets an id of its own.

### Questions for the spec

1. **`RiskClass` is used but never defined.** Swift uses `read < write < execute < elevated`.
2. **The first device.** Enrollment needs an already trusted device, and nothing says how the first one gets in. Swift
   lets the process running the Gateway enroll it.
3. **Attention decay.** No number is given. Swift uses five minutes since the last reported touch.
4. **Default grants.** The spec gives examples but no defaults per device class. Swift's are in `DeviceGrants.standard(for:)`.
5. **A lost acknowledgment.** When grace runs out without an acknowledgment, the spec says "nothing ran". The device
   may have sent one that was lost as the connection dropped, so the call may have run. Swift follows the spec's table.
6. **How long the attended device has an approval to itself.** The spec says "a short delay". Swift waits 15 seconds.
7. **How fresh a local verification has to be.** Swift takes a device's signature for one answer, for five minutes.
