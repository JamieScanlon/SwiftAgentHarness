# December 2026 spec update: departures, gaps and spec questions

**Date Created:** 2026-12-12
**Date Updated:** 2026-12-17
**Classification:** Temporary (implementation notes and open work)

Notes from implementing the harness-template changes in commit `fb4ca74`, and the follow-up revision of 2026-12-17
that answered the first version of these notes. The plan is in `SPEC_UPDATE_2026_12_PLAN.md`. Each entry says what
the spec asks, what the harness does, and why. Entries the follow-up revision settled, or the code has since closed,
have been removed.

## A. Automated approvals

### Departures

- **No `mode` provenance source.** The harness has no permissive bypass mode: `approvalPolicy .never` only stops
  adding approval requirements, it never lets a flagged call through. The spec now lists the row only for harnesses
  that have such a mode. If one lands here, add the case between `allow-always-rule` and `timeout-behavior`.
- **Only automations are known to be unattended.** `ToolApprovalWaitRequest.canAskPerson` becomes `false` on an
  automation's run whose owner has no approval surface. For every other run, a headless API run included, the harness
  can't tell, so it assumes a person is reachable and lets the ask's timeout decide, as the spec allows.
- **Elevated tools are human-only, with no opt-in.** The previous `allowElevatedTools` opt-in is gone: the spec
  lists sandbox escape and elevation among the human-only classes.
- **Durable reviewer state is the host's choice of store.** The streak, recent denials and denied operations live
  behind `ApprovalReviewerStateStoring`. The gate defaults to `InMemoryApprovalReviewerStateStore` so tests and
  embedded hosts share no files. The spec asks a host whose pending approvals survive a restart to persist this state
  with them; such a host must pass `FileApprovalReviewerStateStore()` (JSON per conversation under
  `~/.swiftAgentHarness/approvals/reviewer`).
- **Standing grants are in memory unless the host says otherwise.** The spec now allows a grant ledger of its own.
  `StandingGrantLedger` keeps it over `StandingGrantStoring`; a host that wants grants to outlive the process passes
  `FileStandingGrantStore` (`~/.swiftAgentHarness/approvals/standing-grants.json`).
- **The ledger has no slash command.** The spec wants it reachable from the surface, the CLI and the API. The API has
  it, and a CLI host can bind the same `HarnessRuntimeSession` methods. There is deliberately no slash command: a
  schedule's own prompt text could otherwise approve its own denied operations.
- **Lost authority needs the host's checker.** A grant is invalidated when its maker loses approval authority over the
  automation. The harness checks at every use, but only a host that installs a requester-authority checker can report
  that a user or an API key has lost it. Without one, authority counts as still held.
- **Keeping cards out of the announce channel is the host's routing decision.** `AutomationApprovalRouting` answers
  whether an automation's owner can be reached, as the spec's routing seam does. Where the card then appears is up to
  the host.

### Gaps

- **Delegate tool calls skip the dispatch preflight.** Sub-agent spawn and delegate calls are routed to the
  sub-agent pool rather than through `AgentLoopPortAdapters.preflightOutcome`, so they get the pool's own approval
  handling but no provenance note. They are not reviewer-eligible today either way.
- **Some human-only names are placeholders.** `ApprovalHumanOnlyClasses.builtInToolNames` includes permission-settings
  and card tool names that no bundled tool uses. A tool that does that work under another name must carry the
  `human-only` registry tag. `fill_credential` isn't in the class, because it also fills logins; its card fills always
  ask a person from inside the session, where no reviewer or grant applies.
- **No executable content hash.** The spec allows a mutable file operand in a grant when its content is hashed.
  The harness doesn't hash operands, so interpreters running files and executables outside the system bin
  directories are never grantable.
- **Automation definitions carry no working directory or tool restrictions.** Scheduled tasks and webhook routes
  have no such fields today, so the generation doesn't cover them and the scope line has no "in `<dir>`" part.
- **Generated Python bindings weren't regenerated.** `openapi/openapi.yaml` documents the ledger, overrule and
  elicitation routes and the new answer fields; `openapi/scripts/generate-python-bindings.sh` needs running in an environment
  with the generator installed.

## B. MCP client

The harness logic in `Sources/SwiftAgentHarness/Cross-Cutting/Extensibility/MCP/` runs on SwiftAgentKit 0.27.0 and the fixes after it (`1d4d577`, not yet tagged). `MCPServerConnections` connects the servers and `MCPHarnessToolProvider` offers their tools; the
orchestrator no longer dispatches MCP tools itself. `SWIFTAGENTKIT_MCP_CHANGE_REQUEST.md` says how each requested
change was verified and what is still open there.

### Departures

- **SwiftAgentKit's types at the seam.** The harness uses the Kit's `JSONValue`, era, catalog and content types, and
  its era detection. EasyJSON can't represent `null`, so values are converted at the Tool System boundary, where a
  null member is left out.
