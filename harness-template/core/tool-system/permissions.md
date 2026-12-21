# Tool Permissions — Classification and Policy

> Sibling page of [tool-system/README.md](./README.md). This is the *classification* half of the approval story: which tools exist for an agent, which calls need a decision, and who may escalate. The *delivery* half — how an "ask" reaches a human and comes back — is [approval-ux](../../surfaces/interface/approval-ux.md). The hook mechanics that carry decisions are on [extensibility](../../cross-cutting/extensibility/README.md).

## TL;DR

Permissions are **two planes, both owned by the Tool System**. The *availability plane* filters the registered tool list before the model ever sees it: layered allow/deny policies that **intersect** (a tool must survive every layer) with **deny always winning** and a non-empty allowlist meaning default-deny. The *gating plane* decides per call, at dispatch time, among exactly three outcomes — **allow / ask / deny** — because danger is usually in the *arguments* (the command line, the file path), not the tool name. Every decision carries a typed *reason* (which rule, which mode, which hook, which classifier) so audit and "why was this blocked" tooling come for free. Rules use a tool-name-plus-argument-matcher grammar (`exec(npm run *)`, path globs for file tools) over *normalized* tool names. Permission *modes* are named presets over these primitives, not a second policy system. Sandboxed execution is what makes permissive defaults tolerable — the policy that applies depends on the execution context, and escalation out of the sandbox is a typed, sender-allowlisted mode whose approvals bind the exact approved action to the executed one. An *ask* need not reach a person: a prior decision covering the exact operation, or an optional reviewer model that can allow once, deny with a reason, or ask, may settle it first, and a call that runs without a prompt says which decision let it through ([automated-approvals](./automated-approvals.md)).

---

## The two planes: availability vs. gating

**Availability** is decided when the tool list is assembled for a turn. A tool denied here is not "ask" — it is *absent*: not in the schema block, not callable, invisible. This plane is cheap, cache-stable (the filtered list is deterministic per config), and — critically — robust to prompt injection: no text in the context window can call a tool that was never registered into the turn.

**Gating** is decided when the model actually emits a call. The same tool can be harmless or destructive depending on arguments — a shell tool running `rg -n TODO` versus `rm -rf ~`. So the dispatch pipeline runs a per-call decision (the `before_tool_call` hook seam; see [extensibility](../../cross-cutting/extensibility/README.md)) that returns **allow**, **deny**, or **ask** — the last producing a surface-agnostic approval request that [approval-ux](../../surfaces/interface/approval-ux.md) delivers.

Availability yields the set of tools that exist for the turn. Two presentation steps then split it, and neither can add to it: the registry's `callers` field and [deferral](./deferred-tools.md) decide which of those tools the model is **offered**, and which other tools and [code-mode](./code-mode.md) programs may **call** ([schema-and-registration § Callers](./schema-and-registration.md#callers-who-may-invoke-a-tool)). Gating is the same for both. A nested call, made by a tool or a program rather than emitted by the model, goes through the same per-call decision with the outer call's sender, and its reason records the parent call, so policy can be stricter for programmatic calls through ordinary rules and hooks.

Keep the planes distinct. Folding availability into gating ("register everything, deny at dispatch") wastes context tokens on uncallable tools and leaks their existence to the model. Folding gating into availability ("if it's risky, don't register it") loses argument-level discrimination — you end up denying the whole shell tool because *some* commands are dangerous.

---

## Recommendation

### Layered resolution: intersection, deny-wins, closed-world allowlists

Resolve availability through an ordered pipeline of policy scopes, each a `{ allow?, deny? }` record. The scopes that recur across production harnesses, outermost first:

1. **Profile** — a named base allowlist (`minimal`, `coding`, `messaging`) selected per agent or per provider.
2. **Global policy** — instance-wide `tools.allow` / `tools.deny`.
3. **Provider-specific policy** — overrides keyed by provider or provider/model, for models that can't be trusted with (or don't support) certain tools.
4. **Per-agent policy** — the agent's own allow/deny.
5. **Group/channel policy** — restrictions attached to where the conversation lives (a group chat may deny tools a DM allows).
6. **Sandbox policy** — an extra slice applied *only when the session is sandboxed* (see below).
7. **Mode slice** — the active conversation mode's `.tools` view ([modes](../conversation-manager/modes.md)); composes by intersection with the conversation-level whitelist.
8. **Per-run whitelist** — an optional further narrowing passed with a single run.

