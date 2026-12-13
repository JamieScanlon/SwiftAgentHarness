# December 2026 spec update: departures, gaps and spec questions

Notes from implementing the harness-template changes in commit `fb4ca74`. The plan is in
`SPEC_UPDATE_2026_12_PLAN.md`. Each entry says what the spec asks, what the harness does, and why.

## A. Automated approvals

### Departures

- **No `mode` provenance source.** The spec's provenance table has a *mode* row ("the conversation is in bypass
  mode"). The harness has no permissive bypass mode: `approvalPolicy .never` only stops adding approval
  requirements, it never lets a flagged call through. So there is nothing to cite, and `ToolPriorDecisionSource`
  has no `mode` case. If a bypass mode lands, add the case between `allow-always-rule` and `timeout-behavior`.
- **Nested calls carry provenance in events only.** A call made from inside a code-mode program emits
  `tool.dispatched` with its provenance source and note, but the note is not appended to the program's own result:
  the program's result is the program's output, and splicing harness sentences into it would change what the
  program returns. The outer call's activity line and the audit event carry it instead.
- **The reviewer's deny policy is a second band set.** One `DecisionPolicy` evaluates bands on the top-1
  probability, so one band set can't say both "act when `clear` is likely" and "refuse when a concern is likely".
  The reviewer takes `policy` (act on `clear`) and an optional `denyPolicy` (refuse on a concern). Only a band
  verdict denies; an uncalibrated, untuned or failed answer asks. Without a `denyPolicy` the reviewer is
  allow-only, which is the safe default for a deployment that hasn't tuned deny thresholds.
- **The deny contract is stated unconditionally.** The spec says to state the reviewer-denial contract once in the
  system prompt. The harness puts it in the fixed Approvals block of the constraints section, worded so it only
  applies when a denial actually happens ("When a tool result says a call was denied by the approval
  reviewer…"). Making it conditional on a reviewer being configured would need a deployment flag in prompt
  assembly and its replay; the sentence costs about fifty tokens and keeps the cached prefix identical across
  deployments.
- **"Nobody can be asked" is explicit.** The reviewer's hard stop and the "deny a retried operation with the same
  reason" path apply when no person can answer. The harness has no general notion of an unattended run on the
  model-call approval path (runs park and wait), so `ToolApprovalWaitRequest.canAskPerson` defaults to `true` and
  the reviewer exposes `review(_:canAskPerson:)`. It becomes `false` on an automation's run whose owner has no
  approval surface (see the routing seam below).
- **Strict inline-eval mode is a reviewer setting.** The spec makes inline interpreter evaluation human-only "when
  strict mode is on" but defines no strict mode. `ToolApprovalClassifierConfiguration.strictInlineEval` (default
  `true`) is that switch.
- **Elevated tools are human-only, with no opt-in.** The previous `allowElevatedTools` opt-in is gone: the spec
  lists sandbox escape and elevation among the human-only classes.
- **Reviewer state persistence is the host's choice of store.** The streak, recent denials and denied operations
  live behind `ApprovalReviewerStateStoring`. The gate defaults to `InMemoryApprovalReviewerStateStore` so tests
  and embedded hosts share no files; a host that wants the streak to survive a restart passes
  `FileApprovalReviewerStateStore()` (JSON per conversation under `~/.swiftAgentHarness/approvals/reviewer`).

- **Standing grants live in their own store, not in `PermissionRuleStore`.** The spec says a standing grant is a
  rule in scope `automation:<id>` and that the ledger is a view over that scope. The harness's durable rule store
  keys rules by owner account and holds tool-rule tokens, with no place for a generation, a minting record, terms
  or use counters. `StandingGrantLedger` over `StandingGrantStoring` (in memory by default,
  `FileStandingGrantStore` for `~/.swiftAgentHarness/approvals/standing-grants.json`) keeps the same behavior: the
  scope string is `automation:<id>`, grants are consulted only as prior decisions after base rules flag a call, and
  they never apply outside their automation.
- **The minting record is the automation's host conversation.** A grant dies with "the approval that minted it". The
  harness keeps approval resolutions in memory, so the durable record a grant points at is the trigger host
  conversation where the approval was raised (and the tool call id, for display). Deleting that conversation
  invalidates the grant.
