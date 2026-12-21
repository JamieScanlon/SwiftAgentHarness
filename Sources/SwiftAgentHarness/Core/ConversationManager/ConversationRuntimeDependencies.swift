import Foundation
import Synchronization
import Logging
import SwiftAgentKit

/// Shared infrastructure injected at the composition root and passed into runtime services during migration.
struct ConversationRuntimeDependencies {
    let persistenceDomain: ConversationPersistenceDomain
    let compactionCoordinator: CompactionConcurrencyCoordinator
    let contextEngine: any ContextEngine
    let contextAssemblyRuntime: ContextAssemblyRuntimeFacade
    let modeRegistry: any ModeRegistryAccessing
    let llmFactory: any ModelLLMFactoring
    /// Shared with `llmFactory`, so the turn loop can read the settled cost of a completion the
    /// budget gate priced. Defaulted in the initializer so the construction sites that do not care
    /// are untouched — but it has to be a *parameter*, not a property default: a property default
    /// would mint a fresh sink per dependency set, and the loop would read one the factory never
    /// writes to, silently falling back to catalog pricing forever.
    let modelCompletionSettlementSink: ModelCompletionSettlementSink
    let callScheduler: any ModelCallScheduling
    let invocationCoordinator: any ModelInvocationLifecycleTracking
    let runtimeLaneCoordinator: RuntimeLaneCoordinator
    /// Keeps idle cache entries alive between requests; off unless the operator turns it on.
    let cacheWarmer: CacheWarmer
    /// Each conversation's last real request, for cache-sharing internal calls.
    let cacheSharingBook: CacheSharingRequestBook = .shared
    let precomputedSummaries: PrecomputedSummaryStore = .shared
    /// The secret store, masked requests, run snapshots, grants and the exact-value redactor. Entries are kept in the
    /// host's store, else encrypted beside the catalog, else in memory.
    let secrets: SecretsService
    private let conversationOwners = ConversationOwnerCache()
    /// The owner's enrolled devices and their sign-ins.
    let devices: DeviceService
    /// The devices connected now.
    let deviceConnections: DeviceConnections
    /// Shows open approvals on the owner's devices.
    let deviceApprovals: DeviceApprovals
    /// Tool calls that run on a device, and their answers.
    let deviceCalls: DeviceCalls
    let backgroundTasks: BackgroundTaskLedger
    /// Workspaces whose files are on a device.
    let deviceWorkspaces: DeviceWorkspaces
    /// Computes compaction summaries while idle caches are still warm.
    let compactionPrecomputer = CompactionPrecomputer(
        summarizer: CacheSharingCompactionSummarizer(fallback: ProviderUnavailableSummarizer(slot: "precompute"), book: .shared, logger: nil),
        store: .shared
    )
    /// Full PromptConfig snapshot for the session (parsed once at composition root).
    let configurationSet: HarnessConfigurationSet
    let toolPolicy: ToolPolicyConfiguration
    let trustPolicyConfiguration: TrustPolicyConfiguration
    let agentHarness: AgentHarnessConfiguration
    let thinkingPolicyConfiguration: ThinkingPolicyConfiguration
    let conversationTransformConfiguration: ConversationTransformConfiguration
    let conversationTransformer: any ConversationTransforming
    let registryEntryProvider: (@Sendable (UUID) async -> ModelRegistryEntry?)?
    let rankedRegistryEntriesProvider: (@Sendable (ModelReference) async -> [ModelRegistryEntry])?
    let delegateCostTracker: (any DelegateCostTracking)?
    let runtimeExecutorFactory: AgentRuntimeExecutorFactory
    let workspacePolicy: HarnessWorkspacePolicy
    /// Session-scoped host visibility grants (MCP / additional tool providers).
    let visibilityGrants: ToolVisibilityGrantStore
    /// Filled by ``HarnessRuntimeSession/installComputerUse(_:)``; empty until then.
    let computerUse: ComputerUseInstallation
    /// Each conversation's deferred tools `tool_search` can load, refreshed with every turn snapshot.
    let deferredTools = DeferredToolCatalog()
    /// The code-mode engine and its durable state.
    var codeMode: CodeModeInstallation {
        let journals = PersistedCodeModeJournalStore(domain: persistenceDomain)
        if let codeModeEngine = agentHarness.codeModeEngine {
            return CodeModeInstallation(engine: codeModeEngine.load, journals: journals, store: persistenceDomain)
        }
        return .bundled(journals: journals, store: persistenceDomain)
    }
    /// Classifier-assisted gating between the rules and the human. `nil` means the layer is off.
    let toolApprovalClassifierGate: ToolApprovalClassifierGate?
    /// Where standing grants are kept: the host's choice, else beside the catalog.
    let standingGrantStore: any StandingGrantStoring
    /// Optional `decide` consumers (memory gate, skill filter, guardrails, injection probe, router). `.none` = all off.
    let decisionConsumers: DecisionConsumers
    /// Model Pool per-turn selection for the `main` role. `nil` = every turn uses the conversation's model.
    let turnModelSelector: ModelPoolTurnSelector?
    /// Admission, the pending-input queue, and end-of-run dispositions for every conversation in the session.
    let inputAdmission: InputAdmissionCoordinator
    /// This process's lifetime, the shutdown fence, and the policy and authority check restart recovery uses.
    let restartRecovery: RestartRecoveryEnvironment
    let logger: Logger?

