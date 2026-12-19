# Code Mode & Programmatic Tool Calling

> Sibling page of [tool-system/README.md](./README.md). How a model writes a short program that calls tools, so that the intermediate results never enter its context. Two ideas from this page stand on their own and apply to every harness, code mode or not: the registry entry's **`callers`** field ([schema-and-registration § Callers](./schema-and-registration.md#callers-who-may-invoke-a-tool)) and **deferred tools with a search tool** ([deferred-tools](./deferred-tools.md)). This page assumes both.

## TL;DR

In code mode the model is offered one **`code` tool** (plus the few tools that must stay direct) instead of the full tool catalog. It writes a JavaScript program; the program calls tools as `await tools.<name>(args)`, loops, filters, joins and fans out with `Promise.all`; and **only the program's output and return value come back** as the result of that one call. The nested calls never become `tool_use`/`tool_result` pairs in the transcript. They are recorded as nested-call records under the outer call, for audit and display.

Four rules make this safe to adopt:

1. **The program runs in a capability-only VM.** A WebAssembly interpreter with no filesystem, network, process, clock or module access. Its only way out is the host bridge, and every bridge call is an ordinary dispatch through the Tool System: same policy, same per-call gate, same hooks, same sender, same audit. Code mode changes *who composes the calls*, never *who authorizes them*. An interpreter with ambient access (a Python subprocess with the filesystem) is not code mode in this sense. It is an `exec`-class tool and is sandboxed and gated as one.
2. **`callers` decides what a program may call.** The `code` tool is `["model"]`, so programs cannot start programs. Tools that exist only for programs are `["tools"]` and are never offered to the model. Control-plane, interactive and delegation tools default to `["model"]`.
3. **Programs are deterministic and journaled.** A virtual clock, seeded randomness, UTC and results applied in a numbered order make a program replayable. Every result is journaled before the VM sees it. When a nested call parks (an approval, a webhook) or the process restarts, the outer call parks or resumes by **replaying the journal**, so finished nested calls never run twice.
4. **Tools get a program-facing output channel.** A program needs structured data, not prose meant for a model. A tool that declares an `outputSchema` returns `structuredOutput` alongside its model-facing content; a tool without one hands programs its text.

Code mode pays off for large catalogs and multi-step work over data (search → fetch many → filter → summarize). It costs a model that writes reliable short programs. Enable it per model, never as a silent fallback.

---

## Why this belongs in the Tool System

