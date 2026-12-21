# Quickstart

**Date Created:** 2026-07-06
**Date Updated:** 2026-12-19
**Classification:** Permanent

Embed SwiftAgentHarness in a Swift app, stand up the gateway, and run a first conversation. For what each piece is, see [OVERVIEW.md](./OVERVIEW.md); for adding the package to your project, see the [README](../README.md#installation).

## 1. Add the dependencies

Link both products to your target:

```swift
.product(name: "SwiftAgentHarness", package: "SwiftAgentHarness"),
.product(name: "SwiftAgentHarnessProviders", package: "SwiftAgentHarness"),
```

## 2. Register providers and credentials

```swift
import SwiftAgentHarness
import SwiftAgentHarnessProviders

// Registers OpenAI, Anthropic, and OpenRouter. API-server providers are host-opt-in:
SwiftAgentHarnessProviders.bootstrap(
    options: .init(
        inferenceRuntimes: [
            InferenceRuntimeConfig(
                providerID: "home-lab",
                label: "Home lab",
                adapterKind: .ollama,
                serverURL: URL(string: "http://gpu.example:11434")!,
                modelIDMap: myModels
            ),
            // Add/remove entries freely; another entry might use .lmStudio or a future adapter kind.
        ]
    )
)
```

Credentials come from auth profiles. `AuthProfileStore.production()` reads the process environment, so exporting `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` is enough to start for frontier providers. For each `InferenceRuntimeConfig`, seed a matching `AuthProfile(authType: .local, baseURL:)` with the same `serverURL`. Local OpenAI-compat endpoints can also be added by dropping a `*.providerconfig.json` file into a directory and calling `ConfigPluginLoader.loadAll(from:)` — see `Sources/SwiftAgentHarnessProviders/README.md`.

## 3. Build the composition root

Resolve the host-delivered prompt configuration once, then pass that immutable snapshot to the composition root:

```swift
import Logging

let logger = Logger(label: "harness")
let configuration = HarnessConfigurationSet.resolveFromAmbient(logger: logger)

let persistence = ConversationPersistenceDomain.makeProduction(
    logger: logger, dataStoreURL: nil, allowsSwiftDataSave: true
)
let (scheduler, coordinator) = ModelCallScheduler.resolveInvocationTrackingPair(
    scheduler: nil, coordinator: nil
)
let llmFactory = StandardModelLLMFactory.productionConfigured(
    accounting: AlwaysAllowBudgetAccounting(), logger: logger
)
let transformConfig = configuration.conversationTransforms
let compactionCoordinator = CompactionConcurrencyCoordinator()

let (session, services) = HarnessRuntimeSession.makeProduction(
    persistenceDomain: persistence,
    logger: logger,
    configuration: configuration,
    conversationTransformer: ContextCompactionTransformer.makeProduction(
        config: transformConfig.contextCompaction,
        scheduling: ContextCompactionLLMScheduling(
            scheduler: scheduler,
            modelID: ContextCompactionLLMScheduling.modelID(
                model: transformConfig.contextCompaction.model,
                ollamaServerURL: transformConfig.contextCompaction.ollamaServerURL
            )
        )
    ),
    llmFactory: llmFactory,
    registryEntryProvider: nil,
    rankedRegistryEntriesProvider: nil,
    delegateCostTracker: ModelPoolCostLedger(),
    callScheduler: scheduler,
    invocationCoordinator: coordinator,
    compactionCoordinator: compactionCoordinator,
    contextEngine: DefaultContextEngine(),
    modeRegistry: ModeRegistryPortAdapter(service: ModeRegistryService.makeForHost())
)
```

What has to outlive a restart is kept in the session store folder (`SAH_SESSION_STORE_ROOT`), beside the catalog:
standing grants and the approval reviewer's state under `approvals/`, and stored secrets in `secrets.json`, encrypted
with a key from the keychain (or `secrets.key`, readable only by you, where no keychain is reachable). To keep grants
or secrets somewhere else, pass `standingGrantStore:` or `secretStore:`.

The harness masks credentials in everything it logs through the logger you pass. To cover loggers it doesn't create
from yours, wrap your log handler when your app bootstraps logging, before it creates any logger:

```swift
LoggingSystem.bootstrap { label in
    SecretRedactingLogHandler(wrapping: StreamLogHandler.standardError(label: label))
}
```

## 4. Wire and start the gateway

The `APILayer` is the HTTP + WebSocket gateway every client talks through:

```swift
let ingress = SubAgentAPIIngressService(
    spawn: services.subAgentSpawnService,
    completion: services.subAgentCompletionRuntimeService
)
let runtimeGraph = SplitGatewayServiceFactory.makeRuntimeGraph(
    services: services,
    subAgentLifecycleHost: ingress,
    subAgentCompletionHost: ingress,
    subAgentCompletion: SubAgentCompletionIngressService(host: ingress)
)

let api = APILayer(port: 8080)
await api.setChatGatewayServices(SplitGatewayServiceFactory.makeGatewayServices(runtimeGraph: runtimeGraph))
let modelManager = ModelManager(authProfileStore: AuthProfileStore.production())
await session.offerDeviceModels(in: modelManager) // models on your enrolled devices, while they are connected
await api.setModelManager(modelManager)
await api.setStartupService(services.conversationStartupService)
let tokenFile = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".swiftAgentHarness/local-token")
await api.setListener(bindHost: "127.0.0.1", localCallerAccess: .tokenFile(tokenFile)) // this machine only, with a token
try await api.start()
```

Every caller from outside the process needs a credential: a signed-in device, an account token, or, on a server that only this machine can reach, the token in `tokenFile`. The server writes a new one at each start, readable only by you. Leave out `setListener(...)` to listen on every address; then only devices and accounts can come in.

The first time, the server prints a one-time code on standard error. A device app enrolls with it from this machine (`POST /api/devices/enroll`); every later device pairs from one you already trust. If you lose them all, call `session.devices.reopenEnrollment()` on this machine and start the server again in the same process, or enroll a device directly with `session.devices.enroll(...)`.

A client that can't send a credential yet can be let in with `localCallerAccess: .unauthenticated`. Any program on the machine can then act as you, so use it only while you move that client over. It needs a loopback `bindHost`, and each use is logged.

## 5. Talk to it

The wire contract is specified in [`openapi/openapi.yaml`](../openapi/openapi.yaml) (REST control plane) and [`openapi/asyncapi.yaml`](../openapi/asyncapi.yaml) (WebSocket data plane).

```bash
auth="Authorization: Bearer $(cat ~/.swiftAgentHarness/local-token)"

# Health + available models
curl -H "$auth" http://localhost:8080/api/status
curl -H "$auth" http://localhost:8080/api/models

# Create a conversation (modelRef accepts a UUID or slug from /models)
curl -X POST http://localhost:8080/api/conversations \
  -H "$auth" \
  -H 'Content-Type: application/json' \
  -d '{"modelRef": "<model-id-or-slug>", "userSystemPrompt": "You are a helpful assistant."}'

# Send a message (starts a run; stream events over the WebSocket data plane)
curl -X POST http://localhost:8080/api/conversations/<id>/messages \
  -H "$auth" \
  -H 'Content-Type: application/json' \
  -d '{"message": "Hello!", "imageNames": []}'
```

Assistant output, tool calls, and run lifecycle events stream over the WebSocket topics described in the AsyncAPI spec.

## Shutting down

```swift
await api.stop()
await session.shutdown()
```

## Next steps

- **Tools and approvals** — tool policy is loaded from config (`ToolPolicyConfiguration`); exec approvals surface over `/exec-approvals` and `/approvals` routes.
- **MCP** — connect the servers of an MCP configuration file and attach them: `let servers = MCPServerConnections()`, `try await servers.connect(configFileURL: url)`, `await api.setMCPServerConnections(servers)`. Tools are named `mcp__<server>__<tool>`; permission rules and mode tool lists use those names. A server whose connection is lost is connected again when one of its tools is called, which restarts a local server that has exited. A host that makes its own `MCPManager` passes it to `api.setMCPManager(...)`; its servers can ask people for input only if the host declares that on its clients before connecting them.
- **A2A / ACP** — attach managers from SwiftAgentKit via `session.setA2AManager(...)` / `setACPManager(...)`.
- **Your devices** — apps on your other machines sign in with their own key and join as a `DeviceHost`, which runs the tools, folders, agents and models they offer. `DeviceOutbox` keeps what you write offline until the Gateway has it, and `DeviceConversationCache` keeps conversations readable meanwhile. The Gateway tells the device in use when unattended work ends; `session.setDevicePush(...)` gets those notifications when no device is connected, for a push service.
- **Triggers** — cron, webhook, and channel activation via `TriggersRuntimeWiring`.
- **Design rationale** — every layer used above maps to a topic page in the [Agent Harness Best-Practice Template](../harness-template/README.md) included in this repo.
