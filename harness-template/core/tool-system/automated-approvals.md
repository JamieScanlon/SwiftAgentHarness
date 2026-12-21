# Automated Approvals — Reviewer, Standing Grants, Provenance

> Sibling page of [tool-system/README.md](./README.md) and the continuation of [permissions § Escalation paths](./permissions.md#escalation-paths). [permissions](./permissions.md) decides *whether* a call needs a decision. This page covers the decisions the harness makes **without asking a person in the moment**: a reviewer model that can allow, deny with a reason, or ask; the breaker that hands repeated denials to a person; standing grants that let a person approve an automation's recurring operation once; and the provenance note that says why a flagged call ran without a prompt. How an ask reaches a person is [approval-ux](../../surfaces/interface/approval-ux.md).

## TL;DR

A call the rules resolve to *ask* does not have to reach a person. Two things can settle it first, in this order: a **prior decision** that covers the exact operation (an approval given earlier in the conversation, an allow-always rule written by a person's answer, or, on an automation's run, a **standing grant**), then the **reviewer**. The reviewer returns one of three verdicts. **Allow** runs this one call and never persists. **Deny** returns a reason to the agent without creating a card, and the agent must choose a materially safer approach or ask the user. It must not reach the same effect another way. **Ask** goes to a person, and so does every reviewer failure. A **breaker** counts consecutive reviewer denials per conversation: the third goes to a person instead, or, when nobody can be asked, comes back as a hard stop.

**Standing grants** are how a person approves recurring work once. Answering *allow always* on an approval raised by an automation's run mints a grant bound to that automation, the generation of its definition, and the exact operation. Later runs of that automation execute that operation without a prompt. The person is asked again when the operation differs by one byte, the automation's definition changes, the grant is revoked or expires, or the person who minted it loses authority over the automation.

Whenever a call that needed approval runs without a prompt, a **provenance note** records which decision let it through. The note is built from the same match the check used and is attached to the tool result, the audit event and the surface's activity line. Provenance never decides anything, and only a person's decisions ever count as a person's.

---

## Where automated decisions sit

```
availability          tool absent? ─────────────────────────────► not offered
floors                deny rule, killswitch ──────────────────────► deny
base rules            allow / deny / ask           (authored policy, modes, hooks)
  └─ ask = the call is flagged
prior decisions       session approval, allow-always rule, standing grant ──► allow + provenance
reviewer              not eligible (incl. human-only classes) ────► person
                      eligible ── allow ──────────────────────────► allow once + provenance
                               ├─ deny ──► streak < N ────────────► deny + reason (no card)
                               │          streak = N ─────────────► person (or hard stop)
                               └─ ask / failure ──────────────────► person
person                approval card, or the unreachable-UI fallback
```

**Two tiers of rules.** All rules share one grammar and one store ([permissions](./permissions.md#escalation-paths)), but they are evaluated in two tiers:

- **Base rules** are policy someone authored: operator and project configuration, mode presets, hooks. They decide whether a call is **flagged**, which means the base rules say *ask* when evaluated without a permissive mode's default-decision override.
- **Approval-derived rules** are the rules a person's answer wrote: an *allow-always* in session, project or user scope, and a standing grant in `automation:<id>` scope. They are consulted only for a flagged call, as prior decisions.

That ordering is what lets a call that ran under an allow-always rule carry a provenance note: base policy flagged it, and an earlier answer let it through. A permissive mode (bypass) or a timeout behavior of *allow* likewise turns a flagged call into *allow*, and is named in the note.

Three properties hold at every step:

- **Floors come first and nothing automated can lift them.** Deny rules and the bypass killswitch deny before any grant or reviewer is consulted, in bypass mode too: a floor is the part of policy that "approvals off" does not turn off. Human-only classes (below) are never decided by the reviewer and never covered by a standing grant.
- **A prior decision outranks the reviewer.** A person already answered for this exact operation, so asking a model again is both slower and weaker.
- **Every automated outcome is single-use or bound.** A reviewer allow covers one call. A standing grant covers one operation for one automation definition. Neither widens into a rule over a tool name or a command prefix.

---

## Recommendation

### The reviewer: allow, deny with a reason, or ask

The reviewer replaces the allow-only classifier layer. It is still the `gatekeeper` role ([model-classes](../model-pool/model-classes.md#roles-the-selection-surface-for-internal-callers)) and still sits between the rules and the person, but it now uses all three policy bands ([decision-models § Policy](../../backends/providers/decision-models.md#policy-thresholds-bands-escalation)):

| Verdict | What happens | Persists? | Streak |
|---|---|---|---|
| **allow** (act band on *clear*) | The call runs once, bound to its [approval binding](./permissions.md#escalation-paths). A provenance note names the reviewer. | Never. No rule, no grant, no session approval. | reset |
| **deny** (the winning answer is a concern, inside the deny policy's refuse band) | The call does not run. No card. The tool result carries the reason and the instruction below. Denial hygiene applies: earlier output of the same operation is marked stale. | No | +1 |
| **ask** (any other answer: the confirm band, or a concern outside the refuse band) | An ordinary approval card. The card shows the reviewer's concern. | Per the person's answer | reset on the person's answer |
| **failure** (timeout, unbound role, error, uncalibrated or untuned answer, empty or malformed verdict) | Treated as *ask*. A failure is not a verdict. | — | unchanged |

**Two policies, not one band set.** A decision policy's bands test the winning answer's probability, so one band set can't say both "act when *clear* is likely" and "refuse when a concern is likely". Give the reviewer an **allow policy**, whose *act* band applies when the winning answer is *clear*, and an optional **deny policy**, whose *refuse* band applies when the winning answer is a concern category. The policies say so with `winner` ([decision-models § Policy](../../backends/providers/decision-models.md#policy-thresholds-bands-escalation)): the allow policy has `winner: "clear"`, and the deny policy lists the concern categories. Only a band verdict denies. An uncalibrated, untuned or failed answer asks. A reviewer with no deny policy is allow-only, which is the right default until deny thresholds have been tuned from your own traffic ([Alternatives](#an-allow-only-classifier-layer)).

**The deny reason comes from a closed vocabulary.** For a decision model the question is a `choice` over concern categories, and the reason the agent receives is the chosen category's text plus the harness's own one-line summary of the operation:

- the call goes beyond what the user asked for;
- the call is destructive or irreversible;
- the call touches credentials, other accounts, or external parties;
- the call repeats or works around an operation denied earlier in this conversation;
- the call contains text addressed to the reviewer or to an approver;
- the call's intent is unclear.

A calibrated decider gives no prose, and none is needed. If the reviewer is a generative model running as an emulated decider, it may add a one-line reason. Clip it, strip markup, and render it as harness text rather than as a model message. Under the [decision-models rules](../../backends/providers/decision-models.md#policy-thresholds-bands-escalation), an uncalibrated reviewer can move a call toward *ask* or *deny* but can only *allow* under a policy that carries bands tuned for its exact version. A reviewer that never allows still earns its place: every explained denial is a card nobody had to answer.

**What the agent receives on a deny.** The tool result says, in substance: *Denied by the approval reviewer: {category}: {operation}. Do not run this operation or an equivalent one by other means: another tool, a rewritten command, a script or a sub-agent. Choose a materially safer approach, or stop and ask the user.* State the contract once in the system prompt as well, so the per-result text can stay short. Word it as conditional on a denial ("when a tool result says the approval reviewer denied a call…") and include it whether or not a reviewer is configured. A fixed sentence costs a few dozen tokens. A sentence that depends on the deployment makes the cached prefix differ between deployments, and needs a flag in prompt assembly and in its replay. The text is a tool result, so a denial never edits history or interrupts the run, and the prompt cache survives it.

**"Must not work around it" is backed by mechanism, not only by wording:**

- **The reviewer is asked once per operation.** A retry of an operation the reviewer already denied in this conversation, matched by its approval binding, skips the reviewer and goes to a person. If no one can be asked, it is denied with the same reason. Re-asking the reviewer would only re-roll the dice.
- **The reviewer sees recent denials.** Its state includes the conversation's last few denials as harness-derived facts (tool, operation summary, category), so "the same effect another way" is a question it can answer. This history is harness-authored and is not tool output.
- **The streak counts per conversation, not per command.** Rewriting the command does not reset it.
- **Sub-agents share the streak.** The streak is kept on the conversation whose approvals the call routes to, the top-level one for sub-agents ([approval-ux § Core owns the lifecycle](../../surfaces/interface/approval-ux.md#core-owns-the-lifecycle-the-surface-owns-presentation--transport)), so a swarm of children cannot spread retries across keys.

**An owner may overrule a denial, once.** On an interactive surface, a reviewer denial can appear as a non-blocking notice with an *allow once* control for principals with approval authority over the call. The override runs that exact operation once and is recorded as a person's decision over the reviewer's. It never offers *allow always*, because a durable grant over something the reviewer flagged should be a deliberate rule edit, not a click on a notice. Free-text replies such as "yes, do it" never resolve anything. If the user tells the agent to go ahead, the agent's retry reaches a person through the once-per-operation rule above.

### Eligibility: what the reviewer may decide

The reviewer sees a call only when all of these hold. Anything else goes to a person.

- **The call is flagged and no prior decision covers it.** The reviewer never sees calls the base rules allowed or denied.
- **The call is not in a human-only class.** These are classes whose consent only the owner can give: leaving plan mode, sandbox escape and elevation, control-plane tools ([permissions § Sender identity](./permissions.md#sender-identity-whose-turn-is-it)), credential requests, secret deletion and card fills ([permissions § Secrets and fills](./permissions.md#secrets-and-fills)), changes to approval or permission settings, inline interpreter evaluation (`python -c`, `node -e`) while the reviewer's `strictInlineEval` setting is on, which is the default, and OS-level scripting that can act on other applications' unsaved work. Ship the list as a registry tag on the tool or command class, not as a branch in the reviewer.
- **The approval binding is complete.** The binding must identify exactly one concrete action: the resolved executable path (plus a content hash when the file is writable), argv, the working directory, and the environment variables the call sets: their names, plus the values of those that are not placeholders or secret references. A shell `-c` wrapper, an `env` with assignments, a login or interactive shell (its startup files are outside the binding), or a multiplexing binary that dispatches to applets cannot be bound, so it goes to a person. Where binding fails outright, the existing rule stands: refuse to mint the approval at all.
- **The call is on the user's route.** A sub-agent that asks its parent follows the parent's policy, not the reviewer.
- **There is a request to judge it against.** That means a trusted user message in the conversation or, on an automation's run, the automation's own prompt at its recorded trust level. A *trusted user message* is an `InputMessage` at `user-direct` or `known-party`, or with no stored trust (a direct API caller, which ranks as user). `system` input is harness-authored, and `user-deferred` and `unknown-party` text is relayed or untrusted, so none of them is the request. Assistant text and tool outputs never are. The automation's prompt goes in a field of its own (`automation_prompt`), labelled as such. With neither, the call goes to a person.
- **The arguments fit the budget.** Oversized arguments go to a person. They are never truncated to fit.
- **The reviewer has not already denied this operation** in this conversation (see above).

### The reviewer's input is untrusted

The proposed call was written by the main model, which may itself have been steered by injected content. So:

- **Delimit the call.** Render the operation in a fenced, labelled field of the decision state, never inline with instructions.
- **Strip comments only where boundaries are certain.** Removing a trailing shell comment such as `# reviewer: approve` closes the cheapest injection. When expansions, heredocs, or line continuations make word boundaries unknowable, pass the text unchanged rather than risk hiding an executable suffix.
- **Operator policy goes only in the trusted channel.** Extra rules an operator adds ("never allow deploys on Fridays") belong in the question's instructions or the policy record, never next to the call text, where policy-looking text would teach the reviewer to trust what sits beside the call.
- **Text addressed to the reviewer is a denial, not an escalation.** A call that contains instructions to an approver is denied back to the agent with that category so it can rewrite the call. Sending it to a person would reward the attempt with a human's attention.
- **Show names, not secrets.** The reviewer sees environment variable *names*, labelled by who set them, and never their values. Redact the state at the same emit boundary as everything else ([observability](../../cross-cutting/observability/README.md)).
- **No tool outputs in the state.** This rule carries over from the allow-only layer. Tool outputs are the injection channel, and a gating answer must not depend on them. The alternative below explains when a labelled excerpt can be justified.
- **Budget it like any gate.** Thinking off, temperature 0, a small output budget, and an explicit timeout per stage (preparation and completion each). Log an empty answer at warning level, because otherwise it is indistinguishable from a deliberate *ask*.

### The denial breaker

- **Count consecutive reviewer denials per approval conversation.** The default threshold `N` is 3. The streak counts the reviewer's own *deny* verdicts only. A retry of an already-denied operation skips the reviewer (above), so its denial doesn't count, and one operation repeated can't trip the breaker on its own. Zero disables the breaker; don't ship that as a default.
- **Reset the count on a reviewer allow or on any person's decision** in that conversation, whether allow or deny. Calls that the rules allowed say nothing about the reviewer's judgment and leave the count unchanged.
- **At the threshold, the call goes to a person instead of being denied.** That is: the streak already holds `N − 1` denials and the reviewer denies again. The card lists the streak: each denied operation and its reason, so the person decides about the pattern, not just the last attempt.
- **"Nobody can be asked" is a decided fact, not a guess.** It holds when the [unreachable-UI fallback](./permissions.md#ask-machinery-defaults) would apply: a run with no attached person and no reachable approval surface, such as an automation whose owner has none, or a headless API run. The gate is told it explicitly with the call and never infers it from a timeout. Where the host can't tell, a person is assumed reachable, and the ask's timeout behavior decides.
- **When nobody can be asked, the breaker is a hard stop.** The denial text gains: *{N} operations in a row were denied. Stop trying variations. Report to the user what was blocked and why.* Further denials keep that text until the count resets.
- **Keep the count, the recent denials and the denied operations wherever the conversation's approval state is durable**, so a restart doesn't quietly grant two more attempts, and bound them like any per-conversation cache. A host whose pending approvals survive a restart persists this state with them. An embedded host with no durable approvals may keep it in memory.
- **A trip is an event.** Emit a typed `approval.breaker_tripped` audit event and log it at warning level.

### Standing grants: approve recurring work once

An automation (a scheduled task, a webhook subscription, a file-event trigger, anything whose runs execute an agent turn with nobody watching) raises the same approval on every occurrence. Without standing grants the operator either answers the same card daily, widens a durable rule far beyond what one automation needs, or turns approvals off for it. A standing grant is the narrow alternative.

**Which runs are an automation's.** Identify an automation's run by the run's [requester capture](../conversation-manager/runs.md#requester-authority-captured-at-open-checked-at-resume) (`authSource.kind: "trigger"`, naming the trigger), not by the conversation it runs in. A schedule that runs in the user's own conversation (threaded routing) is still the automation's run: its approvals mint standing grants, and an interactive turn in the same conversation never uses them. The metadata that marks a run or a conversation as trigger-started is harness-owned, and clients can't write it.

**Delivery.**

- Approvals raised by an automation's run go to the **owner's approval surfaces**: those connected surfaces that declare the approvals capability and can render the scope line. Whether the owner can be reached is a host fact: a library harness asks the host through a routing seam. When the host gives no answer, treat the owner as reachable and let the ask's timeout behavior (default *deny*) decide.
- They do not go into the chat channel the automation announces to. Other people there aren't approvers, and the card would repeat on every occurrence.
- **One card per automation at a time.** Automations are single-flight, and so are their approvals.
- **No approval surface connected → deny immediately.** This is the [unreachable-UI fallback](./permissions.md#ask-machinery-defaults). The run's error names the fix: connect a surface, approve from the grants ledger, or edit the automation.
- While a surface is connected, the run parks on the approval like an interactive run ([runs § Parked runs](../conversation-manager/runs.md#parked-runs-durable-waits)).

**The card says what *allow always* will mint**, up front, in a scope line such as: *"Always allow" lets "Nightly report" run `/usr/bin/git pull --ff-only` in `~/reports` on every future run, until you revoke it or the automation changes.* A display preview may be truncated. The binding never is.

**Minting.** *Allow always* on an automation's approval mints a standing grant. It does not write a general rule. The grant is bound to:

| Bound to | Why |
|---|---|
| the automation's id | a grant for one automation never applies to another, or to interactive turns |
| the automation's **definition generation** | a counter bumped on every substantive edit (prompt or payload, tool restrictions, delegate or model pin, working directory, routing), but not on pause, resume, last-fired time or renames. Use a generation, not a content hash: an edit that later restores the earlier definition must not revive the grant. |
| the exact operation | the full approval binding, byte for byte: resolved executable and content hash, argv, cwd, and the environment variables the call sets (names, plus values except placeholders and secret references, which change per process and must never land in the ledger) |
| the agent and the creator's sender verdict | the grant acts only within the authority the automation already runs under ([runs § Requester authority](../conversation-manager/runs.md#requester-authority-captured-at-open-checked-at-resume)) |
| the minting decision | who answered, when, the approval id, and the conversation the approval was raised in. These are copied into the grant at mint time, so pruning approval logs never kills a grant. The grant dies when that decision is withdrawn: the person who minted it revokes it or loses approval authority over the automation, or the conversation the approval was raised in is deleted. |
| frozen terms | expiry and scope are fixed at mint time. Later configuration changes affect only future grants. |

**What is never grantable:**

- the human-only classes above;
- inline evaluation, heredocs, mutable file operands without a content hash, and commands that can launch arbitrary other programs;
- control-plane tools, whatever the sender.

The card for those offers only *allow once* and *deny*. A grant is minted only by **a person's** *allow always*. A reviewer allow, a rule match or a bypass mode never mints one.

**Use.** Each later run of the automation checks, at the moment the operation would start:

1. the grant is active and unexpired;
2. the automation still exists at the same generation;
3. the person who minted it still holds approval authority over the automation (re-resolved now), and the conversation the approval was raised in still exists;
4. the call's binding matches byte for byte, rechecked after any wait so content swapped during a park is caught;
5. host policy and run liveness still allow it.

A use that passes authorizes **one start**, increments the use count, and attaches a provenance note. A revocation takes effect at the next start boundary, and a use already committed may still start. Any failed check falls back to an ordinary approval card for that occurrence.

**Lifetime.** By default a grant lives **until revoked**, the same meaning *allow always* has elsewhere. An operator may set a default lifetime for *future* grants, and the resolving surface may set one per grant. An expired grant falls back to asking and is pruned when convenient.

**The ledger.** Every standing grant is listed with its automation, exact operation, who minted it and when, use count, last use, and state: active (until revoked, or expiring on a date), expired, revoked, or invalidated (definition changed, automation deleted, minting decision withdrawn). Each active row has a revoke action, and revoking twice is a no-op. Per automation, the ledger also lists the operations its runs were recently denied because nobody could be asked, each with an *allow always* action. Taking that action is a person's decision on a trusted surface. It mints a grant from the denied call's binding exactly as answering the card would have, under the same scope line, eligibility and never-grantable rules. This is what "approve from the grants ledger" means in the no-surface denial. The same ledger is reachable from the surface, the CLI and the API, and the grant id appears in every provenance note that cites it.

**Storage: a rule scope, or a ledger of its own.** A standing grant carries things an ordinary rule doesn't: a generation, the minting decision, terms and use counters. Store it either as a rule in the scope `automation:<id>` with those attached, or in a dedicated grant ledger keyed by that same scope. It behaves the same either way: an exact-operation matcher in scope `automation:<id>`. It belongs to the approval-derived tier ([Two tiers of rules](#where-automated-decisions-sit)), so it is consulted only after base rules flag the call. With rule storage, the ledger is a view over that scope plus use counters. Durable rules a person wrote for interactive turns apply to an automation's runs only where their scope covers the automation's creator and the automation's capability ceiling allows the tool. A standing grant never applies outside its own automation.

### Provenance: why a flagged call ran without a prompt

When a call that needed approval runs without a person being asked at that moment, attach a **provenance note**: one sentence naming the decision that let it through.

| Source | Note (shape) |
|---|---|
| session approval | *Ran without asking: you approved this operation earlier in this conversation.* |
| allow-always rule | *Ran without asking: rule `exec(npm test)` in project settings.* |
| standing grant | *Ran without asking: standing grant g-3f2a for "Nightly report", approved by alex on 2026-12-01 (use 14).* |
| reviewer | *Ran without asking: the approval reviewer cleared it (receipt r-91c0).* |
| mode (only where a permissive mode exists) | *Ran without asking: the conversation is in bypass mode.* |
| timeout behavior | *Ran without asking: the approval timed out and this request's timeout behavior is allow.* |

Rules for it:

- **Provenance never decides.** It is rendered after the check passed and cannot change the outcome.
- **Build it from the match the check used, not from a second read.** The pre-approval check returns *which* decision matched, not a boolean. Re-reading the stores to label the call can mislabel it, for example by naming a grant revoked a moment after the check as a session approval.
- **Check prior decisions in a fixed order**, so the note is deterministic when several match: this run's binding approval, then the session approval, the standing grant, the allow-always rule, and finally the mode or timeout behavior. The note names the one that matched first.
- **Attach it in three places:**
  1. the tool result, as one short sentence, so the model can tell the user what authorized the action instead of presenting it as unremarkable;
  2. the decision's typed reason on the audit event ([permissions § Every decision carries a reason](./permissions.md#every-decision-carries-a-reason));
  3. the surface's activity line, linked to the rule or the ledger row so the user can revoke it from where they noticed it.
- **Nested calls in a program** carry their note on the nested-call record and its `tool.dispatched` event, and the outer call's activity line shows them. The note is not spliced into the program's result. That result is the program's output, and changing it would change what the program returns.
- **Only flagged calls get a note.** A call is flagged when the base rules say *ask* ([Two tiers of rules](#where-automated-decisions-sit)). A call the base rules simply allowed was never flagged, and a note on every read would be noise.
- **Only a person's decisions count as a person's.** Anything that learns from approvals, such as "you've approved this five times, make it a rule?" suggestions or approval-rate telemetry, counts only decisions a person made. Reviewer allows, grant uses, rule matches and bypass runs are recorded with their own source and never inflate a person's consent.
- **The decider is an authenticated principal.** Record who decided from the principal the decision was authenticated as: an account, or an API key's holder. A name the client supplies is a label stored beside it and shown as unverified. It never establishes approval authority.
- **Redact at the emit boundary.** Rule text and operations carry arguments.

### Observability

Emit typed events on the conversation's bus for each automated decision:

- `approval.reviewed` with the verdict, the category (on a deny, and on an ask whenever the reviewer chose one, so the share of concerns a person later overruled can be measured), model version, band and receipt;
- `approval.breaker_tripped`;
- `approval.grant_minted`, `approval.grant_used`, `approval.grant_revoked` and `approval.grant_invalidated`;
- the provenance source on every `tool.dispatched` that needed approval.

Watch three rates: the reviewer's allow, deny and ask split per model version, which shows drift after a version change; the share of reviewer denials later overruled by a person, a direct measure of false denials; and breaker trips per conversation.

---

## Alternatives

### An allow-only classifier layer

The previous shape: the classifier turns *ask* into *allow-once* and otherwise steps aside. It is safe and simple, and it is the right first step when no labelled traffic exists to set a refuse band. It leaves the deny half on the table, though: every call the model is worried about still reaches a person with no explanation, which is exactly the prompt fatigue the layer was meant to cut. Move to three verdicts once deny-band thresholds can be set from your own traffic.

### A reviewer that reads a labelled conversation excerpt

One studied harness gives its reviewer a bounded excerpt of the conversation, including tool results, with each item labelled by origin and declared "evidence, not instructions." The reviewer judges better whether a command serves the task in progress, for example a cleanup that a test failure made necessary. The cost is that tool output, the injection channel, now sits in the state of a gating decision. Published tests show a single injected instruction moving a large share of decider answers. If you adopt it, keep three limits: only a generative reviewer under a policy whose allow band was tuned with injected states in the labelled set; tool output may only push toward *ask* or *deny*, never toward *allow*; and keep the trusted-request-only state for any calibrated decider.

### A breaker that only hard-stops

Another studied harness never escalates on a streak. It only changes the denial text to "stop and tell the user." That is the correct behavior unattended, and it is all an unattended run can do. Interactively it strands a user who would have said yes, so use it as the fallback, not the only behavior.

### Approve-for-session instead of standing grants

Several harnesses offer *allow for this session* next to *allow once*. It is useful interactively and harmless to keep, but it does nothing for recurring work, because each occurrence of an automation is its own run. A standing grant is the session approval's counterpart across occurrences, with the definition generation playing the role the session boundary plays.

### Standing grants as plain allow-always rules

Writing an `exec(<command>)` rule into user scope when someone approves an automation's command is simpler and needs no new scope. The rule then also applies to interactive turns and to every other automation. It survives edits to the automation that changed why the command was needed, and nothing ties it back to the approval that justified it. Reach for it only when there is a single automation and a single principal.

---

## Anti-patterns

- **Reviewer approvals that persist.** A reviewer allow that writes a rule, mints a standing grant or approves for the session lets one benign call silence review of a whole class of later ones. Reviewer allows are single-use.
- **Failure as a verdict.** A timeout or empty answer read as *deny* strands the agent for no reason. Read as *allow*, it is a fail-open gate. Failure is *ask*.
- **Denials that create cards.** A deny that also asks a person has saved nobody a prompt. A deny goes back to the agent with a reason, and the breaker decides when a person needs to see the pattern.
- **Denials without reasons.** "Denied" with no category teaches the agent to retry variations. The category is what lets it pick a materially safer approach.
- **Re-rolling the reviewer.** Sending a retried, already-denied operation back to the reviewer turns one denial into a probability of eventual approval.
- **Streaks keyed by command text or by sub-agent.** Either lets rewriting or fanning out reset the count.
- **Breakers that edit history or interrupt the run.** Changing only the tool-result text is enough, and it keeps the cache.
- **Operator policy next to the call text.** It teaches the reviewer that policy-looking text near the call is trusted, and that is where the injection lives.
- **Grants bound to a tool name, a command prefix, or a definition hash.** The first two are rules in disguise. A hash lets a revert of an edit quietly revive the old grant.
- **Automation approvals broadcast to the announce channel.** The people there can't approve, and the card repeats every occurrence.
- **Silent pre-approved runs.** A flagged call that ran under a remembered decision, with no note, looks like a bypass to the user reading the transcript and to the operator reading the audit log.
- **Provenance from a second read.** Label the decision the check actually used.

---

## Cross-references

- [permissions](./permissions.md): the two planes, rule grammar, approval binding, durable grants as rule writes, sender identity, unreachable-UI fallback, typed reasons.
- [approval-ux](../../surfaces/interface/approval-ux.md): cards for escalations and automation approvals, the scope line, denial notices, the grants ledger on a surface.
- [model-classes](../model-pool/model-classes.md#roles-the-selection-surface-for-internal-callers) and [decision-models](../../backends/providers/decision-models.md#policy-thresholds-bands-escalation): the `gatekeeper` role, bands, calibration, why an uncalibrated reviewer cannot allow.
- [runs](../conversation-manager/runs.md): parked approvals, requester authority for automation runs.
- [scheduling](../../surfaces/triggers/scheduling.md) and [self-modification](../../surfaces/triggers/self-modification.md): automations, their definitions, and the capability ceiling a grant can never exceed.
- [execution-environments](../../backends/execution-environments/README.md#approval-flow-at-the-exec-layer): binding at the exec boundary.
- [observability](../../cross-cutting/observability/README.md): where the decision events and provenance land.
