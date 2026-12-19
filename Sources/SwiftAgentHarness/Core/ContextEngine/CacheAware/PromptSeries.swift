import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// The cache-breaking events a prompt series may end at. Anything else that breaks the prefix is a bug.
public enum PromptSeriesRebuildPoint: String, Sendable, Equatable, Codable, CaseIterable {
    case newConversation = "new-conversation"
    case compaction
    case modelChange = "model-change"
    case toolSurfaceChange = "tool-surface-change"
    case operatorRefresh = "operator-refresh"
    /// The first request of a conversation from before pinning existed.
    case migration
}

/// What a series pins when it starts: the system prompt as rendered, by section, and the facts whose change is a
/// rebuild point.
struct PromptSeriesPin: Codable, Sendable, Equatable {
    var text: String
    /// Section texts by name, in prompt order.
    var sections: [String: String]
    var order: [String]
    var modelKey: String
    var toolSurface: String
    var refreshGeneration: Int
    var reason: PromptSeriesRebuildPoint
    var tools: [PinnedToolDefinition]?
    var effort: String?
}

/// The current prompt state: the pin with every later update replayed in order.
struct PromptSeriesState: Sendable, Equatable {
    var sections: [String: String]
    var order: [String]
    var tools: [PinnedToolDefinition]
    var effort: String?
}

/// A pin, stored in the history where its series starts and never sent to a model.
enum PromptSeriesPinMessage {
    static let openingTag = "<prompt-series-pin>"
    static let closingTag = "</prompt-series-pin>"

    static func isPin(_ message: Message) -> Bool {
        message.role == .system && message.content.hasPrefix(openingTag)
    }

    static func message(_ pin: PromptSeriesPin, id: UUID = UUID(), at date: Date = Date()) -> Message? {
        guard let data = try? JSONEncoder.sortedKeys.encode(pin), let json = String(data: data, encoding: .utf8) else { return nil }
        return HarnessInjectedMessageMetadata.systemMessage(id: id, content: "\(openingTag)\n\(json)\n\(closingTag)", timestamp: date)
    }

    static func parse(_ message: Message) -> PromptSeriesPin? {
        guard isPin(message) else { return nil }
        let body = message.content.dropFirst(openingTag.count).dropLast(closingTag.count)
        return try? JSONDecoder().decode(PromptSeriesPin.self, from: Data(body.utf8))
    }
}

enum PromptSeries {
    /// Pseudo-section for text ahead of the named sections (a provider's stable prefix).
    static let preambleSection = "preamble"

    /// The latest pin in the history and its index.
    static func latestPin(in messages: [Message]) -> (index: Int, pin: PromptSeriesPin)? {
        for index in messages.indices.reversed() {
            if let pin = PromptSeriesPinMessage.parse(messages[index]) { return (index, pin) }
        }
        return nil
    }

    /// `currentPrompt(history)` and `currentTools(history)`: the latest pin with every update after it applied.
    static func currentState(_ messages: [Message]) -> PromptSeriesState? {
        guard let (index, pin) = latestPin(in: messages) else { return nil }
        var state = PromptSeriesState(sections: pin.sections, order: pin.order, tools: pin.tools ?? [], effort: pin.effort)
        for message in messages[(index + 1)...] where ContextUpdateMessage.isUpdate(message) {
            guard let update = ContextUpdateMessage.parse(message.content) else { continue }
            apply(update, to: &state)
        }
        return state
    }

    /// The current pin again with a new tool list, for the point in the history where the list grew.
    static func amendedPin(tools: [PinnedToolDefinition], history: [Message], at date: Date = Date()) -> Message? {
        guard var pin = latestPin(in: history)?.pin, let state = currentState(history) else { return nil }
        pin.sections = state.sections
        pin.order = state.order
        pin.effort = state.effort
        pin.reason = .toolSurfaceChange
        pin.tools = tools
        return PromptSeriesPinMessage.message(pin, at: date)
    }