Three invariants make the pipeline predictable:

- **Intersection, never union.** A tool must pass *every* scope. Merging scopes by union is the classic privilege-escalation bug: a permissive global rescuing a tool the agent config deliberately denied.
- **Deny beats allow at every layer.** There is no layer whose allow can override another layer's deny. Tool policy is the hard stop — even the escalation machinery below cannot resurrect a denied tool.
- **Non-empty allow = closed world.** If a scope lists any allows, everything unlisted is blocked in that scope. An empty or absent allowlist means "no opinion," not "allow nothing."

Two operational details worth copying: **warn, don't fail, on unknown allowlist entries** (config written for a plugin that isn't loaded, or a core tool unavailable under the current provider — a startup failure for a stale entry is worse than a deduplicated warning naming the entry and the fix); and **structural denials for sub-agents** — control-plane, scheduling, and direct-messaging tools are denied to sub-agents unconditionally, with a wider deny list for leaf agents than for orchestrators (see [agent-orchestration](../sub-agent-pool/agent-orchestration.md)).

### The rule grammar

Rules need three levels of specificity:

- **Bare tool name** — `exec`, `read`. Match on *normalized* names: lowercase, aliases resolved (`bash` → `exec`), legacy names from renames mapped to canonical ones. An unnormalized match is how a rename silently opens a hole — the deny list still says `bash`, the tool now registers as `exec`.
- **Group aliases** — `group:fs`, `group:runtime`, `group:web`, plus plugin ids and `group:plugins` expanding to a plugin's contributed tools. Groups are maintained by the registry, so policy files survive tool additions ("deny everything that can touch the network" keeps meaning that).
- **Argument matchers** — `tool(pattern)`: `exec(npm run *)`, `web_fetch(https://internal.corp/*)`, path globs for file tools. Parentheses in content are escaped; command patterns match either a bare command name (PATH-invoked only — `rg` matches `/opt/homebrew/bin/rg` but not `./rg`) or a full path glob when you want to trust one binary location. **Canonicalize paths before matching** — resolve symlinks and `..` on the *argument*, and forbid traversal segments in the *pattern* — or path rules are bypassable by construction.