- **An automation's run is recognized by its trigger host conversation.** A conversation (or the root of a
  sub-agent's lineage) counts as an automation's only when it is a harness-created trigger host: root lineage,
  system origin, a trigger fingerprint, and a `cron:<mode>:<id>` or `webhook:[delegated:]<route>` session key. Those
  metadata keys are now harness-owned (clients can't write them). Hosts turn the feature on by installing
  `TriggersRuntimeBundle.automationDefinitions` with `HarnessRuntimeSession.installAutomationDefinitionLookup`.
- **Owner approval surfaces are a host seam.** The harness has no registry of connected surfaces that declare an
  approvals capability. `AutomationApprovalRouting` answers whether an automation's owner can be reached; without
  a router the owner is assumed reachable (the card then waits for its timeout, whose default is deny). With a
  router that says no, the call is denied at once and the result names the fix. Keeping cards out of the announce
  channel is likewise the host's routing decision.
- **Expiry is a term of standing grants only.** `expiresAt` on an approval answer (`POST
  /conversations/{id}/tool-approvals`) is honored when the answer mints a standing grant. Allow-always answers
  outside automations still write ordinary rules, which carry no expiry.
- **Who decided, over REST.** The approval and overrule routes record an authenticated owner's account id as the
  decider, and otherwise the client-supplied `decidedBy` name.

### Gaps

- **Delegate tool calls skip the dispatch preflight.** Sub-agent spawn and delegate calls are routed to the
  sub-agent pool rather than through `AgentLoopPortAdapters.preflightOutcome`, so they get the pool's own approval
  handling but no provenance note. They are not reviewer-eligible today either way.
- **Human-only tool names for future tools.** `ApprovalHumanOnlyClasses.builtInToolNames` lists secret, card-fill
  and permission-settings tool names that don't exist yet (they arrive with area D or later). They're listed by the
  names the spec pages use so the class holds the moment the tools land; tools that use other names must carry the
  `human-only` registry tag.

- **Threaded schedules aren't recognized as automation runs.** A schedule in threaded routing mode runs in the
  user's own conversation, which is not a trigger host, so its approvals behave like interactive ones (allow
  always writes an ordinary rule) and get no standing grant.
- **No executable content hash.** The spec allows a mutable file operand in a grant when its content is hashed.
  The harness doesn't hash operands, so interpreters running files and executables outside the system bin
  directories are never grantable.
- **Approve from the grants ledger.** The no-surface denial names "approve the operation from the grants ledger" as
  a fix, as the spec does. The ledger lists, revokes and filters grants; minting one from a denied approval
  without a card isn't implemented yet.
- **Automation definitions carry no working directory or tool restrictions.** Scheduled tasks and webhook routes
  have no such fields today, so the generation doesn't cover them and the scope line has no "in `<dir>`" part.
- **Generated Python bindings weren't regenerated.** `openapi/openapi.yaml` documents the ledger and overrule
  routes and the new answer fields; `openapi/scripts/generate-python-bindings.sh` needs running in an environment
  with the generator installed.

### Spec questions

- **Retry of an already-denied operation and the streak.** The spec says a retry of a denied binding goes to a
  person (or is denied with the same reason). It doesn't say whether that second denial counts toward the
  breaker. The harness doesn't count it: the reviewer was not consulted, and counting it would let one operation
  trip the breaker on its own.
- **Concern category on an ask.** `approval.reviewed` for an *ask* carries the category the reviewer chose, when
  it chose one, so the "share of concerns overruled" rate can be computed. The spec lists category on the event
  without saying whether asks carry it.

## B. MCP client

The harness code is written against `MCPServerSession` and the other seam types in
`Sources/SwiftAgentHarness/Cross-Cutting/Extensibility/MCP/`. Nothing there talks to a server yet: it waits on the
SwiftAgentKit changes in `SWIFTAGENTKIT_MCP_CHANGE_REQUEST.md`. Until they ship, MCP tools still reach the model
through `MCPManager` and the orchestrator, as before.

### Departures

