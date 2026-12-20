# Placement and Devices

> The rest of this template assumes a **single-user Gateway**, and says little about *where* the user is. In practice one person reaches the harness from several devices: a laptop, a phone, a desktop that holds the repos, maybe a tablet or a watch. This page covers that shape: one owner, many devices, one always-on Gateway. Other principals still exist (channel senders, webhook sources, delegates) at the trust levels the rest of the template gives them. What there is only one of is the *owner*. It is the counterpart to [multi-tenant-deployment.md](./multi-tenant-deployment.md). That page pushes isolation *out* of the inner ring. This one brings device **placement** *in*.

## TL;DR

For one user with several devices, keep **one central Gateway** as the system of record, the scheduler and the place every run executes. Turn **every device into a capability host** as well as a surface. A device enrolls with its own key. At connect it advertises what only it can offer: tools, workspaces, display targets, on-device models, sensors. Those capabilities register into the three Pools as one more transport adapter, `device:{id}`. The connection becomes two-way, so the Gateway can call into a device as easily as a device calls into the Gateway. Two new signals cross the wire: **presence** (which devices are reachable) and **attention** (which device the user is on right now). Attention steers approval delivery, notifications and output shape. It is never authorization. The agent loop does **not** move to the edge. Moving it buys almost nothing (model latency dominates) and costs a run lease, byte-identical prompt assembly on every host, and provider credentials on every device. The sharp new problem is a **device-hosted tool call that crosses a disconnect**. It needs a device-side journal and a reconnect handshake, so a side-effecting call runs at most once and the model can tell "never ran" from "outcome unknown". Fully local or offline use is a **separate instance**, not a mode of this one.

## First, decide which problem you have