- **Refusing a request ends the call.** A modern server's `inputRequests` have no refusal, so a request for sampling,
  or for a method the client doesn't know, fails the call with a fixed text. A link that is neither `https` nor
  `http` on this machine is answered as cancelled.
- **Elicitation is offered to modern servers only.** A modern server's call ends while a person answers, so the wait
  can be parked and survive a restart. A legacy server asks inside an open call, which can't be parked, so the
  capability isn't declared to it. One that asks anyway is refused, and its call goes on.
- **A reopened subscription reads the tool list again.** A change announced while the subscription was down never
  arrives, so the harness doesn't wait for the next `ttlMs` to find it.
- **Lost servers are connected again when they are needed.** The spec asks only that a reconnect never repeats a call.
  - A call to a server whose connection is gone connects it first, so nothing is sent twice. Its known tools stay
    declared meanwhile.
  - A server that couldn't be reached at startup has no tools to call. It is tried again in the background when the
    tool list is read, which doesn't wait for it.
  - A legacy server that forgot the session, as after a restart, answers `404`, and SwiftAgentKit ends the connection.
    It is connected again, and the model is told the call may not have run and to call again if it still needs to.
  - Failed attempts are spaced out, from one second up to a minute. A server that needs a person to sign in is left
    alone until somebody connects it.
- **A read-only claim needs trust.** Being read-only can skip an approval, so a tool's own `readOnlyHint` counts only
  on a server whose annotations the operator trusts (`MCPCallResendPolicy.trustsAnnotations`).
- **Tool names are always prefixed.** Every MCP tool is registered as `mcp__<server>__<tool>`, at most 64 characters.
  A pair whose names don't fit that shape gets a sanitized name ending in a short hash of the originals, so nothing
  is dropped and no two tools share a name. Permission rules and mode tool lists that name MCP tools must use the
  prefixed names.
- **Credentials are never asked for through elicitation.** The harness refuses the elicitation and points the model at
  the masked credential request. It doesn't offer the optional `secret-input` rendering. Whether a field asks for a
  credential is judged from its name, title, description and format and the message around it, so an unusual wording
  can slip through, and a harmless field can be refused.
- **A question that can't be encrypted isn't asked.** The park's checkpoint, card and answer are sealed with a key
  from the keychain, or a `0600` file where there is none. Without a usable key the call fails instead of waiting. If
  the key is lost while a call waits, the call ends with a text saying the wait was lost.
- **Audio is marked by default.** Spilling audio to the results directory is an option (`spillAudio`), off by
  default. Binary resources are saved to the conversation's results directory.

### Gaps

- **A sign-in can still open on a reconnect** when the host passes its own `MCPOAuthHandler` or its own `MCPManager`:
  SwiftAgentKit runs the sign-in inside the reconnect. Such a host can pass `MCPOAuthHandler(allowsNewSignIn: false)`
  to never start one, or check `MCPServerConnections.isReconnectingOnItsOwn` in its own callback receiver. Without a
  handler, no browser opens.
- **A change during a reopening can be missed.** SwiftAgentKit reports a reopened subscription when it asks for it, not
  when the server confirms it. A change between the two shows up after `ttlMs`.
- **Resources can't be read by the model.** No harness tool reads MCP resources, so a resource link in a result names
  no tool that could open it.
- **A host's own manager can't ask people** unless the host declared elicitation on its clients before connecting
  them. `MCPServerConnections.connect(configFileURL:)` does that by itself.
- **Counters aren't published.** `MCPServerCounters` keeps per-server snapshots and logs era verdicts and demotions.
  It isn't wired to the lifecycle event stream or a REST route.

### Spec questions

- **What does a `200` with a JSON-RPC error mean during era detection?** The spec's table sends only a `400` without a
  modern error on to `initialize`. Some legacy HTTP servers answer an unknown method with status `200` and "method not
  found" in the body. SwiftAgentKit treats that as a refusal and tries `initialize`, so such servers connect. The
  table should say so, or say that they need `protocol: legacy`.
- **How does a client refuse an input request on the modern era?** The spec asks for sampling to be refused, and the
  protocol has no such answer. The harness ends the call.

## C. Cache-aware operations

Source: `core/context-engine/cache-aware-operations.md`, with the matching edits to `compaction.md`,
`system-prompt-composition.md`, the Model Pool and the provider README.

### Departures

- **Anthropic's `persistent` cache-control type predates this update.** The harness kept it for the long tier, so
  the "pin the top-level setting at the lowest level" guidance applies to effort only.
- **Fixed: a committed compaction applied only to the run's next model call.** Every later call went back to the whole
  history. The last committed compaction is now replayed on every assembly.
- **Fixed: a merged compaction summary could vanish.** When the summary was merged into the first kept reply, it was
  lost if that reply was rebuilt from its recorded provider blocks.
