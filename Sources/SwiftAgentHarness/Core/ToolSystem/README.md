# Tool System

**Date Created:** 2026-06-20
**Date Updated:** 2026-12-19
**Classification:** Permanent

This folder implements the harness **Tool System** spec. Model-driven tool visibility, policy, and dispatch shaping route through canonical `RegisteredToolDescriptor` → `ToolRegistryEntry` projection seams, while execution remains in **SwiftAgentKit** (`ToolManager`). The harness consumes canonical registered descriptors (`allRegisteredTools`) and supplies policy + result shaping overlays. In-process tool providers live in this folder (`ConversationsToolProvider`, `AgentPlanToolProvider`, `TerminationToolProvider`, and others).

## Gateway contracts

- **`DefaultToolSystemGateway`** is the Tool System boundary for:
  - merged tool discovery (`allRegisteredToolsForTurn`)
  - model-facing tool filtering (`effectiveToolsForConversation`)
  - API-facing listing (`availableToolsForAPI`) — conversation-scoped calls use the same per-turn `evaluateAvailability` / `isAdvertisedToModel` semantics as model-facing lists; session-global listing uses conservative default turn configuration (tools/agents enabled, no pre-approvals) and is not authoritative for per-turn UI
  - dispatch contract derivation (`dispatchContract`)
- **`ToolRegistryEntry`** is the typed registry row used by the gateway (tool definition + source + effect/parallel/policy metadata + explicit execution-environment descriptor + normalized schema summary/fingerprint/version fields for API/WS contracts).
- Execution environment contract: each entry resolves deterministic `executionEnvironment` (`kind`, `adapterID`, `isolationLevel`) from canonical descriptor projection, then runs through one adapter seam (`ToolExecutionEnvironmentAdapting`) before gateway/policy consumers read it.
- Canonicalization invariant: `ToolRegistryEntry(descriptor:)` is a pure projection; Tool System no longer applies name-based fallback metadata inference or app-layer descriptor reconstruction from raw `ToolDefinition`.
- Parallel dispatch matrix invariant: host parallel execution is enabled when `toolPolicy.parallelDispatchEnabled` is true and no effective entry has unknown static capability metadata; per-call `parallelSafety(for:)` predicates (via `ToolCallCapabilityClassifier` for polymorphic tools like `bash` and `process`) drive `mixedDeterministic` batch planning in SwiftAgentKit. Static registration metadata remains fail-closed for polymorphic tools; call-time classification determines read fan-out and call-level approval severity.

### Production gate (batch parallelism)

Batch-level parallelism is **opt-in**. Defaults remain conservative:

- `toolPolicy.dispatch.parallelEnabled` defaults to **`false`**
- `toolPolicy.dispatch.plannerMode` defaults to **unset** (`nil` → serial unless parallel is enabled, in which case the gateway defaults planner to `mixedDeterministic`)

When enabling in PromptConfig:

```json
"toolPolicy": {
  "dispatch": {
    "parallelEnabled": true,
    "plannerMode": "mixedDeterministic"
  }
}
```

`TurnLoop` routes multi-tool turns through Kit `invokeTools` with the per-turn `dispatchContract` (`parallelToolDispatchEnabled` + `plannerMode`). Approval-gated, deny-gated, or sub-agent delegate calls force **serial fallback** for that batch.

**Supported planner modes for hosts:** `serial` and `mixedDeterministic` (partition semantics — order-preserving groups of contiguous concurrency-safe calls). `allParallel` is **deprecated and ignored**: it still parses from PromptConfig for backward compatibility but is always remapped to `mixedDeterministic` at the harness dispatch boundary with a structured warning. No model-turn batch reaches Kit with `plannerMode: allParallel`. See [parallel-execution.md](../../../../harness-template/core/tool-system/parallel-execution.md) for floor vs partition semantics.

## Description change control

Tool `description` strings are **behavioral surface**, not documentation polish. They are sent to the model in the tool block and can change tool-selection behavior with no test failure. Treat edits like system-prompt changes: review for scope, safety, and confusion with sibling tools. MCP/A2A descriptions are third-party passthrough unless the harness explicitly overrides them.

Process: [docs/process/tool-description-change-control.md](../../../../docs/process/tool-description-change-control.md) (author/reviewer checklists, changelog rule, file inventory).

## Boundary: SwiftAgentKit vs harness