| Situation | What it needs | Where it's covered |
|---|---|---|
| **One user, one device** | Embedded mode: Gateway and surface in one process | [library-vs-server-boundary.md](./library-vs-server-boundary.md), [communication-layer § Embedded mode](./communication-layer/README.md#embedded-mode) |
| **One user, many devices, one Gateway** | Per-device identity, presence and attention, devices as capability hosts, disconnect-safe device calls | **This page** |
| **One user, private local-only or offline work** | A separate instance on the device, with its own conversations and memory | This page, [§ Alternatives](#a-separate-instance-per-device) |
| **Several users, one trusted org** | Per-user ownership and authorization | [multi-tenant-deployment.md](./multi-tenant-deployment.md) |
| **Mutually untrusting tenants** | Instance-per-tenant | [multi-tenant-deployment.md](./multi-tenant-deployment.md) |

The rows compose. A multi-user deployment still has users with several devices, and everything here applies per user. But the single-user, multi-device row is the one most personal harnesses actually live in. Designing for it directly removes a lot of tenancy machinery that such a harness never needed.

## Roles, not machines

"Server" and "client" bundle together responsibilities that come apart cleanly once devices are first-class. Name the roles:

| Role | Cardinality | What it owns | Recommended home |
|---|---|---|---|
| **Sequencer** | Exactly one | The system of record: conversation logs, the catalog, memory, registries, approvals, park records. The single writer that orders everything. | Gateway |
| **Scheduler** | Exactly one | Work that must happen while every device sleeps: cron and scheduled triggers, webhook ingest, parked-run deadlines, memory consolidation | Gateway |
| **Runner** | One per run | Hosts the [Agent Runtime](./agent-runtime/README.md) for a run: assembly, model calls through the Pool, dispatch | Gateway |
| **Capability host** | Every device | Tools, workspaces, display targets, on-device models and sensors that exist only on that hardware | Each device (the Gateway host is one too) |
| **Surface** | Every device | Rendering, input, approvals, notifications | Each device |

The recommendation puts the first three roles on the Gateway and gives every device the last two. Under the usual client/server reading, a device held only the Surface role. **Capability host** is the role this page adds.

The Gateway is a role, not a machine class. It can be a cloud VM, or a small always-on machine at home. When the Gateway shares a process with one surface (a desktop app that hosts the Gateway), that surface reaches it through [embedded mode](./communication-layer/README.md#embedded-mode), and the desktop's own capabilities register through the same device adapter as any other device. They are not wired in specially. One code path for "a device's tools" covers both the local and the remote case.

This is not a ninth inner-ring layer. Placement is a property that the existing layers carry: a tool has a host, a workspace has a device, a model offering has a location.

## Recommendation

### A device is an identity, not a user

Authenticate **user + device** on every connection. Each device enrolls once and gets its own key:

```ts
type DeviceRecord = {
  deviceId: string
  name: string                        // "Studio Mac", "Phone"
  class: "desktop" | "laptop" | "phone" | "tablet" | "watch" | "server"
  principal: string                   // whose device this is: the principal it signs in as, known before its first sign-in
  publicKey: string                   // "ed25519:<key>" or "p256:<key>"; the private key stays on the device, and
                                      // nothing else is a device credential. P-256 is allowed because hardware key
                                      // stores (secure enclaves) often hold only P-256 keys
  enrolledAt: number
  lastSeenAt?: number
  revokedAt?: number
  grants: DeviceGrants
}

type DeviceGrants = {
  hostCapabilities: boolean           // may this device register tools / models / display targets?
  approvalCeiling?: RiskClass         // highest risk class this device may approve; absent = may not approve
  stepUpAbove?: RiskClass             // above this, approval needs local user verification on the device
  surfaceOnly?: boolean               // e.g. a watch: render and notify, never approve or host
}
```

`RiskClass` is the ordered `read < write < execute < elevated` scale defined in [permissions § Risk class](./tool-system/permissions.md#risk-class-who-may-answer-an-ask). Grants are set at enrollment from a per-class default, which the confirming device may narrow but never widen beyond its own grants:

| Device class | `hostCapabilities` | `approvalCeiling` | `stepUpAbove` | Why |
|---|---|---|---|---|
| `desktop`, `laptop` | yes | `elevated` | `execute` | A machine the owner works at. Elevated approvals need a fresh local verification. |
| `phone`, `tablet` | yes | `execute` | `write` | Easy to answer, easy to lose. Running code needs local verification; escaping the sandbox is never approved from here. |
| `watch` | no (`surfaceOnly`) | none | n/a | Glanceable. It renders and notifies, and a tap is too easy to make by accident. |
| `server` | yes | none | n/a | Nobody sits at it, so it hosts capabilities but never answers an approval. |

These are defaults, not limits on what an owner may configure.

- **Enrollment** starts from a device that is already trusted. It shows a short-lived pairing code or QR; the new device presents it with its public key; the trusted device confirms. Never enroll on credentials alone, because a leaked password would then mint a permanent device.
- **The first device bootstraps from the Gateway host.** Before any device exists, the root of trust is local access to the machine running the Gateway: its embedded surface, or a one-time enrollment code that the Gateway prints to its own console or writes to a file readable only by its OS user. The code is single-use and short-lived. The bootstrap path closes once one device is enrolled, and reopens only by an operator action on the Gateway host (the recovery path when every device is lost). It is never reachable over the network.
- **Revocation is per device** and immediate. It ends the device's sessions (see [runs § Requester authority](./conversation-manager/runs.md#requester-authority-captured-at-open-checked-at-resume), "device removed"). It refuses the device's pending signals, which includes approvals in flight from it. It closes the device's capabilities in every Pool, and its in-flight hosted calls resolve as described [below](#device-hosted-calls-at-most-once-across-disconnects). A lost phone costs one revocation, not a password change and a re-login on everything else.
- **Revocation also stops work the device started.** A run records the authority it was requested under, and a continuation, a parked-run wake or a restart resume re-checks it ([runs § Requester authority](./conversation-manager/runs.md#requester-authority-captured-at-open-checked-at-resume)). A long job started from a phone that is then revoked is refused at its next resume point, and its queued inputs are withdrawn. This is the right default for a *lost* device. For planned retirement (replacing a phone), the surface should list the device's open and parked runs before revoking, so the user can let them finish or restart them from another device. Revocation does not move a run to a different device's authority.
- **Approval authority is per device.** The [permission gate](./tool-system/permissions.md) already asks whether a principal has approval authority over a call. Add the device to that question: compare the call's risk class with the answering device's `approvalCeiling` and `stepUpAbove`. The decision envelope records which device approved, so the trail answers "approved from where".
- **A step-up proof covers one answer.** Above `stepUpAbove`, the device verifies the user locally (biometric or passcode) and signs `{approvalId, decision, nonce}` with its device key, where the nonce came with the approval card. The proof is single-use, bound to that approval and decision, and valid for at most **5 minutes** after the local verification. A verification never carries over to a second approval, however close in time.

### Presence and attention

Two new resources, each served with reconcile-and-watch like any other:

- **`devices/registry`** (state): the enrolled devices with presence (`online`, `backgrounded`, `offline` plus `lastSeenAt`) and a summary of the capabilities each currently offers. Device presence is derived from the Communication Layer's existing client-presence map ([interface § Liveness](../surfaces/interface/README.md)): each live connection is a client instance, and a device is online when any of its instances is. There is one presence mechanism, viewed at two grains, not two mechanisms.
- **`attention`** (state): which device the user is most plausibly on. Surfaces report foreground/background transitions, idle time, and coarse platform signals (screen locked, focus mode). The Gateway derives the current attended device, with decay, so a laptop left open overnight stops counting. Default decay: a device stops being attended **5 minutes** after its last reported interaction, and at once when it reports locked or backgrounded. When no device is attended, routing treats all eligible devices alike.

Attention is a **routing hint**:

- **Approvals** go to the attended device first. After **15 seconds** (default) with no answer, they fan out to every device whose grant can decide them. The exclusive window is skipped when the attended device's grant can't decide this approval, or when nothing is attended. All of them carry the same durable approval id, so the first valid answer wins and the others go stale cleanly ([approval UX](../surfaces/interface/approval-ux.md)).
- **Notifications** for completed background work, parked-run wakes and trigger results follow attention instead of buzzing every device. News is what the owner didn't just watch happen: the end of a run that a trigger or a background task started, and a run carrying on after a long wait (a minute or more) on something other than the person being notified. The end of a run the owner started by hand on the attended device isn't news. With no device connected, a notification goes to the host's push channel if one is configured.
- **Output shape.** The attended device's class reaches the model as a per-turn context resource ([§ Stable declarations](#stable-declarations-typed-unavailability)), so a reply read on a watch can be short.

Attention never grants anything. Which device is attended doesn't change who may approve, see or do anything. A spoofed attention signal should, at worst, send a notification to the wrong screen.

### Two-way sessions: devices serve as well as subscribe

The [Communication Layer](./communication-layer/README.md) gains a **reverse RPC** direction on the same connection ([communication-layer § Device sessions and outbound invoke](./communication-layer/README.md#device-sessions-and-outbound-invoke)). The Gateway sends `invoke` requests to a device (tool calls, model inference, display actions for [computer use](../backends/computer-use/README.md)), and the device answers with results on the same correlation ids. Nothing new is opened: no inbound port on the phone, no second socket. The device's existing outbound connection carries both directions.

At connect (and on change), a capability-hosting device publishes a **capability manifest**: the tools it hosts, with schemas; the workspaces it exposes, by root; its display targets; its on-device model offerings. The Gateway registers each entry into its Pool behind the `device:{id}` transport adapter. The adapter does not own a connection: the Communication Layer owns device sessions and exposes an outbound `invoke` call, and the adapter is a backend that uses it. That keeps the Communication Layer the only *inbound* door ([core § The inner ring](./README.md#the-inner-ring)) and makes the adapter's dependency on it an explicit edge ([layer-dependencies.md](./layer-dependencies.md)). That is the same slot that MCP servers, remote sub-agents and provider adapters already use, and the three-Pool symmetry is what makes this cheap. Device-hosted tools pass through the same permission gate, budgets, result formatting and observability as every other tool. No device path skips the gate.

### Placement is part of the address

Anything a device hosts is addressed *with* its device:

- **Workspaces are `(deviceId, root)`.** A path without a device is ambiguous the moment two machines exist. The Gateway's own disk is the reserved device id `gateway`, the same name tool placement uses (`host: "gateway"`). It is never enrolled and has no key. The reference is `WorkspaceRef` ([conversation-manager § Workspace](./conversation-manager/README.md#workspace)), and a workspace on a user device is *device-canonical* in the execution-environment sense. Recording the device turns the ambient-`cwd` problem ([library-vs-server-boundary § inventory](./library-vs-server-boundary.md#the-inventory-implicit-library-state)) into an explicit, checkable property of the conversation ([execution environments](../backends/execution-environments/README.md)).
- **Tool registry entries carry placement**: `host: "gateway"`, `host: { device: id }`, or `host: { selector }` (e.g. "the device that holds workspace W"). The dispatcher resolves the host *before* the gate runs, so the approval card can say where the command will run.
- **Model offerings carry location.** A device's on-device models join the [Model Pool](./model-pool/README.md) as ordinary offerings whose availability follows presence. Where a role is `locality: "local-only"` ([model classes](./model-pool/model-classes.md)), configuration must say which hosts count as local: the user's own hardware (enrolled devices, and the Gateway host when the user runs it) versus anything a vendor runs. The Pool still fails closed when no local candidate is online.

**Never fall back across hosts silently.** If the Mac is offline, a `read_file` against `(mac, ~/code/app)` must not quietly run on the Gateway's filesystem. A different host is a different machine, so that fallback returns a wrong answer that looks right. Cross-host fallback happens only when the tool declares that its hosts are interchangeable (a stateless web fetch, a calculator).

### Stable declarations, typed unavailability

Devices come and go every few minutes. The model's tool list must not follow them:

- **Keep declarations stable.** The tool list is pinned for a prompt series ([cache-aware operations § the stability contract](./context-engine/cache-aware-operations.md#the-stability-contract)), so every add or remove has to go out as an in-history tool update, or else break the cache. A laptop that sleeps and wakes every few minutes would fill the transcript with add/remove notices and teach the model a tool list that flickers. Declare a device's tools for as long as the device is enrolled and the conversation's mode allows them. Use [deferred loading](./tool-system/deferred-tools.md) when there are many.
- **Unavailability is a result, not an absence.** A call to an offline host returns a typed result:

```ts
type HostUnavailable = {
  kind: "host_unavailable"
  deviceId: string
  lastSeenAt?: number
  dispatched: false          // the Gateway never sent the call to the device; nothing ran
  retryable: true
}
```

- **Tell the model before it tries.** A one-line availability note ("Studio Mac offline since 21:10; Phone online") goes in the per-turn context, below the cache boundary, so the model can choose not to plan around a sleeping machine.

### Device-hosted calls: at-most-once across disconnects

This is the one genuinely new correctness problem. The Gateway sends `run_shell` to the laptop, the laptop runs it, and the connection drops before the result arrives. A naive retry after reconnect runs the command twice. A naive give-up tells the model it failed when it actually succeeded.

The protocol has three parts.

**1. The device journals before it acts.** On receiving `invoke {callId, tool, args, deadline}`, the device durably records `received(callId)`, then sends `ack(callId)`, then executes. It records `completed(callId, result)` *before* replying. Because receipt is journaled before anything else, an empty journal entry after reconnect proves the call never arrived. The `callId` is minted by the Gateway when the call is first dispatched, unique within the conversation (for example `<conversation>/<run>/<tool_use id>/<random>`), and stored with the call, so it is stable across reconnects and restarts. Don't use the bare `tool_use` id: some models reuse those within a conversation, and a reused id would match an old journal entry. Journal entries are kept until the Gateway acknowledges that the result is committed to the log, and no longer.

**2. The Gateway parks the call across the gap.** If the connection drops while a device call is in flight, the call [parks](./conversation-manager/runs.md#parked-runs-durable-waits). It waits on signal key `device-result:{callId}`, with a deadline from the tool's `hostGrace` (seconds for interactive tools, longer for long jobs). The run holds nothing while parked, survives a Gateway restart like any park, and honors `onInput` so a new user message can supersede a wait that isn't worth keeping.

**3. Reconnect reconciles before it accepts new work.** On reconnect, the device sends `reconcile` with the state of every call the Gateway lists as in flight for it:

| Device journal says | Gateway does |
|---|---|
| `completed(result)` | Delivers the result as the park's signal; the call wakes with the real result. Nothing reruns. |
| `received`, still running | Keeps waiting; the deadline still applies |
| `received`, no result, process restarted since | Result `interrupted` with `outcomeUnknown: true` |
| No record | The call never reached the device. Redispatch if the tool declares `replay: "safe"`; otherwise `host_unavailable` with `dispatched: false`. |

The device accepts new `invoke`s only after `reconcile` completes, so old and new calls never interleave.

If the grace deadline passes with no reconnect, the call resolves as one of two **different** results, decided by what the Gateway *knows*:

- **`host_unavailable` with `dispatched: false`** only when the Gateway never sent the invoke: the device had no live connection at dispatch time, or the write failed before it left the Gateway. Nothing ran, so retrying is safe.
- **`interrupted` with `outcomeUnknown: true`** in every other case. That includes an invoke that was sent but never acknowledged: the device may have received it, journaled it, run it and sent an acknowledgment that was lost as the connection dropped. A missing acknowledgment is not evidence that nothing ran. Only the device's journal is, and it isn't reachable until reconnect.

The model must see the difference, because "check before retrying" and "just retry" are different next steps for a `git push`.

**A late reconcile still reports.** If the device reconnects after the call already resolved as `outcomeUnknown`, the journal now knows the answer. The Gateway doesn't rewrite the committed `tool_result`. It appends a late-outcome entry to the conversation ("call X, reported as unknown, did complete: …" or "never arrived"), which is projected to the model on its next turn and shown to the user, and acknowledges the journal entry so the device can drop it.

The rules for tool authors are the ones [parked runs](./conversation-manager/runs.md#parked-runs-durable-waits) already set: memoize an idempotency key for external work before starting it, declare `replay: "safe"` only when a rerun finds the same work, and provide `cancel`.

### Surfaces through brief outages

Short network outages are a surface concern. The loop isn't involved:

- **Outbox.** Messages sent while disconnected are queued on the device and shown as *queued*, each with a client-generated request id. On reconnect they are submitted in order, and [request-id deduplication](./conversation-manager/runs.md#request-ids-deduplicate-submissions-across-restarts) guarantees a retry never posts twice. Order is kept per conversation: a busy conversation doesn't hold up another's messages. Queued approval answers go first, because a queued message may itself wait for the run an answer unblocks. Messages go out with `If-Match: *` ([runs § appendInput](./conversation-manager/runs.md#post-conversationsidmessages--appendinput)), since they were composed without a live view, so each is appended after whatever was said meanwhile.
- **Snapshot plus cursor.** The device keeps its last reconciled state for each conversation it shows, so the transcript stays readable offline. On reconnect it resumes from its per-topic seq within the replay window, and re-snapshots beyond it ([communication-layer § Sequence numbers and replay window](./communication-layer/README.md#sequence-numbers-and-replay-window)).
- **No offline approvals.** An approval tapped while disconnected is queued like any other request. It may arrive after the ask expired, or after another device already answered. The signal then returns `closed` or `duplicate`, and the surface must say so. A surface never shows an approval as granted until the Gateway confirms it.

Everything on the device is a cache or an outbox. Devices never write the Gateway's memory store, never append to the log directly and never run turns. (Memory files that live *in a repo on the device* are a different thing: the runner reads and writes them through the device's tools, like any other file in that workspace.)

### Per-layer changes

| Layer / tier | Change |
|---|---|
| [Communication Layer](./communication-layer/README.md) | User + device authentication on connect; `devices/registry` and `attention` topics; reverse RPC; capability manifests; the `reconcile` handshake |
| [Conversation Manager](./conversation-manager/README.md) | None to the single-writer model. Conversations were already addressable from any number of clients (see the single-client-lock anti-pattern). Park keys for device results. |
| [Agent Runtime](./agent-runtime/README.md) | None. It stays on the Gateway. |
| [Tool System](./tool-system/README.md) | Placement on registry entries; the `device:{id}` transport adapter; host resolution before the gate; per-device approval authority; `host_unavailable` / `outcomeUnknown` results |
| [Model Pool](./model-pool/README.md) | Device-hosted offerings whose availability tracks presence; an explicit definition of which hosts satisfy `local-only` |
| [Sub-Agent Pool](./sub-agent-pool/README.md) | Device-hosted delegates (an agent running against a workspace on the user's desktop) over the same adapter |
| [Context Engine](./context-engine/README.md) | Device facts (attended device, its class, host availability) as a per-turn resource below the cache boundary. Instruction files for a device-held workspace arrive from that device as a content-hashed set, scanned on the Gateway side. |
| [Memory](./memory/README.md) | One store, on the Gateway, keyed by **project id** rather than path, so clones of a repo on two machines share memory. Instruction-file discovery runs on the host that holds the workspace; memory files that live in the repo are read and written through that host's tools and go stale, not missing, while it is offline ([memory § Project identity and remote workspaces](./memory/memory.md#project-identity-and-remote-workspaces)). |
| [Triggers](../surfaces/triggers/README.md) | Device-originated sources (file events in a device workspace, location, focus changes) arrive as trust-classified envelopes from an enrolled device. Scheduling stays on the Gateway. |
| [Persistence](../backends/persistence/README.md) | Device records and the project table in the catalog; `WorkspaceRef` instead of a bare `cwd`; the device-side call journal |
| [Execution environments](../backends/execution-environments/README.md) | Workspace = `(deviceId, root)`; *device-canonical* as a fourth workspace model; the elevated-exec escape path `device:<id>` replaces a separately paired node host |
| [Computer use](../backends/computer-use/README.md) | A device's display targets (its own screen) ride its session instead of a separate pairing channel. Automating a phone from another host through a debug bridge remains a separate *paired-device* target type. |
| [Secrets](../backends/secrets/README.md) | Provider and connector credentials stay on the Gateway. A device holds its device key, and its own tools use its own local keychain. |
| [Observability](../cross-cutting/observability/README.md) | `deviceId` on every span and decision; per-device availability and call latency |

### What this lets a single-user harness drop

With one owner, the owner axis that multi-user tenancy adds to memory paths, cache keys, budgets and registry snapshots ([multi-tenant-deployment.md](./multi-tenant-deployment.md)) has nothing to separate. Keep connection auth and per-topic authorization. Treat a per-user ownership mode as an optional deployment feature, not something every layer must carry. The device axis takes its place, and it is much smaller: it decides who may *approve* and where things *run*, not who may *see* what.

## Alternatives

### Thin clients only

Devices are surfaces and nothing else. Everything runs on the Gateway host.

**When this works:** the user's only device-local need is to read and approve, and every capability (tools, workspaces, models) lives on the Gateway host.

**Why not as default:** it can't reach the things that make a personal agent personal: the repo on the desktop, the phone's calendar and location, a screen to drive. Teams that start here bolt on a separate "node host" or companion-app channel per capability. Each one comes with its own pairing, its own auth and its own half of a permission story. The capability-host role is that idea done once.

### A placeable runner with a run lease

Any capable device may host the loop for a run. It holds a lease so only one host writes at a time, and hands the run off at turn boundaries. The Gateway stays the sequencer.

**When this works:** genuine offline inference with on-device models, or latency-critical loops on local models where the round trip to the Gateway dominates.

**Why not as default:** it buys little for cloud models, where provider latency dwarfs the hop to the Gateway. It costs a lease protocol and handoff, plus byte-identical prompt assembly on every host, or the prompt cache breaks on every move. It needs provider credentials on every device, and memory and context resources available at the edge. If the need is "works with no network", the next alternative is simpler.

### A separate instance per device

The whole stack runs on the device in embedded mode, with its own conversations, memory and registries. It shares nothing with the Gateway.

**When this works:** local-only and private work, and fully offline use. This is the recommended answer for both. Isolation holds by construction, which is the same argument [multi-tenant-deployment.md](./multi-tenant-deployment.md) makes for tenants, applied to the private you.

**What to watch:** two instances don't share memory, and nothing should make them. If moving a conversation between instances is ever needed, make it an explicit export/import that the user starts, never background sync.

### Peer-to-peer replication

Devices replicate conversation logs and memory to each other (CRDTs or similar) with no central sequencer.

**When this works:** collaborative editing by several people at once, where concurrent writes are the normal case.

**Why not here:** with one user, concurrent writes to one conversation are rare, and the existing [pending-input queue](./conversation-manager/runs.md#the-pending-input-queue) already orders them. Leaderless replication buys conflict resolution that a one-user harness almost never needs. It loses the one property that keeps everything else simple: a single, durable order. Scheduled work still needs an always-on host, so the server doesn't go away either.

## Anti-patterns

- **Device equals user.** One credential shared by every device means a lost phone forces a global password reset. It also means nothing can say which device approved a call. Per-device keys and grants from the start.
- **The tool list follows presence.** Adding and removing tools as devices connect turns every sleep and wake into an in-history tool update (or a cache break), and teaches the model tools that come and go. Stable declarations, typed unavailability.
- **Silent cross-host fallback.** Running a device-addressed tool on whichever host is up returns answers about the wrong machine, and they look correct. Fallback happens only between hosts the tool declares interchangeable.
- **Blind retry after reconnect.** Re-sending in-flight device calls when the socket comes back runs side effects twice. Journal on the device, reconcile on reconnect, redispatch only what never arrived.
- **Collapsing "never ran" and "may have run".** One `failed` result for both sends the model straight into a duplicate deploy. `dispatched: false` and `outcomeUnknown: true` are different facts.
- **Attention as authorization.** "The user is on the phone, so the phone may approve" turns a UI hint into a trust decision. Approval authority comes from the device's grants. Attention only decides where the card shows up first.
- **Offline approvals shown as granted.** A queued tap is a request, not a decision. Show it as pending until the Gateway confirms it.
- **Device facts in the system prompt.** "User is on: Phone" above the cache boundary invalidates the cache every time the user picks up another device. Per-turn context, below the boundary.
- **Moving the loop to the edge "because it's closer".** The loop's cost is the model call, not the hop to the Gateway. Placement work pays off for capabilities, not for the runner.
- **Credentials on every device.** Provider keys copied to phones multiply the exposure for no gain while the runner is on the Gateway. Devices hold one device key.
- **Enrollment by password alone.** Anyone holding the password can mint a permanent, trusted device. Enroll from an already-trusted device with a short-lived code.
- **A separate pairing channel per capability.** One channel for computer use, another for remote exec, a third for notifications, each with its own auth. One device session, one manifest, one adapter.

## References

- [core/README.md](./README.md): the single-user Gateway assumption and the three-Pool pattern this page relies on
- [library-vs-server-boundary.md](./library-vs-server-boundary.md): ids, envelopes and workspace canonicality, which device placement depends on
- [multi-tenant-deployment.md](./multi-tenant-deployment.md): the sibling page for the many-owners axis; instance-per-tenant reused here for local-only instances
- [communication-layer/README.md](./communication-layer/README.md): connection auth, topics, reconcile-and-watch, seq and replay, embedded mode
- [conversation-manager/runs.md](./conversation-manager/runs.md): parked runs, signals, request-id deduplication, requester authority and revocation
- [tool-system/permissions.md](./tool-system/permissions.md): approval authority, asks as parks, durable approval ids
- [tool-system/deferred-tools.md](./tool-system/deferred-tools.md): keeping many device tools declared without bloating the prompt
- [context-engine/cache-aware-operations.md](./context-engine/cache-aware-operations.md): the stability contract that makes presence-driven tool lists and device facts above the boundary expensive
- [model-pool/model-classes.md](./model-pool/model-classes.md): locality as a hard filter; on-device offerings
- [surfaces/interface/approval-ux.md](../surfaces/interface/approval-ux.md): approval cards, delivery and the decision vocabulary
- [backends/execution-environments/README.md](../backends/execution-environments/README.md): exec targets and workspace canonicality
- [backends/computer-use/README.md](../backends/computer-use/README.md): paired-device display targets
- [backends/secrets/README.md](../backends/secrets/README.md): where credentials live