    static func apply(_ update: ContextUpdate, to state: inout PromptSeriesState) {
        for section in update.sections {
            if let text = section.text {
                if state.sections[section.name] == nil, !state.order.contains(section.name) { state.order.append(section.name) }
                state.sections[section.name] = text
            } else {
                state.sections[section.name] = nil
                state.order.removeAll { $0 == section.name }
            }
        }
        let removed = Set(update.toolsRemoved)
        state.tools.removeAll { removed.contains($0.name) }
        for tool in update.toolsAdded {
            if let existing = state.tools.firstIndex(where: { $0.name == tool.name }) {
                state.tools[existing] = tool
            } else {
                state.tools.append(tool)
            }
        }
        if let effort = update.effort { state.effort = effort }
    }

    /// The changed sections between the current state and a fresh render. A reordering of existing sections sends
    /// the whole current prompt in its new order.
    static func diff(current: PromptSeriesState, freshSections: [String: String], freshOrder: [String]) -> ContextUpdate? {
        let fresh = freshSections.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let currentNonEmpty = current.sections.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let freshNames = freshOrder.filter { fresh[$0] != nil }
        let shared = freshNames.filter { currentNonEmpty[$0] != nil }
        let currentShared = current.order.filter { fresh[$0] != nil && currentNonEmpty[$0] != nil }
        var update = ContextUpdate()
        if shared != currentShared {
            update.sections = freshNames.map { ($0, fresh[$0]) }
            for name in current.order where currentNonEmpty[name] != nil && fresh[name] == nil {
                update.sections.append((name, nil))
            }
            return update
        }
        for name in freshNames where fresh[name] != currentNonEmpty[name] {
            update.sections.append((name, fresh[name]))
        }
        for name in current.order where currentNonEmpty[name] != nil && fresh[name] == nil {
            update.sections.append((name, nil))
        }
        return update.isEmpty ? nil : update
    }

    /// The rebuild point a fresh assembly lands on, or nil when the current series continues.
    static func rebuildPoint(
        pin: PromptSeriesPin?,
        history: [Message],
        compacted: Bool = false,
        modelKey: String,
        toolSurface: String,
        refreshGeneration: Int
    ) -> PromptSeriesRebuildPoint? {
        guard let pin else {
            if compacted { return .compaction }
            return history.contains(where: { $0.role == .assistant }) ? .migration : .newConversation
        }
        if pin.modelKey != modelKey { return .modelChange }
        if pin.toolSurface != toolSurface { return .toolSurfaceChange }
        if pin.refreshGeneration != refreshGeneration { return .operatorRefresh }
        return nil
    }

    static func modelKey(for model: Model) -> String {
        "\(model.modelProtocol.rawValue)|\(model.serverURL.absoluteString)|\(model.modelName)"
    }
}

/// The binding facts a series is planned with.
struct PromptSeriesPolicy: Sendable, Equatable {
    var encoding: ProviderPromptUpdateEncoding
    var modelKey: String
    var toolSurface: String
    var refreshGeneration: Int
    /// The effort level the next reply is generated at.
    var effort: String? = nil
    var effortEncoding: ProviderEffortUpdateEncoding = .breaksCache

    /// Metadata key holding the operator's refresh counter; bumping it is a rebuild point.
    static let refreshGenerationMetadataKey = "promptSeriesRefreshGeneration"

    static func bumpingRefreshGeneration(in metadata: JSON?) -> JSON {
        var root: [String: JSON] = if case .object(let existing)? = metadata { existing } else { [:] }
        root[refreshGenerationMetadataKey] = .integer(refreshGeneration(from: metadata) + 1)
        return .object(root)
    }

    static func refreshGeneration(from metadata: JSON?) -> Int {
        guard case .object(let root)? = metadata else { return 0 }
        switch root[refreshGenerationMetadataKey] {
        case .integer(let value)?: return value
        case .string(let value)?: return Int(value) ?? 0
        default: return 0
        }
    }

