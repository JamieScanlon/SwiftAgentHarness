# SwiftAgentKit change request: an MCP client for both protocol eras

**Date Created:** 2026-12-12
**Date Updated:** 2026-12-17
**Classification:** Temporary (change request; everything asked for is delivered)

**From:** SwiftAgentHarness
**For:** the SwiftAgentKit maintainers (`SwiftAgentKitMCP`, `SwiftAgentKitOrchestrator`)
**Against:** SwiftAgentKit 0.26.0 (`6a5c5b6`), swift-sdk (`MCP`) 0.12.1

## Status

Delivered in SwiftAgentKit 0.27.0 (`6ea2106`) and in `1d4d577` after it, which this repository requires. The twelve
items came with `b171615`, the first four follow-ups with `ab0b9bb` (the MCP code of 0.27.0), the last two with
`1d4d577`. "Live" means tests in this repository ran it
against a stdio process or a localhost HTTP server (`MCPLiveConnectionTests`). "Kit" means SwiftAgentKit's own tests
cover it, which we ran at `ab0b9bb`: 288 passed. Nothing was run against a third-party MCP server.

| Item | Verified | Notes |
|---|---|---|
| R1 connection record | Live | era, version, source and the `protocol` setting |
| R2 era detection | Live | both transports, pins, remembered and outdated eras, `404`, `503` and `-32022`. `401`: Kit only |
| R3 modern wire | Live | headers, `_meta`, `subscriptions/listen`, reopening. `-32021`: Kit only. `-32020`: read only |
| R4 raw calls | Live | unknown and broken blocks, nulls, the error flag, `requestState` byte for byte over a new connection |
| R5 no re-send | Live | dropped streams in both eras, `502`, a process that quits, a timeout and reconnect, a failed reconnect. Sign-in renewal: Kit only |
| R6 input requests | Live | modern rounds across a restart, a legacy question refused. Cancelling a handler: Kit only |
| R7 catalog freshness | Live | pages, `ttlMs`, scope, list changes in both eras over stdio. Resources: Kit only. Prompts: read only |
| R8 logging | Live | asked for only when wanted, never in results. Delivery to the handler: Kit only |
| R9 tool definitions | Live | raw schema with `$ref` and `$defs`, annotations. `outputSchema`: Kit only |
| R10 null | Live | in arguments, schemas and `structuredContent` |
| R11 authorization | Kit | no sign-in was run from this repository |
| R12 dispatch | Live | `mcpToolDispatch: .host`, through the whole runtime |

### Follow-ups, closed in 0.27.0

All four were verified live.

| Follow-up | In SwiftAgentKit | In the harness |
|---|---|---|
| A failed reconnect lost the server | `reconnectClient(named:)` works for every configured server, also one that never connected; reconnects at the same time share one attempt | lost servers are connected again when they are needed |
| `listTools(cursor:)` had no time limit | `timeout`, by default the `connectionTimeout`; `MCPRequestTimeoutError`; the connection stays open | its own limit is gone |
| Input kinds were the same for both eras | `MCPInputRequestHandler(legacyKinds:modernKinds:respond:)` | declares elicitation for the modern era only, and no longer connects a server twice to do so |
| Reopened subscriptions were silent | `onSubscriptionReopen(_:)` | counted in `MCPServerCounters`, and the tool list is read again |

### Follow-ups, closed later

Both came with `1d4d577`, on SwiftAgentKit's `release/0.27.1` branch and not yet tagged. This repository requires that
commit. SwiftAgentKit's own MCP tests passed there: 293.

| Follow-up | In SwiftAgentKit | In the harness |
|---|---|---|
| A forgotten session went unnoticed | a legacy server's `404` to the session, with or without a JSON-RPC body, ends the connection with `MCPSessionExpiredError` | the extra read after a refused call is gone; the connection is replaced, and the model is told the call may not have run. Verified live |
| The default sign-in handler contradicted its documentation | the documentation now says a default handler opens the browser; `MCPOAuthHandler(allowsNewSignIn: false)` uses stored sign-ins only | not used: the harness needs a sign-in when a person connects a server and none on its own reconnects, so it keeps its own handler. A host with its own manager can pass it |

