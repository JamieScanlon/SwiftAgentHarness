# December 2026 spec update: implementation plan

**Date Created:** 2026-12-12
**Date Updated:** 2026-12-17
**Classification:** Temporary (implementation plan)

This plan scopes the work for the harness-template changes in commit `fb4ca74` ("spec updates"). The follow-up spec
revision of 2026-12-17 changed some of the details below; where they differ, the spec and the notes are right. It covers four
areas. Each lands as its own series of tested commits. Departures, gaps and spec questions go in
`SPEC_UPDATE_2026_12_NOTES.md` as each area lands.

| Area | Spec pages | Status |
|---|---|---|
| A. Automated approvals | `core/tool-system/automated-approvals.md`, `permissions.md`, `surfaces/interface/approval-ux.md`, `surfaces/triggers/scheduling.md`, `backends/providers/decision-models.md`, `core/model-pool/model-classes.md` | done |
| B. MCP client | `cross-cutting/extensibility/mcp-client.md`, `README.md`, `core/tool-system/result-formatting.md`, `schema-and-registration.md` | harness side done; Kit adapter waits on the change request |
| C. Cache-aware operations | `core/context-engine/cache-aware-operations.md`, `system-prompt-composition.md`, `compaction.md`, `core/conversation-manager/README.md`, `modes.md`, `core/model-pool/README.md`, `backends/providers/README.md` | done |
| D. Secrets | `backends/secrets/README.md`, `egress-proxy.md`, `permissions.md § Secrets and fills`, `code-mode.md`, `execution-environments/README.md`, `computer-use/README.md`, `cross-cutting/observability/README.md` | done |

The MCP client depends on SwiftAgentKit changes described in `SWIFTAGENTKIT_MCP_CHANGE_REQUEST.md`. The harness
side is built against harness-owned protocols with fakes in tests; the Kit adapter is written when the Kit release
lands.

## A. Automated approvals

1. **Floors first.** Call-level deny rules run before any prior decision. Today a binding pre-approval returns
   *allow* before deny rules (`ToolPolicyGatingEvaluator`), and pre-approved calls skip call gating in
   `AgentLoopToolDispatch`. Fix both.
2. **Two tiers and the prior-decision match.** Replace the Boolean pre-approval checks with
   `ToolPriorDecisionMatcher`, which returns *which* decision matched, in the spec's fixed order: this run's binding
   approval, session approval, standing grant, allow-always rule, mode or timeout behavior. Approval-derived rules
   are consulted only for a flagged call (base rules say *ask*).
3. **Typed reasons.** Add `grant`, `reviewer`, `person` and `hook` to the reason kinds; record who decided on every
   resolution (`ToolApprovalDecider`).