Code mode looks like a runtime feature: the loop stops emitting one call per turn. But everything that makes it safe is Tool System machinery. The registry decides which tools a program may reach (`callers`), the gate decides each nested call, the dispatch policy orders them, and result formatting shapes what the program and the model each see. The [Agent Runtime](../agent-runtime/README.md) sees one ordinary tool call that happens to take a while. Putting code mode anywhere else would create a second path to side effects, which is the one thing the [Tool System README](./README.md#why-this-belongs-as-its-own-layer) exists to prevent.

The benefit is concrete. Each direct tool call costs a full model round trip and puts its whole result in context, where it stays until compaction. A program that reads 40 files to find three that matter, or pages through an API and keeps eight rows, spends one round trip and returns only the eight rows. The reference harnesses that adopted it report fewer round trips and much smaller contexts on exactly that kind of work, and one major provider ships the same pattern server-side as "programmatic tool calling."

---

## Recommendation

### The model-facing surface

When code mode is active for a turn, the offered tool list is:

- **`code`** (name it what you like), with input `{ code: string, title?: string }`. The source is the body of an async function: top-level `await` and `return` work. An optional first-line options comment (`// @options: {"timeout_ms": 30000, "max_output_tokens": 2000}`) lets the model ask for a tighter deadline or output budget, never a looser one than the operator's. Where the provider supports grammar-constrained tool input, send the source as a freeform grammar input instead of a JSON string, which avoids a layer of escaping.
- **Direct-only tools**: entries whose `callers` exclude `"tools"`. These are tools whose result must reach the model as a content block the bridge can't carry (a native-vision image loader), interactive tools that need a turn of their own (`ask_user`), control-plane tools, and the search tool from [deferred-tools](./deferred-tools.md) if the catalog also has deferred tools.
- Nothing else. Every tool the program may call is reachable through the `tools` object, not through the tool list.

The tool's description carries a **prompt section of TypeScript declarations**, one line per tool: name, argument object type, result type, a short summary comment. TypeScript signatures are three to five times more compact than the equivalent JSON Schema, and models read them as the code they are about to write. Rules for the section, all learned from failures:

- **A cut list must never read as complete.** The worst failure is a section that silently omits tools: the model concludes the tool doesn't exist and works around it (writes HTML with a shell tool because the artifact tool was cut). When the budget runs out, end with `+N more: a, b, c (listTools("ns"))`, naming them; fall back to `+N more` only when even the names don't fit.
- **Never elide result types.** The program is going to read the result. A large result shape is hoisted to a `type` line, never rendered as `{…}`.
- **Priority is declared, not computed.** A namespace (one per plugin or MCP server) may mark `primary` tools, which are listed first and always with a signature while the namespace is shown. Round-robin and cheapest-first selection both drop the long-signature tools that matter most.
- **Deferred tools are left out** of the section ([deferred-tools](./deferred-tools.md)); programs reach them through discovery.
- **Byte-stable.** Render the section only from declared tools and configuration, sorted deterministically, so it doesn't change when an MCP server connects or reorders its list. The section is part of the cached prefix ([cache-aware-operations](../context-engine/cache-aware-operations.md)).

Inside the program, three **discovery functions** replace a full catalog: `listTools(namespace?)` (every signature line of a namespace, in the section's format, plus its instructions), `searchTools(query | queries, { namespace?, limit? })` (ranked matches with their signature lines, plus configured-but-disconnected sources that match, so a miss isn't mistaken for absence), and `describeTool(name | names)` (full declarations with field docs and constraints). Discovery returns **contracts, not names**: a result the program can't call without a second lookup costs a second program. Discovery functions are async like tool calls (`await listTools("gh")`), so a program has one calling convention and a host may serve them over the same bridge.

**Errors carry the fix.** An unknown tool name returns the closest matches with their signatures; an argument that fails validation names the field, the constraint and the expected signature. One retry then fixes it, which is why a compact one-line signature is acceptable even though it hides some constraints: a hidden constraint fails loudly once, while a missing signature fails silently.

### The executor: a capability-only VM

Run the program in an interpreter whose **only capability is the host bridge**:

- **Engine.** A small JavaScript engine compiled to WebAssembly (QuickJS is the common choice), one fresh VM per execution. Its imports are a WASI shim (clock, random, discarded stdout) and one host-call entry point. No timers, network, filesystem, `require`, modules or `WebAssembly`; `eval` produces only more code inside the same VM. In-process language sandboxes (a `vm` module in the host's own runtime) are convenient and fast but **are not a security boundary**: treat them as trusted-execution executors for development, and use the WebAssembly VM wherever model output could be influenced by untrusted content, which is everywhere that matters.
- **Off the host's thread.** The interpreter runs synchronously, so a program that computes holds its thread until it awaits a tool. Run it in a worker thread, or on a hosted runtime in a separately deployed isolate. Measured on one serverless platform, a ten-second computation run inside the session's own object delayed every other request to that session by the full ten seconds; in a separate isolate the delay was about 50 ms.
- **Limits, all enforced by the host.** A VM memory cap; a wall-clock deadline plus an interrupt budget (on platforms where the clock doesn't advance while computing, the interrupt-poll count is the only thing that stops `while (true) {}`); an output cap in characters and items; a cap on in-flight bridge calls (~16) and on queued calls; and a per-execution cap on total nested calls (~50 is the studied default for interactive use). Hitting a limit fails the execution with a typed error, never hangs it.
- **The deadline counts active time.** `timeout_ms` bounds the time an execution is live: from each start or replay until it parks or settles, including time spent waiting on nested calls that are running. Time spent parked doesn't count. A parked program holds no VM and no lane slot, and the park's own deadline (the ask's timeout, `maxParkDuration`) bounds the wait. The journal records the active milliseconds at each park, so a replay starts with what was left. Counting wall-clock time instead would expire most programs that park on a person's approval while the person decides.
- **No silent fallback.** Check that the executor starts before offering `code` for a run. If code mode is enabled for the model but the executor can't start then, fail the run with a clear error. Falling back to direct exposure of the full catalog changes the model's surface, prompt size and cost without anyone deciding to.
- **A failure on one execution is that call's error.** If a VM fails to start for one `code` call after the run began (memory pressure, a worker that won't spawn), return an error result (`executor_unavailable`) and keep offering `code`, because the tool list doesn't change mid-run. Two such failures in a row end the run with `run_errored` (`code_executor_unavailable`), so the model doesn't spend its budget retrying a broken executor.
- **An announced fallback is an operator's choice.** `codeMode.onExecutorFailure: "fail" | "direct"`, default `"fail"`. With `"direct"`, a run whose executor check fails starts with the direct catalog instead, deferred tools and search included. The switch is announced: a harness notice at run start tells the model that code mode is off for this run, and the change is logged as a [cache-breaking event](../context-engine/cache-aware-operations.md). It happens only at a run start, never mid-run.

**Ambient interpreters are a different tool.** A harness may also offer a real Python or shell interpreter whose scripts call tools over RPC. That is legitimate, but the script itself can touch the filesystem and spawn processes, so the Tool System is no longer the only path to side effects. Treat such a tool as `exec`: it runs in the [execution environment](../../backends/execution-environments/README.md) sandbox, under the exec approval rules, and no real credential value enters its environment. Build the environment from an explicit allowlist rather than inheriting the host's, and drop any inherited variable whose name marks it as a credential (`KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `AUTH`). Then, on a backend whose manifest declares `egress: "proxied"`, add a [placeholder](../../backends/secrets/egress-proxy.md#what-the-child-receives) for each protected entry in the run's snapshot, under its standard name (`OPENAI_API_KEY`, `GITHUB_TOKEN`). The name filter applies to inherited values, never to the placeholders added after it. Other backends get no placeholders and no values. Its nested RPC calls still go through the gate. See [Alternatives](#an-ambient-interpreter-with-rpc-tool-access).

### Nested calls are ordinary dispatches

Every `tools.<name>(args)` crosses the bridge and enters the normal dispatch path as a **nested call** owned by the outer `code` call:

- **Resolution** uses the **callable** list (enabled, passed the availability plane, `callers` includes `"tools"`), not the offered list. Deferred tools are callable; deferral is about what the model is *offered* ([deferred-tools](./deferred-tools.md)).
- **Validation, gating and hooks** run per nested call, exactly as for a model-emitted call: argument validation against the tool's schema, the [permission gate](./permissions.md) (allow / ask / deny with a typed reason), sender identity, `before_tool_call` and result hooks ([extensibility](../../cross-cutting/extensibility/README.md)). Hooks see the call's **parent** (outer call id, and that the caller is a program), so a guard can treat programmatic calls more strictly. Approval binding works as usual because each nested call has concrete arguments when it reaches the gate. That is the reason to gate per call: approving a *program* as a whole can't bind its arguments, which the program decides at run time.
- **Sender, sandbox and session context** are the outer call's. A program runs with exactly the authority of the turn that wrote it, never more.
- **Each nested call keeps its own** output limits, `replay` policy, `interruptBehavior` and parking ability.
- **Errors reject in the program.** A failed, denied or invalid nested call rejects the promise with the tool's error text (a tool with an `outputSchema` may instead resolve with its own error-shaped value, e.g. a shell result with a non-zero `exitCode`). An uncaught rejection fails the program; its result then lists the nested calls already made, so the model can inspect effects before retrying. Cancellation never undoes a completed effect.

**Ordering follows the dispatch policy in issue order.** A program issues calls dynamically, so there is no batch to partition up front. Apply the [order-preserving rule](./parallel-execution.md#batch-level-parallelism-order-preserving-partition) to issue order: a call whose `isConcurrencySafe(input)` is false waits for every earlier-issued nested call to settle and holds every later one until it settles; safe calls between unsafe ones overlap up to the in-flight cap. A nested call does **not** take a run lane: it runs inside the outer call, in the parent run's lane slot.

**Steering treats the program as one call.** The steering checkpoint falls between groups, never inside one ([parallel-execution § Steering checkpoints](./parallel-execution.md#steering-checkpoints-between-groups)), and a `code` call is a single call. A pending steer therefore doesn't interrupt a running program unless the `code` entry declares `interruptBehavior: cancel`, in which case the host aborts the VM, cancels in-flight nested calls through their abort signals (reported as `cancelled`), keeps completed results and effects, and returns a partial result that says so. The program's deadline bounds how long a steer can wait.

**Nested calls never enter the transcript as pairs.** The provider only accepts `tool_use` blocks the model actually emitted. Record each nested call as a nested-call record with `parentCallId`, arguments, outcome, duration and usage, kept with the outer call's task state while it runs. When the outer call settles, the records are summarized to a [receipt](#results-three-channels-one-output) on the outer result's `details`, and the full records go to observability. Surfaces show them as activity under the outer call; [observability](../../cross-cutting/observability/README.md) gets the same events as for direct calls plus the parent id. Provider replay contains only the outer pair, so the [tool-pair invariant](../context-engine/compaction.md) holds without change. Nested results are **not** kept in the model's history: only the program's output is.

### Durable execution: journal and replay

A program is VM state in memory, and VM state does not survive a restart. A crash while `Promise.all` waits on the last of 200 reads would lose the program and every read. Snapshotting the VM heap is possible but couples the stored state to the engine build and grows with the program's data. The robust answer is **deterministic replay**, and it composes with the run model the template already has ([runs § Parked runs](../conversation-manager/runs.md#parked-runs-durable-waits)):

- **Make the VM deterministic.** `Date.now()` reads the execution's `startedAt`, then the timestamp attached to each delivered result, never going backwards; `Math.random()` is seeded; the timezone is UTC; `WeakRef` and `FinalizationRegistry` don't exist; and the host delivers results with sequence numbers 1, 2, 3… that the VM applies strictly in that order whatever order the transport delivers them in. Given the same source, start data, seed, tools and results in the same order, the VM makes the same calls with the same arguments and produces the same output.
- **Journal before delivery.** Before the VM sees a result, append a journal entry: the VM's call id, the clock value, and how many calls the VM had issued when it processed the previous result. Write the start data (source, seed, `startedAt`, engine fingerprint, tool declarations) once before the VM starts, and the outcome once when the call settles. The journal is scoped to the outer call's task and dropped when it settles. It is durable run state, not a cache. Keep it with the park record, or anywhere that evicting derived artifacts doesn't reach: losing it while the call is parked or running turns a resumable program into a failed call.
- **Key nested calls by VM call id.** On replay the same calls come out in the same order, so each reattaches to its nested call by key (`c<callId>`) and gets its stored result instead of running again. A nested call that a crash interrupted before its result committed follows **its own** `replay` policy. Mark the `code` tool `replay: "safe"`: its safety comes from the journal, not from idempotency of the program.
- **Refuse to replay a divergent program.** If the engine fingerprint or the code-mode version changed, the active-time budget is spent, or the replayed program makes a different call or calls in a different order than the journal records, end the outer call with an error result instead of guessing. Abort any nested calls the earlier attempt left running.
- **Parking falls out.** When a nested call parks (an approval ask, which [is a park](./permissions.md#ask-machinery-defaults); a webhook wait), the program's promise is simply pending. The program keeps running until it is **quiescent**: every in-flight nested call has settled or parked, and the VM is waiting only on parked calls. Then the outer `code` call parks, holding no runtime and no lane slot. On wake, the outer call runs again, replays the journal, reattaches to the woken nested call, and the program continues live. The model never sees the suspension; it sees one result when the program finishes.
- **One outer park, one entry per nested park.** The provider knows only the outer call id, and the [runs model](../conversation-manager/runs.md#what-parks) parks per tool call id. So the outer call holds **one** park, whose record lists each parked nested call by VM call id (`c<callId>`), with its own wake sources and its own signal keys, namespaced by the outer call id and the VM call id (an approval key such as `approval:<outerCallId>:c<callId>`). The outer park wakes when any nested wake fires. On replay the woken nested call gets its result, and the others find their entries still armed. They stay parked, with no second ask and no re-dispatch, and once the program is quiescent again the outer call parks again on what remains. The outer park ends when no entry remains. Its deadline is the earliest nested deadline. A nested call that reaches its own deadline resolves as its park says (a denied approval, a timed-out wait), and the program sees that result. Surfaces show each pending nested park (tool, kind, approval card) under the outer call.

The cost is one journal commit per delivered result on top of the nested calls' own, which is small next to a tool call. Hosts that can't afford durable programs may run them in memory and abandon them on restart (`replay: "unsafe"`), in which case the outer call ends `interrupted` with the list of nested calls already made.

### Results: three channels, one output

A tool result has three audiences, and code mode makes the third one real:

| Channel | Reader | Content |
|---|---|---|
| `content` | the model, on a direct call | text and image blocks ([result-formatting](./result-formatting.md)) |
| `structuredOutput` | programs and other tools that call this one | JSON matching the entry's `outputSchema`, validated when declared |
| `details` | surfaces | display data; never reaches a model or a program |

A tool with an `outputSchema` must return `structuredOutput` (an error result may omit it); a tool without one gives programs its bounded output text. A result hook that redacts `content` must redact `structuredOutput` too, or the redaction is bypassable by calling the tool from a program.

The outer call's result is assembled from the program, not from the tools: the program's `text()` / `console.*` output in order, `image()` items (data URLs or image blocks only, no remote URLs), then the return value as JSON, then on failure the error with a stack pointing at program line numbers and the nested calls already made. It goes through the ordinary [three-stage size discipline](./result-formatting.md): past `max_output_tokens` (counted with the model's tokenizer, or estimated at about four characters per token where none is at hand) or the entry's max size, it spills to a file with a bounded head-and-tail preview.

**The receipt.** When the outer call settles, its nested-call records are summarized into `details.codeReceipt` on the outer result. `details` is persisted with the result in `rawEvents`, so the receipt survives restarts and compaction and follows branching, and it never reaches a model or a program.

```ts
type CodeReceipt = {
  outcome: "completed" | "failed" | "timed_out" | "cancelled" | "interrupted" | "divergent"
  activeMs: number                 // time counted against timeout_ms; parked time excluded
  attempts: number                 // 1 + replays (restarts and wakes)
  engine: string                   // engine fingerprint and code-mode version
  nestedCalls: {
    vmCallId: number
    tool: string
    outcome: "ok" | "error" | "denied" | "cancelled" | "interrupted"
    durationMs: number
    argsDigest: string             // hash of the arguments; the arguments are in the observability record
    approvalId?: string            // when the call was asked about
    untrusted?: boolean            // its result carried untrusted provenance
    usage?: Usage                  // when the tool reported model or metered usage
  }[]                              // in issue order, capped (~200)
  omittedNestedCalls?: number      // calls past the cap
  storeWrites?: string[]           // keys committed to the key-value store
  spilledTo?: string               // when the output spilled to a file
}
```

Arguments and results stay out of the receipt. They can be large, and they can hold data that shouldn't sit in every copy of the transcript. The full records, arguments included under the usual redaction, go to [observability](../../cross-cutting/observability/README.md) with the outer call id, and `argsDigest` ties each receipt line to its record. A hook that redacts the outer result redacts its receipt too.

**Untrusted content keeps its provenance.** A program that reads a web page and returns a summary of it is still returning attacker-influenced text, written by a model that read attacker-influenced text. Carry provenance through the bridge: if any nested call returned network or third-party content, the outer result carries the same untrusted marking and wrapping as that content would have on a direct call ([input-provenance](../../surfaces/triggers/input-provenance.md)). Values a program stores (below) carry their provenance into later programs that load them.

### State between executions

Give each execution a **fresh VM**. Variables, functions and imports never carry over between `code` calls. For values a later program needs, offer an explicit **key-value store**: `store(key, value)` and `load(key)`, async like the discovery functions, JSON only, with per-value (~256 KiB) and total (~1 MiB) caps. Buffer a program's writes and **commit them only when it completes successfully**, as one transcript entry on the conversation's branch. The entry stays out of model context, survives compaction, and follows branching (a fork sees the store as it was at the fork point). Loads return copies. Failed, timed-out and cancelled programs commit nothing.

### `callers` and recursion

The [`callers`](./schema-and-registration.md#callers-who-may-invoke-a-tool) defaults that code mode depends on:

- **`code`: `["model"]`.** Programs cannot start programs; nested code is just more code in the same program.
- **The search tool: `["model"]`.** Programs have their own discovery functions; a program that loads tools into the model's list is changing the model's surface from inside a tool call.
- **Tools behind code mode (typically MCP tools): `["tools"]`** when an operator wants them reachable only programmatically, which keeps hundreds of schemas out of the offered list entirely.
- **Control-plane tools (schedules, webhooks, standing configuration), interactive tools and delegation tools: `["model"]` by default.** A program that processes fetched content is the most likely place for injected instructions to turn into actions, and these are the actions that outlive the turn or spawn more agents. Opt in deliberately where fan-out from programs is the point, and then the [Sub-Agent Pool](../sub-agent-pool/README.md)'s depth and concurrency caps apply to each delegation as usual.

### Activation

Code mode is a **per-model** decision. Some models write short, correct programs reliably and gain a lot; others lose more to broken programs than they save in round trips. Record suitability as a capability on the model's registry entry in the [Model Pool](../model-pool/README.md) (evaluated, not assumed), let configuration force it on or off per agent and per model, and default to on only for models marked as evaluated. Mode slices ([modes](../conversation-manager/modes.md)) apply before code mode: a tool the mode removes is neither offered nor callable.

Turn it off for small catalogs with short tasks, where the declarations and the program round trip cost more than they save. When a catalog is large but the model is not a reliable program writer, use [deferred tools](./deferred-tools.md) alone.

### Provider-native programmatic calling

At least one major provider runs model-written code in its own container and lets that code call client tools marked with an allowed-callers field; each call still comes back to the harness as a tool call carrying a caller field. The harness dispatches and gates it as a nested call. Treat this as a **provider binding** of the same design: the normalization seam ([schema-and-registration](./schema-and-registration.md#json-schema-is-canonical-normalization-is-centralized)) maps `callers` onto the provider's field, and nested-call records are built from the caller field. Prefer the harness's own executor as the primary path: it is provider-neutral, its programs are journaled and replayable, and it works with MCP and plugin tools the provider can't see. Use the native mode where its server-side execution saves enough latency to matter.

---

## Alternatives

### An ambient interpreter with RPC tool access

A child Python process whose generated stub module turns tool calls into RPC over a local socket. The strength is the whole language and its libraries (`json`, `re`, data frames) with no VM limits. The cost is that the script is itself side-effectful: it can read files and spawn processes without any tool call. The studied implementation compensates with environment scrubbing, a fixed whitelist of callable tools (no recursion, no delegation, no MCP), a timeout, stdout and tool-call caps, and approvals that differ by surface: on gateway sessions the whole script is approved before it runs. Viable when it lives inside an execution-environment sandbox and is classified as `exec`. It is not a substitute for a capability-only VM when the goal is "programs can only do what tools allow."

### A persistent REPL

Keep the VM (or a Python kernel) alive across calls, so a dataset loaded once can be queried over several turns. Pleasant for data exploration. The costs: hidden state the model must remember, state lost on timeout or restart (and silently stale after the files it imported change), and no replay. If you offer it, bound it (idle timeout, a cap on live kernels per host), make `reset` explicit, report lost state in the result, and rebind authority on every cell.

### VM snapshots and a model-visible `wait` tool

Instead of replay, serialize the suspended VM and return `status: "waiting"` with a run id; the model calls a `wait` tool to resume. This lets the model do other work while a slow program waits, and it needs no determinism. But snapshots are bounded by size, tied to the exact engine build, usually process-local (a restart loses them), and the model has to manage run ids. Prefer journal-and-replay with a parked outer call, and reserve snapshots for hosts that can't make the VM deterministic.

### Structured search/describe/call instead of code

A catalog behind three structured tools (search, describe, call) gives most of the prompt-size benefit without asking the model to write code, but none of the round-trip savings. It is the right choice for models that don't write reliable programs; see [deferred-tools](./deferred-tools.md).

---

## Anti-patterns

- **A second authorization path.** Approving or allow-listing the *program* and then letting its calls skip the gate. Every nested call goes through validation, policy, the gate and hooks, with the outer call's sender.
- **An in-process language sandbox as the security boundary.** A `vm` context in the host runtime is a convenience, not an isolation layer. Use a capability-only WebAssembly VM, or accept the executor as trusted and say so.
- **Silent truncation of the tool section.** A list that ends without "+N more" reads as complete. Models give up on tools they believe don't exist.
- **Synthesizing `tool_use` blocks for nested calls.** The provider rejects calls the model never emitted, compaction treats them as real pairs, and replay diverges. Nested calls are records under the outer call.
- **Non-deterministic programs with replay.** A real clock or unseeded randomness in a replayed program makes the second run diverge from the journal, and divergence must end the call. Determinism first, then replay.
- **Recursion by default.** A `code` tool callable from programs, or a search tool that programs can use to change the model's tool list.
- **Losing provenance through the program.** Wrapping web content as untrusted on direct calls but returning a program's summary of the same content as trusted output.
- **Running the VM on the host's event loop.** One `while (true) {}` stalls every conversation on that process until the interrupt budget runs out.
- **Enabling code mode for every model.** A model that writes broken programs spends more round trips repairing them than it saved. Activate per model, on evidence.

---

## Cross-references

- [schema-and-registration](./schema-and-registration.md) — the `callers`, `loading`, `outputSchema` and `replay` fields this page relies on.
- [deferred-tools](./deferred-tools.md) — deferred tools, the search tool, and how deferral interacts with the code-mode section.
- [permissions](./permissions.md) — the gate every nested call passes through; asks as parks; sender identity.
- [parallel-execution](./parallel-execution.md) — the partition rule applied to issue order; steering checkpoints; lanes.
- [result-formatting](./result-formatting.md) — the three result channels and the size discipline the program's output goes through.
- [runs](../conversation-manager/runs.md#parked-runs-durable-waits) — parked calls, wake, replay safety and restart recovery.
- [execution-environments](../../backends/execution-environments/README.md) — where an ambient interpreter has to run.
- [input-provenance](../../surfaces/triggers/input-provenance.md) — untrusted-content marking that must survive the program.
- [cache-aware-operations](../context-engine/cache-aware-operations.md) — why the declaration section must be byte-stable.
