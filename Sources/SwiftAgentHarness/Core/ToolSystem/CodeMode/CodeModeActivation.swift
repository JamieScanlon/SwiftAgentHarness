import EasyJSON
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

    /// What a run does when the executor can't start.
    public enum ExecutorFailureBehavior: String, Sendable, Codable {
        /// The run ends with an error.
        case fail
        /// The run uses the direct tool catalog instead, and the model is told so.
        case direct
    }

    public var activation: Activation
    /// Per-model overrides keyed by model name (endpoint model id); they win over ``activation``.
    public var modelOverrides: [String: Bool]
    /// Checked when a run starts, never in the middle of one.
    public var onExecutorFailure: ExecutorFailureBehavior

    public init(
        activation: Activation = .auto,
        modelOverrides: [String: Bool] = [:],
        onExecutorFailure: ExecutorFailureBehavior = .fail
    ) {
        self.activation = activation
        self.modelOverrides = modelOverrides
        self.onExecutorFailure = onExecutorFailure
    }
}

/// Whether the executor starts: it loads, opens a VM and runs an empty program.
enum CodeModeExecutorCheck {
    /// Two `code` calls in a row whose VM didn't start end the run.
    static let maxConsecutiveFailures = 2
    static let runFailureDetail = "code_executor_unavailable"
    static let fallbackNotice = "Code mode is off for this run because its executor couldn't start. "
        + "The `code` tool isn't available; call the listed tools directly."

    private struct NoServices: ProgramHostServices {
        func respond(to request: JSON) -> Result<String?, ProgramServiceError> {
            .failure(ProgramServiceError(message: "Not available."))
        }
    }

    /// `nil` when the executor started, otherwise why it didn't.
    static func failure(_ installation: CodeModeInstallation) async -> String? {
        switch await installation.engine() {
        case .failure(let error):
            return message(error)
        case .success(let engine):
            do {
                let start = ProgramStart(source: "return null;", seed: 1, startedAt: Date(), limits: installation.limits)
                _ = try await engine.open(start, services: NoServices()).run()
                return nil
            } catch {
                return message(error)
            }
        }
    }

    static func message(_ error: any Error) -> String {
        if case .engine(let message)? = error as? ProgramEngineError { return message }
        return "\(error)"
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