| Concern | SwiftAgentKit | Harness / host |
|--------|----------------|----------------|
| Tool dispatch / execution | `ToolManager` from `[ToolProvider]`, MCP included (`MCPHarnessToolProvider`); A2A inside `SwiftAgentKitOrchestrator` | [`OrchestratorRuntimeService.setupOrchestrator`](../ConversationManager/OrchestratorRuntimeService.swift) builds providers; MCP/A2A from [`ConversationStartupService`](../ConversationManager/ConversationStartupService.swift) |
| In-process tools | `ToolProvider` protocol | This folder: `ConversationsToolProvider`, `AgentPlanToolProvider`, `TerminationToolProvider` (`finish`, structured `ask_user`, non-halting `think(snapshot)`), `ModeTransitionToolProvider` (`enter_plan_mode`, `exit_plan_mode`), skills wrappers, optional `ContextCompactionToolProvider`, optional `SkillWorkshopToolProvider` ([`../SkillWorkshop/README.md`](../SkillWorkshop/README.md)) |
| Host-supplied tools | `ToolProvider` protocol | Non-harness providers are injected by the host via `OrchestratorRuntimeService.installAdditionalToolProviders(_:visibilityGrant:)` ([`HarnessToolProviderSeam`](HarnessToolProviderSeam.swift)); default grant is `.inheritModeLists`. MCP registration via `setMCPServerConnections(_:visibilityGrant:)` or `setMCPManager(_:visibilityGrant:)` also defaults to `.inheritModeLists`. Dual opt-in (`.grant(modes: .allOptedIn)` or `.explicit([...])` **plus** profile `allowsHostGrants: true`) means the host may **co-author that mode's allow list** — not that grants are another intersecting scope. Deny/routing still intersect afterward. `.allOptedIn` = profiles that opted into host grants, not every user-facing profile. Example: `PersonalMessagingToolProvider` is registered by the app, not the harness |
| Gateway allow / deny (hard enforcement) | N/A | `ToolPolicyConfiguration` (host `PromptConfig.json`) + per-conversation `ModelConversation.disabledToolNames` + send flags via [`DefaultToolSystemGateway`](ToolSystemGateway.swift) |
| Skill gates | N/A | [`ModeProfileSkillsSlice`](../ConversationManager/InteractionModes/ResolvedModeProfile.swift) + `SkillPolicySkillsToolProvider` |
| Runtime result shaping (middleware seam) | Raw `ToolResult` from provider | [`TransformingToolProvider`](TransformingToolProvider.swift) wrapping each provider; host-supplied deterministic middleware mounted via `OrchestratorRuntimeService.registerAgentToolResultMiddleware(_:)` (no LLM call on this seam) |
| Parallelism + pre-dispatch policy | Orchestrator planner/policy seams (`dispatchPlannerMode`, `preDispatchPolicyEvaluator`) | Host maps `toolPolicy.dispatch` into orchestrator config/invocation options, enforces pure-only parallel eligibility from effective entry metadata, and derives per-turn pre-dispatch decisions from gateway availability snapshots |
| Argument validation | None | [`ToolArgumentValidation`](ToolArgumentValidation.swift) checks every model and nested call against the provider's own schema before the permission gate. A failure names the field and carries the schema (or a program's signature). Faults in a third-party schema never fail a call. Vendor computer-use toolsets check their own actions, and user-typed slash commands pass their own argument shape |
| Descriptor validation | `ToolManager(descriptorValidationMode:)` | Validation mode is configured from `toolPolicy.descriptorValidationMode` (`warning` default, `strict` opt-in) |
| Approval contract parity | `ToolPreDispatchPolicyDecision.requireApproval` + `ToolApprovalSpec` | Tool System emits structured approval metadata (`title`, `description`, `severity`, `timeoutMs`, `timeoutBehavior`) and runtime resolves timeout defaults deterministically through `ToolApprovalStateStore` |
| Elevated execution semantics | pre-dispatch decision `.elevated` | Elevated path carries explicit execution-policy provenance (`toolPolicy.elevatedExecutionPolicy`) through pre-dispatch reason codes, policy context, and `tool.elevatedExecuted` lifecycle emission |
| Execution-environment policy ownership | provider/transport-specific behavior | Tool System gateway composes environment-level policy (`toolPolicy.executionEnvironment`) with allow/deny/approval/escalation decisions from one normalized descriptor contract (`kind` + `adapterID` + `isolationLevel`), including adapter-level selectors where needed |
| Runtime lifecycle audit parity | lifecycle hooks vary by invocation surface | Model, slash, and async-completion lifecycle payloads flow through one fanout seam (topic + trace + derived audit), with shared payload shape and validation |
| Call-level traceability + provenance | transport-specific call ids | Lifecycle/trace/audit contracts include per-call IDs (`toolCallID`, completion/delegate IDs) and redaction-safe argument/result provenance fields (digest/byte-count/redaction/truncation) |

