# Cache-aware operations

## TL;DR

Prompt caching makes the projected view a financial asset: an agentic loop re-sends the entire context every iteration, so whether the prefix re-reads from cache or re-writes into it is the dominant per-turn cost lever. The Engine is the layer that decides every byte the model sees, so the Engine owns cache effects. The core discipline is a **stability contract**: within a **prompt series** (the requests between two rebuild points), each request must be a byte-extension of the previous one, *including* the system prompt, the tool list and every request setting the provider keys its cache on. Those are **pinned** when a series starts; a change to any of them mid-series is sent as an **in-history update** appended where it takes effect (a changed prompt section, an added or removed tool, a new effort level), never as an edit of the prefix. Every transformation is classified *cache-neutral*, *cache-editing* or *cache-breaking*, and the breaking ones happen only at an enumerated ledger of rebuild points. On that contract sit four techniques: **surgical prefix edits** (provider edit APIs that delete stale tool results from a cached prefix), **TTL-aware pruning** (projection-only trimming so the next cache *write* is smaller), **expiry inference** (past the TTL the cache is dead anyway, so do the deferred hygiene for free) and **cache warming** (re-send the last request with a one-token output cap just before the TTL lapses, when the expected saving beats the cost). Every request also carries a **provider session ID**: a per-conversation UUID minted with the conversation, persisted, and unchanged across reopen, compaction and model changes, which the provider binding turns into cache-routing keys, affinity headers and the key for per-session transport state. The biggest use of that state is **server-side continuation** (message threads, response chains): the provider keeps the conversation and the harness sends only the new messages, falling back to a full request whenever the prefix it hashed no longer matches. Breakpoint placement, update encoding, continuation and warming eligibility are all questions the runtime *asks the provider binding*, never hardcodes. Trims run through the standard Checkpoint machinery (fine-grained `ToolResultTrim` or coarse `CompactionCheckpoint`, same projection, different granularity).

---

## Recommendation

### Why this is an Engine concern

Provider prompt caches share one contract: the cached prefix must be **byte-identical** across calls, and a request pays a cache *write* premium (~1.25× input on typical 5-minute pricing, ~2× for a 1-hour tier) to make subsequent *reads* cheap (~0.1×). In an agentic loop the arithmetic is extreme — a 150k-token context re-sent over a 40-iteration turn is ~6M prompt tokens, of which all but the growing tail should be cache reads. One careless byte at position 10k re-prices the remaining 140k tokens from read to write, every iteration, silently: the request still succeeds, the reply is identical, only the invoice changes. At large-harness scale, cache-preserving context manipulation is measured in tens of billions of tokens per day.

