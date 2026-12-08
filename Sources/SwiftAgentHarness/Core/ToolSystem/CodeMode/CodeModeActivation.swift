import Foundation

/// Whether a model writes short, correct programs reliably enough for code mode. Evaluated, never assumed.
public enum CodeModeSuitability: String, Sendable, Codable, Hashable {
    case evaluated
    case unsuitable
}

/// When the model is offered the `code` tool instead of the full tool catalog.
public struct CodeModeConfiguration: Sendable, Equatable {
    public enum Activation: String, Sendable, Codable {
        /// On only for models whose registry entry is marked ``CodeModeSuitability/evaluated``.
        case auto
        case on
        case off
    }

    public var activation: Activation
    /// Per-model overrides keyed by model name (endpoint model id); they win over ``activation``.
    public var modelOverrides: [String: Bool]

    public init(activation: Activation = .auto, modelOverrides: [String: Bool] = [:]) {
        self.activation = activation
        self.modelOverrides = modelOverrides
    }
}

enum CodeModeActivation {
    static func isActive(_ configuration: CodeModeConfiguration, modelName: String, suitability: CodeModeSuitability?) -> Bool {
        if let forced = configuration.modelOverrides[modelName] { return forced }
        switch configuration.activation {
        case .on: return true
        case .off: return false
        case .auto: return suitability == .evaluated
        }
    }

    /// The offered list under code mode: `code` (described with the declarations of everything programs may call),
    /// the tools only the model may call, and the search tool when anything is deferred. Everything else stays
    /// callable from programs but is withheld from the model. With code mode off, `code` is withheld.
    static func offered(
        _ decisions: [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)],
        active: Bool,
        callable: [ToolRegistryEntry],
        deferredNames: Set<String>
    ) -> [(entry: ToolRegistryEntry, decision: ToolAvailabilityDecision)] {
        decisions.map { pair in
            let isCode = pair.entry.name == CodeToolProvider.toolName
            guard active else {
                return isCode ? (pair.entry, pair.decision.withheldFromModel(.behindCodeMode)) : pair
            }
            if isCode {
                let catalog = CodeModeCatalog(
                    entries: callable.filter { $0.name != CodeToolProvider.toolName },
                    deferredNames: deferredNames
                )
                return (pair.entry.replacingDescription(CodeToolProvider.description(section: catalog.section())), pair.decision)
            }
            let directOnly = !pair.entry.callers.contains(.tools)
            if directOnly || pair.entry.name == DeferredToolLoading.searchToolName { return pair }
            guard pair.decision.isAdvertisedToModel else { return pair }
            return (pair.entry, pair.decision.withheldFromModel(.behindCodeMode))
        }
    }
}