For evaluation order, prefer **deny-wins over declaration-order first-match**. First-match-in-order (used by one studied harness's filesystem middleware, with a permissive default when nothing matches) is simpler and composes nicely per-sub-agent, but it couples correctness to rule ordering and its permissive default inverts the safe failure mode. If you adopt it anyway, make the default explicit and lint for unreachable rules.

Compound inputs decompose: a shell chain like `echo ok && ./deploy.sh` passes only if *every top-level segment* passes, and the composed decision records per-segment reasons. Matching the raw string instead of parsing the chain is one of the two grammar bypasses that recur in practice (the other is uncanonicalized paths).

### Every decision carries a reason

The gating plane's output is not a boolean. It is `{ behavior: allow | ask | deny, reason }` where reason is typed: *rule* (which rule, from which scope), *mode* (which mode preset), *hook* (which plugin), *grant* (which prior decision: a session approval, a durable rule, or an automation's standing grant), *reviewer* (verdict, category, model version, receipt; below), *person* (who answered), or *composition* (the per-segment map for compound commands). Reasons feed five consumers: the [provenance note](./automated-approvals.md#provenance-why-a-flagged-call-ran-without-a-prompt) on a call that needed approval but ran without a prompt, the audit stream ([observability](../../cross-cutting/observability/README.md)), a user-facing "why was this blocked" explainer with the fix-it config key, shadowed-rule detection (an allow that can never fire because a broader deny precedes it), and denial-pattern telemetry. Deciding without recording *why* costs nothing today and everything the first time an operator asks which config line to change.

### Permission modes are presets, not a second system

Interactive harnesses converge on cycling modes: *default* (rules decide, unknown → ask), *plan/read-only* (mutating tools denied wholesale), *accept-edits* (file edits auto-allowed, exec still gated), *bypass* (everything auto-allowed), sometimes *auto* (reviewer-assisted, below). Implement each mode as a **registry record over the same primitives** — a `.tools` slice plus a default-decision override, with display metadata (title, symbol, color) for surfaces that render a mode indicator — not as branches in the dispatch path. Two hard rules: **bypass needs a killswitch** — an instance-level config that forces deny for designated tools even in bypass mode, because "I turned off approvals" must not mean "nothing can ever be blocked"; and **mode transitions are hookable** (entering plan mode swaps the tool slice; *exiting* it is itself an approval-gated action — the exit request is a classified approval like any other, not free text).

### Sandboxed defaults: policy depends on execution context

Sandbox, tool policy, and elevation answer different questions — *where* code runs, *what* is callable, and *how to escape* — and the three compose (see [execution-environments](../../backends/execution-environments/README.md)). The permission-relevant consequences:

- **A sandbox-only policy slice.** `tools.sandbox.tools.allow/deny` applies only while the session is actually sandboxed. This is what lets a sandboxed agent default toward *allow* (the blast radius is the container) while the same agent unsandboxed defaults toward *ask*.
- **Effective policy is the stricter of requested and host-local.** When execution crosses onto a real host, the host keeps its own approvals state; config requesting `ask: on-miss` cannot loosen a host whose local state says `ask: always`. The host a command runs on gets the last word, always.
- **Ship an `explain` inspector.** A debug command that prints the effective tool list and, per blocked tool, *which scope* blocked it and the config key that would change it. The pipeline has eight scopes; without the inspector every denial becomes a support thread.

### Sender identity: whose turn is it?

The gating plane decides about a call, but a call is made on someone's behalf: the principal whose input drives the turn. Policy keys on that **sender**, not on the conversation's owner and not on whichever surface relayed the message. Tools that change the harness itself (creating schedules and webhooks, editing standing configuration, managing other conversations) are **control-plane** tools, and they are owner-only. A call to one on a turn whose sender is not an owner is denied, whatever durable grants exist for that tool. A grant the owner made for their own turns does not carry over to someone else's turn.

- **The verdict is resolved where the principal is authenticated.** Compute it on the server from the authenticated principal. A client or surface may tell the server that a sender is *not* the owner, which only lowers privilege. It can never claim ownership on the wire.
- **"Can't tell" is not "no".** If no principal is present (an unauthenticated in-process loopback, a channel with no configured owner mapping), the verdict is `null`, meaning no claim: the deny rung doesn't fire and the ordinary gates apply. Reading `null` as "not the owner" would deny operators their own scheduled tools.
- **The deny rung sits where every call passes.** Pre-approval fast paths (session grants, durable rules) must still run the sender check for control-plane tools. A check placed early in the gate function proves nothing if callers can skip calling the gate.
- **It carries across restarts.** A run the harness continues after a restart acts as the original sender. Its verdict is **resolved again** at startup, never copied forward and never replaced by the owner's. A `null` verdict there still means *no claim*, so embedded hosts and unmapped channels resume under the ordinary gates. What refuses is a capture that is missing or a grant that has been revoked. A check that can't complete defers recovery first. **Owner is this verdict, not a trust level**; the rank table that admission and recovery compare is in [runs § Trust rank](../conversation-manager/runs.md#trust-rank-and-the-owner-verdict). See [runs § Requester authority](../conversation-manager/runs.md#requester-authority-captured-at-open-checked-at-resume).

### Escalation paths

Escalation is the controlled inverse of the deny rules, and every path is *scoped, attributed, and bounded*:

- **Elevation** (sandbox escape for exec) is a session-scoped mode with an inline per-message variant, gated by *both* an instance/agent enable flag and a **per-sender allowlist** — what the agent may do and who may authorize it are independent checks. Elevation never overrides tool policy: a denied `exec` stays denied. Full treatment on [execution-environments](../../backends/execution-environments/README.md).
- **Durable grants** ("allow always") are *writes of a new rule into a named scope* — session, project, or user — through the same rule grammar, with provenance retained. There is no separate "remembered approvals" store to drift out of sync; an allow-always answer to `exec(npm test)` simply appends that rule where the user chose. An allow-always on an approval raised by an **automation's** run writes into the narrowest scope of all, `automation:<id>`: a [standing grant](./automated-approvals.md#standing-grants-approve-recurring-work-once) bound to that automation's definition generation and the exact operation, asked again when either changes. Because a grant carries terms a rule can't (the generation, the minting decision, use counts), it may live in a grant ledger of its own keyed by that scope. It is still consulted only as an approval-derived rule. Only a person's answer writes a durable grant of any kind; reviewer allows and bypass runs never do. These approval-derived rules form a second tier. They are consulted only for a call the base rules flag *ask*, which is what lets a provenance note name the earlier answer that let it through ([automated-approvals § Where automated decisions sit](./automated-approvals.md#where-automated-decisions-sit)). Harden the automatic ones: inline interpreter evals (`python -c`, `node -e`) stay approval-only even when the interpreter binary is allowlisted, and never mint durable rules from them.
- **Approval binding.** An approval is a contract about a *specific* action. Bind the approved run to its canonical form — exact argv, cwd, and where feasible a content hash of the script file being invoked — and reject at execution if anything drifted. Approve-then-swap (edit the script between approval and execution) is the TOCTOU attack the binding exists to stop; if the binding can't identify exactly one concrete target, refuse to mint the approval rather than pretend coverage.
- **Denial hygiene.** A denied approval must also poison the session's memory of *prior* runs of the same command, or the model helpfully "reuses" stale output and defeats the denial.

### Ask-machinery defaults

Every ask carries a **timeout and a timeout behavior** (deny is the right default; a queue that waits forever is a hung turn). **An open ask is a park, not a blocked dispatch.** The gate parks the call on an approval signal whose deadline is the ask's timeout ([runs § Parked runs](../conversation-manager/runs.md#parked-runs-durable-waits)). The pending approval then survives a process restart: the prompt is re-published at startup instead of the run being orphaned. Only principals with approval authority over the call may signal the decision, and the approval binding below is checked again when the call wakes, because the world may have changed while it waited. **Approval ids must be durable.** A card already delivered to a channel or a phone carries the approval's id in its buttons or callback, and that id has to resolve to the park's signal key after a restart. An id that lived only in an in-memory registry turns every outstanding card into a dead button. Separately, an **unreachable-UI fallback** decides what happens when nobody can be asked at all — headless runs, dead surface: *deny*, *allowlist-only*, or *allow*, defaulting to deny. Ask frequency is its own knob (*off* / *on-miss* — prompt only when no allowlist rule matched / *always*), and a durable allow-always grant does not suppress prompts when the effective mode is *always*. Convenience trust — e.g. auto-allowlisting the binaries shipped by installed skills — is fine as an explicit opt-in inside one trust boundary, never as a silent default.

### Approval authority: who may decide an ask

Several rules say "a principal with approval authority over the call". That set is:

- **The owner**, meaning a sender whose verdict is `true` when the answer arrives, on a device whose grants cover the call's [risk class](#risk-class-who-may-answer-an-ask).
- **On a host with no owner mapping**, where every verdict is `null` (an embedded host, say): the principal whose input opened the run, through the host's own approval surface. There is nobody else to ask.
- **For a sub-agent's call**, whoever has approval authority over the root run its approval is routed to. Delegation never adds approvers, and a child's requester (its parent run) is not a person who can answer.
- **Nobody else, by default.** The run's requester, collaborators and channel senders don't approve unless the operator lists them in `approvals.approvers`, by principal, with a risk-class ceiling. A non-owner who asked for the work approving its riskiest steps is exactly the escalation the [sender rule](#sender-identity-whose-turn-is-it) exists to stop.

The same set may answer the approval, supersede it with a steer ([runs § Tool batches](../conversation-manager/runs.md#tool-batches-a-committed-plan-with-a-skippable-tail)), and overrule a reviewer denial ([automated-approvals](./automated-approvals.md)).

**A decision covers what its maker decided.** A denial the harness made itself answers only the call it was made for: the approval was superseded, its run was cancelled, it reached its deadline, or nobody could be asked. A later identical call in the same run is asked about again, because no one decided against it. A person's *deny* answers identical calls (the same approval binding) for the rest of the run, so retrying can't wear a person down. A person's *allow once* covers that call only, and *allow always* writes a rule (above).

### Risk class: who may answer an ask

The band (allow / ask / deny) says *whether* a call needs a person. The **risk class** says *how much* is at stake when it does, so the harness can decide who may answer:

```ts
type RiskClass = "read" | "write" | "execute" | "elevated"   // ordered: read < write < execute < elevated
```

| Class | Meaning | Examples |
|---|---|---|
| `read` | Looks at things and changes nothing outside the harness's own state | `read_file`, `grep`, a web search |
| `write` | Changes files or state that the call itself names, so the effect can be listed before it runs | `write_file`, editing a calendar event, a fill on a bound origin |
| `execute` | Runs code or commands, or hands work to an agent that can act, so the effect can't be listed beforehand | shell, code mode, delegation to an ACP or A2A agent |
| `elevated` | Crosses a boundary the sandbox enforces | an exec through the elevation escape path |

- **Declared per call, not per tool.** The registry entry supplies `riskClass(input)`, like the other capability predicates ([schema-and-registration](./schema-and-registration.md)). The builder's fail-closed default is `execute`. The elevation path sets `elevated` itself, whatever the tool declared.
- **It decides who may answer, not whether to ask.** Policy still produces the band. The risk class is compared with the answering device's grants: its ceiling and the level above which a fresh local verification is required ([placement-and-devices § A device is an identity](../placement-and-devices.md#a-device-is-an-identity-not-a-user)). A standing grant or the reviewer may decide an ask only up to the class the grant or reviewer configuration names.
- **Human-only classes stay separate.** Card fills and `secrets.delete` (below) are human-only whatever their risk class. Risk class adds a constraint; it never removes one.

### Secrets and fills

The [secrets](../../backends/secrets/README.md) backend's model-facing actions follow ordinary tool policy, with these defaults:

| Action | Default band | Reviewer may decide | Standing grant | Headless runs | `callers` |
|---|---|---|---|---|---|
| `secrets.list` | allow | n/a | n/a | allowed | `["model"]` |
| `secrets.request` | allow to raise the prompt; the person's answer to the masked prompt is the decision | no | no | `unavailable` | `["model"]`, not offered to sub-agents |
| `secrets.delete` | ask | no (human-only) | never | refused | `["model"]` |
| fill: login, or a TOTP code from the entry's seed, on a bound origin | allow | n/a | not needed | allowed within bindings | `["model"]` |
| fill: address, on a bound origin | allow | n/a | not needed | allowed | `["model"]` |
| fill: card | ask, always | no (human-only) | never | refused | `["model"]` |
| any fill on an origin the entry isn't bound to | refused, never *ask* | n/a | n/a | refused | n/a |

- **A binding is a prior decision.** A person chose the entry's origins when they stored it, so a login or address fill on one of those exact origins needs no second confirmation. A fill anywhere else is refused, not escalated. The fix is a binding edit by a person, and the refusal names it.
- **Card fills are floored at *ask*.** No mode, grant, reviewer or timeout behavior turns one into *allow*, bypass included. The card's confirmation shows the page origin and the amount when the page reports one.
- **A fill is not typing.** The computer-use rule that typing into a password or payment field is consequential covers synthesized keystrokes. A fill is classified by this table. Submitting the form afterwards is a separate action, classified as usual.
- **`callers: ["model"]` for every fill.** A program processing fetched content is the likeliest place for an injected instruction to turn into an action, so programs can't drive fills unless an operator opts a tool in.

### Reviewer-assisted gating (optional layer)

An optional reviewer model sits **between** the rules and the person. Deny rules, the killswitch and human-only classes still win before it runs, and a prior decision covering the exact operation outranks it. For an eligible call it returns one of three verdicts:

- **allow**: this one call runs. It never mints a durable grant, a standing grant or a session approval.
- **deny with a reason**: the call does not run and no card is created. The reason, drawn from a closed set of concern categories, goes back to the agent, which must choose a materially safer approach or ask the user rather than reach the same effect another way.
- **ask**: a person decides.

Any failure (timeout, an unavailable, uncalibrated or untuned answer) means *ask*. Three consecutive denials in a conversation send the next call to a person, or produce a hard stop when nobody can be asked. The reviewer reads the user's requests and the delimited proposed call, never tool outputs, which are the prompt-injection channel. It runs with thinking disabled and a tight budget, because it is on the latency path of every gated call, and every verdict is recorded with a *reviewer* reason so it is auditable and rate-measurable. A calibrated decision model is the natural backend: see the `gatekeeper` role in [model-classes](../model-pool/model-classes.md#roles-the-selection-surface-for-internal-callers) and the policy bands in [decision-models](../../backends/providers/decision-models.md#policy-thresholds-bands-escalation). Eligibility, input hygiene, the breaker and the owner override are on [automated-approvals](./automated-approvals.md#the-reviewer-allow-deny-with-a-reason-or-ask).

---

## Alternatives

### Declaration-order rule lists with permissive default

First matching rule wins; no match → allow. Used per-sub-agent by a graph-middleware harness for filesystem scoping, where each sub-agent gets a short, locally-reasoned list. Attractive for its composability; rejected as the *general* model because the permissive default fails open and correctness couples to ordering. Viable inside an already-sandboxed scope.

### File/mailbox-based approval routing for swarms

A leader-worker harness routes permission requests as files in `pending/` and `resolved/` directories (or mailbox messages): workers write requests, the leader lists and resolves them. This is a *delivery* topology, not a classification model — classification stays as above; the pattern earns its place when workers have no UI and the leader is the only human-adjacent process. See [approval-ux](../../surfaces/interface/approval-ux.md) for the general delivery story.

### A `dangerous: boolean` per tool

The floor. It can't express argument dependence (all shell commands equally dangerous), scope dependence (dangerous in a group chat, fine in the operator DM), or context dependence (sandboxed vs not). Every harness that starts here grows the layered system above; start with the layered system.

---

## Anti-patterns

- **Union-merging policy scopes.** A tool denied per-agent but allowed globally must stay denied. Union is privilege escalation with a config-shaped face.
- **Matching unnormalized names or raw command strings.** Alias drift (`bash` vs `exec`), legacy tool renames, and unparsed shell chains (`safe-cmd && rm -rf ~`) are the three standard grammar bypasses. Normalize names, parse chains, canonicalize paths.
- **Allow rules that shadow nothing.** An allowlist entry that a broader deny makes unreachable is a config lie. Detect and warn — the shadowed rule is usually the fossil of a security decision someone thinks is still in force, or the intended fix that never applied.
- **Approval without binding.** Approving "the command" while executing whatever string the caller holds *now* invites approve-then-swap. Bind argv/cwd/content at approval; reject on drift.
- **Model-controllable escape flags.** A `dangerously_skip_sandbox: true` tool parameter without sender-allowlist machinery lets the model request its own elevation in-band. Escape hatches are session modes granted out-of-band, or they are holes.
- **Approving a program instead of its calls.** A whole-script approval can't bind arguments the script computes at run time. Gate each nested call; see [code-mode](./code-mode.md#nested-calls-are-ordinary-dispatches).
- **Prompt-only enforcement.** "You may not use the browser tool" in the system prompt is guidance, not policy; injection removes it. The Gateway-level allow/deny survives because it never passes through the context window.
- **Per-tool bespoke approval flags.** Each tool growing its own `requires_approval` + message format fragments classification across the codebase and couples it to surfaces — the same trap as per-tool permission UI components ([approval-ux, cautionary tale](../../surfaces/interface/approval-ux.md)).
- **Ask-by-default without timeout defaults.** An ask with no `timeoutBehavior` is an unbounded hang on every headless surface.
- **Automated decisions that pass for a person's.** A reviewer allow, a rule match, a standing-grant use or a bypass run recorded like a human click inflates consent metrics, feeds "make this a rule?" suggestions with decisions nobody made, and leaves the transcript unable to say why a flagged call ran. Record each with its own reason and attach the [provenance note](./automated-approvals.md#provenance-why-a-flagged-call-ran-without-a-prompt).

---

## Cross-references

- [automated-approvals](./automated-approvals.md) — decisions made without asking a person in the moment: the reviewer (allow / deny with a reason / ask), the denial breaker, standing grants for automations, provenance notes.
- [approval-ux](../../surfaces/interface/approval-ux.md) — delivering the *ask*: `MessagePresentation` cards, `/approve` fallback, decision vocabulary (`allow-once | allow-always | deny | timeout | cancelled`), core-owned lifecycle.
- [extensibility](../../cross-cutting/extensibility/README.md) — the `before_tool_call` hook seam, the `requireApproval` structured return, block-beats-approve, decision-vs-observation hook typing.
- [execution-environments](../../backends/execution-environments/README.md) — sandbox modes/scopes, elevated mode, exec-approval flow at the exec boundary.
- [modes](../conversation-manager/modes.md) — the mode's `.tools` slice and intersection with conversation whitelists.
- [deferred-tools](./deferred-tools.md) and [code-mode](./code-mode.md) — the offered/callable split that runs after availability; nested calls through the gate.
- [agent-orchestration](../sub-agent-pool/agent-orchestration.md) — structural sub-agent denials by role and depth.
- [observability](../../cross-cutting/observability/README.md) — where decision reasons land: audit bus, denial telemetry, redaction at the emit boundary.
- [secrets](../../backends/secrets/README.md) — the `secrets` request tool (model-only, not offered to sub-agents or headless runs) and the fill action; their policy is in [§ Secrets and fills](#secrets-and-fills).
