import Foundation
import SwiftAgentKit

/// How to reach one logical model on a concrete backend (spec: `ProviderBinding`, Swift-shaped).
public struct ProviderBinding: Sendable, Hashable, Codable {
    public var providerId: String
    public var modelProtocol: ModelProtocol
    public var endpointModelId: String
    public var serverURL: URL
    /// Lower sorts first when failing over.
    public var priority: Int
    public var authProfile: String?
    /// Downward-only override of the model entry's ``ModelRequestFeatures/toolChoiceModes``.
    public var toolChoiceModesOverride: Set<ToolChoiceMode>?
    /// Per-binding pricing (may differ from the entry-level primary cost on multi-binding rows).
    public var cost: ModelCostBudget?
    /// Per-binding routing metadata (rate limits, etc.).
    public var routing: ModelRoutingMetadata?
    /// Downward-only overrides of the entry's contract profiles for this serving endpoint (surface, limits, features).
    public var contractOverrides: [ContractProfile]?
    /// Per-binding unit-typed prices; wins over ``cost`` when non-empty.
    public var prices: PriceVector?

    public init(
        providerId: String,
        modelProtocol: ModelProtocol,
        endpointModelId: String,
        serverURL: URL,
        priority: Int = 0,
        authProfile: String? = nil,
        toolChoiceModesOverride: Set<ToolChoiceMode>? = nil,
        cost: ModelCostBudget? = nil,
        routing: ModelRoutingMetadata? = nil,
        contractOverrides: [ContractProfile]? = nil,
        prices: PriceVector? = nil
    ) {
        self.providerId = providerId
        self.modelProtocol = modelProtocol
        self.endpointModelId = endpointModelId
        self.serverURL = serverURL
        self.priority = priority
        self.authProfile = authProfile
        self.toolChoiceModesOverride = toolChoiceModesOverride
        self.cost = cost
        self.routing = routing
        self.contractOverrides = contractOverrides
        self.prices = prices
    }
}

/// Registry row for the model pool (spec: `ModelEntry`; capabilities stay ``Set<LLMCapability>``).
public struct ModelRegistryEntry: Sendable, Hashable {
    public var id: UUID
    public var family: String?
    public var displayName: String?
    public var capabilities: Set<LLMCapability>
    /// Per-call request knobs this entry honors (merged from protocol baseline, hardcoded config, and discovery).
    public var requestFeatures: ModelRequestFeatures
    public var maxContextLength: Int?
    public var maxOutputTokens: Int?
    public var providers: [ProviderBinding]
    public var useClasses: [String]
    /// Optional pricing scaffold (spec: `ModelEntry.cost`).
    public var cost: ModelCostBudget?
    /// Rolling observed runtime performance for ranking.
    public var performance: ModelObservedPerformance?
    /// Optional routing metadata (`ModelEntry.routing`).
    public var routing: ModelRoutingMetadata?
    /// Provider-specific declarative quirks (spec: catalog `compat` block).
    public var compat: ProviderModelCompat?
    /// Stable logical-model identity for cross-provider binding merge (family + version).
    public var canonicalModelKey: String?
    /// Explicit contract profiles. Empty means "legacy chat row": one `generate` profile is synthesized
    /// (see ``contractProfiles``).
    public var contracts: [ContractProfile]
    /// Embedding space id, or a declared "same behaviour" group that bounds compat-bound fallback.
    public var compatGroup: String?
    public var lifecycle: ModelLifecycle
    /// Unit-typed prices (spec: `PriceVector`). Empty falls back to the legacy ``cost`` budget.
    public var prices: PriceVector
    public var locality: ModelLocality?
    /// Roles this entry is catalogued for (spec: `routing.roles`); informs default role bindings.
    public var roles: [String]
    /// Whether this model has been evaluated as a reliable writer of code-mode programs. Unset means not evaluated.
    public var codeMode: CodeModeSuitability?