- **Runtime bindings key on the model protocol.** Cache capabilities are looked up by `modelProtocol` and endpoint
  model id, not a separately configured provider id. Two providers that share a protocol share a catalog row.
- **`ToolResultTrim` checkpoints are now applied.** Before this update they were written but never replayed. They now
  replay through projection, which changes earlier outputs for conversations that had trims recorded.
- **Fixed: `SystemPrompt` ignored an explicit `includeCurrentDateTime`.** It applied the flag only when
  `skipConfigLoad` was set. It now always honors it, which the turn carrier depends on.
- **The per-turn thinking override is invisible to the series.** Effort comes from the settings default, the mode
  and the conversation's routing preferences. A turn-level thinking override doesn't reach the engine, so it is not
  recorded in the history.
- **First-call notes are now persisted carriers.** The trigger reminder, `[Active Memory Recall]` and
  `[Skill Shortlist]` used to be prepended ephemerally at index 0 on the first model call. They now go into one
  stored `<turn-context>` carrier after the user message, so later calls in the run replay the same bytes.
- **The tool-surface signal is coarse.** Code mode on or off, and whether the deferred-tool directory is present,
  define the tool surface for rebuild detection. Individual tool changes go through pin-and-gate instead.
- **Continuation has no production adapter yet.** `ContinuationEncodingLLM` and `ContinuationEncodingAdapter` are in
  place, cover streaming and full replies, and are gated to the provider's own endpoint, but no bundled adapter
  conforms.
- **Only the compaction summary shares the cache.** The pre-compaction memory flush and the "give the final answer"
  request still go through their existing paths, and no memory flush follows a precomputed summary.

### Gaps

- **No surface warns before an effort change that breaks the cache.** The engine logs it, but the UI doesn't yet
  get a pre-change warning.
- **No encoding has been measured.** Every bundled model has the conservative row (`note`, `pin`, `break`, tool choice
  inside the cache key). Promoting one needs measured cache reads on that model and endpoint.
- **Reinjected skills and files break the prefix once.** After a compaction they appear only on the request that
  commits it, so the next request misses the cache from that point.
- **Calls aren't checked against the pinned tool definition.** The harness has no argument validation at all, so a call
  shaped for a pinned definition that has since changed reaches the tool as it is.
- **Continuation state, the cache-sharing book and held summaries aren't persisted.** Losing them costs one full
  request or one cold summary, as the spec allows.
- **Archive doesn't release provider session state.** Only deletion calls `releaseSession`; the harness has no
  archive operation that reaches the runtime.

## D. Secrets

Source: `backends/secrets/README.md` and `egress-proxy.md`, with the matching edits to `permissions.md` (Secrets and
fills), `execution-environments/README.md`, `computer-use/README.md` and the provider README.

### Departures

- **Only the local backend is `proxied`.** On macOS the local sandbox gets the proxy through its seatbelt profile.
  Docker, SSH, docker-browser and OpenShell report `direct`, because there's no bridge yet that carries the proxy
  into a container or a remote host. Protected entries are withheld on those backends, and the command result says so.
- **Seatbelt paths are canonicalized with `realpath(3)`**, since `/var` is a symlink the seatbelt doesn't follow.
- **Plain HTTP is forwarded only to a literal loopback address.** Every other destination must use CONNECT.
  Placeholders never travel unencrypted off the machine.
- **Compressed chunked request bodies are buffered whole**, within the body limit, so they can be decoded,
  substituted and re-encoded. Identity chunked bodies stream through the substituter. Unknown content encodings to a
  bound host are refused.
- **The in-memory store is the default.** `ConversationRuntimeDependencies` builds `SecretsService` over
  `InMemorySecretStore`. `EncryptedFileSecretStore` exists, keyed from the keychain or a `0600` file, but no host
  installs it yet, so entries don't survive a restart.
- **Operator traffic settings are API-only.** The allowlist and bypass list are set with
  `SecretsService.configureEgress`. There's no settings-file entry yet.
- **A masked field the page uncovers is blacked out, and a frame that can't be checked is dropped.** The managed browser
  obscures filled card and address fields in the page and checks them around every capture. A live view can therefore
  skip frames on a page that keeps changing its fields.
- **Focus moving away mid-fill isn't a refusal.** The spec lists it as one. Values are written directly into the field
  rather than typed, so focus doesn't affect where they go, and the fill still confirms the page kept them.
- **Only an identifier is ever typed.** An identifier the page discards is typed as trusted input instead, as the spec
  allows. A password or card value the page discards is a refusal.
- **Provider references resolve at catalog reset, not at an activation hook.** The harness has no separate
  activation phase, so `resetConversationsFromCatalog` resolves auth-profile references before restoring
  conversations, under the local owner scope. There is no per-tenant activation.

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
