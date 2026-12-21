# MCP Client — Protocol Eras and Result Projection

> Sibling page of [extensibility/README.md](./README.md), expanding its [§ MCP as both client and server](./README.md#mcp-as-both-client-and-server) on the client side. This page covers how the harness talks to MCP servers of both protocol eras (the session-based revisions up to `2025-11-25` and the stateless revision `2026-07-28` onward), and how what a server returns becomes something a provider will accept. Dispatch, approvals and the generic result shape belong to the [Tool System](../../core/tool-system/README.md); this page is the adapter between the two.

## TL;DR

MCP now has two **eras**. *Legacy* servers (`2025-11-25` and earlier) open a session with an `initialize` handshake. *Modern* servers (`2026-07-28` and later) have no handshake and no session: every request carries its protocol version, client identity and capabilities in `_meta`, and any server instance can answer it. A harness has to speak both for years, so the era is a **property of each server**. Detect it once, record it on the server's connection record, persist the verdict keyed by the server's configuration, and probe again only when the remembered verdict fails. Detection depends on the transport. Over **Streamable HTTP**, probe with `server/discover` first: a legacy server rejects it with a JSON-RPC error that isn't a modern one (usually `-32601` on a `200`) or with a `400`, which is cheap and deterministic. Over **stdio**, send `initialize` first unless the server is pinned modern or remembered as modern, because some older servers stop answering when they receive a method they don't know. Each server also gets an operator pin, `protocol: auto | modern | legacy`.

On the modern era the harness takes over what the session used to hide. A dropped stream loses the request in flight, so a call that may have side effects is **never re-sent automatically**; the model gets an *outcome unknown* result instead. Server-minted handles travel as ordinary tool arguments. A server's requests for input arrive as **multi-round-trip results** (`resultType: "input_required"`), not as push requests. Handle them as a bounded loop: answer roots from the workspace configuration, send elicitation to a person, never declare sampling (and end the call if a server asks for it anyway), and fail the call on any result type the harness doesn't know. List results carry `ttlMs` and `cacheScope`. Honor them, but rebuild the tool block the model sees only when the sorted, policy-filtered catalog actually changed.

Results are where sessions break. A raw MCP result can hold audio, resource links, embedded binary resources, malformed images and block types that don't exist yet. Many providers reject a whole request over a single block they don't accept. Once such a block is stored in history, every later request in the session replays it and fails the same way. So **project every MCP result exactly once, where it enters the harness and before it is persisted**. Use a total mapping: text and valid images pass through, everything else becomes text or a spilled file with a marker. Projection never produces an empty result, keeps the error flag, and renders deterministically. Programs (code mode) receive the raw result rather than the model's view. Provider adapters keep a last-line guard for history written before the projection existed.

---

## Where this sits

| Concern | Owner |
|---|---|
| Server configuration, connection lifecycle, era record, catalog fetch and refresh | Extensibility (this page) |
| Registry entries for MCP tools: naming, schema handling, `loading`, `callers` | [schema-and-registration](../../core/tool-system/schema-and-registration.md), [deferred-tools](../../core/tool-system/deferred-tools.md) |
| Whether a call may run | [permissions](../../core/tool-system/permissions.md), [automated-approvals](../../core/tool-system/automated-approvals.md) |
| The result shape every tool produces, spill and image sanitization | [result-formatting](../../core/tool-system/result-formatting.md) |
| How an elicitation reaches a person | [approval-ux](../../surfaces/interface/approval-ux.md) |

The MCP client converts in both directions. It turns server catalogs into registry entries and turns server results into the Tool System's result shape. Nothing past it should know which era a server speaks.

---

## Recommendation

### The era is recorded per server

Every configured server has one connection record, and the record carries its era:

```
McpServerConnection {
  config:         McpServerConfig        // includes protocol: "auto" | "modern" | "legacy" (default "auto")
  configKey:      hash(command+args+env names | url+header names)  // what a persisted verdict is keyed by
  era:            "unknown" | "legacy" | "modern"
  version:        string                 // e.g. "2025-11-25" or "2026-07-28"
  eraSource:      "pin" | "probe" | "remembered"
  serverInfo:     { name, version, title? }
  capabilities:   ServerCapabilities     // from initialize, or from server/discover
  instructions?:  string                 // untrusted; see deferred-tools for how it may reach the prompt
}
```

Every outbound request is built from this record: a legacy connection sends it inside its session, and a modern connection adds the `_meta` envelope (and, over HTTP, the `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` headers). Callers never choose the era. Keying the persisted verdict by a hash of the configuration, not by the server's display name, means that editing a server's command or URL discards a stale verdict.

### Detecting the era

| Transport | First attempt | Reads as modern | Reads as legacy | Bound |
|---|---|---|---|---|
| **Streamable HTTP** | `server/discover` | Success, or a recognized modern error (`UnsupportedProtocolVersionError` `-32022`, header mismatch `-32020`, missing capability `-32021`) | A JSON-RPC error that is not a recognized modern error, whatever the HTTP status (legacy servers usually send `-32601` with `200`), or a `400` whose body is not a recognized modern error → `initialize`. Other statuses with no JSON-RPC error give no verdict: `401`/`403` start authorization, and `404`/`405`/`429`/`5xx` are connection errors, retried without recording an era | A few seconds, capped at a fraction of the connect timeout |
| **stdio** | `initialize` | A JSON-RPC rejection of `initialize` (the code is implementation-defined; a modern-only code settles it), or an `initialize` answered with a modern version → confirm with `server/discover` on the same process | `initialize` answered with a legacy version | A short bound on the follow-up `server/discover`; no answer to `initialize` at all is a connection failure, not a verdict |
| either, pinned | The pinned era only | — | — | No fallback: a pinned connection fails with an actionable error |

Four rules sit around the table:

- **Over HTTP, the probe is `server/discover`, not the first real call.** A modern server must implement `server/discover`, so a non-modern error to it can only come from a server that predates it; legacy servers send most JSON-RPC errors with status `200`, so the body decides, not the status. A real call doesn't give that guarantee: a modern server may answer it with `-32602` or another ordinary error, which would be misread as legacy.
- **A recognized modern error is not a fallback signal.** `-32022` lists the versions the server supports. Pick a mutually supported version and retry, or surface an error naming both sides' versions. Only a non-modern rejection means legacy.
- **A stdio server may exit, or refuse `server/discover`, after it rejects `initialize`.** Start it once more as a modern connection before reporting failure. Don't loop.
- **A remembered verdict is tried first and re-probed on failure.** If a server remembered as modern now fails as if it were legacy (or the reverse), forget the verdict, probe once, and record the new answer. A server that upgraded should cost one extra round trip, not a broken session.

Why legacy-first on stdio, when the specification suggests probing `server/discover` first: the costs are asymmetric. Most stdio servers deployed today are legacy, and some older implementations stop answering altogether after an unknown method, which turns a probe into a timeout and a restart. A modern-only server rejects `initialize` immediately with a recognizable error. So legacy-first costs one fast round trip for modern servers and nothing for legacy ones. The catch is that a dual-era server answers `initialize` and gets legacy. If an operator wants the modern revision from such a server, they pin it. Over HTTP the asymmetry runs the other way: a legacy server rejects `server/discover` straight away, so modern-first is cheap and is what the specification prescribes. See [Alternatives](#modern-first-on-every-transport) for the probe-first variant.

Record which way detection went (`eraSource`, the attempts, the elapsed time) on the connection, and show it wherever the operator inspects servers. "Why is this server on legacy?" should be answerable without a packet capture.

### What the harness owns once there is no session

The modern revision moves state from the transport to the application. Four things move with it.

**Sending a call again after a drop.** On the legacy era a dropped stream could sometimes be resumed. On the modern era resumption is gone, and a request in flight on a dropped stream is simply lost, possibly after the server acted on it. The harness must not re-send a `tools/call` on its own unless the operator has declared the tool safe to repeat (a read-only or idempotent tool on a server whose annotations the operator trusts; annotations from an untrusted server are hints, not guarantees). Even then, re-send it at most once; a second loss reads as *outcome unknown*. Otherwise the result is a fixed *outcome unknown* text: the call may or may not have run, so check its effect before calling again. The same rule covers the client's existing reconnect-after-timeout path. Reconnecting is fine; repeating the call is not. Calls that are only reads (`tools/list`, `resources/read`, `server/discover`) may be retried with backoff.

**Handles instead of sessions.** Servers that used to keep per-session state now return handles (a cart id, a cursor) that the model passes back as ordinary tool arguments. They need no special plumbing, but they are values the model sees and repeats, so they go through the same redaction rules as any other argument ([secrets](../../backends/secrets/README.md)). Don't key a server's tool catalog to a connection either. A modern server has no connection to vary it by, and code that expects a per-connection catalog breaks on the first load-balanced server.

**Logs on request only.** A modern server sends log notifications only for requests that carry `io.modelcontextprotocol/logLevel`. Send it only when the operator turned server logging on for that server. Route what comes back to [observability](../observability/README.md), never into model context. Logging is deprecated in the protocol either way: stderr for stdio servers and tracing are the long-term channels.

**Authorization hardening is part of the upgrade.** Validate `iss` on authorization responses, bind stored credentials to the issuing authorization server, and register again when a resource moves to another issuer. Credentials stay out of the model's context as on [secrets](../../backends/secrets/README.md).

### Server input requests: a bounded loop

On the legacy era a server could send the client requests mid-call (elicitation, sampling, roots). On the modern era it returns `resultType: "input_required"` with a map of `inputRequests` and an opaque `requestState`. The client answers and re-sends the original request with `inputResponses` and the `requestState`, which it echoes back unchanged. Treat this as a loop inside one dispatch:

- **Bound it.** Allow a fixed number of rounds per call (a small two-digit number is plenty). Past it, fail the call with a result that says the server kept asking for input.
- **Answer by kind.** *Roots* come from the workspace configuration the operator set for that server, never from anything the model or the server chose. *Sampling* is never declared in the request's client capabilities: it is deprecated, and letting a third-party server spend the harness's model budget with a prompt the server wrote is a poor trade. The protocol has no refusal answer for sampling (an input response is a plain result, and a sampling result has no decline form), so the refusal is the missing capability. A conforming server that needs sampling fails the call itself with `-32021`; show the model that as a plain result naming the capability the server wanted. A sampling request that arrives anyway, like any input request of a kind the harness didn't declare, ends the loop: the original request is not re-sent, and the model gets a result saying the server asked for something this client doesn't offer. The server needs no reply, since it holds no state between rounds. Never fake a sampling result to make the call go through. *Elicitation* is a question for a person, under the next rule.
- **Elicitation parks.** A person rarely answers within a tool timeout, so the call [parks](../../core/conversation-manager/runs.md#parked-runs-durable-waits) instead of blocking. The park record holds the original request, the rounds so far and `requestState` (encrypted at rest, never logged), so the wait survives a restart. The card goes through [approval-ux](../../surfaces/interface/approval-ux.md), routed like an approval (on an automation's run, to the owner's approval surfaces), and an eligible steer supersedes it. The reviewer model never answers it. When nobody can be asked, the call fails with a result saying input was required. A URL-mode elicitation (a sign-in) is a link for the person to open. Three more rules:
  - **The server wrote the question.** The card names the server and shows its text as untrusted, never in the harness's own voice.
  - **No credentials through elicitation.** A field that asks for a password, key, token or code is not rendered as an ordinary input. Refuse the elicitation with a result telling the model to use the [masked credential request](../../backends/secrets/README.md#the-masked-credential-request). A harness that supports it may instead render that field as a `secret-input` block whose answer goes only to the server.
  - **Answers go to the server only.** They are not appended to the transcript or published on the conversation's events. The events record that an elicitation was answered, declined or expired.
- **`requestState` is opaque and untrusted.** Echo it byte for byte. Never parse it, show it to the model or log it in full. It belongs to the server.
- **Know your result types.** A result with no `resultType` (an older server) is complete. `complete` and `input_required` are the base protocol. Any other type belongs to an extension the client negotiated. A type the client didn't negotiate fails the call with an error naming the type. Treating an unknown type as complete hands the model an empty or half-filled result as if it were final.

The loop runs inside the call's dispatch, so the Tool System's timeout covers every round except time parked on a person (the park's deadline bounds that), and the result the model sees is the final one. Record the rounds in the tool's details for the surfaces; they don't go to the model.

### Catalog freshness without breaking the tool block

List results (`tools/list`, `prompts/list`, `resources/list`, `resources/templates/list`, `resources/read`) carry `ttlMs` and `cacheScope`. Two separate decisions follow from them:

- **When to fetch again** is the server's call: refetch after `ttlMs` has passed, or when a `listChanged` notification arrives. On the modern era, notifications arrive on a `subscriptions/listen` stream the client opens per server, filtered to the types it wants. When the stream ends, reopen it with backoff.
- **When the model's tool block changes** is the harness's call, and the answer stays "only when the sorted, policy-filtered catalog differs", as on [deferred-tools § Byte-stable](../../core/tool-system/deferred-tools.md). A refetch that returns the same tools in a different order must not touch the prompt prefix.

`cacheScope: "private"` means the result is for this caller only. In a [multi-tenant deployment](../../core/multi-tenant-deployment.md), a private result is cached per principal and never served to another tenant from a shared cache, even when the server configuration is the same.

### Schemas from servers

The modern revision allows full JSON Schema 2020-12 in input schemas (`oneOf`/`anyOf`/`allOf`, `$ref`, `$defs`) and any JSON value as `structuredContent`. The registry rules on [schema-and-registration](../../core/tool-system/schema-and-registration.md) apply as before, plus three MCP-specific ones:

- **Never fetch an external `$ref`.** Resolve only local references, and bound schema depth and validation time. A schema is server-controlled input.
- **An undeclarable schema demotes the tool; it doesn't fail the request.** Some providers reject an entire request when any declared tool has a property name outside a conservative pattern (letters, digits, `_`, `.`, `-`, up to 64 characters), at any depth. Check every MCP input schema at registration. A tool that fails the check gets `callers: ["tools"]`, so it stays reachable from [code mode](../../core/tool-system/code-mode.md) and is never offered to the model. Log the demotion once.
- **`structuredContent` is typed as any JSON value.** Validating it as an object rejects legal modern results: arrays, `null`, scalars.

### Projecting results: once, before persistence

**Why this matters.** A tool result is part of every later request in its conversation. If a block the provider can't accept is stored in history, one bad answer from a third-party server fails every turn after it, and the user's only fix is to start over. Two disciplines prevent that.

**Where.** Projection happens in the MCP client's result path, the single place where a raw `CallToolResult` becomes the Tool System's result. It happens before any middleware, before the [image sanitizer](../../core/tool-system/result-formatting.md#image-sanitization-at-the-dispatch-boundary), before spill, and before the transcript stores anything. Every later stage then sees only text and images. A projection done in a provider adapter protects one request and leaves history poisoned.

**The mapping is total.** Every block, including block types that don't exist yet, maps to something a provider accepts:

| MCP block | Model-facing content |
|---|---|
| `text` with a string `text` | text |
| `image` with string `data` and `mimeType` | image, then through the image sanitizer (bad base64, a mislabeled MIME type or an oversize image become its marker) |
| `image` missing `data` or `mimeType` | marker: `[image omitted: malformed block]` |
| `audio` | marker: `[audio <mimeType> omitted]`; if the operator enabled it, the bytes are spilled to the results directory and the marker names the path |
| `resource_link` | one line: URI, title or name, MIME type and size when present, description, and **the tool that reads resources from this server**, so the model can follow it |
| `resource` with `text` | the text |
| `resource` blob, `image/*` | image, through the image sanitizer |
| `resource` blob, text-like MIME (`text/*`, `application/json`, `*+json`, `*+xml`) | decoded UTF-8 text (invalid UTF-8 → treat as binary) |
| `resource` blob, anything else | spilled to the results directory; marker `[binary resource <uri> (<mime>, <size>) saved to <path>]`; if the spill fails, a marker saying why |
| a type the client doesn't know | marker: `[unsupported MCP content <type>]`. Not the block's JSON: an unknown block can carry megabytes of base64 |

Markers are fixed templates over the block's own fields, so the same result always renders to the same bytes, as [result-formatting](../../core/tool-system/result-formatting.md) requires. Never follow a `file://` URI from a result by reading it from the harness's disk. The path is server-controlled, and reading it with the harness's privileges turns an MCP server into a file-read primitive. A link stays a link. The model reads it through the server's resource tool, or through the harness's own file tools under their own permissions.

**`structuredContent`.** Servers should, but don't always, mirror it as text. Map it onto the result's three channels:

- the raw value goes to `structuredOutput`, the program-facing channel (a top-level `null` counts as absent);
- the model sees the content blocks;
- when the content blocks contain no text at all, the model also sees `structuredContent` rendered as compact JSON with sorted keys, so it is never left with nothing;
- if rendering fails (the value is nested too deeply to serialize), the result becomes an error with a fixed notice asking for a flatter result, and `structuredContent` is not retained in details.

**Never empty, never a silent success.** A result with no content becomes a fixed *completed without returning content* or *failed without returning content* text. Some providers reject an empty tool result, and an empty success tells the model nothing. `isError: true` maps to the result's error status. Dropping it turns server failures into successes the model then builds on.

**Programs get the raw result.** A code-mode program calling an MCP tool receives the server's original `content`, `structuredContent` and `isError`, minus `_meta`, because programs need data, not markers ([code-mode](../../core/tool-system/code-mode.md)). The program's own output is then projected like any other result when it returns to the model.

**Provenance and size.** A projected result is external, untrusted content and carries the MCP-origin label the [input-provenance](../../surfaces/triggers/input-provenance.md) rules wrap. Size limits apply to the *projected* text through the ordinary spill path (stage 1 on [result-formatting](../../core/tool-system/result-formatting.md)), never to the raw result: base64 that is about to become a marker must not count against the model's budget.

**A last-line guard in the provider adapters.** History written before the projection existed (or by a plugin that bypassed it) can still hold blocks a provider rejects. When building a request, the provider request path (each adapter, or one sanitize step that every provider request passes through) converts any tool-result block it can't send into the same marker the projection would have produced, and logs it once per conversation. The guard is not where normalization happens. It is how a conversation that was already poisoned starts working again without being reset.

### Observability

Emit, per server: era, version, `eraSource`, detection attempts and time; list refetches, with the `ttlMs` honored and whether the offered catalog changed; subscription stream reopenings; input rounds per call and how each ended (answered, refused, bound reached, unattended); and per projected result, the count of each block type that was converted, spilled or replaced with a marker. A server that returns a new block type shows up in the counters before a user reports it.

---

## Alternatives

### Modern-first on every transport

Probe `server/discover` first on stdio as well, and fall back to `initialize` on any non-modern error or a timeout. This is the specification's own stdio rule, and it is what an official SDK's automatic mode does. It gets dual-era servers onto the modern revision without configuration. **When it works:** in fleets where the stdio servers are known to be recent. **Why not the default:** an older server that goes silent on an unknown method turns every connection into a timeout followed by a restart, and the harness pays it on every launch until the verdict is remembered. With a persisted verdict and an operator pin the difference shrinks, and a harness that controls its server fleet can reasonably choose this.

### Legacy-first on every transport

Send `initialize` everywhere and switch only when it is rejected. One shipped library harness does exactly this, including over HTTP. **When it works:** maximum compatibility with no probing at all, which is a sound default for a library that can't know its callers' servers. **Why not the default here:** over HTTP a legacy server rejects a modern request deterministically and cheaply, and a dual-era HTTP server — the common shape for hosted servers during the transition — would otherwise never be spoken to statelessly, which loses the load-balancing and serverless benefits the revision exists for.

### Structured-first projection

Put `structuredContent` first in the model's view as compact sorted JSON, and drop text blocks that only mirror it. To do this, detect a mirror: a text block that parses to the same canonical JSON as the structured value, or as the only value of a single-key wrapper. Keep any other text, since it can carry recovery guidance. One gateway harness ships this. **When it works:** servers whose text mirror is noisy or pretty-printed, where the structured form is the shorter and more exact view. **Why not the default:** the model then sees every server through its structured form even when the server wrote readable text for it, and mirror detection is a heuristic. Having structured content stand in only when there is no text is the smaller change.

### Drop what can't be converted

Keep text and images and drop every other block silently. It is the floor many clients start at, and it does stop the provider errors. It also hides content: a resource link or an embedded text resource that held the actual answer vanishes, and a result made only of such blocks becomes empty. Use markers instead. They cost a line each and tell the model something was there.

---

## Anti-patterns

- **Normalizing in the provider adapter only.** The request goes through and the stored history keeps the bad block; the next provider, model switch or replay fails again. Project before persistence; keep the adapter guard for old history only.
- **Treating "unknown" as "omit" or as "raw JSON".** Omitting hides content; stringifying a block of unknown type can put megabytes of base64 into context. Use a marker naming the type.
- **Discarding `isError`.** Server failures arrive as successes and the model plans on them.
- **Reading `file://` links from the harness's disk.** A server-chosen path read with the harness's privileges. Links stay links.
- **Re-sending a `tools/call` after a dropped modern stream.** The first one may have run. Return *outcome unknown* unless the tool is declared safe to repeat.
- **Probing an older stdio server with methods it doesn't know, on every launch.** Remember the verdict; let operators pin.
- **Falling back to legacy on a recognized modern error.** `-32022` means "pick another modern version", not "this server is old".
- **Letting the reviewer model, or an unattended run, answer an elicitation.** It is a question for a person. With no person present, fail the call.
- **Honoring `sampling` requests from third-party servers.** A deprecated feature that spends the harness's model budget on a prompt written by the server.
- **Rebuilding the tool block on every list refetch.** TTL expiry is a reason to fetch, not to change the prompt; compare the sorted, filtered catalog first.
- **Sharing a `cacheScope: "private"` result across tenants.** Private means this caller.
- **Validating `structuredContent` as an object.** Modern servers may return arrays, `null` or scalars.
- **Failing a request because one MCP tool's schema is undeclarable.** Demote that tool to programs-only and keep the rest.

---

## Cross-references

- [extensibility](./README.md) — MCP as client and server, deterministic catalog sort, session-level MCP rejected on the external bridge.
- [result-formatting](../../core/tool-system/result-formatting.md) — the result's three channels, spill, image sanitization, deterministic rendering.
- [schema-and-registration](../../core/tool-system/schema-and-registration.md) — MCP passthrough schemas, origin names, `callers`.
- [deferred-tools](../../core/tool-system/deferred-tools.md) — MCP tools deferred by default; byte-stable directory; untrusted server text in the prompt.
- [code-mode](../../core/tool-system/code-mode.md) — programs receive raw results; programs-only tools.
- [approval-ux](../../surfaces/interface/approval-ux.md) and [automated-approvals](../../core/tool-system/automated-approvals.md) — where an elicitation goes, and why the reviewer never answers one.
- [input-provenance](../../surfaces/triggers/input-provenance.md) — wrapping untrusted external content.
- [multi-tenant-deployment](../../core/multi-tenant-deployment.md) — per-principal caches.
- [secrets](../../backends/secrets/README.md) — credentials and handles out of model context and logs.
- [observability](../observability/README.md) — where server logs and projection counters go.
