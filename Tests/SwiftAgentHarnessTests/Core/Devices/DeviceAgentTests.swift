import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: agents")
struct DeviceAgentTests {
    private static let name = "device__studio_mac__coder"

    /// An owner with one Mac, whose app offers a coding agent.
    private struct Rig {
        let service = DeviceService(store: TestDeviceStore())
        let calls = DeviceCalls()
        let connections: DeviceConnections
        let work: DeviceWork
        let app: DeviceHost
        let mac: DeviceSessionIdentity
        let pool: DefaultSubAgentPool
        let conversation = UUID()

        init(held: Bool = true, grace: TimeInterval = 60, workspace: WorkspaceRef? = nil) async throws {
            let work = DeviceWork(held: held)
            self.work = work
            connections = DeviceConnections(devices: service, calls: calls)
            mac = try await service.enrolled().identity
            let capabilities = DeviceCapabilities(
                agents: [.init(name: "coder", description: "Writes code.", hostGraceSeconds: grace)]
            )
            try await service.publish(capabilities, by: mac)
            app = DeviceHost(capabilities: capabilities, journal: MemoryJournal()) { try await work.run($0) }
            let delegates = LateBound<DeviceDelegates>()
            delegates.install(DeviceDelegates(devices: service, calls: calls) { [mac] _ in
                (InputSubmitter.localPrincipal, workspace.map { $0.deviceId == "mac" ? WorkspaceRef(deviceId: mac.deviceId, root: $0.root) : $0 })
            })
            pool = DefaultSubAgentPool(
                adapters: SubAgentDefaultAdapters.make(sessionStore: SubAgentRemoteTransportSessionStore(), deviceDelegates: delegates),
                hostingPolicyConfiguration: .empty
            )
        }

        var provider: DeviceToolProvider {
            DeviceToolProvider(devices: service, calls: calls, principal: InputSubmitter.localPrincipal, parkAfter: 30, runContext: { nil })
        }

        func connect() async -> DeviceLink {
            let link = DeviceLink(app, as: mac, to: connections)
            await waitUntil { await calls.isReachable(mac.deviceId) }
            return link
        }

        func entry() async throws -> ToolRegistryEntry {
            let manager = ToolManager(providers: [provider], descriptorValidationMode: .warning)
            return try #require(await manager.allRegisteredToolsAsync().map(ToolRegistryEntry.init(descriptor:)).first)
        }

        func delegate(granted: Bool = true) async throws -> (SubAgentTransportInvocationCorrelation, AsyncStream<SubAgentDelegateEvent>) {
            let entry = try await entry()
            var plan = try pool.planLaunch(
                SubAgentLaunchRequest(
                    context: .isolated, taskDescription: "Fix the build", subagentType: "device", agentID: entry.name,
                    permissionAlreadyGranted: granted
                ),
                parentConversationID: conversation
            )
            plan.asyncHandleID = "call_1"
            let row = try #require(await pool.listSubAgents(from: [entry], routingContext: nil, conversationID: nil).first)
            let result = try await pool.invokeSubAgent(
                launchPlan: plan, registryEntry: row, toolEntry: entry, parentConversationID: conversation
            )
            guard case .remoteStarted(let correlation) = result.outcome else {
                throw SubAgentPoolError.operationFailed(reason: "the work stayed here")
            }
            return (correlation, await pool.streamDelegateEvents(.init(correlation: correlation, parentConversationID: conversation)))
        }
    }

    private static func ending(_ events: AsyncStream<SubAgentDelegateEvent>) async -> SubAgentDelegateEvent? {
        for await event in events where event.phase == .done || event.phase == .failed { return event }
        return nil
    }

