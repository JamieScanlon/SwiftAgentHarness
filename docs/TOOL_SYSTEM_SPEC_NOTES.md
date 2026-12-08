# Tool System update (callers, deferred tools, result channels): spec notes

This covers the Tool System pages updated alongside code mode: `schema-and-registration.md § Callers`,
`deferred-tools.md`, and the three-channel rule in `result-formatting.md`. It lists where the Swift implementation
knowingly departs from the spec, what isn't implemented yet, and questions about the spec itself. Code mode has its
own plan in `CODE_MODE_PLAN.md` and notes in `CODE_MODE_SPEC_NOTES.md`.

## What landed

| Area | Where |
|---|---|
| `callers` with defaults by tool class; offered vs callable lists; both directions enforced at dispatch | `ToolCallers`, `ToolOfferResolution`, `OrchestratorRuntimeService.callerRefusal` |
| Nested calls carry their parent to the gate and hooks | `NestedToolDispatcher`, `ToolCallParent.policyContext` |
| `loading: eager / deferred`, source defaults, pins within a shared fair byte budget | `DeferredToolLoading`, `DeferredToolPlacement` |
| Loaded set in metadata, journaled per load, rebuilt at a fork point, empty for sub-agents | `deferred_tools_loaded` event, `inheritedDeferredToolNamesForSplitAnchor` |
| `tool_search`: multi-query, BM25F over parameters too, sources on a miss, every match loaded at once | `ToolSearchToolProvider` |
| Direct calls to unloaded tools admitted and loaded | `RuntimeToolTurnPolicySnapshot.admittingDeferredTools`, `AgentLoopToolDispatch` |
| Tiered, sorted, byte-stable directory in the cached Capabilities section | `DeferredToolDirectory`, `SystemPrompt.renderAssemblyProduct` |
| Loads recorded as cache-break events | `CacheBreakEventReason.deferredToolLoad` |
| `outputSchema`, validated `structuredOutput`, hooks can't split the channels | `ToolResultChannels`, `JSONSchemaValidator` |

## Departures and gaps

1. **No native provider deferral.** The spec maps `loading: deferred` onto a provider's own deferred-loading field
   where one exists. SwiftAgentKit's request models have no such field, so Swift always uses the harness path: the
   tool stays out of the offered list until loaded. This needs a SwiftAgentKit change first.
2. **No plugin source.** The default "MCP and non-core plugin tools are deferred" has nothing to apply to on the
   plugin side: Swift has no plugin tool source. Only MCP tools default to deferred.
3. **Operator selectors and tool families aren't implemented.** Operators can pin a tool with
   `loading:eager`, but there are no include/exclude selectors and no family grouping.
4. **Validation errors don't carry the schema.** The spec has argument-validation failures echo the expected
   signature. Swift returns SwiftAgentKit's validation text unchanged.
5. **Fixed directory budget.** The directory budget is 8,000 characters and doesn't scale with the context window.
   The spec gives the tiers but no sizing rule.
6. **No-match replies list connected sources only.** The spec also lists configured-but-disconnected servers and
   their descriptions. The harness doesn't keep MCP server descriptions, and disconnected servers have no
   registered tools to count.
7. **A fork's loaded set comes from the journal.** The spec says the loaded set follows branching. Swift rebuilds
   it at the fork point from `deferred_tools_loaded` events instead of copying the parent's current set. A
   conversation whose loads predate those events falls back to the copied set.
8. **MCP structured output isn't read.** MCP tools can declare `outputSchema` and return `structuredContent`, but
   SwiftAgentKit doesn't surface either. So MCP tools always hand programs their text.
9. **`details` is not a separate channel.** Display data stays in `ToolResult.metadata` beside `structuredOutput`.
   Surfaces already read metadata; programs read only `structuredOutput`.
10. **Pin budget.** The spec names a shared byte budget for pinned deferred-source tools but no number. Swift uses
    8 KB of definition JSON, allocated max-min fair across sources. Pins that don't fit stay deferred and are logged
    once.

## Questions for the spec

- `deferred-tools.md` says a load takes effect on the next step. It doesn't say whether a direct call to an unloaded
  tool should count as a load for cache-break accounting. Swift counts it, because the next request's tool list
  changes the same way.
- The spec's no-match reply lists sources "with counts", but doesn't say whether pinned tools from a source count.
  Swift counts only tools still loadable.
