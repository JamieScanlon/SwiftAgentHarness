# Steering and `continue`: spec notes

This covers steering, the pending-input queue and `continue`, which close gap G1. The spec is
`harness-template/core/conversation-manager/runs.md`, plus the agent-runtime, tool-system, communication-layer,
modes and sub-agent-pool sections it links to. This document lists two things for review: where the Swift
implementation knowingly departs from the spec, and gaps in the spec itself that came up while implementing it.

## What landed

| Area | Where |
|---|---|
| Admission modes `steer` / `followup` / `reject`, the six steer conditions, `steerFallback` | `InputAdmissionCoordinator.admit` |
| Durable pending queue in catalog `state_meta`, `maxPending`, `Idempotency-Key` | `PendingInputQueueStore`, `InputAdmissionCoordinator` |
| Inbound guardrails at admission for input that would queue | `appendInput` (`needsScreening` → screen → re-admit) |
| Three steering boundaries; a pending steer overrides a natural stop | `TurnLoop.runIterations` (top-of-iteration delivery, natural-stop override) |
| Atomic close: `drainSteering(closeIfEmpty:)` / `closeSteering` | `RuntimeSteeringPort`, `TurnLoop.run` |
| Serial-batch skip, pinned steers, `tool.callCompleted` `outcome: "skipped"` | `TurnLoop` serial dispatch |
| End-of-run dispositions (completed / bounded / cancelled / errored / archived / suspended) | `InputAdmissionCoordinator.runEnded`, lifecycle hooks |
| `continue`: `run_continued` marker, interrupted results, held steers at the first boundary, chain authority, run-option inheritance | `AgentRuntimeSessionService+Continue` |
| Run fields `openedBy`, `continuesRunId`, `steeredInputCount`, `skippedToolCallCount` | `TranscriptRunDerivation` |
| `input.*` events, `pendingInputs` on the state topic | `publishInputQueueEvent`, `ConversationStateSnapshotBuilder` |
| Mode field `runtime.acceptsSteering` | `ModeRegistryService`, `admissionRunTraits` |
| Startup orphan hold | `ConversationStartupService` |
| HTTP: `POST /messages`, `GET` / `DELETE /inputs`, cancel `pending` | `APIInputAdmissionHTTP`; `openapi/openapi.yaml` 1.39.0, `openapi/asyncapi.yaml` 1.2.0 |

## Deliberate departures from the spec

1. **`run_continued` payload layout.** The spec nests `runId`, `continuesRunId` and `requestedBy` under
   `metadata`. Swift writes them flat on the marker payload, beside `customType`, like the other run lifecycle
   markers (`run_cancelled`, `run_errored`, …). The marker also carries its own `id`, which becomes the run's
   `firstMessageId` and the `messageId` in the `201` response. Custom transcript rows don't otherwise expose an id
   that clients can anchor on.

2. **Approval supersede isn't implemented.** The spec lets a steer from a principal with approval authority
   resolve a call parked on approval as `superseded`. Swift has no in-loop parked-approval state for the steering
   path. An exec approval waits inside the tool's own execution, so from the loop's point of view that call has
   already started. Under `runtime.stopOnApprovalRequest` the run ends instead of parking. Either way, a steer
   waits for the decision, which is what the spec prescribes for a steer from someone without approval authority.

3. **No sub-agent auto-resume.** The sub-agent pool spec says auto-resume sends `continue`. Swift has no
   auto-resume, so nothing sends one. `SubAgentPool/README.md` notes the contract for when it lands.

4. **Steer condition 5 (content check) doesn't consult the model.** `InputAdmissionRunTraits.acceptsImages` is
   always `true`. The harness has no admission-time capability probe for the run's model, so an image steer is
   not refused there. Image handling falls back to the attachment pipeline at delivery.

5. **Trust vocabulary.** The spec orders `owner > user > channel-trusted > channel-untrusted` and leaves out
   `trigger`. Swift maps its persisted trust strings onto that order in `InputTrustRank.resolve`:
   - an affirmative ownership verdict is `owner`
   - absent, `direct_user_entry`, `user-direct` and `system` are `user`
   - `known-party` is `channel-trusted`
   - `unknown-party` and any unrecognized value are `channel-untrusted`
   - `automation`, `scripted` and `user-deferred` are trigger-class

   There is no `delegate` rank. Sub-agent runs aren't admission targets here.

6. **Principal.** A principal is `account:<uuid>` for an authenticated owner account, `sender:<id>` for a
   channel sender, and otherwise the local caller (`local`).

7. **Wire field names.** The request body keeps the existing `ChatRequest` names: `message` (the spec's
   `content`) and `inputTrust` (the spec's `trustClass`). `GET /inputs` reports `trustClass` as the persisted raw
   trust string, or `user` when it is absent. `runOptions.model` is a model slug.

8. **Unknown chain opener.** A run's chain opener is remembered in memory and in the durable queue record (the
   last 16 runs per conversation). If it's unknown, for example for a run from before this feature or one that
   has aged out, `continue` treats the local principal as the opener. Only the local caller or an owner can then
   continue that run.

9. **`continue` ignores `runOptions.maxIterations`.** The spec lets the caller override the model and narrow the
   tool whitelist, and says run options are otherwise inherited. Swift inherits the resumed run's
   `maxIterations` and silently drops a caller-supplied one rather than rejecting the request.

## Spec gaps and inconsistencies

1. **No error code for a blocked input at admission.** runs.md says inbound screening runs at admission "so input
   that would be blocked is refused at admission rather than queued". The error list for `POST /messages`
   defines no code for that refusal. Swift returns **`422 InputBlocked`** with `guardrailIds`. Input that would
   start a run immediately is still screened at run start and answered with the blocked-guardrail reply, as
   before, because that path already never saves the message. The spec should name the code and say whether the
   start path should use it too.

2. **Unknown chain opener.** The authority rule ("only that principal or an owner") doesn't say what happens when
   the chain's original opener can't be determined. Swift's answer is item 8 above.

3. **`requestedBy` vs the opener's principal.** `run_continued.requestedBy` records who sent the `continue`. The
   continued run acts as the chain opener. The spec doesn't say which principal later `continue`s of the
   continued run should check against. Swift keeps the original chain opener through the whole chain.

4. **Iteration cap on `continue`.** The spec lists what a caller may override (the model) and narrow (tools), but
   doesn't say whether a `continue` carrying `maxIterations` is rejected or ignored. Swift ignores it (item 9).

5. **Screening twice.** "Nothing gets uploaded or screened twice" conflicts with the followup drain rule that
   "starting a followup goes through every gate a fresh `appendInput` would". Swift reads gates as lifecycle,
   budgets and lane admission, and doesn't re-run inbound guardrails on a queued input at delivery. The spec
   should list which gates the drain re-runs.