- **`MCPValue` instead of EasyJSON at the seam.** MCP schemas, arguments and `structuredContent` can hold `null`,
  which `JSON` can't represent (R10). The seam uses its own value type and converts at the Tool System boundary,
  where a null member is left out and a top-level `null` structured result isn't put on the program channel.
- **The era detector decides, the transport only answers.** `MCPEraDetector` holds the decision table over an
  `MCPEraProbe` that offers `server/discover`, `initialize` and a process restart. If SwiftAgentKit ships R2 as one
  `connect(rememberedEra:)` call, the adapter can report its trace directly and skip the detector.
- **Tool names stay as servers give them.** The provider doesn't prefix tool names with the server, as before. When
  two servers offer the same name, the first configured server keeps it.
- **Re-send covers one retry.** A tool declared safe to repeat is sent again once after a lost call. Further
  failures read as *outcome unknown*.
- **The adapter guard runs where every request is sanitized.** The spec puts the last-line guard in each provider
  adapter. The harness applies it once, in `RenderableMessageInvariant.sanitizeForDispatch`, which every provider
  request passes through. It handles empty tool results and images without valid bytes, the two shapes a
  SwiftAgentKit `Message` can hold.
- **Audio is marked by default.** Spilling audio to the results directory is an option (`spillAudio`), off by
  default. Binary resources always spill when a results directory is configured.

### Gaps

- **Not mounted yet.** `ConversationStartupService.setMCPManager` still registers tools through the manager.
  Switching it to mount `MCPHarnessToolProvider` waits on the `SwiftAgentKitMCPServerSession` adapter.
- **Elicitation surface.** The input loop takes an `MCPElicitationAnswering`. No approval-card implementation exists
  yet, so attended runs fail an elicitation the same way unattended runs do.
- **Subscription stream.** `MCPReconnectBackoff` and `MCPCatalogFreshness.markListChanged()` are ready.
  `subscriptions/listen` itself is SwiftAgentKit's (R7).
- **Logging on request and authorization hardening** (R8, R11) are entirely in SwiftAgentKit. The harness has no
  per-server logging switch yet.
- **Counters aren't published.** `MCPServerCounters` keeps per-server snapshots and logs era verdicts and demotions.
  It isn't wired to the lifecycle event stream or a REST route.

## C. Cache-aware operations

Source: `core/context-engine/cache-aware-operations.md`, with the matching edits to `compaction.md`,
`system-prompt-composition.md`, the Model Pool and the provider README.

### Departures

- **Anthropic's `persistent` cache-control type predates this update.** The harness kept it for the long tier, so
  the "pin the top-level setting at the lowest level" guidance applies to effort only.
- **Runtime bindings key on the model protocol.** Cache capabilities are looked up by `modelProtocol` and endpoint
  model id, not a separately configured provider id. Two providers that share a protocol share a catalog row.
- **Regression warnings gained an `unattributed` component.** When a cache read drops and no tracked component
  changed, the monitor attributes it to `unattributed` instead of staying silent.
- **The expiry hygiene window still assumes the short lifetime.** `resolveCacheExpiredHygieneWindow` passes `.short`
  eligibility. The reported TTL from the last touch narrows the threshold, but a binding without a touch falls back
  to the short tier.
- **`ToolResultTrim` checkpoints are now applied.** Before this update they were written but never replayed. They now
  replay through projection, which changes earlier outputs for conversations that had trims recorded.
- **Fixed: `SystemPrompt` ignored an explicit `includeCurrentDateTime`.** It applied the flag only when
  `skipConfigLoad` was set. It now always honors it, which the turn carrier depends on.
- **The turn carrier is written on send-path run openings only.** Continue and restart reuse the run's existing
  carrier rather than writing a fresh one.
- **Carriers are rendered as notes even under `collapse`.** Collapse drops in-history updates, but a carrier holds
  the current date and turn-scoped notes, which the model still needs. Under collapse they become user-role notes.
- **The pin is a raw harness note, not a derived event.** `<prompt-series-pin>` is stored in the transcript as a
  harness-injected system message holding JSON. Projection strips it before dispatch. The spec describes the pinned
  state as a pure function of history; here that history includes the pin note.
- **Updates are planned at any assembly and saved by the applicator.** The engine plans the series and appends the
  update to the outgoing request; `ContextAssemblyPersistenceApplicator` stores it. An assembly whose request never
  goes out still stores its update.
