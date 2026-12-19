# Secrets

> Backend page beside [execution-environments](../execution-environments/README.md) and [computer-use](../computer-use/README.md). How the harness lets the agent *use* credentials it never *sees*. The outbound proxy that swaps placeholders for real values has its own page: [egress-proxy.md](./egress-proxy.md).

## TL;DR

**A secret value never enters anything the model reads or writes.** Not the transcript, not tool arguments or results, not the system prompt, compaction summaries, memory, sub-agent context, or the event stream. The model handles **names**: a secret reference to put in config, a placeholder in an environment variable, a login handle to fill. The harness turns a name into a value only at the last moment, inside a component the model can't read, and only for a destination the human approved.

Five rules:

1. **Every use of a protected secret goes through one of four delivery paths, and none of them is the context window.** One entry may be bound for more than one path (a login with page origins and API hosts). Readable entries (below) are plaintext by definition and sit outside these rules.
   - **In-process consumers** (provider auth, channel tokens, connector OAuth) resolve a reference inside the harness, and carry a placeholder until the final network call.
   - **Subprocesses** (exec, sandboxes, ambient interpreters) get placeholders. An [egress proxy](./egress-proxy.md) swaps in the real value only for the destination hosts bound to that secret.
   - **Pages and forms** (managed browser, computer use) get an **origin-bound fill**: the harness writes the value straight into the field after checking the page's exact origin.
   - **One-off answers** (a texted 2FA code, a password-manager master password) go from a masked prompt straight to their consumer.
2. **Only a human writes a secret value.** The agent may *request* a credential: it proposes a name, a reason and the destinations. The human types the value into a **masked prompt** on a trusted surface and has the final say on destinations. No model-callable action takes a value, and none returns one.
3. **Bind every secret to where it may go, and check that at the last moment.** A secret is bound to exact hosts (for HTTP) or exact origins (for page fills). The binding is checked immediately before the bytes leave: after redirects, inside the page, after the proxy has authenticated the caller. A placeholder that can't be resolved or isn't allowed there **fails closed**. It is never forwarded and never silently stripped.
4. **Access is a revocable grant over a snapshot.** A run sees one snapshot of the store, taken at its first use. Each process gets its own grant from that snapshot. Exit, cancellation and timeout revoke the grant. Changes to the store apply from the next run, with one exception: an entry the run itself requested, and a human stored, goes into the run's snapshot at once, so the retry that prompted the request can use it.
5. **Exact-value redaction is the backstop, not the mechanism.** Every value the harness resolves is registered with a redactor before it is used. Model-facing results, events and logs are scrubbed against those exact bytes. Pattern-based redaction stays on for secrets the harness never resolved. Neither one is what keeps secrets out: the delivery paths do that.

Be honest about the limits. A destination you allow can echo the credential back. A page you fill has the password, exactly as if the user had typed it. A subprocess that ignores the proxy settings bypasses the proxy (the placeholder it carries is still worthless). Request-signing schemes can't be swapped by text replacement. This page narrows the paths by which a secret reaches the model. It doesn't make an allowed destination trustworthy.

---

## How this fits the architecture

Secrets are a backend (the store and its adapters) with obligations on six other places:

