import Foundation
import SwiftAgentKit

struct RuntimeToolAvailabilitySnapshot: Sendable {
    let entry: ToolRegistryEntry
    let decision: ToolAvailabilityDecision
}

struct RuntimeToolTurnPolicySnapshot: Sendable {
    let availabilitySnapshots: [RuntimeToolAvailabilitySnapshot]
    let effectiveEntries: [ToolRegistryEntry]
    /// What nested calls may reach: allowed by availability and `callers` include tools, whether or not the model
    /// is offered the tool. Decisions are the availability plane's, before presentation (callers, deferral).
    let callableSnapshots: [RuntimeToolAvailabilitySnapshot]
    /// Deferred tools the model could load, with their decisions before deferral. A direct call to one of these is
    /// admitted and loads it.
    let deferredSnapshots: [RuntimeToolAvailabilitySnapshot]
    let dispatchContract: AgentRuntimeToolDispatchContract
    let groupIndex: ToolPolicyGroupIndex
    let nameIndex: ToolRegistryNameIndex
    let modePolicyContext: ModePolicyContext

    init(
        availabilitySnapshots: [RuntimeToolAvailabilitySnapshot],
        effectiveEntries: [ToolRegistryEntry],
        callableSnapshots: [RuntimeToolAvailabilitySnapshot] = [],
        deferredSnapshots: [RuntimeToolAvailabilitySnapshot] = [],
        dispatchContract: AgentRuntimeToolDispatchContract,
        groupIndex: ToolPolicyGroupIndex? = nil,
        nameIndex: ToolRegistryNameIndex? = nil,
        modePolicyContext: ModePolicyContext? = nil,
        catalogEntriesForNameIndex: [ToolRegistryEntry]? = nil
    ) {
        self.availabilitySnapshots = availabilitySnapshots
        self.effectiveEntries = effectiveEntries
        self.callableSnapshots = callableSnapshots
        self.deferredSnapshots = deferredSnapshots
        self.dispatchContract = dispatchContract
        let entriesForGroups = catalogEntriesForNameIndex ?? effectiveEntries
        let builtNameIndex = nameIndex ?? ToolRegistryNameIndex.build(entries: entriesForGroups)
        self.groupIndex = groupIndex ?? ToolPolicyGroupIndex.build(from: entriesForGroups)
        self.nameIndex = builtNameIndex
        self.modePolicyContext = modePolicyContext
            ?? ModePolicyContext(interactionMode: .agent, resolvedProfile: .builtIn(for: .agent))
    }

    /// This snapshot with only the tools whose registry name is in `allowlist`. Name resolution is unchanged, so a
    /// call to a removed tool still resolves, and is refused as unavailable. Narrowing what the model is offered
    /// leaves what nested calls may reach unchanged.
    func restricted(to allowlist: Set<String>) -> RuntimeToolTurnPolicySnapshot {
        RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: availabilitySnapshots.filter { allowlist.contains($0.entry.name) },
            effectiveEntries: effectiveEntries.filter { allowlist.contains($0.name) },
            callableSnapshots: callableSnapshots,
            deferredSnapshots: deferredSnapshots.filter { allowlist.contains($0.entry.name) },
            dispatchContract: dispatchContract,
            groupIndex: groupIndex,
            nameIndex: nameIndex,
            modePolicyContext: modePolicyContext
        )
    }

    /// This snapshot with any deferred tool named in `callNames` admitted as offered, and the names admitted.
    /// Models sometimes call a tool they saw in the directory without searching; rejecting a correct call on that
    /// technicality only costs a round trip.
    func admittingDeferredTools(named callNames: [String]) -> (snapshot: RuntimeToolTurnPolicySnapshot, admitted: [String]) {
        guard !deferredSnapshots.isEmpty else { return (self, []) }
        let deferredEntries = deferredSnapshots.map(\.entry)
        var admitted: [RuntimeToolAvailabilitySnapshot] = []
        for name in callNames where nameIndex.resolveEntry(named: name, in: effectiveEntries) == nil {
            guard let entry = nameIndex.resolveEntry(named: name, in: deferredEntries),
                  !admitted.contains(where: { $0.entry.name == entry.name }),
                  let original = deferredSnapshots.first(where: { $0.entry.name == entry.name })
            else { continue }
            admitted.append(original)
        }
        guard !admitted.isEmpty else { return (self, []) }
        let admittedNames = Set(admitted.map(\.entry.name))
        let snapshot = RuntimeToolTurnPolicySnapshot(
            availabilitySnapshots: availabilitySnapshots.filter { !admittedNames.contains($0.entry.name) } + admitted,
            effectiveEntries: (effectiveEntries + admitted.map(\.entry)).sorted { $0.name < $1.name },
            callableSnapshots: callableSnapshots,
            deferredSnapshots: deferredSnapshots.filter { !admittedNames.contains($0.entry.name) },
            dispatchContract: dispatchContract,
            groupIndex: groupIndex,
            nameIndex: nameIndex,
            modePolicyContext: modePolicyContext
        )
        return (snapshot, admitted.map(\.entry.name).sorted())
    }

    /// Whether the model can load deferred tools this turn, so an unknown-tool error can point at the search.
    var offersToolSearch: Bool {
        effectiveEntries.contains { $0.name == DeferredToolLoading.searchToolName }
    }

    var callableEntries: [ToolRegistryEntry] {
        callableSnapshots.map(\.entry)
    }

    var effectiveTools: [ToolDefinition] {
        effectiveEntries.map(\.definition)
    }
}