    @Test("An agent is declared as a delegate of its device, and never as a plain tool")
    func declared() async throws {
        let rig = try await Rig()
        let entry = try await rig.entry()
        #expect(entry.name == Self.name && entry.host == .device(rig.mac.deviceId))
        #expect(entry.description.contains("\"coder\" agent on Studio Mac (desktop)"))
        #expect(entry.callers == [.model])
        #expect(entry.policyTags.isSuperset(of: [.requiresApproval, .exactContentObservation, .compactionProtected]))
        #expect(rig.pool.isDelegateTool(entry: entry) && SubAgentTransportKind.resolve(for: entry) == .device)
        let row = try #require(await rig.pool.listSubAgents(from: [entry], routingContext: nil, conversationID: nil).first)
        #expect(row.transportKind == "device" && row.permissionPolicy == .askUser && row.defaultTrustLevel == .knownParty)
        // It says nothing until it is done, so silence isn't a sign that it hangs.
        #expect(row.longRunning == true && row.limits.idleTimeoutSeconds == nil)
        await #expect(throws: DeviceToolProvider.Error.agentCalledAsTool(Self.name)) {
            try await rig.provider.executeTool(ToolCall(name: Self.name, arguments: .object([:]), id: "t"))
        }
    }

    @Test("The agent gets the brief, and the folder only when it is on that device", arguments: ["mac", "other"])
    func task(workspaceDevice: String) async throws {
        let rig = try await Rig(held: false, workspace: WorkspaceRef(deviceId: workspaceDevice, root: "/src/app"))
        let link = await rig.connect()
        let (_, events) = try await rig.delegate()
        let ending = try #require(await Self.ending(events))
        #expect(ending.phase == .done && ending.completionSource == "ran coder" && ending.asyncHandleID == "call_1")
        let call = try #require(await rig.work.started.first)
        #expect(DeviceAgentTask(call) == DeviceAgentTask(
            instructions: "Fix the build", workspaceRoot: workspaceDevice == "mac" ? "/src/app" : nil
        ))
        withExtendedLifetime(link) {}
    }

    @Test("An agent on a device that is away fails at once, saying nothing ran")
    func offline() async throws {
        let rig = try await Rig()
        let ending = try #require(await Self.ending(rig.delegate().1))
        #expect(ending.phase == .failed && ending.error?.contains("never ran") == true)
    }

    @Test("Work goes on while the device is out of reach, and its report arrives afterwards")
    func acrossDrop() async throws {
        let rig = try await Rig()
        let link = await rig.connect()
        let (_, events) = try await rig.delegate()
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        await rig.work.release()
        let again = await rig.connect()
        #expect(await Self.ending(events)?.completionSource == "ran coder")
        #expect(await rig.work.started.count == 1)
        withExtendedLifetime(again) {}
    }

    @Test("A device that stays away ends the work as unknown, not as failed to start")
    func graceOver() async throws {
        let rig = try await Rig(grace: 0.2)
        let link = await rig.connect()
        let (_, events) = try await rig.delegate()
        await waitUntil { await rig.work.started.count == 1 }
        await link.cut()
        let ending = try #require(await Self.ending(events))
        #expect(ending.phase == .failed && ending.error?.contains("outcomeUnknown") == true)
        await rig.work.release()
    }

    @Test("Cancelling stops the agent on the device")
    func cancelled() async throws {
        let rig = try await Rig()
        let link = await rig.connect()
        let (correlation, events) = try await rig.delegate()
        await waitUntil { await rig.work.started.count == 1 }
        let result = try await rig.pool.cancelTransport(.init(
            lifecycleID: correlation.lifecycleID, transportKind: .device, sessionHandleID: correlation.sessionHandleID, completionHandleID: nil
        ))
        #expect(result.disposition == .cancelled)
        #expect(await Self.ending(events)?.error == "cancelled_by_operator")
        await waitUntil { link.sent.contains { if case .cancel = $0 { true } else { false } } }
        await waitUntil { await rig.work.cancelled == 1 }
        #expect(await rig.work.cancelled == 1)
        #expect(await rig.calls.openCallIDs.isEmpty)
    }

    @Test("Nothing reaches the device before the person allowed it")
    func approval() async throws {
        let rig = try await Rig(held: false)
        let link = await rig.connect()
        let (correlation, events) = try await rig.delegate(granted: false)
        #expect(!link.sent.contains { if case .invoke = $0 { true } else { false } })
        _ = try await rig.pool.resolveTransportPermission(.init(
            lifecycleID: correlation.lifecycleID, transportKind: .device, sessionHandleID: correlation.sessionHandleID,
            completionHandleID: nil, parentConversationID: rig.conversation, approvalRoute: .user, decision: .approved, source: "test"
        ))
        #expect(await Self.ending(events)?.phase == .done)
    }

    @Test("Without a way to reach devices the work is refused, never done here")
    func noFallback() async throws {
        let rig = try await Rig()
        let entry = try await rig.entry()
        let pool = DefaultSubAgentPool(adapters: [InProcessSubAgentTransportAdapter()], hostingPolicyConfiguration: .empty)
        let row = try #require(await pool.listSubAgents(from: [entry], routingContext: nil, conversationID: nil).first)
        let plan = try pool.planLaunch(
            SubAgentLaunchRequest(context: .isolated, taskDescription: "x", subagentType: "device", agentID: entry.name),
            parentConversationID: rig.conversation
        )
        await #expect(throws: SubAgentPoolError.transportUnavailable(kind: .device)) {
            try await pool.invokeSubAgent(launchPlan: plan, registryEntry: row, toolEntry: entry, parentConversationID: rig.conversation)
        }
    }

    @Test("A conversation hands work to a device's agent")
    func throughATurn() async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: Self.name, callArguments: .object(["instructions": .string("Fix it.")]))
        let gateway = try await store.boot(createConversation: true, model: model)
        let mac = try await gateway.host.devices.enrolled().identity
        let work = DeviceWork()
        let app = DeviceHost(
            capabilities: DeviceCapabilities(agents: [.init(name: "coder", description: "Writes code.")]), journal: MemoryJournal()
        ) { try await work.run($0) }
        let link = DeviceLink(app, as: mac, to: gateway.host.deviceConnections)
        let calls = await gateway.runtime.deps.deviceCalls
        await waitUntil { await calls.isReachable(mac.deviceId) }
        let id = try await gateway.conversationID()
        let outcome = try await gateway.append("fix it", conversationID: id)
        await waitUntil(timeoutMS: 10_000) { await !gateway.lifecycleEvents(id, .toolApprovalRequired).isEmpty }
        #expect(await work.started.isEmpty)
        try await gateway.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
            conversationID: id, runID: outcome.response.runId, toolName: Self.name, route: .user, status: .approved, source: "test", reason: nil
        )
        await waitUntil(timeoutMS: 10_000) { await work.started.count == 1 }
        #expect(await work.started.map(\.kind) == [.agent])
        await waitUntil(timeoutMS: 10_000) {
            let lifecycle = await gateway.host.subAgentSpawnService.lifecycleSnapshot(parentConversationID: id)
            return lifecycle.entries.first?.phase == .done
        }
        let lifecycle = await gateway.host.subAgentSpawnService.lifecycleSnapshot(parentConversationID: id)
        #expect(lifecycle.entries.first?.phase == .done)
        withExtendedLifetime(link) {}
    }
}
