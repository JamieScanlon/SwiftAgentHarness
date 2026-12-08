# Code mode: spec notes

This covers `harness-template/core/tool-system/code-mode.md`. It lists what landed, where the Swift implementation
knowingly departs from the spec, what isn't implemented yet, and questions about the spec itself. The plan the work
followed is `CODE_MODE_PLAN.md`; the Tool System pages updated alongside it are covered in
`TOOL_SYSTEM_SPEC_NOTES.md`.

## What landed

| Area | Where |
|---|---|
| VM: QuickJS-ng v0.18.0 compiled to `wasm32-wasip1`, run in-process by WasmKit with fuel metering; virtual clock, seeded `Math.random`, UTC | `Engines/CodeModeQuickJS`, `QuickJSWasmProgramEngine` |
| Limits enforced by the host: memory, stack, deadline, instruction budget, output characters and items, in-flight, queued and total nested calls; `// @options` can only tighten | `ProgramLimits`, `QuickJSHostState` |
| Issue-order scheduling under the parallelism rule; every result journaled before delivery; replay by `<outer>.c<id>`; divergence refused | `CodeModeExecutor`, `CodeModeJournal` |
| TypeScript declarations section with named "+N more" cuts; `listTools` / `searchTools` / `describeTool` return signatures | `CodeModeCatalog`, `TypeScriptRenderer` |
| `store` / `load`, committed only on success as a branch-inherited raw event; provenance tracked per value | `CodeModeHostServices`, `code_store_committed` |
| Per-model activation; offered list of `code`, direct-only tools and `tool_search`; everything else `behindCodeMode` | `CodeModeActivation`, `CodeModeConfiguration`, `ModelRegistryEntry.codeMode` |
| The `code` tool: result assembly, untrusted marking, parking through a nested park, no silent fallback | `CodeToolProvider`, `CodeModeNestedCalls` |
| Nested approvals wait like model-call approvals and park the run under the outer call | `awaitToolApproval`, `nestedToolApproval` |
| Nested calls emit `tool.*` lifecycle and audit events with `parentToolCallID` | `nestedToolCallObserver` |
| Output past `max_output_tokens` spills to a file with a head-and-tail preview | `ToolResultSpillEnvelope.requestKey` |

## Departures and gaps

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

## Questions for the spec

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
