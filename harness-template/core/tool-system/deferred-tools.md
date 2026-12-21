# Deferred Tools & Tool Search

> Sibling page of [tool-system/README.md](./README.md). How a harness keeps a large tool catalog callable without sending every schema on every request: the registry entry's `loading` field, the per-conversation **loaded set**, the **search tool** that grows it, and the **directory** that tells the model what it could search for. This replaces the bare `shouldDefer` / `alwaysLoad` flags the template used to carry. It applies with or without [code mode](./code-mode.md); the two interact only where noted.

## TL;DR

A deferred tool is **callable but not yet offered**: it passed every policy layer, but its schema stays out of the model's tool list until the model asks for it. The model asks through a **search tool** that ranks deferred tools against a query and **loads** the matches. Loading writes the names into the conversation's **loaded set**, which is conversation state on the branch: it survives compaction and restarts and is never inferred from old search results in the transcript. Loaded tools are offered from the next model request on. A bounded, byte-stable **directory** in the system prompt lists what is deferred (names, short descriptions, or per-source counts, depending on budget) so the model knows a capability exists before it searches; the directory never reads as complete when it is cut.

Three invariants:

1. **Deferral is presentation, never authorization.** Policy runs first; a tool the policy hides is not searchable, not listed, not loadable. Operator selectors that choose what to defer cannot make anything callable that policy forbids.
2. **Deferral never makes a tool unreachable.** If the search tool isn't offered (a mode blocks it, the model doesn't support it), nothing is deferred.
3. **Loading is a cache event.** Where the provider supports native deferred loading, map onto it and the prompt cache survives. Otherwise each load event rewrites the cached tool block, so load the matches of one search together and log it like any other [cache-breaking event](../context-engine/cache-aware-operations.md).

---

## Why defer

Every tool schema in the request costs tokens on every turn, slows planning, and raises the chance of picking the wrong tool. A harness with a few MCP servers easily carries hundreds of tools, most irrelevant to any given task. Deferral keeps the core working set eager and lets the rest load on demand.

It is not always cheaper. A deferred tool costs a search round trip before its first use, and a small catalog can cost more in directory text and discovery turns than its schemas would. One studied harness measured the break-even for an MCP server at roughly 8 KB of name, description and schema over an eight-request session: below that it declares the server's tools directly. Defer by size, not by habit.

---

## Recommendation

### The `loading` field