    init(
        persistenceDomain: ConversationPersistenceDomain,
        compactionCoordinator: CompactionConcurrencyCoordinator,
        contextEngine: any ContextEngine,
        contextAssemblyRuntime: ContextAssemblyRuntimeFacade,
        modeRegistry: any ModeRegistryAccessing,
        llmFactory: any ModelLLMFactoring,
        modelCompletionSettlementSink: ModelCompletionSettlementSink = ModelCompletionSettlementSink(),
        callScheduler: any ModelCallScheduling,
        invocationCoordinator: any ModelInvocationLifecycleTracking,
        runtimeLaneCoordinator: RuntimeLaneCoordinator,
        cacheWarmer: CacheWarmer = CacheWarmer(),
        configurationSet: HarnessConfigurationSet = .lockedDownBaseline,
        toolPolicy: ToolPolicyConfiguration,
        trustPolicyConfiguration: TrustPolicyConfiguration,
        agentHarness: AgentHarnessConfiguration,
        thinkingPolicyConfiguration: ThinkingPolicyConfiguration,
        conversationTransformConfiguration: ConversationTransformConfiguration,
        conversationTransformer: any ConversationTransforming,
        registryEntryProvider: (@Sendable (UUID) async -> ModelRegistryEntry?)?,
        rankedRegistryEntriesProvider: (@Sendable (ModelReference) async -> [ModelRegistryEntry])?,
        delegateCostTracker: (any DelegateCostTracking)?,
        runtimeExecutorFactory: @escaping AgentRuntimeExecutorFactory,
        workspacePolicy: HarnessWorkspacePolicy = .default,
        visibilityGrants: ToolVisibilityGrantStore = ToolVisibilityGrantStore(),
        computerUse: ComputerUseInstallation = ComputerUseInstallation(),
        toolApprovalClassifierGate: ToolApprovalClassifierGate? = nil,
        standingGrantStore: (any StandingGrantStoring)? = nil,
        secretStore: (any SecretStoreBackend)? = nil,
        decisionConsumers: DecisionConsumers = .none,
        turnModelSelector: ModelPoolTurnSelector? = nil,
        inputAdmission: InputAdmissionCoordinator = InputAdmissionCoordinator(),
        restartRecovery: RestartRecoveryEnvironment = RestartRecoveryEnvironment(),
        logger: Logger?
    ) {
        let logger = logger?.redactingSecrets()
        self.persistenceDomain = persistenceDomain
        // Pending approvals outlive a restart when the catalog does, and so must what was decided about them.
        let approvalsDirectory = persistenceDomain.stateDirectory?.appendingPathComponent("approvals", isDirectory: true)
        self.secrets = SecretsService(
            store: secretStore ?? persistenceDomain.stateDirectory.map { EncryptedFileSecretStore(directory: $0) } ?? InMemorySecretStore()
        )
        self.llmFactory = Self.attachingAuthSecretSnapshot(to: llmFactory)
        let devices = DeviceService(store: persistenceDomain, logger: logger)
        self.devices = devices
        let deviceCalls = DeviceCalls(store: persistenceDomain, logger: logger, awaitStartup: { await restartRecovery.startupFinished.wait() })
        self.deviceCalls = deviceCalls
        self.backgroundTasks = BackgroundTaskLedger(
            epoch: restartRecovery.epoch,
            logger: logger,
            currentRunID: { await persistenceDomain.modelConversation(id: $0)?.currentRunID },
            store: { await persistenceDomain.backgroundTaskStore() }
        )
        (self.llmFactory as? StandardModelLLMFactory)?.deviceModels.install(DeviceModels(devices: devices, calls: deviceCalls))
        let deviceWorkspaces = DeviceWorkspaces(devices: devices, calls: deviceCalls, store: persistenceDomain, logger: logger)
        self.deviceWorkspaces = deviceWorkspaces
        persistenceDomain.deviceWorkspaces.install(deviceWorkspaces)
        let memoryService = (contextEngine as? DefaultContextEngine)?.memoryService
        memoryService?.deviceWorkspaces.install(deviceWorkspaces)
        memoryService?.redactor.install(secrets.redactor)
        let deviceConnections = DeviceConnections(devices: devices, calls: deviceCalls, logger: logger)
        self.deviceConnections = deviceConnections
        let deviceApprovals = DeviceApprovals(devices: devices, connections: deviceConnections)
        self.deviceApprovals = deviceApprovals
        deviceConnections.onJoin.install { [weak deviceApprovals] in await deviceApprovals?.joined($0) }
        self.compactionCoordinator = compactionCoordinator
        self.contextEngine = contextEngine
        self.contextAssemblyRuntime = contextAssemblyRuntime
        self.modeRegistry = modeRegistry
        self.modelCompletionSettlementSink = modelCompletionSettlementSink
        self.callScheduler = callScheduler
        self.invocationCoordinator = invocationCoordinator
        self.runtimeLaneCoordinator = runtimeLaneCoordinator
        self.cacheWarmer = cacheWarmer
        self.configurationSet = configurationSet
        self.toolPolicy = toolPolicy
        self.trustPolicyConfiguration = trustPolicyConfiguration
        self.agentHarness = agentHarness
        self.thinkingPolicyConfiguration = thinkingPolicyConfiguration
        self.conversationTransformConfiguration = conversationTransformConfiguration
        self.conversationTransformer = SecretScrubbingTransformer(base: conversationTransformer, redactor: secrets.redactor)
        self.registryEntryProvider = registryEntryProvider
        self.rankedRegistryEntriesProvider = rankedRegistryEntriesProvider
        self.delegateCostTracker = delegateCostTracker
        self.runtimeExecutorFactory = runtimeExecutorFactory
        self.workspacePolicy = workspacePolicy
        self.visibilityGrants = visibilityGrants
        self.computerUse = computerUse
        self.toolApprovalClassifierGate = toolApprovalClassifierGate
        if let approvalsDirectory {
            toolApprovalClassifierGate?.defaultStateStore.install(FileApprovalReviewerStateStore(
                directory: approvalsDirectory.appendingPathComponent("reviewer", isDirectory: true)
            ))
        }
        self.standingGrantStore = standingGrantStore
            ?? approvalsDirectory.map { FileStandingGrantStore(fileURL: $0.appendingPathComponent("standing-grants.json", isDirectory: false)) }
            ?? InMemoryStandingGrantStore()
        self.decisionConsumers = decisionConsumers
        self.turnModelSelector = turnModelSelector
        self.inputAdmission = inputAdmission
        self.restartRecovery = restartRecovery
        self.logger = logger
    }
}