    public init(
        id: UUID,
        family: String? = nil,
        displayName: String? = nil,
        capabilities: Set<LLMCapability>,
        requestFeatures: ModelRequestFeatures = .unknown,
        maxContextLength: Int? = nil,
        maxOutputTokens: Int? = nil,
        providers: [ProviderBinding],
        useClasses: [String] = [],
        cost: ModelCostBudget? = nil,
        performance: ModelObservedPerformance? = nil,
        routing: ModelRoutingMetadata? = nil,
        compat: ProviderModelCompat? = nil,
        canonicalModelKey: String? = nil,
        contracts: [ContractProfile] = [],
        compatGroup: String? = nil,
        lifecycle: ModelLifecycle = .active,
        prices: PriceVector = [],
        locality: ModelLocality? = nil,
        roles: [String] = [],
        codeMode: CodeModeSuitability? = nil
    ) {
        self.codeMode = codeMode
        self.id = id
        self.family = family
        self.displayName = displayName
        self.capabilities = capabilities
        self.requestFeatures = requestFeatures
        self.maxContextLength = maxContextLength
        self.maxOutputTokens = maxOutputTokens
        self.providers = providers.sorted { $0.priority < $1.priority }
        self.useClasses = useClasses
        self.cost = cost
        self.performance = performance
        self.routing = routing
        self.compat = compat
        self.canonicalModelKey = canonicalModelKey
        self.contracts = contracts
        self.compatGroup = compatGroup
        self.lifecycle = lifecycle
        self.prices = prices
        self.locality = locality
        self.roles = roles
    }

    /// Primary wire target for the shared ``Model`` DTO (lowest `priority` wins).
    public var primaryBinding: ProviderBinding? {
        providers.first
    }

    /// Authoritative slug for this entry — primary binding's ``ProviderBinding/endpointModelId``,
    /// falling back to ``displayName`` and finally the UUID string. Used by ``ModelReference/slug(_:)``.
    public var slug: String {
        if let primary = primaryBinding { return primary.endpointModelId }
        if let displayName { return displayName }
        return id.uuidString
    }

    /// Every binding's ``ProviderBinding/endpointModelId`` (deduped, primary first) — lets the slug index
    /// resolve callers who address a non-primary binding.
    public var allSlugs: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for binding in providers where seen.insert(binding.endpointModelId).inserted {
            ordered.append(binding.endpointModelId)
        }
        return ordered
    }

    public func toModel() -> Model {
        guard let primary = primaryBinding else {
            preconditionFailure("ModelRegistryEntry requires at least one ProviderBinding")
        }
        let caps = Self.stableCapabilityArray(capabilities)
        return Model(
            id: id,
            protocol: primary.modelProtocol,
            modelName: primary.endpointModelId,
            serverURL: primary.serverURL,
            capabilities: caps,
            modelProtocol: primary.modelProtocol,
            maxContextLength: maxContextLength,
            maxOutputTokens: maxOutputTokens,
            requestFeatures: requestFeatures,
            cost: cost,
            performance: performance,
            routing: routing
        )
    }

    /// Builds a minimal registry row from an existing ``Model`` (e.g. cache hydration).
    public static func from(model: Model, cost: ModelCostBudget? = nil) -> ModelRegistryEntry {
        let resolvedCost = cost ?? model.cost
        let binding = ProviderBinding(
            providerId: model.modelProtocol.rawValue,
            modelProtocol: model.modelProtocol,
            endpointModelId: model.modelName,
            serverURL: model.serverURL,
            priority: 0,
            authProfile: nil,
            cost: resolvedCost,
            routing: model.routing
        )
        return ModelRegistryEntry(
            id: model.id,
            family: nil,
            displayName: model.modelName,
            capabilities: Set(model.capabilities),
            requestFeatures: model.requestFeatures,
            maxContextLength: model.maxContextLength,
            maxOutputTokens: model.maxOutputTokens,
            providers: [binding],
            useClasses: [],
            cost: resolvedCost,
            performance: model.performance,
            routing: model.routing
        )
    }

    static func stableCapabilityArray(_ set: Set<LLMCapability>) -> [LLMCapability] {
        set.sorted { $0.rawValue < $1.rawValue }
    }
}
