# December 2026 spec update: departures, gaps and spec questions

Notes from implementing the harness-template changes in commit `fb4ca74`. The plan is in
`SPEC_UPDATE_2026_12_PLAN.md`. Each entry says what the spec asks, what the harness does, and why.

## A. Automated approvals

### Departures

- **No `mode` provenance source.** The spec's provenance table has a *mode* row ("the conversation is in bypass
  mode"). The harness has no permissive bypass mode: `approvalPolicy .never` only stops adding approval
  requirements, it never lets a flagged call through. So there is nothing to cite, and `ToolPriorDecisionSource`
  has no `mode` case. If a bypass mode lands, add the case between `allow-always-rule` and `timeout-behavior`.
- **Nested calls carry provenance in events only.** A call made from inside a code-mode program emits
  `tool.dispatched` with its provenance source and note, but the note is not appended to the program's own result:
  the program's result is the program's output, and splicing harness sentences into it would change what the
  program returns. The outer call's activity line and the audit event carry it instead.
- **The reviewer's deny policy is a second band set.** One `DecisionPolicy` evaluates bands on the top-1
  probability, so one band set can't say both "act when `clear` is likely" and "refuse when a concern is likely".
  The reviewer takes `policy` (act on `clear`) and an optional `denyPolicy` (refuse on a concern). Only a band
  verdict denies; an uncalibrated, untuned or failed answer asks. Without a `denyPolicy` the reviewer is
  allow-only, which is the safe default for a deployment that hasn't tuned deny thresholds.
- **The deny contract is stated unconditionally.** The spec says to state the reviewer-denial contract once in the
  system prompt. The harness puts it in the fixed Approvals block of the constraints section, worded so it only
  applies when a denial actually happens ("When a tool result says a call was denied by the approval
  reviewer…"). Making it conditional on a reviewer being configured would need a deployment flag in prompt
  assembly and its replay; the sentence costs about fifty tokens and keeps the cached prefix identical across
  deployments.
- **"Nobody can be asked" is explicit.** The reviewer's hard stop and the "deny a retried operation with the same
  reason" path apply when no person can answer. The harness has no general notion of an unattended run on the
  model-call approval path (runs park and wait), so `ToolApprovalWaitRequest.canAskPerson` defaults to `true` and
  the reviewer exposes `review(_:canAskPerson:)`. The automation routing work (no approval surface → deny) is
  where `false` is set.
- **Strict inline-eval mode is a reviewer setting.** The spec makes inline interpreter evaluation human-only "when
  strict mode is on" but defines no strict mode. `ToolApprovalClassifierConfiguration.strictInlineEval` (default
  `true`) is that switch.
- **Elevated tools are human-only, with no opt-in.** The previous `allowElevatedTools` opt-in is gone: the spec
  lists sandbox escape and elevation among the human-only classes.
- **Reviewer state persistence is the host's choice of store.** The streak, recent denials and denied operations
  live behind `ApprovalReviewerStateStoring`. The gate defaults to `InMemoryApprovalReviewerStateStore` so tests
  and embedded hosts share no files; a host that wants the streak to survive a restart passes
  `FileApprovalReviewerStateStore()` (JSON per conversation under `~/.swiftAgentHarness/approvals/reviewer`).

### Gaps

- **Delegate tool calls skip the dispatch preflight.** Sub-agent spawn and delegate calls are routed to the
  sub-agent pool rather than through `AgentLoopPortAdapters.preflightOutcome`, so they get the pool's own approval
  handling but no provenance note. They are not reviewer-eligible today either way.
- **Human-only tool names for future tools.** `ApprovalHumanOnlyClasses.builtInToolNames` lists secret, card-fill
  and permission-settings tool names that don't exist yet (they arrive with area D or later). They're listed by the
  names the spec pages use so the class holds the moment the tools land; tools that use other names must carry the
  `human-only` registry tag.

### Spec questions

- **Retry of an already-denied operation and the streak.** The spec says a retry of a denied binding goes to a
  person (or is denied with the same reason). It doesn't say whether that second denial counts toward the
  breaker. The harness doesn't count it: the reviewer was not consulted, and counting it would let one operation
  trip the breaker on its own.
- **Concern category on an ask.** `approval.reviewed` for an *ask* carries the category the reviewer chose, when
  it chose one, so the "share of concerns overruled" rate can be computed. The spec lists category on the event
  without saying whether asks carry it.
