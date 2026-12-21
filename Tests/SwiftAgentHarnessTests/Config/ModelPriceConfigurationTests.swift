import Foundation
import SwiftAgentHarnessProviders
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Configured model prices")
struct ModelPriceConfigurationTests {
    private static func load(_ modelPrices: String) throws -> ModelPriceConfiguration {
        let json = #"{ "settings": { "modelPrices": \#(modelPrices) } }"#
        return HarnessConfigurationSet.load(from: try PromptConfigDocument.parse(data: Data(json.utf8))).modelPrices
    }

    private static func model(
        _ name: String = "claude-opus-4-6",
        cost: ModelCostBudget? = ModelCostBudget(inputPer1MUSD: 5, outputPer1MUSD: 25, cachedInputPer1MUSD: 0.5, cacheWritePer1MUSD: 6.25)
    ) -> Model {
        Model(
            protocol: .anthropic, modelName: name, serverURL: URL(string: "https://api.anthropic.com")!, capabilities: [.completion],
            modelProtocol: .anthropic, cost: cost
        )
    }

    private static func binding(_ provider: String, _ modelID: String, cost: ModelCostBudget?, priority: Int = 0) -> ProviderBinding {
        ProviderBinding(
            providerId: provider, modelProtocol: .anthropic, endpointModelId: modelID,
            serverURL: URL(string: "https://\(provider).example")!, priority: priority, cost: cost
        )
    }