    /// The section names and texts a render contributes, in prompt order, with any provider prefix first.
    static func sections(from product: SystemPromptAssemblyRenderProduct, providerStablePrefix: String?) -> (texts: [String: String], order: [String]) {
        var texts: [String: String] = [:]
        var order: [String] = []
        if let prefix = providerStablePrefix?.trimmingCharacters(in: .whitespacesAndNewlines), !prefix.isEmpty {
            texts[PromptSeries.preambleSection] = prefix
            order.append(PromptSeries.preambleSection)
        }
        for name in SystemPromptSectionName.stableAssemblyOrder + SystemPromptSectionName.volatileAssemblyOrder {
            guard let text = product.sections[name], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            texts[name.rawValue] = text
            order.append(name.rawValue)
        }
        return (texts, order)
    }
}

/// What one assembly did to the series.
struct PromptSeriesOutcome: Sendable {
    /// The prompt to send: the pinned text.
    var promptText: String
    /// A pin to store where the new series starts.
    var newPin: Message?
    /// An update to store at the end of the history.
    var update: Message?
    var rebuild: PromptSeriesRebuildPoint?
    /// What a series starting with this request would pin.
    var fresh: PromptSeriesPin?
    /// The effort moved on a binding that can't express it in history: this request pays a full cache write.
    var effortChangeBreaksCache = false

    /// The outcome once this request turns out to commit a compaction, which starts a new series.
    func restartingAfterCompaction(now: Date = Date()) -> PromptSeriesOutcome? {
        guard var pin = fresh else { return nil }
        pin.reason = .compaction
        return PromptSeriesOutcome(
            promptText: pin.text, newPin: PromptSeriesPinMessage.message(pin, at: now), rebuild: .compaction, fresh: pin
        )
    }
}

enum PromptSeriesPlanner {
    /// Pins on a rebuild point; otherwise sends the pinned prompt and, where the binding can carry them in history,
    /// describes what changed as an update. Collapsed bindings keep the pinned prompt until the next rebuild point.
    static func plan(
        history: [Message],
        compacted: Bool = false,
        freshText: String,
        freshSections: [String: String],
        freshOrder: [String],
        modelKey: String,
        toolSurface: String,
        refreshGeneration: Int,
        encoding: ProviderPromptUpdateEncoding,
        effort: String? = nil,
        effortEncoding: ProviderEffortUpdateEncoding = .breaksCache,
        now: Date = Date()
    ) -> PromptSeriesOutcome {
        let latest = PromptSeries.latestPin(in: history)
        var fresh = PromptSeriesPin(
            text: freshText,
            sections: freshSections,
            order: freshOrder,
            modelKey: modelKey,
            toolSurface: toolSurface,
            refreshGeneration: refreshGeneration,
            reason: .newConversation,
            tools: nil,
            effort: effort
        )
        if let reason = PromptSeries.rebuildPoint(
            pin: latest?.pin,
            history: history,
            compacted: compacted,
            modelKey: modelKey,
            toolSurface: toolSurface,
            refreshGeneration: refreshGeneration
        ) {
            fresh.reason = reason
            return PromptSeriesOutcome(promptText: freshText, newPin: PromptSeriesPinMessage.message(fresh, at: now), rebuild: reason, fresh: fresh)
        }
        guard let latest, let state = PromptSeries.currentState(history) else {
            return PromptSeriesOutcome(promptText: freshText, fresh: fresh)
        }
        var update = encoding == .collapse
            ? ContextUpdate()
            : (PromptSeries.diff(current: state, freshSections: freshSections, freshOrder: freshOrder) ?? ContextUpdate())
        let effortChanged = effort != nil && effort != state.effort
        if effortChanged { update.effort = effort }
        return PromptSeriesOutcome(
            promptText: latest.pin.text,
            newPin: nil,
            update: update.isEmpty ? nil : ContextUpdateMessage.message(update, at: now),
            rebuild: nil,
            fresh: fresh,
            effortChangeBreaksCache: effortChanged && state.effort != nil && effortEncoding == .breaksCache
        )
    }
}