Replace the two booleans with one optional field on the [registry entry](./schema-and-registration.md#the-registry-entry-a-typed-record-with-fail-closed-defaults):

```ts
loading?: "eager" | "deferred"     // unset: the source's default
searchHint?: string                // 3–10 words the search should match, beyond name and description
```

- **Unset** takes the source default: **core tools eager; MCP and non-core plugin tools deferred.** That default is what makes deferral useful without per-tool configuration.
- **`"deferred"`** on a core tool marks it cold: event-driven or rarely needed tools (computer use, session search, plan-mode transitions, notebook editing) whose schemas are large relative to how often they're used.
- **`"eager"`** pins a tool from a deferred-by-default source, typically an MCP server's most-used read tool. Pinned plugin tools share a **fixed byte budget** of definitions (~8 KB), divided equally among plugins that ask, with unused share passed on, so one plugin with huge schemas can't crowd out the rest. A pinned tool that doesn't fit stays deferred and the startup log says so.
- **Tool families defer as one unit.** Where tools only make sense together (spawn / list / wait for sub-agents), declare the family; it is offered or deferred whole, so the model never mistakes one member for the whole capability.

Operators may also override placement with **selectors** (`include` / `exclude`, each matching on `source` and a normalized-name glob, exclusion winning). These are presentation controls: they run after policy and cannot widen it.

### Resolving what is offered

Per turn, the Tool System produces **two lists** from the registry ([permissions](./permissions.md#the-two-planes-availability-vs-gating) for the availability plane; [schema-and-registration § Callers](./schema-and-registration.md#callers-who-may-invoke-a-tool) for `callers`):

```
callable = availability-plane result (all policy layers, mode slice)
           ∩ { callers includes "tools" }                       → what nested calls resolve among
offered  = availability-plane result
           ∩ { callers includes "model" }
           ∩ ( not deferred  ∪  loaded set )                     → what the model's tool list carries
```

`offered` never contains anything the availability plane removed, and a per-run narrowing (offer fewer tools to the model for one run) only removes. **Deferred tools are always callable by other tools**: deferral is about the model's list, not about who may call. A program in [code mode](./code-mode.md) can call a deferred tool directly.

If the search tool itself is not in `offered` (policy or mode removed it), **deferral switches off for that turn**: every deferred tool that would otherwise be offered is offered directly. A deferred tool with no way to load it is a tool silently removed.

### The loaded set

The loaded set is the list of deferred tool names this conversation has loaded. Keep it as **conversation state on the branch**, beside the mode and the per-run whitelist ([conversation-manager](../conversation-manager/README.md)), not in the transcript:

- **It survives compaction.** If loading were inferred from earlier search results in the history, a compaction that summarized them away would silently unload the tool, while the summary still mentions using it.
- **It follows branching.** A fork sees the set as it was at the fork point.
- **It is cumulative** for the conversation. Mode changes don't clear it; the mode slice is applied before it, so a loaded tool the new mode removes simply isn't offered.
- **Sub-agents start with their own**, empty unless their profile pre-loads tools. A parent's loaded set says nothing about what a child's task needs.
- **Sorted and persisted with the conversation**, so a restart offers the same list and the tool block is byte-identical.

Changes take effect from the **next** model request. The tool result of the search says so, so the model calls the tool on its next step rather than in a parallel call of the same step.

### The search tool

One tool, fixed text:

```
tool_search({ query: string | string[], limit?: number })  →  loads the matches; returns one line per loaded tool
```

- **Search** deferred, not-yet-loaded tools in `offered`'s candidate pool (policy-filtered, `callers` includes `"model"`). Rank with BM25 or similar over the name, the description, parameter names and descriptions (following local `$ref`s), and the `searchHint`. Accept several queries at once, ranked independently, so the model can find a GitHub and a Slack tool in one step. Stem queries ("issues" finds `create_issue`).
- **Load** the top matches (default ~5–8, capped) in one write to the loaded set, and return each loaded tool's name and first description line. On no match, return the configured sources that might cover the query (server names, what they do, and how many of their tools are still unloaded) so a lexical miss isn't read as "no such capability."
- **A fixed description.** The search tool's own description must not change as deferred tools are registered or MCP servers connect; a description that lists the catalog changes the tool block every time the catalog does.
- **`callers: ["model"]`.** Programs have their own discovery functions; a program that changes the model's tool list from inside a tool call is a surprising side effect.
- **Errors carry schemas.** When a loaded tool is then called with bad arguments, the validation error names the field and includes the tool's schema if it is small (a few KB), so the model retries in one step.

**A direct call to an unloaded tool.** Models sometimes call a tool they saw in the directory without searching. If the name is unique, passes policy, and `callers` includes `"model"`, accept the call: validate against the tool's full schema, dispatch it normally, and add it to the loaded set. Otherwise return an error that points at the search tool. Rejecting a correct call on a technicality only costs a round trip. An accepted direct call **counts as a load** in every respect: the tool joins the loaded set, the next request's tool list changes exactly as it would after a search, and the event is logged as a load (`via: "direct-call"`) and as a [cache-breaking event](../context-engine/cache-aware-operations.md). Accounting that skips it under-reports cache breaks for the models that most often skip the search.

### The directory

Without a directory, the model doesn't know what is worth searching for. Put a bounded listing of the deferred catalog in the **cache-stable part of the system prompt** ([cache-aware-operations](../context-engine/cache-aware-operations.md)), built only from the policy-filtered catalog and configuration, never from user messages or per-turn guesses. Tier it by budget. The default budget is 2% of the context window, at least 1,000 and at most 4,000 tokens (estimate about four characters per token where no tokenizer is at hand); operators may set it:

| Tier | When | What the model sees |
|---|---|---|
| 0 | nothing is deferred | no directory, no search tool |
| 1 | the listing fits | every deferred tool as name + short description, grouped by source; sources that don't fit degrade to names only, **per source**, so one huge server doesn't flatten the small ones |
| 2 | names alone don't fit | one line per source: name, what it covers, tool count; tools are found only by search |

Rules:

- **A cut listing ends in a count.** `+N more (search)` per group. The single failure every model agrees on is a list that reads as complete when it isn't.
- **Byte-stable.** Sorted by source then name; rebuilt only when the policy-filtered catalog changes, not when a server reconnects with the same tools. Prefer building MCP entries from configuration (server name, configured description, sign-in hint) so the bytes don't depend on connection state.
- **Untrusted metadata stays out or gets sanitized.** MCP and client tool descriptions are third-party text in the system prompt. Truncate to a short sanitized line, or list names only, and never let them carry instructions into the cached prefix.
- **Omit what is already offered.** Eager and loaded tools are in the tool list; repeating them in the directory wastes tokens.
- **Counts are of what is left to find.** Every count the model sees, whether on a tier-2 source line, in a `+N more` or in a no-match reply, counts that source's tools that are deferred and not yet loaded. Pinned (`eager`) and loaded tools are already in the tool list, and counting them would send the model searching for tools it already has. A count of zero means the source has nothing left to load; drop the source from the listing.

### Mapping to the provider

How a load reaches the provider is a binding capability ([providers](../../backends/providers/README.md)), asked, not assumed:

- **Native deferred loading.** At least two major provider families accept the full tool list with a per-tool deferred flag and a server-side search tool; a found tool is referenced into context without changing the cached prefix. Map `loading: "deferred"` onto that flag and the harness's loaded set onto the references the provider returns. This is the cheapest path and should be used where available.
- **Load-on-search (default otherwise).** The harness sends only `offered`. Loading adds real tools to the list, which the provider validates under its normal (and strict) schema rules and the model calls like any tool. The cost is a rewrite of the cached tool block per load event, which is why one search loads all its matches at once, loads are logged as cache-breaking events, and deferral is skipped for catalogs small enough not to need it.
- **Bridge mode (alternative).** Keep the tool list byte-stable forever: offer `search`, `describe` (returns full schemas as a result) and `call({ name, arguments })` (dispatches a deferred tool). See [Alternatives](#a-searchdescribecall-bridge).

### Interaction with code mode

When [code mode](./code-mode.md) is active, deferral governs the **declaration section** instead of the tool list: deferred tools are left out of the section and reached by the program's own discovery functions (`searchTools`, `describeTool`). The model-facing search tool is still offered for deferred tools that are `["model"]`-only, such as an on-demand computer-use delegate. A direct-only tool found this way loads as a top-level tool and stays offered.

### Observability

Emit load events (conversation, query, tools loaded, tier, `via: "search" | "direct-call"`), searches with no match, direct calls to unloaded tools, and pinned tools that didn't fit their budget ([observability](../../cross-cutting/observability/README.md)). Misses are the signal that a `searchHint` or a description needs work; a tool that is loaded in most conversations should be eager.

---

## Alternatives

### A search/describe/call bridge

Three structured tools replace the deferred catalog: `search` returns matches with input signatures, `describe` returns full schemas, and `call` dispatches by name with an `arguments` object (several calls may be batched). The tool list never changes, so the cached prefix survives every discovery. The price: the provider can't validate `call`'s arguments against the target schema, so the harness must, and every guard must see through the bridge. **Unwrap before dispatch**: split a batched `call` into one dispatch per entry, each with the real tool name, its own validation, hooks, approval, result and concurrency class, and show the real name on surfaces. A guard that sees only `call` is a guard that has been bypassed. A reasonable choice for very large, churning catalogs where cache stability dominates, or for models that handle structured indirection better than a growing tool list.

### Bare boolean flags

`shouldDefer` plus `alwaysLoad` on each entry, which is what the template carried before. It works, but it can't express a source-level default (every MCP tool deferred unless pinned) without setting the flag on every tool, and it puts deferral next to the tool's identity when it is really a property of the deployment's catalog size. Keep `loading` unset on most entries and let sources and budgets decide.

### Defer everything, no directory

The smallest prompt: only the search tool. Models then have to guess that a capability exists before searching for it, and often they don't search at all; they work around the gap with the tools they can see. The harnesses that defer at scale all give the model some listing, even if only one line per source.

---

## Anti-patterns

- **Search that sees past policy.** A search tool that ranks the whole registry and then fails on dispatch leaks the existence and description of tools the agent may not use, and invites the model to argue its way to them.
- **Inferring the loaded set from the transcript.** Compaction unloads tools the summary still talks about.
- **A search tool whose description embeds the catalog.** Every registration and every server reconnect changes the tool block.
- **A directory that reads as complete.** No count, no "+N more", and the model concludes the tool doesn't exist.
- **Deferring with no way to load.** A mode that blocks the search tool while tools stay deferred removes them silently.
- **Loading one tool per round trip.** Each load is a cache event and a model step; load every match of a query at once and let the model ignore the extras.
- **Deferring a small catalog.** Discovery round trips cost more than the schemas they save.
- **Treating deferral as a security control.** A tool that should not be used is denied by policy, not hidden behind search.

---

## Cross-references

- [schema-and-registration](./schema-and-registration.md) — `loading`, `searchHint`, `callers` on the registry entry.
- [permissions](./permissions.md) — the availability plane that runs before deferral; modes and per-run narrowing.
- [code-mode](./code-mode.md) — deferral of the declaration section and program-side discovery.
- [cache-aware-operations](../context-engine/cache-aware-operations.md) — where the directory sits; load events as cache events.
- [extensibility § MCP](../../cross-cutting/extensibility/README.md) — MCP catalogs, deterministic sort, mid-session capability deltas.
- [computer-use](../../backends/computer-use/README.md) — the computer-use delegate as a deferred tool in the parent.