- **Catalog in-history encodings come from known API shapes.** `inHistoryUpdates` for Anthropic (`prompt: note`,
  `tools: pin`, `effort: break`) and OpenAI (`prompt: native`, `tools: pin`, `effort: break`) were set from the
  documented request shapes, not measured against live caches.
- **Compaction rebuild detection is heuristic.** A conversation with assistant replies and no pin is treated as a
  compaction rebuild. Conversations created before this update therefore start their first series as `compaction`.
- **The per-turn thinking override is invisible to the series.** Effort comes from the settings default, the mode
  and the conversation's routing preferences. A turn-level thinking override doesn't reach the engine, so it is not
  recorded in the history.
- **First-call notes are now persisted carriers.** The trigger reminder, `[Active Memory Recall]` and
  `[Skill Shortlist]` used to be prepended ephemerally at index 0 on the first model call. They now go into one
  stored `<turn-context>` carrier after the user message, so later calls in the run replay the same bytes.
- **The tool-surface signal is coarse.** Code mode on or off, and whether the deferred-tool directory is present,
  define the tool surface for rebuild detection. Individual tool changes go through pin-and-gate instead.
- **Tool pins are in memory and per session.** The pinned tool list for a series lives in `ToolSeriesPinStore`.
  A restart re-pins from the current list, which is a rebuild the ledger doesn't name.
- **Continuation has no production adapter yet.** `ContinuationEncodingLLM` and `ContinuationEncodingAdapter` are in
  place and gated to the provider's own endpoint, but no bundled adapter conforms. Streams always go out in full,
  since a started stream is never resent and a mid-stream thread error couldn't fall back.
- **Cache-sharing summaries leave tool choice as sent.** On Anthropic a tool-choice change invalidates the message
  cache, and no catalog field says where tool choice sits. The instruction asks for no tool calls, and a reply that
  makes any falls back to the aux summarizer.
- **Only the compaction summary shares the cache.** The pre-compaction memory flush and the "give the final answer"
  request still go through their existing paths.
- **Precompute is an opt-in operator setting.** `CacheWarmingSettings.precomputeCompactionSummary` defaults to off
  because it spends money nobody asked for. The held summary is committed only when it covers exactly the slice the
  compaction summarizes. With an earlier summarized checkpoint the slice usually differs, and the compaction then
  runs a fresh (cold) summary in the expired window. The memory flush on the same warm prefix is not done.

### Gaps

- **No surface warns before an effort change that breaks the cache.** The engine logs it, but the UI doesn't yet
  get a pre-change warning.
- **Continuation state, tool pins, the cache-sharing book and held summaries aren't persisted.** Losing them costs
  one full request or one cold summary, as the spec allows.
- **Archive doesn't release provider session state.** Only deletion calls `releaseSession`; the harness has no
  archive operation that reaches the runtime.

### Spec questions

- **Where does tool choice sit in each provider's cache key?** The cache-sharing rule says to set `tool_choice` to
  `none` "on protocols where `tool_choice` sits outside the cache key", but the catalog has no field for it.
- **What does "the conversation has moved" cover for a held summary across a compaction checkpoint?** Discarding on
  any slice difference is safe but means precompute rarely pays after the first compaction.

## D. Secrets

Source: `backends/secrets/README.md` and `egress-proxy.md`, with the matching edits to `permissions.md` (Secrets and
fills), `execution-environments/README.md`, `computer-use/README.md` and the provider README.

### Departures

- **Only the local backend is `proxied`.** On macOS the local sandbox gets the proxy through its seatbelt profile.
  Docker, SSH, docker-browser and OpenShell report `direct`, because there's no bridge yet that carries the proxy
  into a container or a remote host. Protected entries are therefore withheld on those backends, and the command
  result says so. The spec's example shows SSH as `proxied`.
- **The seatbelt profile grants reads of `/private/etc/ssl` with egress.** OpenSSL-based clients (curl, git) won't
  start without their config, so a proxied exec may read the system TLS directory alongside the proxy's CA bundle.
  Paths in the profile are canonicalized with `realpath(3)`, since `/var` is a symlink the seatbelt doesn't follow.