extension ConversationRuntimeDependencies {
    /// The standard factory's auth store gets a snapshot of its own unless a host gave it one.
    static func attachingAuthSecretSnapshot(to factory: any ModelLLMFactoring) -> any ModelLLMFactoring {
        guard var standard = factory as? StandardModelLLMFactory, standard.authProfileStore.secretSnapshot == nil else { return factory }
        standard.authProfileStore.secretSnapshot = AuthSecretSnapshot()
        return standard
    }

    /// Takes the secrets of a conversation's owner out of text that leaves it.
    func secretScrubber(conversationID: UUID) async -> SecretScrubber {
        let owner: SecretOwnerScope
        if let known = conversationOwners[conversationID] {
            owner = known
        } else {
            let conversation = await persistenceDomain.modelConversation(id: conversationID)
            owner = SecretOwnerScope(accountID: conversation?.ownerAccountID)
            if conversation != nil { conversationOwners[conversationID] = owner }
        }
        return SecretScrubber(registry: secrets.redactor, owner: owner)
    }

    /// Resolves the auth profiles' secret references into their snapshot. Unresolved ones are logged by name and
    /// their profiles aren't offered, so the failure is visible now instead of mid-turn.
    func activateAuthSecretReferences() async {
        guard let standard = llmFactory as? StandardModelLLMFactory, let snapshot = standard.authProfileStore.secretSnapshot else { return }
        let refs = standard.authProfileStore.secretReferences()
        guard !refs.isEmpty else { return }
        let secrets = self.secrets
        await snapshot.activate(refs) { ref in try await secrets.resolveReference(ref, owner: .local) }
        for (ref, reason) in snapshot.unresolvedReferences.sorted(by: { $0.key.id < $1.key.id }) {
            logger?.warning("auth_profile_secret_unresolved", metadata: ["secret": .string(ref.id), "reason": .string(reason)])
        }
    }
}

/// Whose each conversation is. That never changes, and looking it up for every event would queue behind the
/// conversation store.
private final class ConversationOwnerCache: Sendable {
    private let owners = Mutex<[UUID: SecretOwnerScope]>([:])
    private static let capacity = 4_096

    subscript(conversationID: UUID) -> SecretOwnerScope? {
        get { owners.withLock { $0[conversationID] } }
        set {
            owners.withLock { owners in
                if owners.count >= Self.capacity { owners.removeAll() }
                owners[conversationID] = newValue
            }
        }
    }
}