## Why

The harness spec now has an MCP client page (`harness-template/cross-cutting/extensibility/mcp-client.md`). It
asks the client to speak both MCP eras (the `initialize`-based revisions through `2025-11-25`, and the stateless
`2026-07-28` revision), to project every result into text and images once before it is stored, and to hand code-mode
programs the raw result. The harness side of that is built against harness-owned protocols
(`MCPServerSession` and friends, see "Harness seam" below). It needs SwiftAgentKit to expose what those protocols
describe.

Today the client loses most of what a server returns, so the harness can't build any of it on top:

| Today | Effect |
|---|---|
| `MCPClient.connect(transport:)` discards the `Initialize.Result` | no negotiated version, `serverInfo`, server capabilities or `instructions` |
| `MCPClient` stores `newClient.capabilities` (the client's own) as if they were the server's | capability checks read the wrong side |
| `MCPClient.callTool` uses the SDK convenience that returns `(content, isError)` and keeps only `content` | `isError` and `structuredContent` are lost; server failures arrive as successes |
| `Tool.Content.init(from:)` throws on an unknown `type`, or on an image without `data`/`mimeType` | one unusual block fails the whole call with a decoding error |
| `MCPToolContentConversion.toolResultParts` drops audio, resource links, text resources, non-image blobs and invalid base64 | content vanishes silently; a result made only of such blocks becomes empty |
| `SwiftAgentKitOrchestrator.executeInvocationRequest` keeps `responses.first` and sets `success: true` | only the first text block survives; images and later blocks are dropped; an empty result falls through to "No provider handled tool" |
| `RemoteTransport` retries every POST on 5xx, network error and 401 | a `tools/call` that may already have run is sent again |
| `getTools`/`getResources`/`getPrompts` read the first page only | servers with paginated catalogs lose tools |
| `ToolDefinition(tool:)` drops annotations, `outputSchema` and `title` | no read-only/idempotent hints, no structured output schema |
| `MCPValueJSONConversion.convert` maps `.null` to `.string("")` | `structuredContent: null` and `"type": "null"` schemas are corrupted |
| No handlers for elicitation, roots, sampling or logging; no `listChanged` | nothing to route server requests to a person, or to refresh a catalog |
| swift-sdk 0.12.1 knows no `2026-07-28`, `server/discover`, `resultType`, `inputRequests`, `requestState`, `ttlMs`, `cacheScope` or the modern error codes | the modern era can't be spoken at all |

## Requested changes

Numbered so the harness notes can refer to them. Names are suggestions; the shapes are what matter.

### R1. Connection record with the era

```swift
public enum MCPProtocolEra: String, Sendable, Codable { case legacy, modern }
public enum MCPProtocolPin: String, Sendable, Codable { case auto, modern, legacy }   // config: protocol

public struct MCPServerConnectionInfo: Sendable {
    public var era: MCPProtocolEra
    public var protocolVersion: String          // "2025-11-25", "2026-07-28", …
    public var serverInfo: (name: String, version: String, title: String?)
    public var capabilities: JSONValue          // the *server's* capabilities, from initialize or server/discover
    public var instructions: String?            // untrusted text; the harness decides whether it reaches a prompt
    public var detection: MCPEraDetectionTrace  // attempts made, in order, with elapsed time and outcome
}

extension MCPClient {
    public var connectionInfo: MCPServerConnectionInfo? { get }
}
```

- Add `protocol: auto | modern | legacy` (default `auto`) to `ServerBootCall` and `RemoteServerConfig`.
- Fix the capabilities bug: store the server's capabilities from the handshake.

### R2. Era detection per transport

Implement the table from the spec's "Detecting the era":

| Transport | First attempt | Modern if | Legacy if |
|---|---|---|---|
| Streamable HTTP | a modern request (`server/discover`) | success, or a modern error `-32020`, `-32021`, `-32022` | a `400` whose body is not a modern error, then `initialize` |
| stdio | `initialize` | `initialize` rejected (a modern-only code settles it), or answered with a modern version, then confirmed by `server/discover` on the same process | `initialize` answered with a legacy version |
| pinned | the pinned era only, no fallback | | |

- Report the HTTP status of a failed handshake. Over HTTP only a `400` is evidence of a legacy server: `401` and `403`
  start authorization, and `404`, `405`, `429` and `5xx` are connection errors that record no era.
- `-32022` (`UnsupportedProtocolVersionError`) carries the server's versions. Retry with a mutually supported
  version, or fail naming both sides' versions. Never fall back to legacy on it.
- A stdio server that exits, or refuses `server/discover`, after rejecting `initialize`: restart it once as a
  modern connection, then fail. No loop.
- Accept a *remembered* era as a hint: `connect(…, rememberedEra: MCPProtocolEra?)`. Try it first; if it fails as
  the other era, probe once and report the new verdict. The harness persists verdicts, keyed by a hash of the
  configuration; SwiftAgentKit does not need to.
- No answer to `initialize` at all is a connection failure, not a verdict.

### R3. The modern era on the wire (2026-07-28)

- Every request carries `_meta` with protocol version, client identity and client capabilities.
- Over HTTP, send `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` headers; no session header.
- `server/discover` for capabilities.
- Surface the modern error codes as typed errors (`MCPModernError.headerMismatch` `-32020`,
  `.missingCapability` `-32021`, `.unsupportedProtocolVersion(supported:)` `-32022`) rather than as transport text.
- `subscriptions/listen` per server, filtered to the notification types the caller asks for, reopened with backoff
  when it ends. Deliver notifications to a callback (R7).
- Only send `io.modelcontextprotocol/logLevel` when the caller turned logging on for that server (R8).

This likely means a swift-sdk upgrade, or a modern-era JSON-RPC layer inside SwiftAgentKitMCP until swift-sdk has
the revision.

### R4. A raw tool-call API that loses nothing

```swift
public indirect enum MCPContentBlock: Sendable {
    case text(String)
    case image(data: String?, mimeType: String?)                 // malformed blocks decode, they don't throw
    case audio(data: String?, mimeType: String?)
    case resourceLink(uri: String, name: String?, title: String?, mimeType: String?, size: Int?, description: String?)
    case resource(uri: String, mimeType: String?, text: String?, blob: String?)
    case unknown(type: String)                                   // payload not retained; it can be megabytes of base64
}

public struct MCPCallToolOutcome: Sendable {
    public var resultType: String?                // nil (older server) means complete
    public var content: [MCPContentBlock]
    public var structuredContent: JSONValue?      // any JSON value, including null, arrays and scalars
    public var isError: Bool?
    public var inputRequests: [String: MCPInputRequest]?   // when resultType == "input_required"
    public var requestState: String?                       // opaque, echoed byte for byte
    // _meta is stripped
}

extension MCPClient {
    public func callToolRaw(
        name: String,
        arguments: JSONValue,
        meta: JSONValue? = nil,
        inputResponses: [String: JSONValue]? = nil,
        requestState: String? = nil,
        timeout: Duration? = nil
    ) async throws -> MCPCallToolOutcome
}
```

- **Decoding is total.** An unknown `type`, or an image/audio missing a field, decodes into the enum above instead of
  throwing. `resourceLink` keeps `size` when present.
- `MCPManager` gets the same call, routed to the owning client, plus `client(owningTool:)` so a caller can find the
  server for a tool.
- Keep the existing `callTool` for compatibility.

### R5. No automatic re-send of a call that may have run

- `RemoteTransport` retries only methods that are reads (`tools/list`, `resources/list`, `resources/read`,
  `prompts/list`, `server/discover`, `initialize`). A `tools/call` is never retried by the transport.
- A modern stream that drops while a `tools/call` is in flight throws a typed `MCPCallError.outcomeUnknown`. A
  legacy session that can resume may resume; a re-send is the caller's decision.
- Reconnecting after a timeout stays as it is; it must not repeat the call.
- 401 with refreshed credentials: re-send only for reads. For `tools/call`, refresh and throw
  `.authenticationRefreshed` so the caller can decide.

### R6. Server input requests

- **Legacy:** let the caller install handlers for `elicitation/create`, `roots/list` and `sampling/createMessage`
  (`MCPClient.setInputRequestHandler(_:)`). A handler may take as long as the
  call itself, and the call's cancellation must cancel it. With no handler installed, keep today's behaviour (method not found).
  Declare only the client capabilities whose handler is installed.
- **Modern:** return `input_required` results raw through R4. The harness runs the bounded loop: it answers roots
  from workspace configuration, parks the call while a person answers an elicitation, refuses sampling, and re-sends
  with `inputResponses` and the echoed `requestState`. The re-send can come hours later and from a new process, so
  `callToolRaw` must not need any state from the first call beyond its parameters.
- Expose a `resultType` the client didn't negotiate as-is, so the harness can fail the call naming the type.

### R7. Catalog freshness

```swift
public struct MCPListPage<Item: Sendable>: Sendable {
    public var items: [Item]
    public var nextCursor: String?
    public var ttlMs: Int?
    public var cacheScope: MCPCacheScope?         // .shared | .private
}
```

- Public `listTools(cursor:)`, `listResources(cursor:)`, `listResourceTemplates(cursor:)`, `listPrompts(cursor:)`,
  `readResource(uri:)` returning `MCPListPage` (or the read result with `ttlMs`/`cacheScope`).
- Read every page when building the tool list.
- A notification callback for `notifications/tools/list_changed` and friends, on both eras
  (`MCPClient.onListChanged(_:)`).

### R8. Logging on request

`MCPClient.setServerLogging(level:handler:)`. Off by default. Log notifications go to the handler, never into
tool results.

### R9. Tool definitions that keep everything

- `ToolDefinition` (or a new `MCPToolDescriptor`) keeps `title`, `annotations` (`readOnlyHint`, `destructiveHint`,
  `idempotentHint`, `openWorldHint`), `outputSchema` and the raw `inputSchema`, including JSON Schema 2020-12
  (`$ref`, `$defs`, `oneOf`/`anyOf`/`allOf`).
- Don't resolve `$ref` in SwiftAgentKit, and never fetch an external one. The harness resolves local refs with
  bounds.

### R10. JSON null

A JSON value type with a `null` case for schemas, arguments and `structuredContent`, or at least a conversion that
keeps `null` distinguishable from `""`. EasyJSON has no null case; if EasyJSON stays the currency, add one there.

### R11. Authorization hardening

Validate `iss` on authorization responses, bind stored credentials to the issuing authorization server, and
register again when a resource moves to another issuer.

### R12. Orchestrator dispatch

Either:

- (preferred) let the host register MCP tools through its own `ToolProvider` while the manager stays attached for
  connection lifecycle, so `executeInvocationRequest` doesn't route MCP tools itself; or
- make `executeInvocationRequest` keep every part of the result, propagate `isError` to `success`, and accept an
  optional projection hook that maps `MCPCallToolOutcome` to `ToolResult` before anything else sees it.

The harness plans to use the first: `MCPHarnessToolProvider` calls `callToolRaw`, projects, and returns a
`ToolResult` with the projected content plus the raw result on the program-facing channel.

## Harness seam

The harness code that consumes these changes is in `Sources/SwiftAgentHarness/Cross-Cutting/Extensibility/MCP/`:

| Harness type | Consumes |
|---|---|
| `MCPServerConnections` | R1, R2, R6, R7, R8 |
| `SwiftAgentKitMCPServerSession` | R4, R5, R7 |
| `MCPResultProjector` | R4 |
| `MCPInputRequestLoop` | R4, R6 |
| `MCPCallResendPolicy` | R5 |
| `MCPCatalogFreshness` | R7 |
| `MCPToolSchemaGuard` | R9, R10 |
| `MCPHarnessToolProvider` | R12 |