- **Plain HTTP is forwarded only to a literal loopback address.** Every other destination must use CONNECT.
  Placeholders never travel unencrypted off the machine.
- **HTTPS to an IP literal is refused.** No leaf certificate is issued for an address, so a bound host is always a
  name.
- **Each intercepted connection serves one request.** The proxy rewrites requests and responses to
  `Connection: close` rather than tracking keep-alive framing across substitutions. Clients reconnect, at the cost of
  a handshake per request.
- **Compressed chunked request bodies are buffered whole**, within the body limit, so they can be decoded,
  substituted and re-encoded. Identity chunked bodies stream through the substituter. Unknown content encodings to a
  bound host are refused.
- **The in-memory store is the default.** `ConversationRuntimeDependencies` builds `SecretsService` over
  `InMemorySecretStore`. `EncryptedFileSecretStore` exists, keyed from the keychain or a `0600` file, but no host
  installs it yet, so entries don't survive a restart.
- **Operator traffic settings are API-only.** The allowlist and bypass list are set with
  `SecretsService.configureEgress`. There's no settings-file entry yet.
- **Fills use `-webkit-text-security` to mask plain fields.** The managed browser renders filled card and address
  fields as discs inside the page, so screenshots, the live view and recordings hide them without the harness
  painting over captures. The page tree reports those fields as a character count, as it does for password fields.
  The mask lifts when the page changes the value.
- **Login identifiers are written with the value setter, like the password.** The spec allows typing the identifier
  as trusted input for frameworks that only keep input events. The setter fires `input` and `change`, and the fill
  confirms the page kept every value, so a framework that discards it shows up as a refusal.
- **Card and address entries are JSON keyed by autocomplete token** (`cc-number`, `cc-exp`, `postal-code`, …). Each
  field value is registered with the redactor separately. The spec doesn't say how a structured entry is stored.
- **TOTP codes aren't registered with the redactor.** They're six digits and expire in 30 seconds. Registering them
  would scrub unrelated numbers from results for the rest of the run.
- **Provider references resolve at catalog reset, not at an activation hook.** The harness has no separate
  activation phase, so `resetConversationsFromCatalog` resolves auth-profile references before restoring
  conversations. References resolve under the local owner scope.

### Gaps

- **No placeholder through the model-call chain.** Provider credentials resolved from references are handed to
  SwiftAgentKit's adapters as values at construction. Carrying a process-local placeholder to a guarded HTTP client
  needs a client hook in SwiftAgentKit.
- **Redaction covers tool results only.** The `secret-redaction` middleware scrubs content, error and structured
  output. Events, logs, compaction inputs and memory writes aren't scrubbed against the registry yet.
- **Code-mode interpreters get no placeholders.** Ambient interpreters run without secrets rather than with
  placeholders.
- **No job-scoped grants.** Grants are per process. A background process keeps its grant until it exits or is
  killed. Ending the run doesn't revoke it.
- **Nothing outlives the harness.** The proxy and its CA stop with the harness, and processes that should outlive
  it aren't supported.
- **No request signing by the proxy.** Only placeholder substitution is supported, not schemes such as SigV4 that
  sign the request with the secret.
- **Sub-agent exec runtimes have no egress provisioner.** Commands run by sub-agents through
  `SubAgentHarnessACPClientDelegateFactory` get no placeholders.
- **Only the managed browser fills.** Native-app fills (`SecretBindings.apps`) are in the policy and the session,
  but no desktop target adopts `CredentialFillingTarget` yet, so fills there are refused in favor of a handoff. No
  target suspends capture instead of masking.
- **`ModelManager`'s discovery store doesn't see references.** Model discovery builds its own `AuthProfileStore`, so a
  provider whose only key is a reference isn't discovered, though calls through the factory resolve it.
- **No doctor command for plaintext residue.** Nothing yet finds keys left in config files after moving to
  references.

### Spec questions

- **Which owner resolves a provider reference?** Activation happens before any conversation exists. The harness
  uses the local scope. A multi-tenant host would need references resolved per account.
- **Should a fill that the page reformats count as kept?** Some pages reformat a card number with spaces as it's
  entered. The fill compares the stored value exactly, so such a page reports that it didn't keep the value.
