# Where SwiftAgentHarness departs from the harness spec

**Date Created:** 2026-12-17
**Date Updated:** 2026-12-19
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

2. **No sub-agent auto-resume.** The sub-agent pool spec says auto-resume sends `continue`. Swift has no
   auto-resume, so nothing sends one. `Sources/SwiftAgentHarness/Core/SubAgentPool/README.md` notes the contract for when it lands.

3. **Steer condition 5 (content check) doesn't consult the model.** `InputAdmissionRunTraits.acceptsImages` is
   always `true`. The harness has no admission-time capability probe for the run's model, so an image steer is
   not refused there. Image handling falls back to the attachment pipeline at delivery.

4. **Principal.** A principal is `account:<uuid>` for an authenticated owner account, `sender:<id>` for a
   channel sender named by an in-process channel dispatch, and otherwise the local caller (`local`).

5. **Wire field names.** The request body keeps the existing `ChatRequest` names: `message` (the spec's `content`).
   `GET /inputs` reports `trust`, absent for a direct API caller. `runOptions.model` is a model slug.

6. **A continue whose opener can't be checked right now** answers `503 AuthorityUnavailable` with `Retry-After`. The spec
   names what a lost authority gets (`403`), and what restart and the followup queue do when the authority service is
   unreachable, but not what a person's `continue` gets.

7. **No operator maximum for `maxIterations`.** The spec caps a run's `maxIterations` at the operator's maximum. The harness
   has no such setting, so the number a caller sends is used as it is.

## Runs: restart recovery, parks and pause

Spec: `core/conversation-manager/runs.md` (§ Restart recovery, § Parked runs, and the `continue`, cancellation and
endpoint edits that go with them), with the tool-permissions, agent-runtime, sub-agent-pool, persistence,
communication-layer and triggers sections it links to.

### Departures

1. **Where the in-flight record lives.** The spec puts it on the conversation header. Swift keeps it in the
   admission catalog record (`PendingInputQueueRecord`, catalog `state_meta`), next to the pending queue and the
   request ids. That makes a followup start (queue entry, in-flight record, request id) one write, which is the
   property the spec asks the header for. The latest run's requester (`lastRun`) is kept there too.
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
7. **Crash-loop alert content.** At the limit Swift logs an error naming the tool calls in flight in the last
   assistant turn. The spec asks for an alert naming the suspect calls across the chain; only the current turn's are
   listed.
8. **Recovery lane and sub-agent children.** A child's restart continuation runs on the sub-agent lane like any
    child run, not on the `recovery` lane. A continued parent may be waiting on its child, so queuing the child
    behind other continuations can deadlock with a small lane.
9. **Startup ordering.** Continuations and followups that recovery reserves wait for startup to finish
    (`StartupGate`), so they never race the projection rebuild. `run.recovered` is published during startup, so it
    reaches only publishers bound before `resetConversationsFromCatalog`.
10. **Waits in a live process keep their runtime.** The spec has a parked run give up its runtime and lane slot. Swift
    stores the wait durably (marker and park record) but, while the process lives, the waiting call keeps both, and
    the decision or signal resumes the same call. That holds for approvals, tool parks and programs. In-process
    sub-agent children are awaited by their parent's spawn tool, so releasing the runtime would need delegation parks
    first. Only a park re-armed after a restart is woken without a runtime.
11. **Approvals that aren't tool calls.** Exec and slash-command approvals still wait in memory only; a restart
    loses them as before.
12. **`stopOnApprovalRequest`.** Runtime policies that end the run on an approval request still end it; nothing is
    parked for them.
13. **A wake checked during shutdown stays parked.** If the authority check is still retrying when shutdown starts,
    the run stays parked and the next process re-arms it. The decision itself was held in memory, so the next
    process asks again.
14. **The batch doesn't settle before `run_parked`.** The spec settles the rest of the batch before the park is
    written. Swift's serial dispatch appends a batch's results only once the batch finishes, so a call that ran
    before the parked one holds its result in memory. If the process dies while parked, that result is lost: on
    wake the call gets an `interrupted` result and doesn't run again. Without a restart nothing is lost.
15. **No lane slot at wake.** If the run lane has no slot when an admitted wake starts the runtime, the park is put
    back and the wake is tried again every 2 seconds, rather than queuing for a slot.
16. **A wake settles its batch serially.** A batch with an approval-gated call is dispatched serially, so the woken
    run checks for steers before each later call, which matches a serial batch. The woken run's iteration budget is
    what remains of its `runOptions.maxIterations`, as for a continuation.
17. **How a tool parks and wakes.** A tool parks by returning a `ToolResult` that carries a `ToolPark`
    (`ToolPark.toolResult(toolCallId:)`), since SwiftAgentKit's tool protocol returns results only. When it runs
    again, the wake (`reason`, `signal`, checkpoint) is in the task-local `ToolParkWake.current` rather than added
    to its arguments, so the arguments still match the model's call.
18. **`422 SignalInvalid` is never returned.** Signal keys have no schemas yet, so any JSON value is accepted.
19. **Cancel hooks.** A tool's `cancel` hook is registered on the host (`setToolParkCancelHook(toolName:_:)`) rather
    than on the tool's registry entry, which SwiftAgentKit owns.
20. **Parks in a parallel group.** The group's other results are written before its parked calls wait, so they sit ahead
    of the parked calls' results in the log rather than in call order.
21. **In-process wakes are admitted too.** A wake of a run that still holds its runtime checks the requester again,
    like one that reopens the runtime. A refused one cancels the run's other parks and ends the run `run_errored`
    (`wake_refused`), but the queue then takes the ordinary errored disposition (held), not the refused-restart
    one.
22. **Loop failures are recorded.** A run the loop ends on a failure of its own (a tool timeout, a refused wake)
    now gets a `run_errored` entry carrying its terminal reason. Before, such a run had no closing entry and read
    back as `stale_running_reconciled`.
23. **Where a pause parks.** The loop checks for a pause at the top of each iteration: at run start and after each
    batch, before anything the next model call reads (the conversation, its tools, the runtime policy), so a run
    resumed hours later works from what is current then. It doesn't park between the groups of a batch. Steers
    pending at that point wait out the pause, as they do behind any park, and are delivered first on resume.
24. **Where the pause request lives.** `pauseRequested` is kept on the run's in-flight record in the admission
    catalog, not on the conversation's state, so it isn't shown on the conversation resource.
25. **Pause and resume request ids.** Both are kept on the run's in-flight record, scoped to the sender, for as long
    as the run is in flight. A retry gets the original answer and changes nothing: a retried pause doesn't pause the
    run again after a resume, and a retried resume doesn't resume a later pause. The same id used for a pause and then
    a resume is `422` (`idempotency_key_reused`). After the run ends, a retry gets `409 RunNotInFlight`.
26. **Resume and the boundary don't race.** Clearing a pause that hasn't been reached and committing `resume` to a
    stored pause happen in one admission step (`resumePause`), and the boundary takes the request and stores the
    park in one step (`beginPause`). Whichever comes first, the other sees it, so a resume is never answered
    `409 RunNotPaused` while the run parks.
27. **Expiry acts on its own pause only.** An expiry ends the pause it was armed for (matched by `parkedAt`) and
    does nothing once the process is shutting down; the next process re-arms the park. A cancelling expiry takes
    the park first, so a resume that lands after it is answered `409 RunNotPaused` rather than having its run
    cancelled.
28. **A pause asked for during a wake is kept.** Reopening a woken run keeps a `pauseRequested` (and request ids)
    written while the wake was being admitted, so the run pauses at its next boundary.
29. **Signals during startup.** Until a conversation's records are loaded, a signal answers `404`. Only pause and resume
    answer `503` with `Retry-After`, as the spec asks of them; it doesn't say what a signal gets.
30. **An MCP server's question is answered like an approval.** Its signal rule is approval authority, judged at the risk
    class `execute`, since a question has no risk of its own. A steer that replaces a tool park needs the same.

### Gaps

1. **In-process child completion after a restart.** The sub-agent pool spec says a continued child's completion
   is delivered to the parent exactly once through the async completion path. Swift's blocking delegation awaits the
   child's stream in memory, so after a restart a continued child's completion isn't routed back to the parent. It
   appears in the child's transcript only.
2. **Lost background work.** Background processes started by tools (`BashProcessRegistry`) live in memory only.
   The spec has each one that didn't survive a restart reported once, through its ordinary completion notification, with
   outcome `lost`. Swift reports nothing, so a model holding a background task id isn't told that the task is gone.
3. **Spawn-derived request ids.** Child runs open directly rather than through admission, so `(parentRunId,
   toolCallId)` request ids aren't derived for them.
4. **Trigger loopback digest.** The trigger loopback fallback uses the derived request id as its body digest, so a
   re-fire with different text under the same id replays instead of conflicting.
5. **Archive or delete while parked.** The spec cancels a parked run with reason `conversation_closed` and runs its
   `cancel` hooks. In Swift both only withdraw the queued input with that reason.
   - Archiving leaves the parked run as it is. Its wake is refused later (`run_errored`, `wake_refused`), which ends the
     run but under the wrong marker.
   - Deleting cancels a run that still holds its runtime, with reason `task_cancelled`. A park re-armed after a restart
     has no runtime to cancel, so its `cancel` hook doesn't run.
6. **Children wakes.** `wake.children` (a delegation tool parking on its child runs) isn't implemented; in-process
   sub-agent children are still awaited by the spawn tool.
7. **`replay: "safe"`.** Only a tool offered by a device can declare replay safety, and it is used only to send a call
   again that never reached the device. Other tools can't declare it. A call cut off by a crash before its park was stored
   always gets an `interrupted` result, never a rerun.
8. **Early signals.** The spec keeps a value that arrives before the call parks on its key. In Swift a signal for a key
   no stored park declares is `not_found`, and the value isn't kept. The exception is `resume`, which is kept for a
   paused run that startup hasn't re-armed yet.
9. **Branching at a parked call.** A branch taken where a parked call has no result isn't closed with an
   `interrupted` result yet. Branching also cancels a run of the original conversation that still holds its runtime, a
   waiting one included, where the spec leaves the park with the original.
10. **Idle timeout and run deadline while parked.** An approval wait pauses a sub-agent's idle timeout. A tool park or a
    pause doesn't, so a sub-agent waiting on one can be cancelled as idle. Top-level runs have no deadline setting at all.
    A sub-agent's `runTimeoutSeconds` counts parked time, as the spec asks, but isn't enforced again after a restart.
11. **A sub-agent's parent.** The default signal rule (cancel authority) doesn't yet admit the parent run of a
    sub-agent; nor do pause and resume.

## Planning

Spec: `core/conversation-manager/planning.md`.

### Gaps

- **Plan artifact recovery tiers aren't implemented** (lifecycle invariant 4). The plan's source of truth is the local
  `~/.swiftAgentHarness/conversations/<id>/plan.md`. Journal snapshots, exit-tool recovery and restoring the plan
  from a compaction attachment wait until a remote or ephemeral execution backend exists, since such a backend loses
  the local file as a matter of course. Until then, a plan file that somebody deletes isn't recovered either.

## Tool System: callers, deferred tools and result channels

Spec: `core/tool-system/schema-and-registration.md` § Callers, `deferred-tools.md`, and the three-channel rule in
`result-formatting.md`.

### Departures and gaps

1. **No native provider deferral.** The spec maps `loading: deferred` onto a provider's own deferred-loading field
   where one exists. SwiftAgentKit's request models have no such field, so Swift always uses the harness path: the
   tool stays out of the offered list until loaded. This needs a SwiftAgentKit change first.
2. **No plugin source.** The default "MCP and non-core plugin tools are deferred" has nothing to apply to on the
   plugin side: Swift has no plugin tool source. Only MCP and device tools default to deferred.
3. **Operator selectors and tool families aren't implemented.** Operators can pin a tool with
   `loading:eager`, but there are no include/exclude selectors and no family grouping.
4. **Arguments aren't validated.** The spec checks a call's arguments against the tool's schema, and has the error name
   the field and carry the expected signature. Neither the harness nor SwiftAgentKit checks them, so a malformed call
   reaches the tool, and the model sees whatever the tool says about it. The same holds for calls from a code-mode
   program, and for calls shaped for a pinned definition that has since changed.
5. **No-match replies list connected sources only.** The spec also lists servers that are configured but disconnected;
   those have no registered tools to count. What a source is for is said only when the operator wrote it
   (`MCPServerOptions.summary`), because a server's own description is third-party text.
6. **A fork's loaded set comes from the journal.** The spec says the loaded set follows branching. Swift rebuilds
   it at the fork point from `deferred_tools_loaded` events instead of copying the parent's current set. A
   conversation whose loads predate those events falls back to the copied set.
7. **`details` holds only the code receipt.** Other display data stays in `ToolResult.metadata` beside
   `structuredOutput`. Surfaces already read metadata; programs read only `structuredOutput`.
8. **Pin budget.** The spec names a shared byte budget for pinned deferred-source tools but no number. Swift uses
    8 KB of definition JSON, allocated max-min fair across sources. Pins that don't fit stay deferred and are logged
    once.
9. **The directory's budget is estimated.** Tokens are counted as four characters each. A model whose context window isn't
   known gets the smallest default, 1,000 tokens. The setting's name, `deferredToolDirectoryTokens`, is ours.

## Tool System: code mode

Spec: `core/tool-system/code-mode.md`.

### Departures and gaps

1. **Memory cap.** WasmKit's resource limiter is SPI-only, so the hard memory ceiling is the module's linked
   `--max-memory` (256 MiB), with QuickJS's own allocator limit (64 MiB by default) enforced inside it.
2. **`interruptBehavior: cancel` isn't modeled.** A pending steer never aborts a running program; the program's
   deadline bounds the wait, as for any `code` entry without that declaration.
3. **Nested calls have no usage, and their events no arguments.** Per-call usage isn't collected, so the receipt leaves
   `usage` out. The full record the spec sends to observability is the nested-call lifecycle event, which carries the
   outcome, timing and parent id but not the arguments.
4. **Discovery gaps.** `listTools(namespace)` returns signature lines without namespace instructions, and
   `searchTools` doesn't list configured-but-disconnected sources. Swift keeps neither MCP server instructions nor
   disconnected servers' descriptions.
5. **No freeform grammar input.** The program is always sent as a JSON string; SwiftAgentKit has no
    grammar-constrained tool input.
6. **No native provider binding.** The provider-run variant (allowed-callers on client tools) isn't implemented.
    The harness executor is the only path.
7. **Activation is per harness and per model.** `AgentHarnessConfiguration.codeMode` forces code mode on or off,
    with per-model overrides. There is no per-agent-profile override yet.
8. **Paths without nested approvals or events.** Batched model dispatch and the re-dispatch after a `code` call's
    own approval build nested dispatchers without the approval handler or observer. Nested approvals there fail as
    "needs approval", and nested calls emit no events. `code` is serial-only, so batching never carries it.
9. **JSON `null` in schema validation.** EasyJSON has no null case, so `JSONSchemaValidator` doesn't check
    `"type": "null"`. Program values travel as JSON text, so a program's own `null`s survive.
10. **Output budget in bytes.** `max_output_tokens` becomes a spill threshold at four bytes per token, so text outside
   ASCII spills sooner than four characters per token would.
11. **A program waits like any other call.** While the process lives, a program that waits keeps the run's runtime (see
    [waits in a live process](#runs-restart-recovery-parks-and-pause)). After a restart it is replayed from its journal.
12. **Only approval keys are namespaced.** A nested tool that waits for a signal keeps the key it chose, because whoever
    sends the signal knows only that key. Two nested calls that choose the same key wait on the same signal.
13. **Changed tool declarations refuse a replay.** The spec lists the engine, the version, the budget and the order of the
    calls. Swift also refuses when the declarations the program was written against have changed.
14. **A question queued behind an automation's open card isn't stored.** An automation shows one card at a time. A nested
    approval that waits its turn is kept in memory: the run reads as running, and a restart replays the program, which
    asks again.
15. **A wake queued behind another is kept in memory.** When two nested calls can go on at the same moment, the first wakes
    the program and the second follows in the same process. After a crash between the two, the second reads as
    interrupted.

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
- **Elevated calls never get a standing grant, and the reviewer never decides one.** The spec lets a grant or the
  reviewer go up to the class it names, `elevated` included, and also lists elevation as human-only. Human-only wins.
- **Standing grants are in memory unless the host says otherwise.** The spec now allows a grant ledger of its own.
  `StandingGrantLedger` keeps it over `StandingGrantStoring`; a host that wants grants to outlive the process passes
  `FileStandingGrantStore` (`~/.swiftAgentHarness/approvals/standing-grants.json`).
- **The ledger has no slash command.** The spec wants it reachable from the surface, the CLI and the API. The API has
  it, and a CLI host can bind the same `HarnessRuntimeSession` methods. There is deliberately no slash command: a
  schedule's own prompt text could otherwise approve its own denied operations.
- **Lost authority needs the host's checker.** A grant is invalidated when its maker loses approval authority over the
  automation. The harness checks at every use, but only a host that installs a requester-authority checker can report
  that a user or an API key has lost it. Without one, authority counts as still held.
- **The person at the host may answer when owners can't be told apart.** Where every verdict is unknown, the spec admits
  whoever opened the run. Swift also admits the local user, since that is who sits at the host. An authenticated
  account facing a conversation without an owner counts as not the owner, except an automation's owner on its run.
- **Names the spec leaves open.** A listed approver is `{principal, ceiling}` under `approvals.approvers`, and someone who
  may not answer gets `403 ApprovalNotPermitted`. Command approvals count as `elevated`.
- **A listed approver's allow always allows once.** Only the owner's answer writes a rule, so a listed approver can't
  extend their own ceiling to later calls.
- **Keeping cards out of the announce channel is the host's routing decision.** `AutomationApprovalRouting` answers
  whether an automation's owner can be reached, as the spec's routing seam does. Where the card then appears is up to
  the host.

### Gaps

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
- **Continuation state, the cache-sharing book and held summaries aren't persisted.** Losing them costs one full
  request or one cold summary, as the spec allows.
- **Archive doesn't release provider session state.** Only deletion calls `releaseSession`. Archiving a conversation
  (`lifecycle: archived`) leaves the state in place.

## Decision models

Spec: `backends/providers/decision-models.md` and `core/model-pool/model-classes.md`. Behavior chosen where the spec
is silent or ambiguous, and gaps worth revisiting. How to set decision models up is in `docs/DECISION_MODELS.md`.

### Wire and codecs

| Topic | Behavior |
|---|---|
| Image assets | The spec's `ImageAsset { mediaType, blobRef }` is carried as inline bytes (`data: Data`), because the decide path has no blob-store resolver. Switch to `blobRef` once one exists. |
| `parts` image encoding | Multipart with a JSON part named `request` plus one part per asset key. The spec doesn't fix the vendor layout. |
| Decide bindings' `ModelProtocol` | Decide-only bindings carry the placeholder `.openAIAPI`. Nothing reads it, because non-`generate` rows are filtered out of every chat path (`ModelQuery`, slug index, `getAvailableModels`, `resolve`). |
| Logprobs emulation rung | SwiftAgentKit has no logprobs API. The codec sends `logprobs` / `top_logprobs` in `additionalParameters` and reads `modelMetadata.top_logprobs`. No adapter fills that in today, so the rung is chosen only when a `generate` profile declares a `logprobs` feature. Otherwise the schema rung is used. |
| Key cooldown | The spec keeps a rate-limited or out-of-credit key out of selection until its cooldown ends. A decision binding with one key keeps using it, because a gate that fails for 15 minutes after one 429 costs more than the extra request. Cooldowns are kept per decision provider, at the default lengths, and aren't shared with chat models. |
| Endpoint paths | `serverURL` is the API root. A URL ending in the surface's endpoint path is trimmed at config time, and `DecisionEndpoint.url` leaves a base that already ends in the path unchanged. Both the decide call and the `v1/models` warm-up use it. |

### Selection, policy, and cost

| Topic | Behavior |
|---|---|
| Refused and cooling keys in one binding | The spec says a refused key never causes fallback and a rate-limited one may, but not what a binding with both does. Swift treats it as unavailable for now, so the call may move on. |
| No model substitution on exhausted credit | The spec lets a `generate` call fall back to another model when credentials are exhausted. Swift tries the model's other bindings, but not another model: the harness's own spent budget raises the same `quotaExceeded` error, and that must never be worked around by switching models. |
| A key check that fails before the call | When the harness holds no stored key for a binding, some adapters check their key before the call, and a failed check skips to the model's next binding. The spec rules out model fallback on `auth-error` but doesn't mention checks made before a call. |
| Assumed price for an unknown cost | The spec lets the operator state an assumed price without saying per what. Swift's `assumedUSDWhenUnknownProjectedCost` is one amount per call. A model query's price ceiling reads it in that ceiling's unit. |
| Emulation cost | Reasoning tokens settle at their own price, but SwiftAgentKit reports no reasoning-token count today, so they are billed only where an adapter adds one. |
| Declared aliases | The spec lets an answer count as tuned whenever its served version matches a tuned one. Swift never tunes an id the registry declares as an alias, even when the bands name it. |

### Use cases

| Topic | Behavior |
|---|---|
| Gatekeeper "user's messages" | The spec counts a message with no stored trust as the user's. Two kinds have none and aren't: an agent's brief to its sub-agent, and a compaction summary. Swift leaves both out. |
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
- **Only an identifier is ever typed.** An identifier the page discards is typed as trusted input instead, as the spec
  allows. A password or card value the page discards is a refusal.
- **Provider references resolve at catalog reset, not at an activation hook.** The harness has no separate
  activation phase, so `resetConversationsFromCatalog` resolves auth-profile references before restoring
  conversations, under the local owner scope. There is no per-tenant activation.

### Gaps

- **No placeholder through the model-call chain.** Provider credentials resolved from references are handed to the
  provider adapters as values at construction. The adapters are the harness's own, and most send their requests
  themselves, so a guarded HTTP client that swaps in the value can be built here. Only LM Studio's requests go through
  SwiftAgentKit's `RestAPIManager`.
- **Tool results are scrubbed by exact value only.** Memory, compaction, events, traces and logs also mask credentials
  by shape and by field name, for secrets the harness never resolved. Tool results don't, because a model that reads a
  file with a masked key in it can no longer edit that file by exact match, or would write the mask back.
- **A command can write to memory unscrubbed.** The file tools, the ACP file writes and the memory store scrub what they
  write. `bash` writes to the memory folder directly, so a secret it puts there stays on disk and is masked only when
  memory is loaded into a prompt.
- **Cache-shared compaction resends the conversation as it was.** The summary request reuses the conversation's cached
  prefix, which must match byte for byte, so it isn't scrubbed. It goes to the model that has already seen it, and the
  summary is scrubbed. Every other compaction input is scrubbed first.
- **The stored transcript and REST message reads aren't scrubbed.** The event stream, its snapshots and its replays are,
  so a client can see a masked value in the stream and the original in a message it reads over REST.
- **A provider key resolved from a reference is registered for the local owner only.** In another account's
  conversation it's masked by shape, not by value.
- **Logs are scrubbed where the harness is handed a logger.** A component that makes its own logger is covered only if
  the host installs `SecretRedactingLogHandler` in `LoggingSystem.bootstrap`, as `docs/QUICKSTART.md` shows.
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
- **A link that can't be opened safely is answered as cancelled.** The person isn't asked about a link that is neither
  `https` nor `http` on this machine, and the call goes on.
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

## Triggers

Spec: `surfaces/triggers/`.

### Departures

- **`events/` serves two roles.** `file-event-triggers.md` keeps the event *queue* and the *configuration store*
  strictly separate. We keep both in `events/`, discriminated by `FileEventPayload.type`: `immediate` is a queue
  event, `periodic` / `one-shot` are registrations. The registration half now goes through
  `TriggerRegistrationService`, so those rows get creator stamping and an audit trail and are visible to
  `schedule_list` — previously they were written straight to the store with no creator and were both invisible and
  undeletable from the tools.
- **Some prompt changes are refused, not asked about.** The spec has an update pass the same checks as a create. Creating
  a task that fires into another conversation asks for approval, but `schedule_update` refuses to change the prompt of
  one, because the approval was given for the earlier prompt. The way around it is to delete the task and create it again.

### Gaps

- Session-scoped rows die with the process but are not dropped on conversation reset (no lifecycle hook is wired).

## Placement and devices

Spec: `core/placement-and-devices.md`, `core/communication-layer/README.md`.

### Departures

1. **Tokens don't survive a Gateway restart.** Sessions are stored and tokens aren't, so after a restart a device signs
   in again with its key. A lapsed token answers `DeviceTokenExpired`; only a revoked one answers `DeviceRevoked`.
2. **A local token stands for the local owner, not for a device session.** The spec has a loopback credential mint a
   session for "the implicit local device". A caller with the token file's token counts as the Gateway's own device
   without a session record. The peer's OS user isn't checked: a token file is the only local credential.
3. **Who manages devices.** Enrolling and changing grants needs a trusted device or the Gateway's own process; an
   account token alone isn't enough. Listing and revoking work with an account token, so a lost phone can be cut off
   from anywhere.
4. **Presence is new here.** The spec derives device presence from an existing client-presence map. Swift had none, so
   the map of live connections in `DeviceConnections` is that map. A WebSocket ping every 30 seconds takes the place of
   a TTL. Connections without a device session aren't in it.
5. **State topics don't replay.** `devices/registry` and `attention` answer a subscribe with the current value whatever
   `since` says. Only the latest value matters.
6. **Closing a socket cancels the run only for callers without a device.** The older behaviour stays for clients that
   don't sign in with a device key. A device's connection can drop and come back while its runs carry on.
7. **Offers travel over the socket.** The spec publishes the capability manifest through an ordinary RPC. Swift sends it
   in the `device_host` frame, checked against the same session and grants, because the offer and "this connection
   takes calls" belong together. A device has one hosting connection; the latest wins.
8. **A long device call parks even while its device stays connected,** shortly before the tool-call time limit would end
   it. The spec parks only on a drop.
9. **A step-up proof also signs when it was made.** The spec signs approval, decision and nonce, and limits the proof to
   five minutes after the local verification. Only the device knows when that was, so the time is signed along.
10. **Workspaces outside a device's offer are refused.** A device offers folders, and a conversation's workspace has to be
    one of them or inside one. The device checks again on every call.
11. **Elevated commands go to one chosen machine.** `toolPolicy.elevated.path` is `gateway` (the default) or
    `device:<id>`, for all sandbox backends together; the spec allows a choice per backend. The device must offer to run
    commands. A command the sandbox denied isn't sent to another machine by itself: the model has to ask for that. In a
    device's workspace there is no elevation unless a path to a device is set.
12. **The address on an agent's card is the one its agent card gives.** SwiftAgentKit keeps the configured server address
    to itself. A remote agent could name another address than the one the work goes to.
13. **Approval ids are the harness's own.** An id names the conversation, run, tool, arguments and route, so it stays the
    same across devices and restarts. The same call asked about twice in one run has one id.
14. **What an answer covers.** Rules and standing grants for file and shell tools hold only for the machine they were
    given for. Rules given before devices existed hold for the Gateway.
15. **Slash commands can't carry a verification,** so a device that has to verify the person first is refused there and
    has to answer from its card.
16. **Trust of device events.** An event from an enrolled device is `known-party`, or `unknown-party` when the device says
    the text comes from a stranger. Like a scheduled trigger's text, it isn't the owner's own words, so it never counts as
    `user-direct`. Devices that may only show things can't send events.
17. **Display hosts still get the old initiator names.** A lease's initiator is `{trust, ownerVerdict}` here, and travels
    to a display host as `operator`, `non-owner` or `trigger`, because hosts already in use know only those.
18. **Displays use channels, not calls.** The spec sends display actions to a device as `invoke` requests. Swift opens a
    channel on the same connection and speaks the display-host protocol over it, as with any other display host. Display
    actions therefore aren't in the device's call journal. A lease survives a short drop; a batch that was running when
    the connection dropped fails, without saying how far it got, and isn't sent again.
19. **Agents on devices don't report progress.** The device answers once, with the final report, so an agent on a device
    has no idle timeout. The host grace (ten minutes) and the offering's own timeout bound it. The call isn't a park: a
    Gateway restart ends it as `interrupted`.
20. **Models on devices don't stream.** The whole answer arrives at once. A model is offered only while its device is
    connected, unlike a tool, because the spec has models follow presence.
21. **A conversation on a device's model is never moved to another model.** When the device is away the call fails, rather
    than falling back to a vendor's model, which would send a private conversation somewhere its owner didn't choose.
    For the same reason a device's copy of a model isn't merged with a vendor's copy.
22. **Which hosts are local.** `ModelManager(localHosts:)` says whether the Gateway's own models, and which devices' models,
    satisfy `local-only`. By default all do. A model on a host that isn't local has no locality, so a role that asks for
    one refuses it.
23. **The end of a run someone started by hand is never announced,** even when they have since moved to another device.
    The spec rules it out only on the attended device, and doesn't name the other case as news.
24. **Device health is counted in memory.** Availability, drops and latency start afresh with each Gateway process.
25. **Events without a device.** `deviceId` is missing from an event about a device tool that the device no longer
    offers, because only the offer ties the tool's name to a device. Everything else names a device or `gateway`.
26. **A device keeps the last full state of a conversation, not its events.** It resumes from the last transcript
    sequence it saw. Progress of a running turn isn't kept.
27. **The Gateway's own process can still start a pairing** once devices exist, and so can a caller with the local token.
    The spec closes the bootstrap path after the first device. Pairing isn't that path: it still needs a new device to
    present the code.
28. **First-device codes are made when the server starts,** and work only for a direct connection from the same machine.
    A request that came through a proxy is refused, since its real origin can't be known. After
    `DeviceService.reopenEnrollment()` the server has to start again to show a new code.

### Gaps

1. **No compaction hooks.** The spec adds the workspace to `before_compaction` and `after_compaction`. Swift has no plugin
   hook system for them to run in.
2. **No `sessionPatch`.** The spec lets a slash command's result change the conversation's model or mode through this
   field. Swift's slash commands have no such field.
3. **Agents' tasks don't report late after a Gateway crash.** A tool call that was with a device when the Gateway stopped
   gets its late report when the device is back. A task handed to an agent on a device ends as `interrupted`, and what
   the agent did isn't reported.