| Concern | Owner | Why |
|---|---|---|
| Secret store, references, bindings, resolution, grants, redaction registry | **Secrets (this page)** | One component that resolves values, so there is one place to audit |
| Placeholder substitution for subprocess HTTP traffic | **Secrets**, run by [execution-environments](../execution-environments/README.md) | The exec layer launches the process and owns its environment and network. [egress-proxy.md](./egress-proxy.md) has the design |
| The `secrets` request tool, the fill action, policy, approval of card fills | [Tool System](../../core/tool-system/permissions.md) | The model reaches the store only through the Tool System's gate |
| Origin-bound fill on browser and desktop targets | [computer-use](../computer-use/README.md) | The display target is what can report a page origin and write into a field |
| The masked prompt | [Interface](../../surfaces/interface/README.md) and [approval UX](../../surfaces/interface/approval-ux.md) | A new presentation block every surface renders natively or degrades to a link |
| Provider credentials | [Providers](../providers/README.md#auth-profiles--cooldown-rotation-not-env-vars) | Auth profiles hold *references* into the store, not values |
| Nothing secret in transcripts, summaries, memory, logs | [Persistence](../persistence/README.md), [Context Engine](../../core/context-engine/compaction.md), [Memory](../../core/memory/memory.md), [Observability](../../cross-cutting/observability/README.md) | They persist references and names. The redactor scrubs whatever slips through |

The [tool-invocation vs context-resource](../../core/README.md) framing gives the invariant a precise shape. A tool result becomes a context resource on later turns, so **no tool result may contain a value**. A tool may return a reference, a count, a status, a host list. That is all.

---

## What a secret-store backend owns

### The entry

```ts
type SecretEntry = {
  name: string                    // UPPER_SNAKE; also the default env name for placeholders
  kind: "protected" | "readable"
  bindings: {
    hosts?: string[]              // exact HTTP hosts for egress substitution; empty = no egress
    origins?: string[]            // exact page origins (scheme://host[:port]) for fills
    apps?: AppIdentity[]          // native apps for fills: bundle id plus code-signing identity
  }
  form?: "token" | "login" | "card" | "address" | "totp-seed"
  login?: { identifier: string }  // visible metadata for logins
  aliases?: string[]              // more env names for the same placeholder (GH_TOKEN for GITHUB_TOKEN)
  gitHosts?: string[]             // hosts where git over HTTPS should present this secret
  owner: OwnerScope               // tenant / agent / user, never global by accident
  version: string                 // changes on every write
  updatedAt: number
  updatedBy: Principal
  deletedAt?: number              // soft delete; purge after a retention window
}

type SecretRef = { source: "store" | ExternalSource; provider: string; id: string }
```

- **Two kinds, and the difference is a promise.** A **protected** entry is write-only after saving. No list, get or reveal operation returns it, to the model or to an administrator. It is usable only through a reference resolved in-process, egress substitution, or a fill. A **readable** entry is plaintext the operator chose to hand to commands (a non-secret base URL, a deliberately shared dev token). The agent can print it. Readable entries exist so that operators don't put plaintext into protected entries and then wonder why it leaks. Nothing else may be called "secret".
- **Metadata is visible; the value is structurally absent.** `list` returns names, kinds, bindings, login identifiers, versions and timestamps. The type a listing returns has no value field, so a code change can't leak one by accident.
- **Empty protected values are rejected.** They only ever show up later as a confusing authentication failure downstream. Preserve whitespace and newlines exactly (PEM keys, service-account JSON). Cap the size (tens of KiB).
- **Structured forms are JSON keyed by autocomplete token.** A `card` or `address` entry's value is a JSON object keyed by its fields' autocomplete tokens (`cc-name`, `cc-number`, `cc-exp`, `cc-csc`, `street-address`, `postal-code`, …). Each field is filled into the field that carries its token, and registered with the redactor on its own, subject to the registry's minimum length.

### The backend contract

```ts
interface SecretStoreBackend {
  list(scope: OwnerScope): Promise<SecretMeta[]>                    // no values, ever
  snapshot(scope: OwnerScope, names?: string[]): Promise<Snapshot>  // one coherent read
  resolve(snapshot: Snapshot, name: string): Promise<SecretBytes>   // internal only; see below
  write(scope: OwnerScope, entry: SecretWrite, via: HumanChannel): Promise<SecretMeta>
  delete(scope: OwnerScope, name: string, by: Principal): Promise<void>
}
```

- **`resolve` is not a capability of anything model-reachable.** Only three callers may hold it: the in-process credential resolver, the egress proxy, and the fill path. The Tool System never gets it. Tools that need a credential receive a reference or a placeholder.
- **`write` takes a `HumanChannel`**: the masked prompt, the settings page, or the CLI's masked input or file input. A write that comes from a tool call is not a `HumanChannel`, so the type system refuses it.
- **Snapshots are coherent.** The names, values and bindings a run uses come from one read, so a concurrent edit can't pair an old binding with a new value.
- **Adapters.** The built-in store encrypts at rest with a key kept in the OS keychain where one is reachable, or in a `0600` file next to it. Be explicit about the trade-off: a key in the keychain means a backup of the data directory can't open the store, and an unattended run while the user is logged out can't open it either. External managers (1Password, Bitwarden, HashiCorp Vault, cloud secret managers) plug in as resolvers behind the same contract. Their unlock secret is itself a one-off answer, so it goes from a masked prompt to the manager's own non-interactive input. Keep only the session token, in memory, with an idle timeout, and hand it to the single command that needs it.

### Third-party backends

A backend plugin is in the path of every value, so treat registration as a privilege:

- **Handle in, value out.** A backend gets its own handle and nothing else. It never sees the page, the browser session, the task, another backend's entries, or the decrypted values of other backends. Handles are namespaced by the backend's registered name, and core decides ownership from that name, not from the plugin's code.
- **Fixed error text.** Replace any exception a backend raises with a fixed message before it can reach a tool result, a log line or an exception chain. A secret in error text must not reach the model.
- **Off until enabled, and from a trusted source.** Installing a backend doesn't enable it. Accept registrations only from bundled or reviewed sources, recorded by the installer rather than claimed by the plugin. A backend may not prompt for a master password with a dialog it labels itself.
- **In-process plugins are an API contract, not a sandbox.** Code in the harness process can read what the harness can read. If secrets are in scope, run unreviewed plugins out of process ([extensibility](../../cross-cutting/extensibility/README.md)).

---

## Recommendation

### Delivery path 1: references resolved in-process

Config fields that take a credential (provider API keys, channel bot tokens, connector OAuth tokens, webhook signing secrets) accept a `SecretRef` instead of a value. The resolver reads them into an **in-memory runtime snapshot** when the harness activates, not lazily on request paths, so a secret-manager outage shows up at activation as a degraded owner, not in the middle of a turn. Activation comes before any conversation exists, so these references resolve under the scope that owns the configuration. On a single-user host that is the local owner. On a [multi-tenant](../../core/multi-tenant-deployment.md) host it is each tenant's own scope, resolved when that tenant's runtime activates. They never resolve under a conversation's requester.

Carry a **process-local placeholder** through the harness's own model-call chain as well. Auth storage, stream options, SDK configuration, error objects and logs see the placeholder. The guarded HTTP client swaps it at the last moment before the request leaves the process. An SDK that won't accept a custom HTTP client gets the real value at client construction, as late as possible. This isn't process isolation, since the value is still in memory. What it does is keep the value out of every error message, debug dump and log line that would otherwise carry it. An unresolvable placeholder-shaped value blocks the request rather than being sent.

A reference is not protection on its own. If a plaintext copy remains anywhere the agent can read (an old config file, a `.env`, a generated model file), file and shell tools will read it. Treat migration to references as complete only when that residue is gone, and have a doctor command that finds it.

### Delivery path 2: placeholders for subprocesses

Exec commands, sandboxes and ambient interpreters get **placeholders** under the variable names their tools already read (`OPENAI_API_KEY`, `GITHUB_TOKEN` and its aliases). A git credential helper presents the placeholder for the secret's `gitHosts`. The proxy substitutes the real value in outbound HTTPS requests to the secret's bound hosts, and refuses every other use. The full design is in [egress-proxy.md](./egress-proxy.md).

Without the proxy, protected entries are **not injected at all**. The child environment stays scrubbed ([execution-environments](../execution-environments/README.md): an allowlist of variables, credential roots never mounted). Falling back to the real value when the proxy is down undoes the whole design, so it is an explicit, logged operator opt-out, never a default.

### Delivery path 3: origin-bound fills

For logins, cards and addresses on a page, the agent calls a **fill** action with a handle and the target fields. It never types the value.

```ts
// computer-use / browser tool family
fill_credential({ handle: "store:GITHUB_LOGIN", fields?: { identifier?: Ref; secret?: Ref } })
  → { filled: 2, identifierFilled: true, origin: "https://github.com" }
```

1. **The origin comes from the target, not the model.** The display target reports the page's origin (scheme, host, port) from the browser's own state, or a native app's identity from the OS: bundle id plus code-signing identity. The handle's binding must match it **exactly**. An entry bound to several origins fills on each of those exact origins and on nothing derived from them. A target that can't report an origin (pixel-only, a browser with no control channel) **refuses**. Fall back to [takeover](../computer-use/README.md#safety-is-layered-not-a-single-gate), never to typing.
2. **Freeze, then re-check inside the page.** Resolve the entry's binding and value from one snapshot. Immediately before writing, assert the origin again *inside the page* (or the frontmost process), so a navigation between the check and the write is caught.
3. **Register, then write.** Register the value with the redactor *before* the write, so no later observation can echo it. Write every value **directly into the field's value** through the DOM's native value setter or the accessibility API, never as synthesized keystrokes another frame could listen to. Then dispatch the field's `input` and `change` events, so that framework-controlled inputs keep the value. Typing the identifier as trusted input is the fallback for a framework that still discards it, and step 5 is what catches that.
4. **Pick the field structurally.** For a password, choose the current-password control by autocomplete token, then `type=password` (or the accessibility secure-text role), then by label, and exclude new-password, confirm-password and one-time-code fields. Fill a password only into a field the target reports as secure: a plain text field would render it in the next screenshot, and pixels can't be redacted. A one-time code goes into the one-time-code field. Card and address values go into their autocomplete-tagged fields (`cc-number`, `cc-exp`, `cc-csc`, `street-address` and the like). Those are usually plain text, so the masking rule below the list applies to them.
5. **Confirm the page kept it.** The fill counts only once the page has held every value for a moment. A page that reverts the value, leaves the origin, or, while an identifier is being typed as the fallback, moves focus away, returns a refusal, not a partial success. A value written directly into its field doesn't depend on focus, so a focus change during a direct write isn't a refusal; the check that the page kept the value is what counts. Compare values after the field type's normalization: digits only for card numbers and codes, `MM/YY` for expiry dates, collapsed whitespace for address lines. A page that formats a card number as `4242 4242 4242 4242` has kept it.
6. **Fill is not submit.** Submitting stays a separate action, classified like any other ([computer-use § Permission classification](../computer-use/README.md#permission-classification-per-action)).
7. **Spending asks.** A card fill is a consequential action and **always** goes through a human confirmation, even in permissive modes. Headless runs (triggers, schedules, API calls with no attached user) refuse card fills outright. A prompt injection that reaches a checkout page can ask, but it can't spend. Login and address fills on a bound origin don't ask, because the binding is the person's earlier decision. The full policy table is in [permissions § Secrets and fills](../../core/tool-system/permissions.md#secrets-and-fills).

**Values in plain fields stay out of captures.** A card number, expiry, security code or address filled into a plain field is visible on screen. Mask it in one of two ways. **In the page:** render the filled field obscured, as a password field is (a text-security style, for example), and report it to the page tree as a character count. Before each capture, check that the obscuring is still in place, because the page's own scripts can remove it. If it has gone while the field still holds the filled value, use the second way. **In the capture:** mask the field's bounds in every frame the target captures (screenshots, the live view, recordings), and re-read the bounds every frame so a scroll or reflow can't uncover them. Either mask lasts until the page navigates away, or until the field no longer holds the filled value after normalization. A page that only reformats the number still holds it, so its mask stays. A target that can't report field bounds suspends capture from the fill until submit or navigation, and the fill result tells the model so. A target that can do neither refuses card fills. It may still fill addresses, and the result says the values will be visible. A one-time code is short-lived and isn't masked.

**Second factors:**

- **A TOTP seed saved with the login** generates the code, bound to the same origins.
- **A code sent by text or email** is a one-off answer (path 4), routed to the fill.
- **Passkeys, hardware keys and push approvals** are a `handoff`. The agent says what to do, and waits.

Logins the user's own browser has saved can be a read-only source. Read only the site and the username, let the user's browser decrypt the password at fill time, and scrub it from every result.

Fills change the computer-use credential story without replacing it. [Takeover](../computer-use/README.md#verification-ask-user-and-handoff-are-actions) remains the path for first-time logins the user doesn't want to save, CAPTCHAs, passkeys, and any target that can't verify an origin.

### Delivery path 4: one-off answers

Some secrets are needed once and shouldn't be stored: a texted verification code, a password-manager master password, an SSH key passphrase for a single operation. Ask through the same masked prompt as a request (below), but send the answer **straight to its consumer**: the fill, the manager's non-interactive input, the process's stdin. Nothing is written to the store or the transcript. The tool result says only whether the consumer accepted it.

### The masked credential request

The agent learns a credential is missing (a 401, a provider marked unavailable, a sign-in page with no saved login). It asks for one with a tool:

```ts
secrets.request({
  name: "STRIPE_API_KEY",
  reason: "Create the test-mode products you asked for",
  hosts?: ["api.stripe.com"],             // proposed; the human edits
  origins?: ["https://dashboard.stripe.com"],
  timeoutSeconds?: number,                // clamped, e.g. 30–3600; default ~15 min
})
→ { status: "stored", ref: SecretRef, currentPolicy: { hosts: [...]; origins: [...] } | { omitted: { hostCount; originCount } } }
| { status: "no_answer" | "cancelled" | "unavailable", guidance: string }

secrets.list()            → SecretMeta[]   // names, kinds, bindings, timestamps; no values
secrets.delete({ name })                   // soft delete
```

- **No action writes a value.** There is deliberately no `secrets.set(value)`. A model-supplied value would already have passed through context, which defeats the point.
- **Only protected entries can be requested.** A readable entry is visible through `list`, so requesting one would break the masked prompt's promise.
- **The human has the final say on destinations.** The prompt shows who is asking (agent, conversation, run), the entry name, the agent's reason, and an **editable** host and origin list. If the name already exists, it says so, with when and by whom it was last changed. Submitting saves the displayed list, edits included. An empty list is allowed and means "usable through config references only, no egress, no fills".
- **The result reports the policy as it stands now**, from a fresh metadata read after the write, not the agent's proposal. Another write may have changed it in between. The agent reports what is there and claims nothing when the list is unavailable.
- **Bound to the requesting run's live authority.** Creating a request needs the operator scope for writing secrets **and** the run's own live authority. An administrator connection or a run id alone isn't enough. If the run ends while the prompt is open, the prompt is cancelled and a late submission is refused. Answering needs only access to the conversation, because answering gives a value rather than reading one.
- **Blocking, bounded, and not a budget extension.** The call waits for an answer, a skip or the timeout. The wait counts against the run's existing deadline. Skip and expiry both return `no_answer`, and the agent then states the blocker or carries on without the credential. **It never asks for the value in chat.**
- **A committed write is final.** If the store write succeeds and refreshing the dependent clients afterwards fails, the result reports both. The fix is to repair the provider and reload, not to answer again.
- **Ordinary tool policy governs it.** A mode can deny it like any other tool. It is `callers: ["model"]` ([schema-and-registration](../../core/tool-system/schema-and-registration.md#callers-who-may-invoke-a-tool)) and is **not offered to delegated sub-agents** by default. A child that needs a credential reports the blocker to its parent, which asks.
- **Headless runs can't request.** Triggers and schedules with no attached user receive `unavailable` immediately, with guidance for the operator. They can still *use* stored entries within their bindings.
- **The tool description sets the order:** list first, request only what the current task needs, include a reason, and propose exact destinations. Check that a supported consumer exists before asking (for example, egress substitution doesn't provide SSH or `sudo` passwords).

### The masked prompt is a presentation block

Add one block type to the [`MessagePresentation`](../../surfaces/interface/approval-ux.md#an-approval-is-a-messagepresentation) vocabulary:

```ts
{ type: "secret-input",
  requestId: string,
  label: string,                              // "API key for STRIPE_API_KEY"
  requester: { agent: string; conversation: string },
  reason: string,
  destinations: { hosts: string[]; origins: string[]; editable: boolean },
  existing?: { updatedAt: number; updatedBy: string },
  fields: Array<{ id: "identifier" | "secret" | "code"; masked: boolean; multiline?: false }> }
```

Its delivery rules differ from every other block:

- **Native rendering only, or a link.** A surface that can render a masked field with transport straight to the harness renders it: native apps, the web UI, a terminal overlay where typed characters appear as bullets and never enter the chat log or input history. Where the surface can't, core's degradation is **a link to a trusted surface that can**, never a text prompt. This is the one block whose text fallback is a link rather than text.
- **Chat channels never take the value.** On Slack, Telegram, Discord and the like, the card carries the link. A plain-text reply is not captured as an answer, because typing a credential into a chat message is exactly what this flow exists to prevent. With no public origin to link to, delivery reports a visible blocker and the request is cancelled with guidance.
- **The answer goes to the store, not to the event stream.** The submission travels on a dedicated request-response call to the secret-store writer. It isn't a conversation event, isn't replayed to other subscribers, and isn't logged. The conversation's event stream sees only `requested`, `answered`, `skipped`, `expired` and `cancelled`.
- **Reveal is local.** An eye toggle may show what the user typed. The value starts hidden for each question, and revealing it sends nothing anywhere.
- **Multiline values use the CLI's file input.** The masked field is single-line. PEM keys and service-account JSON arrive through `--value-file` or the settings page.
- **Never inside `ask_user`.** A credential is never a valid answer to a generic question, and a free-text composer is never a credential input. Say so in the runtime prompt.

### The redaction registry

Pattern redaction (key prefixes, JWT shapes, `password=` parameters; [observability](../../cross-cutting/observability/README.md)) can't recognize an arbitrary password. So every value the harness resolves, for any delivery path, is also registered for **exact-value redaction**:

- **Register before use.** Register the exact bytes before the first use, plus the forms a consumer normalizes them to (a text field drops CR and LF, and a card field may group digits with spaces). Don't register short values. Below a minimum length (around eight characters), an exact-value match scrubs unrelated text throughout the run. A six-digit TOTP code, a postal code or an expiry date stays out of the registry and relies on its delivery path and masking.
- **Scrub every model-facing path.** That means every tool result (all three channels: [result-formatting](../../core/tool-system/result-formatting.md) requires `structuredOutput` to be redacted with `content`), browser evaluation results, text observations, compaction inputs, memory writes, events and logs.
- **Memory only.** The registry is never persisted, and never logged.
- **Keyed by owner.** One tenant's output is never scrubbed against another tenant's values ([multi-tenant deployment](../../core/multi-tenant-deployment.md)). Scrubbing B's output with A's passwords would also tell B those bytes exist.
- **Bounded.** A long session evicts the oldest entries rather than growing without limit.

Redaction is a backstop. It can't scrub pixels, or catch a value that was transformed (encoded, split, hashed). The delivery paths are what keep values out.

### Snapshots, grants and runs

- **One snapshot per run**, taken at first use, covering the entries and bindings the run may use. Store changes made outside the run (additions, rotations, deletions, binding edits) apply from the next run.
- **A run's own requests update its snapshot.** The usual reason to request a credential is a failure that already used the store (a 401 from a stale key, a missing entry), so the run has a snapshot by then. When this run's `secrets.request` returns `stored`, that entry is added to the run's snapshot, or replaces the copy the snapshot held, with its value and bindings exactly as the human saved them. Nothing else in the snapshot changes. Processes started after the request get the new entry. Processes already running keep their grants unchanged. The result's guidance says so, so the agent retries in a new command.
- **One grant per process**, from that snapshot ([egress-proxy § Grants](./egress-proxy.md#grants-are-per-process)). Background processes keep theirs after the turn ends. Exit, cancellation, timeout and shutdown revoke it. Cancellation revokes *before* the process is killed. Bytes already handed to the network can't be recalled.
- **Processes that outlive the harness get no grant.** A durable process that survives a restart can't hold a grant whose proxy is gone. Launch it without secrets and report how many it was refused.
- **Runs act under their requester's authority.** A resumed or scheduled run uses the secrets its requester may use, captured when the run started and revalidated on resume ([runs § Restart recovery](../../core/conversation-manager/runs.md)). A scheduled job doesn't inherit its owner's interactive privileges: no requests, no card fills.

### What may cross into context

| May appear in context | Never appears in context |
|---|---|
| Entry names, kinds, bindings, login identifiers, version, timestamps | Values, in any encoding |
| `SecretRef` objects | Placeholder **contents** where the format embeds ciphertext. The variable *name* is fine; printing the variable is discouraged and its value is redacted anyway |
| Fill results: field counts, origin | The answer to a masked prompt |
| Refusals naming the secret, the host, and the operator command that would allow it | Proxy credentials, CA keys, manager session tokens |

Refusals should name the fix ("`STRIPE_API_KEY` is not allowed for `evil.example`. To allow it: `secrets store set STRIPE_API_KEY --allow-host evil.example`"). The model reports the refusal and the human decides. The runtime prompt tells the agent never to work around a refusal by putting plaintext into a command, an argument, a URL, a log or the chat.

---

## Alternatives

### Takeover only

Every credential is entered by the user through a live view while the agent's capture is paused ([computer-use](../computer-use/README.md#safety-is-layered-not-a-single-gate)). It needs no store and no proxy, and the harness never holds the secret at all. **Why not alone:** it needs a human at every login, so unattended work stalls. It can't serve subprocesses or provider keys. It also puts the burden on the user's attention every time. Keep it as the path for human-only steps and for targets that can't verify an origin.

### Environment scrubbing plus an operator passthrough list

Strip credential-shaped variables from child environments, and forward only names the operator declares (or a skill declares as required), with the owning agent's value. **Why not alone:** a forwarded variable is plaintext in the process. The agent can print it, and an injected command can send it anywhere. It is the right baseline for readable entries, and wrong for anything the model must not see.

### Opaque random tokens mapped by a host daemon

Mint a random token per credential, give the sandbox the token, and let an off-the-shelf credential-injection proxy (configured with a mapping and a default-deny host allowlist) swap it in. **Trade-off:** simple, and it reuses existing proxy software. The tokens are long-lived until rotated, bound to the allowlist as a whole rather than to each secret's own hosts, and shared by every sandbox that got them. Acceptable for provider keys behind a short allowlist. For anything more, prefer per-process grants and per-secret host bindings ([egress-proxy § Alternatives](./egress-proxy.md#alternatives)).

### Agent-supplied secret writes

Let the model call `secrets.set(name, value)` when the user pastes a key into chat. **Why not:** the value has already been in context, and in the provider's logs, by the time the tool runs. Storing it afterwards only tidies up. The right response to a pasted secret is to tell the user it has been exposed, offer the masked prompt for a fresh one, and suggest rotating the old one.

---

## Anti-patterns

- **A model-callable action that returns a value.** A `get_secret` tool, a `reveal` RPC reachable by an agent, a debug tool that dumps resolved config. Each one bypasses every rule on this page.
- **Asking for credentials in chat.** "Paste your API key here" puts the key in the transcript, the provider's logs, any compaction summary, and possibly memory. Use the masked request, or tell the user where to enter it.
- **Real values as the fallback when the proxy is down.** The fallback becomes the normal path the first time the proxy fails, and nobody notices.
- **Origin checked once, at the start.** A page can navigate between the check and the write. Re-assert inside the page immediately before writing.
- **Typing a password as keystrokes.** Key events can be observed by other frames and scripts. They also land wherever focus has moved.
- **Filling into an unmasked field.** The next screenshot shows the password, and pixels can't be redacted.
- **Binding by suffix or wildcard the agent proposed.** `*.example.com` lets any subdomain receive the credential, including one that is attacker-controlled through a dangling DNS record. The agent proposes exact hosts only. Patterns, if supported at all, are authored by the operator.
- **Silently stripping an unknown placeholder.** The request then goes out unauthenticated, fails in a confusing way, and hides a possibly tampered placeholder. Refuse it, and say why.
- **Treating a readable entry as secret.** If the agent can `list` it or the command receives plaintext, it isn't protected. Name it honestly.
- **Persisting the redaction registry, or sharing it across tenants.** The registry is a list of every secret value. Persisting it creates a new place to steal them from. Sharing it confirms one tenant's values to another.
- **Card fills in headless runs.** A trigger-started run reached by an injected instruction can then spend money with nobody watching.
- **Secrets in error messages.** Backend exceptions, HTTP client errors with full request dumps, and stack traces with local variables. Replace them with fixed text at the boundary.

---

## Cross-references

- [egress-proxy.md](./egress-proxy.md): placeholder substitution for subprocess traffic, grants, TLS interception, traffic policy.
- [execution-environments](../execution-environments/README.md): child-environment scrubbing, credential roots, sandbox network policy, remote backends.
- [computer-use](../computer-use/README.md): takeover, `handoff`, action classification, secret URLs, the live view's paused frame.
- [macos.md](../computer-use/macos.md): accessibility secure-text fields and app identity on the Mac.
- [providers](../providers/README.md#auth-profiles--cooldown-rotation-not-env-vars): auth profiles that reference store entries.
- [permissions](../../core/tool-system/permissions.md): tool policy for `secrets`, confirmation for card fills, approval binding.
- [schema-and-registration](../../core/tool-system/schema-and-registration.md#callers-who-may-invoke-a-tool): `callers` for the request tool.
- [code-mode](../../core/tool-system/code-mode.md): ambient interpreters receive placeholders, never values.
- [approval-ux](../../surfaces/interface/approval-ux.md) and [channels](../../surfaces/interface/channels.md): the `secret-input` block and its link fallback.
- [runs](../../core/conversation-manager/runs.md): run snapshots, requester authority on resume.
- [observability](../../cross-cutting/observability/README.md): pattern redaction at the emit boundary, and audit records that name secrets and destinations but never values.
- [multi-tenant deployment](../../core/multi-tenant-deployment.md): owner scopes for entries and for the redaction registry.