    @Test("Prices load by provider and model id")
    func loads() throws {
        let configuration = try Self.load("""
        { "anthropic": { "claude-opus-4-6": { "inputPer1MUSD": 4, "outputPer1MUSD": 20.5, "cachedInputPer1MUSD": 0.4, "cacheWritePer1MUSD": 5 } },
          "openrouter": { "anthropic/claude-sonnet-4-6": { "inputPer1MUSD": 0 } } }
        """)
        #expect(configuration.prices == [
            "anthropic": ["claude-opus-4-6": ModelCostBudget(inputPer1MUSD: 4, outputPer1MUSD: 20.5, cachedInputPer1MUSD: 0.4, cacheWritePer1MUSD: 5)],
            "openrouter": ["anthropic/claude-sonnet-4-6": ModelCostBudget(inputPer1MUSD: 0)],
        ])
    }

    @Test("No section means no configured prices")
    func absent() throws {
        #expect(HarnessConfigurationSet.load(from: .empty).modelPrices == .none)
        #expect(HarnessConfigurationSet.lockedDownBaseline.modelPrices == .none)
    }

    @Test("A bad price is skipped and the good ones beside it still load", arguments: [
        #"{ "p": { "m": { "inputPer1MUSD": 2, "outputPer1MUSD": -1 } } }"#,
        #"{ "p": { "m": { "inputPer1MUSD": 2, "outputPer1MUSD": "ten" } } }"#,
        #"{ "p": { "m": { "inputPer1MUSD": 2, "output": 10 } } }"#,
        #"{ "p": { "m": { "inputPer1MUSD": 2 }, "n": 3, "o": { "input": 1 } }, "q": [] }"#,
    ])
    func skipsBadPrices(json: String) throws {
        #expect(try Self.load(json).prices == ["p": ["m": ModelCostBudget(inputPer1MUSD: 2)]])
    }

    @Test("A section that isn't an object is ignored")
    func wrongShape() throws {
        #expect(try Self.load("[1]") == .none)
    }

    @Test("A configured price replaces the catalog's; prices it leaves out stay")
    func overridesFieldByField() throws {
        let configuration = ModelPriceConfiguration(prices: ["anthropic": ["m": ModelCostBudget(inputPer1MUSD: 4)]])
        let catalog = ModelCostBudget(inputPer1MUSD: 5, outputPer1MUSD: 25, cachedInputPer1MUSD: 0.5)
        let entry = ModelRegistryEntry(
            id: UUID(), capabilities: [.completion], providers: [Self.binding("anthropic", "m", cost: catalog)], cost: catalog
        )
        let priced = configuration.applying(to: entry)
        let expected = ModelCostBudget(inputPer1MUSD: 4, outputPer1MUSD: 25, cachedInputPer1MUSD: 0.5)
        #expect(priced.cost == expected)
        #expect(priced.providers.first?.cost == expected)
        #expect(priced.toModel().cost == expected)
        #expect(configuration.applying(to: priced) == priced)
    }

    @Test("Each provider of a model is priced on its own; the model's price follows its first provider")
    func perProvider() {
        let catalog = ModelCostBudget(inputPer1MUSD: 5, outputPer1MUSD: 25)
        let configured = ModelCostBudget(inputPer1MUSD: 1, outputPer1MUSD: 2)
        let entry = ModelRegistryEntry(
            id: UUID(), capabilities: [.completion],
            providers: [Self.binding("anthropic", "m", cost: catalog), Self.binding("openrouter", "a/m", cost: catalog, priority: 40)],
            cost: catalog
        )
        let second = ModelPriceConfiguration(prices: ["openrouter": ["a/m": configured]]).applying(to: entry)
        #expect(second.cost == catalog)
        #expect(second.providers.map(\.cost) == [catalog, configured])
        let first = ModelPriceConfiguration(prices: ["anthropic": ["m": configured]]).applying(to: entry)
        #expect(first.cost == configured)
        #expect(first.providers.map(\.cost) == [configured, catalog])
    }

    @Test("A configured price also replaces unit prices, which would otherwise win")
    func replacesUnitPrices() {
        var entry = ModelRegistryEntry(id: UUID(), capabilities: [.completion], providers: [Self.binding("p", "m", cost: nil)])
        entry.prices = [PriceComponent(unit: .inputToken, usd: 9, per: 1_000_000)]
        let priced = ModelPriceConfiguration(prices: ["p": ["m": ModelCostBudget(inputPer1MUSD: 1)]]).applying(to: entry)
        #expect(priced.effectivePrices(binding: priced.primaryBinding).component(for: .inputToken)?.usd == 1)
    }

    @Test("The model manager serves configured prices, for models the app adds and ones with no price at all")
    func modelManager() async throws {
        let unpriced = Self.model("claude-unpriced", cost: nil)
        let priced = Self.model()
        let provider = try #require(ModelRegistryEntry.from(model: priced).primaryBinding?.providerId)
        let configured = ModelCostBudget(inputPer1MUSD: 1, outputPer1MUSD: 2)
        let manager = ModelManager(
            modelPrices: ModelPriceConfiguration(prices: [provider: ["claude-opus-4-6": configured, "claude-unpriced": configured]]),
            authProfileStore: AuthProfileStore(environment: [:])
        )
        try await manager.addModels([priced, unpriced])
        let costs = await Dictionary(uniqueKeysWithValues: manager.activeModels.map { ($0.modelName, $0.cost) })
        #expect(costs["claude-opus-4-6"] == ModelCostBudget(inputPer1MUSD: 1, outputPer1MUSD: 2, cachedInputPer1MUSD: 0.5, cacheWritePer1MUSD: 6.25))
        #expect(costs["claude-unpriced"] == configured)
    }

    @Test("Configured prices replace a bundled catalog's when the manager discovers it")
    func discoveredCatalog() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let manager = ModelManager(
            modelPrices: ModelPriceConfiguration(prices: ["anthropic": ["claude-opus-4-6": ModelCostBudget(inputPer1MUSD: 123)]]),
            authProfileStore: ProviderTestSupport.authStoreWithAllProvidersRegistered()
        )
        let opus = try #require(await manager.getAvailableModels().first { $0.modelName == "claude-opus-4-6" })
        #expect(opus.cost?.inputPer1MUSD == 123)
        #expect(opus.cost?.outputPer1MUSD == 25)
    }
}
