import Foundation
import Logging
import SwiftAgentKit

/// Pin and gate: on bindings with no way to change tools mid-series, the tool list advertised when a series starts
/// stays byte-identical until its next rebuild point.
///
/// A tool that later drops out of the turn's surface keeps its pinned definition in the list, and calls to it are
/// refused at dispatch, which only admits the turn's own tools. A tool a later turn would describe differently keeps
/// its pinned definition, and the difference is logged once per tool. A tool that becomes available mid-series is
/// appended after the pinned ones.
actor ToolSeriesPinStore {
    private struct Series {
        var key: String
        var entries: [ToolRegistryEntry]
        var loggedDrift: Set<String> = []
    }

    private var series: [UUID: Series] = [:]
    private let capacity: Int

    init(capacity: Int = 512) {
        self.capacity = capacity
    }

    /// The entries to advertise for this request.
    func advertise(
        current: [ToolRegistryEntry],
        conversationID: UUID,
        seriesKey: String,
        logger: Logger?
    ) -> [ToolRegistryEntry] {
        guard var pinned = series[conversationID], pinned.key == seriesKey else {
            if series.count >= capacity, series[conversationID] == nil, let evicted = series.keys.first {
                series[evicted] = nil
            }
            series[conversationID] = Series(key: seriesKey, entries: current)
            return current
        }
        let currentByName = Dictionary(current.map { ($0.definition.name, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in pinned.entries {
            guard let now = currentByName[entry.definition.name], !pinned.loggedDrift.contains(entry.definition.name) else { continue }
            if Self.fingerprint(now.definition) != Self.fingerprint(entry.definition) {
                pinned.loggedDrift.insert(entry.definition.name)
                logger?.info("[ToolSeries] \(entry.definition.name) changed mid-series; keeping its pinned definition until the next rebuild point conversation=\(conversationID)")
            }
        }
        let pinnedNames = Set(pinned.entries.map(\.definition.name))
        let additions = current.filter { !pinnedNames.contains($0.definition.name) }
        if !additions.isEmpty {
            pinned.entries.append(contentsOf: additions)
            logger?.info("[ToolSeries] appended \(additions.map(\.definition.name).joined(separator: ", ")) to the pinned tool list conversation=\(conversationID)")
        }
        series[conversationID] = pinned
        return pinned.entries
    }

    func pinnedNames(conversationID: UUID) -> [String] {
        series[conversationID]?.entries.map(\.definition.name) ?? []
    }

    /// The series a request belongs to: the pinned prompt it sends, on the model it sends to.
    static func seriesKey(systemPrompt: String?, model: Model) -> String {
        "\(PromptSeries.modelKey(for: model))|\(SystemPromptDispatchCodec.sha256Digest(of: systemPrompt ?? ""))"
    }

    static func fingerprint(_ definition: ToolDefinition) -> String {
        (try? JSONEncoder.sortedKeys.encode(definition)).map { String(decoding: $0, as: UTF8.self) } ?? definition.name
    }
}
