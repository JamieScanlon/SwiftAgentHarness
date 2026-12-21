import EasyJSON
import Foundation
import Logging

/// Prices the host sets for models, over the ones the bundled catalogs and provider discovery report.
///
/// Read from `settings.modelPrices`, and passed to ``ModelManager`` so every cost the harness projects, caps or
/// reports uses them.
public struct ModelPriceConfiguration: Sendable, Equatable {
    /// Prices by provider id, then by the model id that provider uses. A price left nil keeps its catalog value.
    public var prices: [ProviderID: [String: ModelCostBudget]]

    public static let none = ModelPriceConfiguration(prices: [:])

    public init(prices: [ProviderID: [String: ModelCostBudget]]) {
        self.prices = prices
    }

    /// A price that can't be used (an unknown name, a negative or non-numeric amount) is skipped with a warning, and
    /// the model's other prices still apply.
    public static func load(from document: PromptConfigDocument, logger: Logger? = nil) -> ModelPriceConfiguration {
        guard case .object(let settings)? = document.settings, let raw = settings["modelPrices"] else { return .none }
        guard case .object(let providers) = raw else {
            logger?.warning("settings.modelPrices must be an object; ignored")
            return .none
        }
        var prices: [ProviderID: [String: ModelCostBudget]] = [:]
        for (providerID, rawModels) in providers {
            guard case .object(let models) = rawModels else {
                logger?.warning("settings.modelPrices.\(providerID) must be an object of model ids; ignored")
                continue
            }
            for (modelID, rawPrice) in models {
                let path = "settings.modelPrices.\(providerID).\(modelID)"
                guard case .object(let fields) = rawPrice else {
                    logger?.warning("\(path) must be an object of prices; ignored")
                    continue
                }
                let cost = cost(from: fields, path: path, logger: logger)
                guard cost != ModelCostBudget() else { continue }
                prices[providerID, default: [:]][modelID] = cost
            }
        }
        return ModelPriceConfiguration(prices: prices)
    }

    private static func cost(from fields: [String: JSON], path: String, logger: Logger?) -> ModelCostBudget {
        var cost = ModelCostBudget()
        for (name, value) in fields {
            guard let field = priceFields[name] else {
                logger?.warning("\(path) has an unknown price \"\(name)\"; ignored")
                continue
            }
            guard let amount = amount(value), amount.isFinite, amount >= 0 else {
                logger?.warning("\(path).\(name) must be a number of US dollars, zero or more; ignored")
                continue
            }
            cost[keyPath: field] = amount
        }
        return cost
    }

    private static var priceFields: [String: WritableKeyPath<ModelCostBudget, Double?>] {
        [
            "inputPer1MUSD": \.inputPer1MUSD,
            "outputPer1MUSD": \.outputPer1MUSD,
            "cachedInputPer1MUSD": \.cachedInputPer1MUSD,
            "cacheWritePer1MUSD": \.cacheWritePer1MUSD,
        ]
    }

    private static func amount(_ value: JSON) -> Double? {
        switch value {
        case .integer(let amount): Double(amount)
        case .double(let amount): amount
        default: nil
        }
    }

    /// The entry with these prices on each binding they name, and on the entry itself when they name its first one.
    func applying(to entry: ModelRegistryEntry) -> ModelRegistryEntry {
        guard !prices.isEmpty else { return entry }
        var priced = entry
        for index in entry.providers.indices {
            let binding = entry.providers[index]
            guard let configured = prices[binding.providerId]?[binding.endpointModelId] else { continue }
            let cost = (binding.cost ?? entry.cost ?? ModelCostBudget()).overriding(with: configured)
            priced.providers[index].cost = cost
            // Unit prices win over `cost`, so a row that declares them needs the new ones there too.
            if binding.prices?.isEmpty == false || !entry.prices.isEmpty {
                priced.providers[index].prices = .fromLegacy(cost)
            }
            if index == entry.providers.startIndex { priced.cost = cost }
        }
        return priced
    }
}

private extension ModelCostBudget {
    func overriding(with other: ModelCostBudget) -> ModelCostBudget {
        ModelCostBudget(
            inputPer1MUSD: other.inputPer1MUSD ?? inputPer1MUSD,
            outputPer1MUSD: other.outputPer1MUSD ?? outputPer1MUSD,
            cachedInputPer1MUSD: other.cachedInputPer1MUSD ?? cachedInputPer1MUSD,
            cacheWritePer1MUSD: other.cacheWritePer1MUSD ?? cacheWritePer1MUSD
        )
    }
}
