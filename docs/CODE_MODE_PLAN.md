# Code mode: implementation plan

This plan scopes the code-mode work, phase 4 of the tool-system update. The spec is
`harness-template/core/tool-system/code-mode.md`. It relies on three earlier phases, which have all landed:
`callers` (`ToolCallers`, `NestedToolDispatcher`), deferred tools (`DeferredToolLoading`, `DeferredToolDirectory`)
and result channels (`ToolResultChannels`).

**Status:** every work item below has landed. The engine is WasmKit running QuickJS-ng. Departures, gaps and spec
questions are in `CODE_MODE_SPEC_NOTES.md`. The protocol sketch under "Shape" predates the implementation; the
shipped seam is `ProgramEngine.open(_:services:)`, which returns a `ProgramSession` the executor steps.

## Shape

The `code` tool is an ordinary tool provider. Its executor runs a program in a VM, and every `tools.<name>(args)`
the program makes goes back out through `NestedToolDispatcher.current`. That dispatcher already resolves against
the callable list, runs `preflightOutcome`, and invokes the orchestrator with the parent in `policyContext`, so the
gate, hooks and sender identity apply per nested call. Nothing in code mode authorizes a call itself.

The JavaScript engine sits behind one protocol, so everything except the engine adapter can be built and tested
against a scripted fake engine:

```swift
protocol ProgramEngine: Sendable {
    var fingerprint: String { get }          // engine build + code-mode version; replay refuses a mismatch
    func run(_ program: ProgramStart, host: any ProgramHost) async throws -> ProgramCompletion
}

protocol ProgramHost: Sendable {             // the only way out of the VM
    func call(_ id: Int, tool: String, arguments: JSON) async -> ProgramCallDelivery  // sequence, clock, value
    func discover(_ request: DiscoveryRequest) async -> JSON                          // listTools / searchTools / describeTool
    func store(_ key: String, _ value: JSON) async throws
    func load(_ key: String) async -> JSON?
}
```

## Work items

### 4a. Engine-independent core (tested with a fake engine)

1. **Activation and the offered list.**
   - Add a code-mode suitability to `ModelRegistryEntry`: `evaluated`, `unsuitable`, or unset meaning not evaluated.
   - Add configuration overrides per agent and per model.
   - When code mode is active, `ToolOfferResolution.offered` returns `code`, the direct-only tools (callers without
     `.tools`) and `tool_search` when anything is deferred. Mode slices apply first.
   - If the engine can't start, the run fails. There is no silent fallback to the full catalog.
2. **Declarations section.**
   - Render one TypeScript line per callable, non-deferred tool: parameters from the normalized schema, the result
     type from `outputSchema` (or `string`), and a summary comment. Large result shapes are hoisted to `type` lines.
   - Group into namespaces, one per MCP server or source. A namespace's `primary` tools are listed first.
   - Keep it byte-stable and sorted. Under a budget it ends `+N more: a, b, c (listTools("ns"))`, falling back to
     `+N more`.
   - It goes in the `code` tool's description, so it is part of the cached prefix.
3. **Discovery functions.**
   - `listTools(namespace?)`.
   - `searchTools(query | queries, {namespace?, limit?})`, which reuses the BM25F ranking.
   - `describeTool(name | names)`, which returns full declarations.
   - Unknown-tool and argument errors return the closest signatures.
4. **Scheduler.**
   - Run nested calls in issue order under the order-preserving partition. `ToolCallCapabilityClassifier`
     supplies `isConcurrencySafe`.
   - Up to 16 calls in flight, a queued-call cap, and 50 nested calls per execution.
   - Nested calls run in the outer call's lane slot.
5. **Nested-call records.**
   - A `nested_tool_call` raw journal event for each call: `parentCallId`, VM call id, arguments, outcome,
     duration.
   - Surfaces show them under the outer call. Provider replay sees only the outer pair.
6. **Result assembly.**
   - The result is built from, in order: `text()` and `console.*` output, `image()` items (data URLs only), the
     return value as JSON, then, on failure, the error with program line numbers and the nested calls already made.
   - It passes through the ordinary formatting stack, so oversized output spills.
7. **Provenance.**
   - If any nested call's result would have been wrapped as external content (`ToolExternalContentPolicy`), the
     outer result is wrapped too.
   - Stored values keep a provenance flag, and loading one into a later program taints that program's result.
8. **Key-value store.**
   - `store` and `load` take JSON only, with caps of 256 KiB per value and 1 MiB total.
   - Writes are buffered and committed only when the program succeeds, as one `code_store_committed` raw journal
     event (`rawPrefixScoped`).
   - The current state is rebuilt from those events, so it survives compaction and a branch sees the store as it was
     at the fork point, the same way the deferred loaded set works.
9. **Journal, replay and parking.**
   - Before the VM starts, journal the start data: source, seed, `startedAt`, engine fingerprint, declarations
     hash.
   - Journal each delivery (VM call id, clock, issued-count) before the VM sees the result.
   - When a nested call parks or needs approval, the outer call returns a `ToolPark` whose checkpoint references the
     journal.
   - On wake (`ToolParkWake.current`) or after a restart, the program runs again. Each call reattaches by key `c<id>`
     and gets its stored result instead of running again.
   - A divergent call, a changed fingerprint or a passed deadline ends the outer call with an error.
   - The `code` tool is `replay: safe`.
10. **Steering.** A program is one call. `interruptBehavior: cancel` is not modeled in the Swift registry yet, so
    the `code` tool behaves as `block`, bounded by its deadline (recorded as a gap).

### 4b. Engine adapter (blocked on the engine decision)

- Provide a fresh VM per execution, with no timers, modules, network, filesystem or `WebAssembly`.
- Make the clock virtual (`startedAt`, then each delivery's timestamp), seed `Math.random`, fix the timezone to UTC,
  and remove `WeakRef` and `FinalizationRegistry`.
- Enforce a memory cap, a wall-clock deadline plus an interrupt budget, and output caps. Hitting a limit is a typed
  error.
- Run off the cooperative pool, on a dedicated thread.
- Support the `// @options:` first line, which may only tighten limits.

### 4c. End-to-end

- Tests against the real engine:
  - determinism and replay
  - `while (true) {}`
  - the memory cap
  - `Promise.all` fan-out ordering
  - approval park and wake
  - store commit and rollback
  - provenance taint
- Run a full suite.

## Engine options

| | WasmKit + QuickJS (wasm) | Native QuickJS (vendored C target) | JavaScriptCore |
|---|---|---|---|
| Spec fit | Exact: a capability-only WebAssembly VM | In-process native interpreter; not a wasm boundary | In-process system engine; not a wasm boundary |
| Isolation | An engine bug stays inside wasm linear memory | An engine memory-safety bug is a host bug | Same as native, though Apple-maintained and hardened |
| Limits | Memory via store limits; interrupt via host poll | `JS_SetMemoryLimit`, `JS_SetInterruptHandler` | No public memory cap; time limit only through a private C API |
| Determinism | Full control of the WASI clock and random | Full control | Override `Date` and `Math.random` by script; harder to make airtight |
| Speed | Slowest (interpreted wasm), fine for glue code | Fast | Fastest |
| Cost | New dependency (WasmKit) plus a reproducible `quickjs.wasm` build; needs `lld` and a WASI sysroot, which this machine lacks | Vendor about 60k lines of C | None: a system framework on every platform this package targets |

Any choice other than WasmKit + QuickJS is a documented departure from the spec's "capability-only VM" rule. The
`ProgramEngine` protocol keeps the choice swappable.
