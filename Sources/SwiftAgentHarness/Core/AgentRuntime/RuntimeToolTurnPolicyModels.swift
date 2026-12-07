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
    let dispatchContract: AgentRuntimeToolDispatchContract
    let groupIndex: ToolPolicyGroupIndex
    let nameIndex: ToolRegistryNameIndex
    let modePolicyContext: ModePolicyContext

    init(
        availabilitySnapshots: [RuntimeToolAvailabilitySnapshot],
        effectiveEntries: [ToolRegistryEntry],
        callableSnapshots: [RuntimeToolAvailabilitySnapshot] = [],
        dispatchContract: AgentRuntimeToolDispatchContract,
        groupIndex: ToolPolicyGroupIndex? = nil,
        nameIndex: ToolRegistryNameIndex? = nil,
        modePolicyContext: ModePolicyContext? = nil,
        catalogEntriesForNameIndex: [ToolRegistryEntry]? = nil
    ) {
        self.availabilitySnapshots = availabilitySnapshots
        self.effectiveEntries = effectiveEntries
        self.callableSnapshots = callableSnapshots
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
            dispatchContract: dispatchContract,
            groupIndex: groupIndex,
            nameIndex: nameIndex,
            modePolicyContext: modePolicyContext
        )
    }

    var callableEntries: [ToolRegistryEntry] {
        callableSnapshots.map(\.entry)
    }

    var effectiveTools: [ToolDefinition] {
        effectiveEntries.map(\.definition)
    }
}