4. **The reviewer.** Rework `ToolApprovalClassifierGate` into a three-verdict reviewer:
   - a `choice` over `clear` plus six closed concern categories;
   - *act* on `clear` allows once, *refuse* on a concern denies with that category, anything else asks; failures ask;
   - deny result text with the operation summary and the "don't work around it" contract; a one-time system-prompt
     statement of the contract;
   - once per operation: a retry of a binding the reviewer already denied in the conversation goes to a person;
   - recent denials (tool, summary, category) in the decision state;
   - input hygiene: delimited call, trailing shell comment stripped only when boundaries are certain, text
     addressed to the reviewer denied with that category, environment names only;
   - eligibility: human-only classes (registry tag), complete binding, user route, a request to judge against
     (trusted user message, or the automation's own prompt on an automation run), argument budget.
5. **Denial breaker.** Count consecutive reviewer denials per approval conversation (sub-agents share the root's
   count), threshold 3, reset on a reviewer allow or any person's decision. At the threshold the call goes to a person
   with the streak on the card; with nobody to ask it is a hard stop with the stop text. Persist the count; emit
   `approval.breaker_tripped`.
6. **Human-only classes.** A `human-only` policy tag plus a built-in list: exit plan mode, elevated tools,
   control-plane tools, secrets request and delete, card fills, permission-settings changes, inline interpreter evals
   under strict mode, OS scripting.
7. **Approval binding completeness.** `ToolCallApprovalBinding.completeness` for exec-like calls: shell `-c`,
   `env` with assignments, login/interactive shells and multiplexing binaries can't be bound, so they go to a person
   and never mint grants.
8. **Standing grants.**
   - `definitionGeneration` on scheduled tasks and webhook routes, bumped on substantive edits only.
   - `automation:<id>` rule scope with exact-operation matcher, generation, minting approval record, agent, sender
     verdict, frozen expiry; use counter; states active / expired / revoked / invalidated.
   - A person's *allow always* on an automation run's approval mints a grant (never a general rule); never for
     non-grantable operations.
   - Use checks at start, rechecked after a park; one start per use.
   - Ledger API (list, revoke) on the REST surface.
   - Approvals from automation runs go to owner approval surfaces, one pending per automation; no surface means an
     immediate deny naming the fix.
9. **Provenance notes.** Built from the matcher's result, attached to the tool result, the audit event and the
   activity line; only for flagged calls. Only a person's decisions count as a person's.
10. **Events.** `approval.reviewed`, `approval.breaker_tripped`, `approval.grant_minted|used|revoked|invalidated`,
    provenance source on dispatched tool events; wire schema updated.
11. **Approval UX.** `allow-always` may carry `expiresAt`; reviewer denials as non-blocking notices with an
    *allow once* override for approvers; automation cards carry the scope line and offer only allow-once/deny for
    non-grantable operations.
12. **Denial hygiene for reviewer denials.** Earlier output of the same operation is marked stale.

## B. MCP client

1. **Result projection** (`MCPResultProjector`): the total mapping, markers as fixed templates, `structuredContent`
   onto the three channels, never empty, `isError` kept, deterministic, no `file://` reads. Spill hook for binary
   resources and audio.
2. **Provider adapter guard:** malformed images and empty tool results replaced with the same markers when a request
   is built; logged once per conversation.
3. **Schema guard** (`MCPToolSchemaGuard`): local `$ref` only, depth and size bounds, property-name pattern check
   with demotion to `callers: ["tools"]`, logged once.
4. **Connection record and era detection** (`MCPServerConnectionRecord`, `MCPEraDetector`, `MCPEraVerdictStore`):
   per-transport rules, pins, remembered verdicts keyed by a configuration hash, re-probe on failure.
5. **No re-send** (`MCPCallResendPolicy`): *outcome unknown* text unless the operator declared the tool safe to
   repeat.
6. **Input request loop** (`MCPInputRequestLoop`): bounded rounds, roots from configuration, elicitation to a
   person (never the reviewer, never unattended), sampling refused, unknown result types fail.
7. **Catalog freshness** (`MCPCatalogFreshness`): refetch after `ttlMs` or `listChanged`; rebuild the offered block
   only when the sorted, filtered catalog changed; private results cached per principal.
8. **`MCPHarnessToolProvider`**: a `ToolProvider` over `MCPServerSession`s that runs the loop, applies projection,
   and gives programs the raw result.
9. **Observability counters** per server.

## C. Cache-aware operations

1. **Provider session ID:** UUIDv7 on the conversation, minted in the creating commit, persisted in the catalog
   resource payload, fresh for branches, copies and sub-agents, lazily back-filled; passed to the binding.
2. **Provider cache capabilities:** `cacheLifetimes`, `inHistoryUpdates`, `sessionAffinity`, `continuation`,
   `warmable`, `releaseSession` on the provider contract, with per-model compat fields in catalogs.
3. **Session affinity on the wire:** `prompt_cache_key` (clamped or hashed) for OpenAI-shaped endpoints, affinity
   headers where compat says so, suppressed when caching is off.
4. **Turn-scoped carrier:** per-turn content (current date, recall hints, dynamic additions) leaves the system prompt
   and rides in a `turnContext` raw event rendered once at run open, stored as rendered, replayed unchanged.
5. **Pinned prompt series and in-history updates:** `ContextUpdateMessage` raw events (sections, tools
   added/removed, effort); `currentPrompt`/`currentTools` as pure functions of history; the rebuild-point ledger;
   per-binding encoding (native / note / collapse; inline / additional / search / pin; marker / config-item /
   break); mode switches carry their prompt delta.
6. **Effort markers:** each assistant reply records its effort; replay emits per-message markers where the binding
   supports them.
7. **Expiry inference:** touches include warms; TTL from the provider's reported write tier; anchored at request
   start; persisted touch so a restart doesn't lose it. Fix the TTL-pruning flip-flop.
8. **Cache warming** in the Model Pool: economics, timing, stop conditions, eligibility, `cache_warm` usage kind,
   operator setting `off | in-run | idle`, extension hook.
9. **Server-side continuation** in the binding: per-session in-memory state keyed by session and credential, prefix
   hash, consume-once, fall back once, never for warms; default on only for the provider's own endpoint.
10. **Cache-sharing internal calls:** compaction summary (and final-answer request) sent as the conversation's own
    next request plus one appended instruction.
11. **Precompute while warm:** hold a summary computed while warm; commit only if the cache expired.
12. **Breakpoints:** keep the previous conversation breakpoint reachable.
13. **Observability:** regression warnings per component, warn once, continuation fallback counts, "key sent"
    status.

## D. Secrets

1. **Store:** `SecretEntry` / `SecretMeta` (no value field) / `SecretRef`, kinds protected and readable,
   `SecretStoreBackend` with `HumanChannel` writes, coherent snapshots, soft delete; in-memory and encrypted-file
   backends (key in the keychain where reachable, else a `0600` file).
2. **Redaction registry:** exact values plus normalized forms, per owner, memory only, bounded; applied to tool
   results (all channels), events and logs, and to placeholders.
3. **Tools:** `secrets_list`, `secrets_request` (masked prompt, blocking, timeout clamp, headless → `unavailable`,
   not offered to sub-agents, `callers: model`, result reports current policy), `secrets_delete` (ask, human-only).
4. **`secret-input` presentation block:** native or a link, never text; answers on their own request path.
5. **Runs and grants:** a snapshot per run at first use, the run's own stored requests added; per-process grants
   revoked by the supervisor.
6. **Egress proxy:** placeholders (`hp-sent-v1.<AEAD>.end`), grant table, the request path (auth → normalize →
   traffic policy → find placeholders with a carry window → binding check → resolve → substitute → forward), body
   framing rules, SSRF ranges at connect time, bypass list, per-start CA with short-lived leaves.
7. **Exec integration:** `capabilities.egress` in sandbox manifests; child environment from an allowlist, credential
   names filtered from inherited values, placeholders added after; refuse overrides; no proxy, no secrets.
8. **Origin-bound fills:** `fill_credential` on targets that report an origin; policy table (login/address allow on a
   bound origin, card always asks, headless refuses card fills, unbound origin refused); filled plain fields masked
   in captures.
9. **Provider credentials by reference:** auth profiles accept a `SecretRef` resolved into the runtime snapshot at
   activation.