Every layer contributes *content*, but only the Engine decides *bytes and their order* — so cache classification cannot be delegated to contributors. The system-prompt side of this discipline (named sections, stable content above a boundary marker, load-time-only contributions) is covered in [system-prompt-composition.md](./system-prompt-composition.md) and [providers § cache boundary](../../backends/providers/README.md#cache-boundary-and-prompt-contributions); this page covers what happens after the series starts — the transformations that touch message history, and the changes that would otherwise touch the prompt.

Two pieces on this page sit on the provider side of the seam because they are transport, not content: the wire forms of the provider session ID, and server-side continuation state. The Engine guarantees stable bytes; the provider binding turns guaranteed-stable bytes into cheaper requests. Cache warming sits with the Model Pool, which holds the last request as sent, the binding's lifetimes and prices, and the conversation's budget.

### The stability contract

State it as an invariant the Engine enforces, not a convention transformations follow:

> Within a prompt series, the request built from `project(rawEvents_n+1, derivedEvents_n+1, config)` must begin with the bytes of the request built from `project(rawEvents_n, derivedEvents_n, config)` — system prompt, tool definitions, fixed request settings and every earlier message.

**Request settings are part of the prefix.** Providers key cache entries on more than text: the model, thinking mode and budget, top-level effort, tool choice on some protocols, service tier, beta flags. A changed setting under an unchanged prompt is still a miss. "Pinned" covers all of them.

**The system-prompt suffix is not cache-neutral.** The system prompt precedes the conversation, so a per-turn change anywhere in it — above *or below* the boundary marker — invalidates every cached message after it. The boundary keeps the stable *system* checkpoint alive; the conversation checkpoints behind it are lost, which on a long session is nearly all of the value. Content that legitimately varies per turn (timestamps, run status, active-job snapshots, recall hints) rides in a **turn-scoped carrier** placed after the current user message; content that changes occasionally goes as an [in-history update](#pinned-prompt-series-and-in-history-updates). The carrier is rendered once, when the run opens. It is appended to `rawEvents` as a `turnContext` entry right after the run's opening entry, stored as rendered. Later requests in the run, and every later turn, replay it byte for byte. The next run adds its own carrier after its own opening entry and never edits an earlier one. Dropping or re-rendering an old carrier would rewrite everything after it, which is exactly the prefix break the carrier exists to avoid. Keep carriers small: they stay in history until a compaction baseline, which doesn't carry old carriers forward. A `continue` run, whether a person or restart recovery sent it, appends a fresh carrier after its `run_continued` marker. Appending is cache-neutral, and a continuation hours later needs the current date. The carrier is not an in-history update, so collapse doesn't apply to it. On a model that won't take a mid-conversation system message, it goes as a user-role note.

Classify every transformation against the contract:

| Class | Behavior | Examples |
| ----- | -------- | -------- |
| **Cache-neutral** | Appends after the previous request's end | New messages, tool results, in-history updates, turn-scoped carriers after the current user message, late-placed memory blocks ([memory-injection.md](./memory-injection.md)) |
| **Cache-editing** | Modifies the prefix through a provider edit API that preserves cache validity | Surgical tool-result deletion (Technique 1) |
| **Cache-breaking** | Starts a new prompt series; the next request pays a full cache write | The rebuild points below; on bindings that can't encode in-history updates, also every prompt, tool or effort change (batched to the next rebuild point) |

**The rebuild-point ledger.** Cache-breaking events aren't forbidden — compaction *is* one, and it's the right trade — they're **enumerated, budgeted and logged**. The ledger is short and user-meaningful:

1. A new conversation, or an explicit reset.
2. A compaction commit. The compaction baseline re-renders the prompt and tools in canonical order and absorbs every earlier in-history update.
3. A model, provider, route or endpoint change (a different model is a different cache lineage by definition).
4. A tool-surface change: direct tools ↔ [deferred tools](../tool-system/deferred-tools.md) ↔ [code mode](../tool-system/code-mode.md).
5. An operator-requested refresh ("re-render the prompt now").
6. The first request of a conversation that has no stored pin, because it was created before pinning existed. Log this one as a migration, not as a compaction.

These double as the points where an operator can force the model to see a fully re-rendered prompt. Anything that breaks the prefix outside the ledger is a bug the observability section below is designed to catch.

**Determinism is a corollary.** A trim that lands at a different offset depending on evaluation order produces a prefix mismatch that *looks* stable in code review. The projection being a pure function of `(rawEvents, derivedEvents, config)` is what makes the contract testable — assemble twice, compare bytes. In practice the violations come from replay, not from the first send. Whatever was rendered into a request is captured as rendered, so a reopen, retry, restart or recovery turn replays the same bytes:

- Hook-added text and prompt rewrites are stored on the user message they modified, not recomputed on replay.
- Turn-scoped carriers are stored as rendered with their run and replayed, never recomputed or dropped.
- Tool-result truncation is applied once, with the same cap, before the first send and when persisting; replay never introduces a different truncation notice.
- Images go through the same sanitization on first submission and on replay; no separate delivery resize.
- Message timestamps render from the recorded time, never the current one.
- Catalogs are sorted deterministically (MCP tools by server, then tool name; enum values after policy filtering), so discovery order can't churn the tool block.
- Synthetic IDs (tool-call IDs, assistant message IDs) derive from recorded identity, not counters.

### Pinned prompt series and in-history updates

When a series starts, the Engine pins three things: the **system prompt** as rendered, the **tool definitions** (names, descriptions, schemas), and the **fixed request settings**. They stay byte-identical until the next rebuild point. Everything that changes in between — a mode directive, a refreshed skill, an MCP server that connected, a permission change the model should know about, the user flipping the thinking level — is appended to the history as an update:

```ts
interface ContextUpdateMessage extends Message {
  kind: "contextUpdate"
  sections?: Record<SectionName, string | null>   // changed sections, by name; null removes a section
  toolsAdded?: ToolDefinition[]                   // by value; a same-name definition replaces the earlier one
  toolsRemoved?: string[]                         // by name
  effort?: EffortLevel                            // the effort from this point on
}
```

Five rules make this work:

1. **Updates are raw events, stored as rendered.** The update holds the section text and tool definitions as they were when the change took effect, not a pointer to configuration. Replay never re-renders history from current config — that would rewrite every earlier update the moment a config file changes. A [mode switch](../conversation-manager/modes.md) already appends a `ModeChangeMessage`; its prompt delta rides on it the same way. The series **pin** is stored the same way. At each rebuild point, the rendered system prompt, tool definitions and pinned settings go into the transcript, either as a harness entry the projection strips before dispatch, or as a content-addressed blob that such an entry references. A restart or a config change then reuses the exact bytes instead of re-pinning from current configuration. Store an update (and a pin) when the request that first carries it is committed for sending. An assembly made only to preview or count tokens stores nothing.
2. **Replaying the updates in order yields the current state.** `currentPrompt(history)` and `currentTools(history)` are pure functions of the history: the last pin plus the updates after it. The compaction baseline, bindings that can't encode updates, and sub-agent composition all use them.
3. **Send deltas, not snapshots.** Only changed sections and changed tools go out. State-style carriers (active jobs, sub-agents, granted tools) are compared with the latest copy the request already carries and sent only when they differ; after compaction, when the request carries none, they go in full. A reordering of existing sections is a change: send the whole current prompt in its new order.
4. **Updates are addressable.** Keep each named section self-delimiting (a tag or heading) so the model can relate an update to the original. Named sections remain the authoring model ([system-prompt-composition.md](./system-prompt-composition.md)); in-history updates are how changes to them are transported.
5. **Encoding is the binding's job, per model.** The capability is verified per model in the catalog, not assumed per provider family. Models in the same family differ: some accept mid-conversation instructions natively, some ignore instructions folded into the leading prompt, some move later system messages into the leading prompt themselves (in which case send one merged leading prompt), and one family places top-level instructions *after* the conversation, so the system prompt has to be sent as the first input item to be cacheable at all. Start every catalog row conservative (`note`, `pin`, `break`), and promote an encoding only after measured cache reads on that model and endpoint confirm the change kept the prefix. A documented request shape is not proof that the cache survives it.

How each kind of change is encoded, best first:

**Prompt changes.** Native mid-conversation system messages where the model accepts them, placed at the point of change. Otherwise a user-role (or developer-role) note at the same point. Otherwise *collapse*: replay the updates into the leading prompt and send that. Collapse is correct but cache-breaking, so batch collapsed changes to the next rebuild point rather than applying each one.

**Tool changes.** In order of preference:

- *Native inline tool changes.* The top-level tool list holds the initial tools plus a stable deferred placeholder and never changes again; later tools are defined by value in the message where they become available, and removals are references. A redefinition under the same name replaces the earlier one. Nothing in the prefix moves.
- *Additional-tools items.* Later definitions appended as input items. Removals can't be expressed, so announce them as text and let calls to removed tools fail at execution.
- *Search-loaded deferral* ([deferred-tools.md](../tool-system/deferred-tools.md)): one rewrite of the tool state per removal or redeclaration, with later loads anchored at their message.
- *Pin and gate.* On bindings with none of the above, list the full tool set for the whole series and enforce per-turn restrictions by **refusing calls, not removing tools** ([permissions § availability vs. gating](../tool-system/permissions.md#the-two-planes-availability-vs-gating)). A tool a later turn would describe differently keeps its pinned definition, calls are validated against the pinned definition, the new one applies at the next rebuild point, and the harness logs the difference once per tool. The exception is a tool list that *is* a boundary between people: a shared conversation where an invited participant may see fewer tools keeps one list per requester class, and accepts that each switch between classes costs a cache write.

**Effort and thinking-level changes.** Pin the top-level effort for the series and express the level as **per-message effort markers**:

- Each assistant reply records the effort it was generated at.
- The request replays a marker before each historical reply with that reply's recorded effort, then ends with a marker for the current effort.
- History therefore replays byte-identically and only the tail changes when the user moves the slider.
- Pin the top-level value at the lowest level the account accepts. Organizations can cap effort and reject any request that names a level above the cap.

The other major family takes configuration-update input items against a fixed top-level effort, which is the same idea. Where the model supports neither, an effort change breaks the cache: choose the level when the conversation starts, and have the surface say so before the user changes it mid-session. Turning thinking off entirely usually can't be expressed as a marker; treat it as breaking unless the binding says otherwise.

### Technique 1: surgical prefix edits

Where the provider API supports it, delete stale blocks *from inside the cached prefix* without invalidating the cache — the `cache_edits` / `apiMicrocompact` pattern. The canonical target is old tool results: a `read_file` result from forty iterations ago is dead weight the model no longer attends to, but it sits mid-prefix where ordinary deletion would break every byte after it. A cache-edit API tells the provider "the cached entry minus these spans," and the cache survives.

Engine mechanics are the standard ones: append a fine-grained `ToolResultTrim` Checkpoint per raw message being cleared; the projection substitutes the marker (`[Old tool result content cleared]`); `rawEvents` is untouched and the full result remains recoverable from the transcript. The *only* novelty is the transport — the trim is communicated to the provider as an edit rather than expressed as a rebuilt prefix.

Honesty requirement: **capability-gate this on the provider binding, and never fake it.** Most harnesses don't control an API surface with edit support. When the binding lacks the capability, the same `ToolResultTrim` checkpoints are still correct — they just take effect as a cache-breaking rebuild, which means the Engine should *batch* them (accumulate trims, apply at the next natural break event) instead of applying them eagerly. Applying prefix edits one-per-turn on a provider without edit support converts a cost optimization into a guaranteed full cache write per turn — the exact failure the technique exists to prevent.

### Technique 2: TTL-aware pruning (`contextPruning`)

A lighter pass than compaction, on a different cadence, with a different goal: **shrink the next cache write, not the context.** Provider caches expire (5-minute sliding TTL is the common default; some offer a long-TTL tier). When the cache entry is going to be re-written anyway — TTL about to lapse, or a natural break event pending — old tool-result blocks in the about-to-be-rewritten span are pure cost. The pruning pass trims them in the projection *before* the write happens:

```
contextPruning: {
  mode: "off" | "cache-ttl",
  ttlSeconds: 300,           // match the provider binding's cache TTL
  keepRecentToolResults: 5,  // never prune the working set
  targetTools: [...]         // heavy, stale-tolerant tools only
}
```

Three properties define it against compaction. It is **projection-only** — the on-disk transcript never changes (contrast compaction's persisted summary; pruning appends `ToolResultTrim` checkpoints, or for the most conservative variant, computes trims transiently at assemble time). It is **deterministic and free** — no LLM call, no summary, just marker substitution on old tool results. And it is **complementary, not competing** — pruning runs *between* compactions and defers to them; a session that prunes aggressively still compacts on the same thresholds. Auto-enable it for provider profiles with known TTL semantics; leave it off where the binding reports no caching (nothing to optimize) rather than letting it degrade tail quality for no benefit.

The tool-pair rule from [compaction.md](./compaction.md) applies unchanged: never trim a `tool_result` in a way that orphans its `tool_use` — the marker substitution preserves the pair structure, which is why pruning replaces content rather than deleting messages.

### Technique 3: expiry inference

The cheapest cache operation is noticing the cache is already dead. Track the **last cache touch** per conversation; when the gap exceeds the binding's TTL (with margin — a 2.5-hour threshold against a 5-minute TTL is the battle-tested shape, allowing for server-side grace), the next request pays a full cache write *no matter what the Engine does*. That's a free window: apply every deferred trim, run pending pruning, even trigger a due compaction — all the cache-breaking hygiene that was being politely deferred costs nothing extra now.

Three details decide whether the inference is right:

- **A touch is any request that read or wrote the prefix**, warming refreshes included — not the last user-visible turn. Inference keyed on the last real request prunes a cache that warming has kept alive, and pays exactly the write warming was spending money to avoid.
- **Take the TTL from what the provider reported writing.** Use the cache-write tier in the response's usage, not configuration. A proxy that forces the long tier, or a provider default that moved, otherwise skews every timer on this page. With no recorded touch, assume the shortest lifetime the binding offers.
- **TTLs start when the request begins.** Generation time counts toward expiry, so anchor timers at request start, not at the end of the stream.

This inverts the usual discovery order. Without expiry inference, the harness learns the cache expired by paying the write and *then* wondering why; with it, the Engine front-loads the cleanup into the rebuild it was going to pay for anyway. Resumed sessions are the common case — a user returning after lunch should get a freshly-pruned, possibly freshly-compacted context at no marginal cache cost.

**Precompute while warm.** The strongest version of this combines with warming (below). When an interactive session goes idle with a large context, send compaction's summary request *while the cache is still warm* — it reads the cached prefix, so it costs a fraction of a cold summary — and hold the result in memory. When the next request arrives:

- **The cache has expired:** commit the held summary as a compaction before sending. The full write was coming anyway; now it is a write of the smaller context.
- **The cache is still warm:** discard the summary and send on the full history, which reads the cache.

Generate the held summary with the planner the commit uses, for the exact slice it would summarize at that moment: the same starting checkpoint and the same kept tail. Commit it only if the planner, run again at commit time, returns that same slice. Otherwise the conversation has moved, and the summary is discarded: another reply or checkpoint after the slice, a compaction, a reset, a model or route change, or a kept tail that is no longer on the branch. A summary planned from a different start (the whole history rather than from the last summarized checkpoint, say) never matches. That is a planning bug, not a reason to discard on any difference. Precompute spends money nobody asked for, so it is an operator setting, off by default. A pre-compaction memory flush can run on the same warm prefix right after the summary, so durable notes are saved before history is compacted. A message that arrives during the flush takes priority over it.

### Technique 4: cache warming

Re-send the conversation's last request *as it was sent* — same model, pinned prompt, tools, settings, history, cache markers and provider session ID — with the output capped at one token (or a provider's zero-output prewarm mode where one exists), shortly before the cache entry expires. The refresh reads the prefix, which restarts a sliding TTL. It is the only technique on this page that spends money to save money, so it runs on explicit economics and tight bounds.

**Two windows.**

- *In-run:* the run is still active but the model is not being called — a build or test suite runs longer than the TTL. The next model call is certain.
- *Idle:* between runs. Whether anyone comes back before the entry expires is a guess.

**The rule.** Warm when `p × missCost − warmCost ≥ threshold`, where:

- `missCost` is the cache-write cost of the prompt minus its cache-read cost.
- `warmCost` is a cache read of the prompt plus one output token.
- `p` is the chance a real request arrives before the entry expires: 1 in-run. Idle `p` is low; one large deployment measured roughly 15% and found per-session estimates did no better than the constant.
- The threshold is a few cents.

On 5-minute pricing this makes in-run warming almost always worth it and idle warming worth it only for large prompts. A complementary bound for idle series: keep the series' total warm spend below half the cost of one rewrite, so the worst case (nobody returns) costs at most half of what a single miss would have.

**Timing.** Schedule each refresh at about 90% of the TTL, keeping at least ten seconds of margin, anchored at the last touch's request start. If the timer fires late (laptop sleep, a blocked event loop) and has used up more than half of that margin, stop: a late refresh is a full-price write, not a warm.

**Stop conditions.** Each warm run (one series of refreshes for one cached entry) stops when any of these happens:

- A real request starts. It re-anchors the schedule.
- The projection, model or any pinned setting changes. The warmed entry is no longer the one the next request will read.
- The refresh missed: it read less than half the prompt, or wrote more than it read.
- An error, which triggers a back-off.
- The idle budget is spent.
- A maximum age is reached: about an hour in-run and about half an hour idle, counted from the real request that started the run.

**Eligibility.** All of these must hold:

- The provider's lifetime is known, short (an hour or less) and **sliding**. A fixed long lifetime that reads don't restart gets nothing from warming.
- The prompt is above a size floor (tens of thousands of tokens) and below the compaction threshold. A prompt about to be compacted is a cache entry about to be abandoned.
- The request can be replayed without changing its cache key. Budget-style thinking derives its budget from the output limit, which is part of the key. Forced tool choice and structured output can't be capped, and an auto-selected service tier can't be matched.
- The conversation is interactive. A person used it within one lifetime of its last request. Automation runs, sub-agents and headless sessions don't warm; nobody is coming back within minutes, and [scheduled work](../../surfaces/triggers/scheduling.md) should pick a cadence for useful work instead.

**Mechanics.**

- The refresh doesn't use or replace [server-side continuation](#server-side-continuation) state. It repeats an earlier request; letting it advance the thread would point the next real continuation at the warm's empty reply.
- It has no retries, and it is aborted the moment a real request starts.
- It never touches the transcript. Its usage is recorded as its own kind (`cache_warm`), with cost, counted against the conversation's [budget](../model-pool/README.md#budget-enforcement-as-a-pool-concern) and shown to the user.
- Its schedule is derived from stored facts (the last reply, the last warm's time and route, the warm count since the last human turn), so a restart resumes a series instead of resetting it or double-warming.
- The warm run belongs to the Model Pool. The Engine supplies a "still current" predicate: the projection hasn't changed since the warmed request.
- Expose it as an operator setting (`off | in-run | idle`), not a per-conversation one, since it spends money nobody explicitly asked for. Give extensions a hook to override the per-refresh decision.

**Cache-sharing internal calls.** The same "send the conversation's own request" move applies to the harness's own calls on a conversation:

- the compaction summary
- a pre-compaction memory flush
- a "give the final answer" request after a turn that ended without one

Each can go as the conversation's next normal request (same pinned prompt, tools, settings, history, markers and session ID) plus one appended instruction that carries no cache marker and is never replayed. It reads the prefix the conversation already paid for, and writes no more than a normal request would. Whether `tool_choice` is part of the cache key is a per-model, per-endpoint fact (`toolChoiceInCacheKey` below). On at least one major provider, changing it invalidates the cached messages. Where it is outside the key, set it to `none` on the extra request so it can't call tools. Where it is inside the key, or unknown (the default), leave it as sent and let the appended instruction ask for no tool calls. A reply that calls a tool anyway is a miss: discard it and fall back to the ordinary path for that call.

This conflicts on purpose with the defaults that route background calls to a smaller model or turn thinking off ([model-pool § thinking configuration](../model-pool/README.md#thinking-configuration)). A cache-sharing call must use the conversation's own model and settings, or it is a separate request that pays full price. Decide per call: share the cache (same model, cached prefix) or use the aux model (cheaper per token, cold prefix). Overflow recovery can't share the cache, because the prefix is the problem.

### Provider session identity

Every conversation carries an opaque identity for the provider side of the seam:

```ts
conversation.providerSession = {
  id: string        // UUIDv7, minted in the conversation's creating commit
}
```

**Lifecycle rules.**

- **Distinct** from the conversation ID, from any application session or auth token, and from user identity. It carries no user data, so don't derive it from user IDs or titles.
- **Minted with the conversation** in the same commit, and **persisted**.
- **Unchanged** across reopen, retries, reset, compaction, model changes and process restarts.
- **Fresh** for every branch, fork and spawned sub-agent. A branch diverges from its parent, and two live conversations sharing one identity contend for one continuation slot and blur accounting.
- **Shared** with the cache-sharing internal calls above: the compaction summary, flushes and warms use the conversation's identity.
- **Back-filled lazily** for conversations created before the field existed. Mint the ID and persist it atomically before the first provider request, so concurrent first callers all see the same value.

**Why it survives compaction and model changes.** It is an identity, not a content key. After compaction the system prompt and tools are usually unchanged and still cached on the same backend, and affinity routing is what lets the post-compaction request find them. Where a provider needs the model folded in, the binding does that when it builds the wire form.

**What the binding does with it.** The wire forms are provider-specific, which is why they live in the binding:

- a cache-key field (OpenAI's `prompt_cache_key`, which is length-limited, so clamp or hash it)
- affinity headers, which several gateways and inference hosts use to route a session to the backend holding its prefix
- the key for continuation state (threads, response chains)
- the key for pooled persistent connections
- the key for per-session learned downgrades, for example a tool feature the provider rejected once and should not be sent again this session, rather than paying a rejected request every turn

The format is per endpoint: some reject the field, and others want a different header name. Record it in the model's compat settings, never infer it from the provider's name. Suppress it when caching is off for the request.

**Scope transport state by credential too.** A pooled connection or a continuation opened under one account must never serve a request made with another account's credentials, even for the same session ID.

**Release on end.** Free per-session transport state when the conversation ends or is archived (`releaseSession(id)` on the binding). Also cap the state with an LRU for embedders that never call release. Losing the state is cheap: the next request starts fresh.

**Isolated automation runs.** A scheduled job that starts a fresh conversation per run can derive a stable identity from the job (job ID, agent and account) so successive runs route to the same cached prefix. A run that shares a persistent conversation uses that conversation's identity.

### Server-side continuation

Some providers can keep the conversation on their side:

- Anthropic's message threads: a request names the previous reply and sends only the new messages.
- OpenAI's stored response chains (`previous_response_id`).
- Persistent-socket transports that accept only the new items after the first request.

Token counts and cache pricing don't change: the provider still processes the whole prefix, from cache. The win is request size, serialization and upload time, which matter when a 150k-token context is re-sent forty times a turn.

**The harness still builds the full request every time.** Continuation is an encoding decision inside the binding, keyed by the provider session ID. The Engine never knows about it, and continuation state is never a source of truth for history.

The algorithm, per provider session:

1. **Record after each clean reply.** Store the reply ID, the message count of the full request plus the converted reply, and a hash of the fixed settings and those messages.
2. **Compare before each request.** If the new full request has more messages than recorded, and the hash of the settings plus its first *N* messages matches, send a continuation: the tail only, without the system prompt and tools, which the server keeps. Otherwise send the full request and start a new thread.
3. **Hash everything a continuation omits or the server pins.** That means endpoint, model, system prompt, tools, thinking, output config, tool choice, beta flags and fallback config. The client-side hash is the *only* check on the system prompt and tools, because a continuation doesn't send them. Normalize what moves without changing meaning: cache markers (the rolling breakpoint moves every request) and equivalent content encodings.
4. **Continue each reply at most once.** Consume the recorded state before sending, so a concurrent request can't fork the thread.
5. **Fall back once, and only for thread errors.** If the thread can't be continued (expired, already continued, a continuation in flight, a fingerprint mismatch), resend in full as a new thread. If the endpoint can't use threads at all, resend without one and turn continuation off for the session. Pass every other error through unchanged, since resending would only fail again. Record a diagnostic on the reply either way, and never resend a stream that has already started. Thread errors arrive as a request-level rejection before the first stream event, so the fallback happens before anything has streamed, and continuation works with streaming. An error after the first event is a stream failure, handled like any other, never by a resend.
6. **Skip replies the server didn't store.** A reply produced by a server-side fallback model, for example, can't be continued.
7. **Exclude repeats.** Requests that repeat an earlier one (cache warming) neither use nor replace the state.

**Default it on only for the provider's own endpoint.** A gateway that silently drops an unknown continuation field turns a continuation into a request *without the earlier conversation*. The model answers with no history and nothing errors. That's a correctness failure, not a cost one, so enable continuation per gateway only once it is known to forward the field.

**Keep the state in memory, per process, bounded.** Losing it costs one full request, and threads expire after a few idle minutes anyway, so persisting continuation IDs across restarts is optional. A harness that does persist them must re-check the prefix hash before using one.

The stability contract pays twice here. Continuation only fires when the request is a byte-extension of the last one, and every rebuild point also ends the thread.

### Breakpoint policy: ask the binding

Where cache breakpoints land is provider knowledge, not Engine knowledge. The provider binding exposes its caching model ([providers README](../../backends/providers/README.md#the-runtime-contract)); the Engine supplies the *candidates*, the binding decides. The candidate set that serves explicit-breakpoint providers:

1. **End of the stable system prefix** — at the boundary marker. The big win; shared across every conversation on the same configuration.
2. **End of the tool schemas** — pinned for the series, so with in-history tool changes this checkpoint never moves. Where the binding has to rewrite the tool list (search-loaded deferral without native support, collapse), each rewrite is a cache-breaking event: batch it (one search loads all its matches) and log it.
3. **A rolling conversation breakpoint** — near the tail, advanced as history grows, so each iteration re-reads the conversation body and writes only the delta. **Keep the previous conversation breakpoint reachable as well.** Providers look back only a bounded number of blocks for an earlier entry (20 on one major provider). A turn that appends many blocks at once, such as a burst of parallel tool results, can otherwise step past the lookup window and miss with nothing changed.

For implicit-caching providers (automatic prefix caching, no breakpoint API), the candidate machinery is a no-op, and the stability contract plus the provider session ID *is* the whole optimization. For providers with no caching, all of this quiesces — which is why every piece above is gated on the binding rather than global config. The counter-anti-pattern from the providers page bears repeating from this side of the seam: a runtime that places breakpoints without consulting the binding gets inconsistent savings and misattributes them to the Engine.

What the runtime asks the binding, in one place:

```ts
interface ProviderCacheCapabilities {
  cacheTtlEligibility(ctx): "none" | "short" | "long"
  cacheLifetimes(model): { short?: Seconds; long?: Seconds; slidingOnRead: boolean }
  inHistoryUpdates(model): {
    prompt: "native" | "note" | "collapse"
    tools:  "inline" | "additional" | "search" | "pin"
    effort: "marker" | "config-item" | "break"
  }
  sessionAffinity(model, endpoint): { kind: "cache-key" | "header"; name: string; maxLength?: number } | undefined
  continuation(model, endpoint): "thread" | "response-chain" | "socket" | undefined
  warmable(request): boolean            // replayable at a one-token cap without changing the key
  toolChoiceInCacheKey(model, endpoint): boolean   // default true until measured
  releaseSession(providerSessionId): void
}
```

### Observability: cache regressions are silent

Nothing about a broken cache errors. The request succeeds, latency barely moves at small scale, and the invoice arrives later. So cache health must be *watched*, through the usage plane ([observability](../../cross-cutting/observability/README.md)):

- Record `cacheReadTokens` / `cacheWriteTokens` per model call, alongside the computed cost and the cache-write tier the provider reported. **Cache hit rate per conversation-turn is the tuning metric** for everything on this page.
- Record warm requests as their own usage kind and show their running cost. A cache that looks healthy only because warming keeps paying for it should be visible as such.
- Alert on the signature of a regression: cache *write* where the stability contract predicted a *read* — a prefix rebuild outside the rebuild-point ledger. The Engine knows when it deliberately broke the prefix; an unexplained write is a contributor violating the contract, and catching it at emit time beats diffing invoices. Warn once per conversation and component (`systemPrompt`, `tools`, `settings`, `historyRewrite`, and `unattributed` when no tracked component changed), with enough to debug: whether the cache key was sent and its hash, whether a continuation was used, a hash of the first few KiB of the request, and model and route hashes.
- Make it testable: a **cache-stability test** that runs two consecutive `assemble()` calls with an appended message and asserts byte-prefix containment catches most violations in CI, before they meet a bill. Turn the prefix assertion on by default in the test suite.
- Count continuation fallbacks. A steady non-zero rate means a gateway is dropping the field or a pinned setting is churning.
- **Cold-cache notice.** Before sending a request that expiry inference or a pinned-setting change predicts will miss, a surface can show the estimated re-warm cost, computed from the last prompt size and the model's prices. Skip it below the provider's minimum cacheable size, and let the user suppress it.
- Show in status whether the last request carried the session identity or cache key. "Key not sent" explains a lot of low hit rates.

---

## Alternatives

**No cache awareness.** Assemble the best context and let costs land where they fall. Correct for prototypes, low-volume harnesses, short sessions, and providers without caching — the machinery above has real complexity, and premature adoption of it obscures the projection logic it wraps. The upgrade path is incremental, roughly in this page's order:

1. The stability contract (it's mostly free — stop churning the prefix), with the provider session ID.
2. In-history updates for the changes users actually make.
3. Pruning and expiry inference.
4. Warming and continuation.
5. Surgical edits, only if the provider seam ever allows them.

**Implicit-caching reliance only.** On providers that cache prefixes automatically, skip breakpoints and TTL machinery entirely and keep only the stability contract, stability-ordered assembly and the session identity. This is genuinely sufficient for those providers — the risk is portability, not correctness: the first deployment against an explicit-breakpoint provider silently gets zero caching until the candidate machinery exists.

**Collapse on change instead of in-history updates.** Re-render the leading prompt and tool list whenever anything changes. Simple, correct, and the only option for models that don't accept later instructions. Every effort toggle, tool load and mode switch then costs a full-price request, so it belongs in the binding as the fallback encoding, batched to rebuild points — not as the architecture.

**Pin and wait.** Fix the prompt, tools and settings for the series and apply every change at the next rebuild point. Zero cache cost and no update machinery. Workable for tools (gate per turn) and for cosmetic prompt changes; wrong for changes the model must act on now, like a mode switch or a newly granted capability.

**Per-series cache keys.** Derive the cache key from the session identity plus the compaction count, so each series gets a new key. Accounting splits cleanly per series, and a post-compaction request never routes toward a backend holding only the dead conversation prefix. The cost is the still-valid system and tool prefix after compaction, which a stable identity would have found. Prefer the stable identity unless the provider's guidance says otherwise.

**Cadence instead of warming.** A persistent-conversation automation whose interval sits just under the TTL keeps its own cache warm with useful work. Defensible when the work is due anyway; never as a ping that exists only to touch the cache.

**Restart-over-management.** Instead of surgically maintaining one long cached context, encourage shorter sessions: compact early, hand off via summary, start fresh (session-splitting per [compaction.md § resumability](./compaction.md#resumability)). Each fresh session pays one small cache write instead of managing a large decaying one. Defensible for task-shaped work with natural boundaries; it trades away long-session continuity, which is precisely what conversational harnesses can't give up.

**Aggressive always-prune (ignore TTL).** Prune old tool results on a fixed depth threshold every turn, cache be damned. Simpler than TTL tracking and *sometimes right* — if the working set genuinely fits in recent results, the context quality loss is nil. But unsynchronized with cache lifetimes it breaks the prefix mid-TTL (paying writes the "cache-ttl" mode would have avoided), and it throws away the recoverability cadence: TTL-aware pruning trims exactly when the write was coming anyway. Per-turn incremental summarization ("micro-compaction") is the same trade at higher cost: it keeps context flat but rewrites sent history every turn, one broken prefix per turn. Ship it off by default, and only where caching is absent or shallow.

---

## Anti-patterns

- **Per-turn edits inside the cached prefix.** One contributor "refreshing" a timestamp, re-sorting a list, or updating a counter mid-prefix converts every subsequent token from cache read to cache write, every iteration, with no functional symptom. The stability contract exists to make this a detected violation instead of a billing surprise.

- **Per-turn content in the system-prompt suffix.** Below the boundary is still before the conversation. A suffix that changes every turn keeps the system checkpoint and loses every conversation checkpoint behind it. Per-turn state rides after the current user message.

- **Changing pinned settings per turn.** Moving top-level effort, thinking budget, tool choice or service tier between requests is a prefix change even when no prompt text moved. Use effort markers or configuration items, or treat the change as a rebuild point.

- **Removing tools to enforce per-turn policy.** Taking a tool out of the list because this turn's sender may not use it rewrites the tool block on every sender switch. List the tool and refuse the call.

- **Re-rendering history from current configuration.** A replay that rebuilds earlier updates, hook additions or truncation notices from today's config rewrites history the provider already cached. Store what was sent, replay what was stored.

- **Faking surgical edits without provider support.** Applying eager per-turn prefix deletions on a binding with no edit API means paying a full rebuild each time while the code believes it's saving money. Capability-gate; batch trims to break events when the capability is absent.

- **Pruning that rewrites the transcript.** The trim is a projection concern; `rawEvents` stays lossless. A pruning pass that deletes tool results from persisted history breaks recovery, branching, and the audit trail to save disk space nobody was short of.

- **Nondeterministic trim placement.** Trims computed from wall-clock time, map iteration order, or mutable side state land at different offsets across assemblies of the same state — a prefix mismatch invisible in review. Trim decisions derive from `(rawEvents, derivedEvents, config)` like every other projection input.

- **Orphaning tool pairs.** Trimming a `tool_result` message away entirely (rather than marker-substituting its content) leaves a dangling `tool_use` the provider rejects. Same rule as compaction's boundary handling; content substitution, never message deletion.

- **Hardcoded breakpoints.** Breakpoint placement encodes provider knowledge — count limits, lookback windows, minimum cacheable sizes, TTL tiers. The runtime proposes candidates; the binding disposes. Hardcoding one provider's rules produces silently degraded caching on every other binding.

- **Treating pruning as compaction.** Pruning bounds the *cache write*, not the context. A session relying on pruning alone still grows toward overflow — the LLM summary, re-injection, and anti-thrashing machinery of [compaction.md](./compaction.md) remain load-bearing. Two passes, two jobs.

- **Refreshing "live" surfaces mid-session by rewriting them.** The memory snapshot, the skills index, a status line in the system prompt — rewriting any of them in place is a cache-breaking event per turn. Either freeze it for the session (the frozen-snapshot pattern, [memory.md](../memory/memory.md#agent-written-memory-the-frozen-snapshot-pattern): disk now, prompt next session) or send the change as an in-history update.

- **Warming on a timer with no economics.** A ping every four and a half minutes, forever, spends money on every idle conversation that nobody returns to. Warm on expected savings, with age caps, a budget and stop-on-miss.

- **Warming that changes the request.** A refresh with a different output limit under budget-style thinking, a different tool choice, or a re-rendered prompt writes a *new* entry and warms nothing. Replay the exact request or don't warm.

- **Warming that advances continuation state.** The refresh's empty reply becomes the thread's latest reply, and the next real request continues from it. Warms neither use nor replace continuation state.

- **Expiry inference that ignores warms.** Pruning "expired" context that warming kept alive pays the write twice: once in warm spend, once in the rebuild.

- **Continuation on by default through gateways.** A proxy that drops the continuation field silently sends the model a conversation with no history. Default on for the provider's own endpoint only.

- **Continuation state as history.** A harness that stops building the full request because "the server has it" can't recover from an expired thread, a fallback model, a restart or a branch. The full request is always built; continuation only decides what is sent.

- **A provider session identity that rotates.** Minting a new ID per run, per model or per compaction throws away affinity for the prefix that survived; sharing one ID across forks makes them fight over continuation state. One ID per conversation, fresh per fork, stable otherwise.

- **Per-session transport state keyed only by session.** A pooled connection or continuation reused across different account credentials leaks one tenant's session into another's. Key by session *and* credential.

- **No cache accounting.** Without per-call read/write token metrics, a regression is indistinguishable from organic growth until someone audits the bill. The usage shape already carries the fields; record them and alert on unexplained writes.

---
