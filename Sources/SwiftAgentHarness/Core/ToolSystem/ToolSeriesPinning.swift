import EasyJSON
import Foundation
import SwiftAgentKit

/// Pin and gate: on bindings with no way to change tools mid-series, the tool list a series started with stays
/// byte-identical until its next rebuild point. The list is stored with the series' pin, so a restart sends the same
/// bytes.
///
/// A tool that later drops out of the turn's surface keeps its pinned definition in the list, and calls to it are
/// refused at dispatch, which only admits the turn's own tools. A tool a later turn would describe differently keeps
/// its pinned definition. A tool that becomes available mid-series is appended after the pinned ones.
struct PinnedToolList: Sendable {
    /// What to advertise.
    var batch: ProviderToolSchemaBatchResult
    /// The list to pin.
    var pinned: [PinnedToolDefinition]
    var added: [String] = []
    /// Tools whose current definition differs from the pinned one.
    var drifted: [String] = []

    /// A list that starts a series.
    init(starting current: ProviderToolSchemaBatchResult) {
        batch = current
        pinned = current.pinnedDefinitions
    }

    /// The list for a request in a series that pinned `pinned`.
    init(continuing pinned: [PinnedToolDefinition], current: ProviderToolSchemaBatchResult) {
        let offered = current.pinnedDefinitions
        let offeredByName = Dictionary(offered.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let known = Set(pinned.map(\.name))
        let additions = offered.filter { !known.contains($0.name) }
        self.pinned = pinned + additions
        added = additions.map(\.name)
        drifted = pinned.filter { tool in offeredByName[tool.name].map { $0 != tool } ?? false }.map(\.name)
        batch = ProviderToolSchemaBatchResult(pinned: self.pinned, diagnostics: current.diagnostics)
    }

    static func fingerprint(_ definition: ToolDefinition) -> String {
        canonicalJSON(definition) ?? definition.name
    }

    static func canonicalJSON(_ value: some Encodable) -> String? {
        (try? JSONEncoder.sortedKeys.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}

extension ProviderToolSchemaBatchResult {
    /// The batch by value, as normalized for the provider.
    var pinnedDefinitions: [PinnedToolDefinition] {
        tools.map { tool in
            PinnedToolDefinition(
                name: tool.name,
                description: tool.description,
                parametersJSON: parameterSchemasByName[tool.name].flatMap(PinnedToolList.canonicalJSON) ?? "",
                definitionJSON: PinnedToolList.canonicalJSON(tool),
                strict: strictByName[tool.name]
            )
        }
    }

    init(pinned: [PinnedToolDefinition], diagnostics: [ToolSchemaNormalizationDiagnostic]) {
        var tools: [ToolDefinition] = []
        var schemas: [String: JSON] = [:]
        var strict: [String: Bool] = [:]
        for tool in pinned {
            let decoder = JSONDecoder()
            tools.append(
                tool.definitionJSON.flatMap { try? decoder.decode(ToolDefinition.self, from: Data($0.utf8)) }
                    ?? ToolDefinition(name: tool.name, description: tool.description, parameters: [], type: .function)
            )
            schemas[tool.name] = try? decoder.decode(JSON.self, from: Data(tool.parametersJSON.utf8))
            strict[tool.name] = tool.strict
        }
        self.init(tools: tools, parameterSchemasByName: schemas, strictByName: strict, diagnostics: diagnostics)
    }
}