**Statement:** SwiftAgentKit owns tool **execution**; the harness owns discovery, policy, dispatch contracts, result shaping, and lifecycle audit surfaces.

## Host integration

At boot, the host app typically:

1. Loads **`ToolPolicyConfiguration`** from `PromptConfig.json` (allowlists, dispatch mode, descriptor validation, elevated execution policy).
2. Registers in-process **`ToolProvider`** implementations and wraps them with **`TransformingToolProvider`** middleware.
3. Wires **`DefaultToolSystemGateway`** with orchestrator registry access, mode/skill policy, and per-conversation disabled-tool state.
4. Connects approval resolution (`ToolApprovalRuntimeService`, `ConversationToolModePolicyRuntimeService`) to REST and timeout paths.

## Gateway vs prompt-only guidance

- **Gateway (enforced):** `ToolPolicyConfiguration` allowlists in **PromptConfig.json**; per-conversation **disabled** tool names; **send** options (`enableTools`, `enableAgents` for A2A tool names); registration-time **`ToolVisibilityGrant`** (defaults `.inheritModeLists`; dual opt-in `.grant` + `allowsHostGrants: true` = host co-authors that mode's allow list — **not** a separate intersecting scope; deny/routing still intersect afterward; machine profiles never opt in). Mode allow lists may also use MCP name globs / group aliases such as `"mcp__<server>__*"` or `group:mcp`. The model cannot “talk its way” into a blocked tool if it is not in the filtered set passed to the orchestrator.
- **Prompt-only:** system prompt / skills text that *discourages* tool use is **not** a substitute for the allowlist; both layers are recommended (harness: prompt injection does not defeat Gateway policy).

## Deferred tool loading

A tool tagged `bounds-own-run-time` enforces its own wall-clock budget, so the per-call `toolCallTimeoutSeconds` doesn't apply to it; the watchdog still logs heartbeats. In-process local-agent delegates carry it, because each child run is bounded by its agent's `runTimeoutSeconds`. So does the computer-use family, because any of its calls can wait on the user and each is bounded by the session's end time and the specialist's idle timeout.

A tool whose descriptor carries the `loading:deferred` policy tag, and every MCP or device tool without `loading:eager`, stays out of the model's tool list until the model loads it with `tool_search`. This keeps a large schema out of the prompt, and lets a cheaper tool for the job be seen first. Add `search-hint:<keywords>` to give the search words that aren't in the name or description.

- **Policy decides first.** Deferral applies to a tool the conversation would otherwise be offered. Its decision becomes `deferredUntilLoaded`, a hold rather than a policy block. A tool the mode or allow-list blocks is no candidate, so a search can't reveal it.
- **`tool_search` is offered only while something is deferred.** It ranks candidates by query words: name 3, search hint 2, description 1, with an exact name loading just that tool. Matches are recorded in conversation metadata (`loadedDeferredToolNames`, which clients can't write). The snapshot is rebuilt before every model call, so loaded tools are callable on the next step and stay loaded for the conversation.
- **The directory.** The system prompt lists what can be loaded (`DeferredToolDirectory`), by source. It takes 2% of the model's context window, between 1,000 and 4,000 tokens, or `agentHarness.deferredToolDirectoryTokens`. Sources that don't fit fall back to names, then the whole listing to one line per source. `MCPServerOptions.summary` adds what a server is for to its line and to no-match replies.
- **Counts are of what is left.** Every count the model sees leaves out tools that are already loaded or always offered.
- **A direct call loads too.** Calling a tool from the directory without searching runs it and loads it. Load events say which way it went: `via: "search"` or `"direct-call"`.
- **Never stranded.** If policy blocks `tool_search` itself, nothing is deferred.
- **Cache cost.** Loading a tool changes the tool list once, which re-writes the prompt cache from the tools onward.

`DeferredToolLoading.resolve` applies these rules for both the model-facing snapshot (`buildToolTurnPolicySnapshot`) and the gateway's `effectiveEntriesForConversation`. `delegate_computer_use` is the first deferred tool.

## Code mode

With code mode on (`AgentHarnessConfiguration.codeMode`), the model gets one `code` tool and calls the others from a JavaScript program.

- **Waiting.** When nested calls wait for an approval, a signal or a time, the program runs on until only those are left, then the `code` call parks once for all of them. The first to wake wakes the program, which replays its journal and goes on. A nested approval's key is `approval:<code call id>:c<n>`. Time spent waiting doesn't count against the program's deadline.
- **After a crash.** The journal is kept in the catalog until the program settles. A nested call that was running when the process died reads as `interrupted` and isn't run again.
- **The receipt.** `details.codeReceipt` on the result says how the program ended and lists its nested calls, with a digest of their arguments. Models and programs never see it.
- **When the executor can't start.** `onExecutorFailure` decides at the start of a run: `.fail` (the default) ends the run with `code_executor_unavailable`; `.direct` offers the ordinary tools for that run and tells the model so. Later, one failed start is that call's error, and two in a row end the run.

## Halting-tool contract

- Loop-halting tool semantics are defined on `ToolRegistryEntry.haltsLoop`, not mode-name branches in runtime code.
- Canonical halting tools are `finish`, `ask_user`, `exit_plan_mode`, and `declare_agent_build_complete`.
- `think` is intentionally non-halting (`haltsLoop == false`) and is used as a continuation/no-op tool for required-tool-choice rounds.
- `ask_user` returns a structured prompt payload (`question`, `options`, `allowMultiple`, optional `defaultOptionID`) in `ToolResult.metadata.askUser` for UI/API consumers.

## Sensitive write scanning

[`WorkspaceFilesystemToolProvider`](WorkspaceFilesystemToolProvider.swift) and sub-agent ACP `writeTextFile` scan **post-edit content** before persisting when the resolved path is inside either:

- the session **memory directory** (agent-written memory), or
- the configured **skills directory** (`settings.skillsFolderPath`, resolved via [`SkillsDirectoryResolver`](../Common/SkillsDirectoryResolver.swift) against the workspace root).

Rules come from [`ProjectInstructionContentScanner`](../Memory/ProjectInstructionContentScanner.swift) (instruction injection, exfiltration shapes, invisible unicode) — the same trust profile for both surfaces. Writes elsewhere in the workspace are not scanned. The skill workshop apply path uses a broader scanner on proposals ([`../SkillWorkshop/README.md`](../SkillWorkshop/README.md)).

## Approval and elevated lifecycle

- Approval-gated tools are **advertised** to the model (`isAdvertisedToModel`); dispatch enforces approval when the model calls them (harness snapshot gate + live pre-dispatch evaluator backed by `ToolSystemGateway` and `ToolApprovalStateStore`).
- `tool.approvalRequired` always includes structured approval contract metadata and timeout/default-action semantics.
- A command rule such as `bash(npm run *)` reads the command the way the shell splits it (`ShellCommandChain`). An allow rule has to cover every command in a chain, and never covers one that may hide another: a substitution, a background job, a here-document, or quoting that can't be followed. Such a call asks. A deny rule needs only one match, also inside those and behind wrappers such as `sudo` and `bash -c`; its `*` reaches past slashes, where an allow rule's stops. *Allow always* on a chain saves that exact command. The durable exec approvals (`ExecApprovalStore`) read commands the same way.
- Every ask has a risk class, `read < write < execute < elevated`, worked out per call by `ToolRegistryEntry.riskClass(for:)` and `ToolCallPlacement.risk`: elevation first, then what the tool declares (a `risk:` policy tag), then `read` for a call that only reads, else `execute`. It doesn't decide whether to ask. It limits who may answer: a device up to its ceiling, a standing grant up to the class it was given for, and the reviewer up to `riskCeiling`.
- Pending approvals are recorded in `ToolApprovalStateStore` and auto-resolve by policy timeout (`autoDeny` / `autoApprove`) with canonical `tool.approvalResolved` emission.
- API-driven approval resolution (`POST /api/conversations/{id}/tool-approvals`) and timeout-driven resolution route through `ConversationToolModePolicyService` (`ConversationToolModePolicyServicing`) backed by **`ConversationToolModePolicyRuntimeService`**, with runtime approval state in `ToolApprovalRuntimeService`.
- Classifier-assisted gating (optional, `ToolApprovalClassifierGate` on the `gatekeeper` decide role): after the rules resolve a model call to *ask* (deny rules and the killswitch have already won), the agent loop asks the gate before waiting on or parking for the human. A calibrated `clear` answer inside the policy's act band becomes an `allow-once` resolution with kind/source `classifier` and a reason carrying the version, band, and route-receipt id; it never mints a durable grant. Anything else (caution, untuned version, uncalibrated, refusal, error, timeout, unbound role) leaves the call with the human; an answer from a version the policy has no bands for asks with reason `untuned-version`, not `not-in-act-band`. The gate checks once, on first use, that the policy's bands cover a version the bound deciders serve and logs an error when they cannot; `prepare()` runs that check at startup plus an alias-drift probe. Setup walkthrough: [docs/DECISION_MODELS.md](../../../../docs/DECISION_MODELS.md#tool-call-gatekeeper). The state holds only trusted user messages and the pending call, never tool outputs. Hosts enable it by passing a gate to `HarnessRuntimeSession` / `makeProduction`; `nil` keeps the layer off.
- Elevated executions use the configured execution policy seam (`toolPolicy.elevatedExecutionPolicy`) and emit provenance-aligned `tool.elevatedExecuted`.

## Audit and shaping parity

- Runtime lifecycle publish uses a single fanout seam that consistently performs conversation-topic publish, trace projection, and derived-audit persistence.
- `tool.callStarted` / `tool.callCompleted` / `tool.completionAnnounced` carry per-call correlation (`toolCallID`, delegate/completion ids) and redaction-safe provenance metadata (argument/result digest + byte count + redaction tier + truncation flag).
- Tool lifecycle/trace payloads include execution-environment provenance (`executionEnvironmentKind`, `executionEnvironmentAdapterID`, `executionIsolationLevel`) for diagnostics across model + slash paths.
- Correlation contract for tool lifecycle fanout is normalized across topic + trace + derived audit sinks (`runID`, `toolName`, `toolCallID`, optional `delegateHandleID` / `completionAnnounceID`) so operational joins are deterministic across model, slash, and pending-completion surfaces.
- Model turns build one authoritative per-turn Tool System snapshot (availability decisions + advertised tool set + dispatch contract from fully-allowed entries) and install a live pre-dispatch evaluator at orchestrator bootstrap.
- `ToolResultFormattingStack` applies stage-aware shaping with one canonical policy source: character + byte caps, metadata byte caps, deterministic metadata placeholders, and runtime/persistence/compaction-specific image/marker behavior.
- **Oversized tool results (R1):** when `toolResultFormatting.spillEnabled` and on-disk session store are present, runtime delivery **spills** full output to `agents/<agentId>/sessions/<conversationId>/tool-results/<toolCallId>.txt` and returns a bounded preview envelope (~2KB) plus recoverable path. `read_file` allowlists the conversation spill directory. Lossy `[tool result truncated]` markers are fallback only when spill is disabled or unavailable. `read_file` / `glob` / `grep` are **spill-exempt**.
- **Exact-content observations (R2):** registry entries tagged `exact-content-observation` bypass lossy line/char/byte and metadata trim at **runtime + persistence** only (`read_file`, `activate_skill`, `get_plan`, `ask_user`, sub-agent delegates). `read_file` self-bounds via optional `offset`/`limit` (256KB cap per call). **Compaction-protected** entries (sub-agent delegates) are never cleared by compaction hygiene; re-derivable reads stay compactable.
- Inline image payload handling is **vision-gated**: vision-capable conversations run canonicalize → magic-byte MIME inference → resize/recompress at **runtime + persistence**; text-only conversations strip inline `data:image/...;base64,...` payloads to placeholders. **Compaction** formatting always strips to compaction placeholders regardless of vision. Caps default to ~1200px / ~5MB (`maxInlineImagePixelDimension`, `maxInlineImageBytes`). Failures degrade to `[inline image payload omitted: <reason>]` without failing the tool call. The same policy applies to typed image parts (`ToolResult.parts`), which every middleware keeps when it rewrites a result's text; tools tagged `geometry-bound-images` (computer-use screenshots) are never resized, and over the caps become a marker instead.
- **Truncation markers (R4):** runtime/persistence line trim may include a dropped-line count (deterministic per input); compaction formatting uses **strictly constant** markers for line/char/byte/metadata trims (`compactionTruncationMarker`, `compactionMetadataPlaceholder`, etc.) to preserve prompt-cache prefix stability. History aging via `ContextCompactionToolResultPruning` uses a separate fixed `[Old tool result content cleared]` marker.
- **Tool-use summary floor:** after each loop iteration with completed tools, runtime publishes `tool.usageSummary` on the lifecycle stream with a deterministic template label (`Ran {tool} ×{count}, …`). Display/audit only — not transcript content, not model context, non-load-bearing. Cheap-model labeler deferred until a mobile/SDK surface needs intent-aware labels.
- Compaction path keeps deterministic recency behavior through existing pruning/hygiene policy while using explicit compaction-stage placeholders for older payload/image content, and cache-aware TTL pruning preserves assistant/tool rows to avoid breaking tool-pair integrity.

## Tool list ordering (discovery)

The LLM-facing list is **filtered** then **sorted by `ToolDefinition.name`** (Unicode scalar string order) in [`DefaultToolSystemGateway`](ToolSystemGateway.swift) so ordering is **deterministic** across runs (harness: stable prompt-cache / discovery prefixes).

Merged orchestrator descriptor lists (`allRegisteredToolDescriptorsForOrchestration`) are sorted by tool name after combining SwiftAgentKit’s `allRegisteredTools` with local baseline descriptors when needed.

API listing and runtime entry resolution both use the same descriptor-source policy seam (`OrchestrationToolCatalog.registryEntriesForListing` / `allRegisteredToolDescriptorsForOrchestration`) so fallback behavior is explicit and consistent when no orchestrator-backed registry is available yet.

Sub-agent transport ownership follows the same contract: transport resolution is adapter-first (from `executionEnvironment.adapterID`) with deterministic environment-kind fallback, and resolved transport metadata is carried into launch planning.

## Result pipeline (runtime middleware vs persistence middleware)

- **Runtime delivery stage:** `TransformingToolProvider` applies ordered middleware on results before they are returned to the orchestrator/model path.
  - Order 50: subdirectory hint tracking
  - Order 100: host-registerable deterministic middleware (`registerAgentToolResultMiddleware(_:)`) — the runtime-neutral interception point for reshaping tool output before the model sees it. No LLM call; the eager LLM tool-result summarizer that previously lived here was removed (spec divergence). A content-rewriting middleware mounted here feeds the otherwise-dormant `tool_result_trim` checkpoint.
  - Order 200: `external-content-envelope` — [`ToolResultExternalContentMiddleware`](../../cross-cutting/Provenance/ToolResultExternalContentMiddleware.swift) wraps non-exempt tool output via [`ExternalContentEnvelope`](../../cross-cutting/Provenance/ExternalContentEnvelope.swift) immediately before the model sees it.
- **Persistence stage:** the runtime session applies a separate ordered persistence-stage middleware pipeline before durable tool-result append/checkpoint writes.
- **Durable append:** conversation/transcript persistence owns message journal and projection writes after middleware stages complete.

## Slash-command consumer boundary

- Tool System scope is **narrow** for slash surfaces: only slash commands that resolve to **tool dispatch** should enter Tool System dispatch/evaluation.
- Non-tool slash kinds (`local`, `prompt`, `directive`, `skill`) are command-surface concerns and are not Tool System responsibilities.
- Implemented contract for tool-dispatch slash commands uses direct orchestrator invocation (`invokeTool`) with `source: .command` and raw envelope forwarding (`argMode: raw`) so Tool System policy/audit seams stay consistent with model-originated tool calls, including shared execution-environment context and policy evaluation.

## Compaction hygiene interaction

- Context compaction deterministic hygiene runs through a single staged policy surface before compaction summarizer calls.
- Tool-result content pruning remains one stage in that pipeline and is explicitly toggleable via `ContextCompactionConfiguration.deterministicToolResultPruningEnabled`.
- Attachment/document/image hygiene stages are additive and policy-gated, so tool dispatch semantics remain unchanged while compaction input shaping becomes explicit and testable.

## Related modules

- **Agent Runtime:** [`../AgentRuntime/README.md`](../AgentRuntime/README.md) — inner loop that **dispatches** tool calls after assistant completion.
- **Sub-Agent Pool:** [`../SubAgentPool/README.md`](../SubAgentPool/README.md) — remote **A2A** delegation vs harness pool (registry, transports, delegate tools).
- **Context Engine:** [`../ContextEngine/README.md`](../ContextEngine/README.md) — context assembly; **tool-pair** integrity with compaction checkpoints.
- **Model pool:** [`../ModelPool/ModelCallScheduler.swift`](../ModelPool/ModelCallScheduler.swift), [`../ModelPool/ModelInvocationCoordinator.swift`](../ModelPool/ModelInvocationCoordinator.swift).

## Diagnostics types

- [`ToolAvailabilityBlockReason`](ToolAvailabilityBlockReason.swift) — labels for **why** a tool might be excluded from the model-facing list (logging/tests); filtering logic stays in `DefaultToolSystemGateway`.
