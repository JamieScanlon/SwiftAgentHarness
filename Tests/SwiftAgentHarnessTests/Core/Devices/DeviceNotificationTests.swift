import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: notifications")
struct DeviceNotificationTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let connections: DeviceConnections
    private let local = InputSubmitter.localPrincipal

    init() { connections = DeviceConnections(devices: service) }

    private func notifications(_ transport: RecordingTransport) -> [DeviceNotification] {
        transport.sent.compactMap { if case .notification(let one)? = DeviceServerFrame.decode($0) { one } else { nil } }
    }

    private func connect(_ name: String, _ transport: RecordingTransport, active: Bool, quiet: Bool = false) async throws -> UUID {
        let device = try await service.enrolled(name: name, deviceClass: .phone).identity
        let id = try #require(await connections.connect(device, over: transport.transport))
        await connections.receive(.state(.init(foreground: active, idleSeconds: active ? 0 : nil, quiet: quiet)), from: id)
        return id
    }

    private let news = DeviceNotification(.finished, conversationId: UUID(), runId: nil, title: "Nightly build", createdAt: Date(timeIntervalSince1970: 1_000))

    @Test("Only the device in use hears, and in a focus mode it hears quietly")
    func followsAttention() async throws {
        let (inUse, other) = (RecordingTransport(), RecordingTransport())
        _ = try await connect("Phone", inUse, active: true, quiet: true)
        _ = try await connect("Tablet", other, active: false)
        await connections.notify(news, principal: local)
        var quiet = news
        quiet.quiet = true
        #expect(notifications(inUse) == [quiet])
        #expect(notifications(other).isEmpty)
    }

    @Test("With none in use every connected device hears; with none connected the host does")
    func nobodyThere() async throws {
        let pushed = Mutex<[(DeviceNotification, String)]>([])
        connections.onUnreachable.install { notification, principal in pushed.withLock { $0.append((notification, principal)) } }
        let transports = [RecordingTransport(), RecordingTransport()]
        var ids: [UUID] = []
        for (index, transport) in transports.enumerated() { ids.append(try await connect("Device \(index)", transport, active: false)) }
        await connections.notify(news, principal: "account:other")
        #expect(pushed.withLock { $0.map(\.1) } == ["account:other"])
        await connections.notify(news, principal: local)
        #expect(transports.map { notifications($0).count } == [1, 1])
        #expect(pushed.withLock { $0.count } == 1)
        for id in ids { await connections.disconnect(id) }
        await connections.notify(news, principal: local)
        #expect(pushed.withLock { $0.last?.0 } == news)
    }

    @Test("A run is news when nobody started it in person, and only when it ended by itself")
    func whichRuns() {
        func kind(_ origin: RunLaneOriginKind, _ category: ConversationRunTerminalCategory) -> DeviceNotification.Kind? {
            DeviceNotification.kind(forRunFrom: origin, ending: ConversationRunTerminalReason(category: category))
        }
        for origin in [RunLaneOriginKind.trigger(.cron), .pendingCompletionResume] {
            #expect(kind(origin, .naturalStop) == .finished)
            #expect(kind(origin, .failure) == .failed)
            #expect(kind(origin, .boundedStop) == .failed)
            #expect(kind(origin, .externalCancellation) == nil)
        }
        for origin in [RunLaneOriginKind.interactive, .subagentSpawn, .planExitDenialResume] { #expect(kind(origin, .naturalStop) == nil) }
    }

    @Test("A wake is news after a real wait on anything but the owner")
    func whichWakes() {
        let now = Date()
        func isNews(
            _ kind: ParkKind, _ reason: ParkWakeReason, byOwner: Bool? = nil, signals: [String] = [], asks: Bool = false,
            waited: TimeInterval = 600
        ) -> Bool {
            var park = ParkRecord(
                runId: UUID(), toolCallIds: ["t"], kind: kind, wake: ParkWakeSources(signals: signals), deadline: now, onInput: .wait,
                parkedAt: now.addingTimeInterval(-waited)
            )
            if asks { park.elicitationJSON = "{}" }
            return park.isNewsWhenWoken(reason, endedByOwner: byOwner, at: now)
        }
        #expect(isNews(.tool, .signal, signals: ["ci"]))
        #expect(isNews(.tool, .until))
        #expect(isNews(.pause, .until))
        #expect(isNews(.tool, .signal, signals: [DeviceCalls.signalKey("c")]))
        #expect(!isNews(.tool, .until, waited: 59))
        #expect(isNews(.tool, .until, waited: 60))
        for (kind, reason) in [(ParkKind.approval, ParkWakeReason.signal), (.tool, .signal), (.pause, .signal), (.tool, .superseded), (.approval, .superseded)] {
            #expect(isNews(kind, reason, byOwner: false))
            #expect(!isNews(kind, reason, byOwner: false, waited: 5))
            #expect(!isNews(kind, reason, byOwner: true))
        }
        // It waited for the owner, who didn't answer in time.
        #expect(!isNews(.approval, .deadline))
        #expect(!isNews(.tool, .deadline, asks: true))
        #expect(!isNews(.tool, .cancelled, byOwner: false))
    }

    @Test("The owner is known by account or verdict; where nobody owns the conversation, the opener and the person at the host stand in")
    func whoIsTheOwner() {
        let account = UUID()
        func capture(_ principal: String, owner: Bool? = nil) -> RequesterCapture {
            RequesterCapture(submitter: InputAdmissionHost.submitter(principal, owner: owner))
        }
        func waker(_ principal: String, owner: Bool? = nil) -> ParkWaker { ParkWaker(InputAdmissionHost.submitter(principal, owner: owner)) }
        #expect(ParkWaker(ApprovalDeciderIdentity(principal: .account(account))).isOwner(accountID: account, opener: nil))
        #expect(!ParkWaker(ApprovalDeciderIdentity(principal: .account(UUID()))).isOwner(accountID: account, opener: nil))
        #expect(waker("sender:U1", owner: true).isOwner(accountID: account, opener: nil))
        #expect(!waker("sender:U1", owner: false).isOwner(accountID: nil, opener: capture("sender:U1")))
        #expect(!waker("account:b").isOwner(accountID: account, opener: capture("account:b")))
        #expect(waker("api-key:k").isOwner(accountID: nil, opener: capture("api-key:k")))
        #expect(!waker("api-key:k").isOwner(accountID: nil, opener: capture("api-key:k", owner: false)))
        #expect(!waker("api-key:k").isOwner(accountID: nil, opener: capture("api-key:other")))
        #expect(ParkWaker(.host).isOwner(accountID: nil, opener: nil))
    }

    private func connectedPhone(to gateway: RestartHost) async throws -> RecordingTransport {
        let phone = try await gateway.host.devices.enrolled(name: "Phone", deviceClass: .phone).identity
        let transport = RecordingTransport()
        #expect(await gateway.host.deviceConnections.connect(phone, over: transport.transport) != nil)
        return transport
    }

    private func passTenMinutes(_ gateway: RestartHost) async {
        await gateway.runtime.deps.restartRecovery.setClock { Date().addingTimeInterval(600) }
    }

    private static let bob = UUID()
    private static let approverBob = InputAdmissionHost.submitter("account:\(bob.uuidString.lowercased())")

    enum Ending: CaseIterable { case ownerAnswers, approverAnswers, ownerSteers, approverSteers }

    @Test("An approval that someone else settled is news for the owner, and one the owner settled isn't", arguments: Ending.allCases)
    func approvalSettled(_ ending: Ending) async throws {
        let policy = ToolPolicyConfiguration(
            approvalRequiredToolNames: [ApprovalScriptedLLM.toolName], approvalTimeoutMilliseconds: 3_600_000,
            approvalApprovers: [ApprovalApprover(principal: Self.approverBob.principal, ceiling: .elevated)]
        )
        let gateway = try await RestartRecoveryStore().boot(
            metadata: .object([InputQueuePolicy.metadataKey: .object(["collaborativeSteering": .boolean(true)])]),
            createConversation: true, toolPolicy: policy, model: ApprovalScriptedLLM()
        )
        let phone = try await connectedPhone(to: gateway)
        let id = try await gateway.conversationID()
        let runID = try #require(try await gateway.append("look it up", conversationID: id).response.runId)
        await waitUntil(timeoutMS: 10_000) { !(await gateway.admissionRecord(id)?.parks ?? []).isEmpty }
        await passTenMinutes(gateway)
        switch ending {
        case .ownerAnswers, .approverAnswers:
            try await gateway.host.toolApprovalRuntimeService.resolveToolApprovalForAPI(
                conversationID: id, runID: runID, toolName: ApprovalScriptedLLM.toolName, route: .user, status: .approved,
                source: "test", reason: nil,
                decidedBy: ending == .ownerAnswers ? .host : ApprovalDeciderIdentity(principal: .account(Self.bob))
            )
        case .ownerSteers, .approverSteers:
            _ = try await gateway.runtime.appendInput(AppendInputCommand(
                conversationID: id, text: "never mind", delivery: .steer,
                submitter: ending == .ownerSteers ? InputAdmissionHost.submitter("account-alice") : Self.approverBob,
                configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
            ))
        }
        await gateway.awaitIdle(id)
        let isNews = ending == .approverAnswers || ending == .approverSteers
        #expect((await gateway.transcriptMarkers(id)).contains { $0.customType == "run_woken" })
        #expect(notifications(phone).map(\.kind) == (isNews ? [.woken] : []))
        #expect(notifications(phone).allSatisfy { $0.runId == runID })
    }

    enum Sender: CaseIterable { case owner, someoneElse, webhook }

    @Test("A signal is news unless the owner sent it, also after a restart", arguments: Sender.allCases, [false, true])
    func signalled(by sender: Sender, afterRestart: Bool) async throws {
        let store = try RestartRecoveryStore()
        let model = ApprovalScriptedLLM(callToolName: ParkingTool.toolName)
        let rule: SignalAuthorizationRule = sender == .webhook ? .webhookRoute("ci") : .principals(["account-alice", "account-bob"])
        let tool = ParkingTool(log: ParkingToolLog(), rule: rule)
        var gateway = try await store.boot(createConversation: true, model: model, tools: [tool])
        let id = try await gateway.conversationID()
        let runID = try #require(try await gateway.append("run the job", conversationID: id).response.runId)
        await waitUntil(timeoutMS: 10_000) { [gateway] in !(await gateway.admissionRecord(id)?.parks ?? []).isEmpty }
        let key = try #require(await gateway.admissionRecord(id)?.parks.first?.wake.signals.first)
        if afterRestart { gateway = try await store.boot(model: model, tools: [tool]) }
        let phone = try await connectedPhone(to: gateway)
        await passTenMinutes(gateway)
        let from: SignalSender = switch sender {
        case .owner: .submitter(InputAdmissionHost.submitter("account-alice"))
        case .someoneElse: .submitter(InputAdmissionHost.submitter("account-bob"))
        case .webhook: .webhook(route: "ci")
        }
        #expect(await gateway.host.signalRun(conversationID: id, runID: runID, key: key, value: .string("ok"), sender: from) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await model.toolResults.count == 1 }
        await gateway.awaitIdle(id)
        #expect(notifications(phone).map(\.kind) == (sender == .owner ? [] : [.woken]))
    }

    @Test("A trigger's finished run reaches the owner's device, and a message typed by the owner doesn't", arguments: [true, false])
    func throughARun(fromTrigger: Bool) async throws {
        let gateway = try await RestartRecoveryStore().boot(createConversation: true)
        let phone = try await gateway.host.devices.enrolled(name: "Phone", deviceClass: .phone).identity
        let transport = RecordingTransport()
        let connection = await gateway.host.deviceConnections.connect(phone, over: transport.transport)
        #expect(connection != nil)
        let id = try await gateway.conversationID()
        let outcome = try await gateway.runtime.appendInput(AppendInputCommand(
            conversationID: id, text: "check the mail", submitter: InputAdmissionHost.submitter("account-alice"),
            configuration: AgentRuntimeTurnConfiguration(
                originSurface: fromTrigger ? "cron" : InteractiveSurfaceID.rest, runLaneOrigin: fromTrigger ? .trigger(.cron) : .interactive
            )
        ))
        if let stream = outcome.stream { for await _ in stream.partialContent {} }
        await gateway.awaitIdle(id)
        if fromTrigger { await waitUntil { !notifications(transport).isEmpty } }
        #expect(notifications(transport).map(\.kind) == (fromTrigger ? [.finished] : []))
        #expect(notifications(transport).allSatisfy { $0.conversationId == id && $0.title == "check the mail" })
    }

    @Test("Background work that finishes is news for the owner's conversation, and a sub-agent's isn't")
    func backgroundWork() async throws {
        let gateway = try await RestartRecoveryStore().boot(createConversation: true)
        let phone = try await gateway.host.devices.enrolled(name: "Phone", deviceClass: .phone).identity
        let transport = RecordingTransport()
        let connection = await gateway.host.deviceConnections.connect(phone, over: transport.transport)
        #expect(connection != nil)
        let id = try await gateway.conversationID()
        let child = try await gateway.runtime.deps.persistenceDomain.createIsolatedSubAgent(
            parentConversationID: id, selectedModel: section6Model(), userSystemPrompt: "s", interactionMode: .chat
        )
        let orchestrator = await gateway.host.services.orchestratorSessionRuntimeService
        await orchestrator.resumeAfterDelegateCompletionIfIdle(conversationID: child.id)
        // A chat conversation doesn't start a run for it, so this is the only word the owner gets.
        await orchestrator.resumeAfterDelegateCompletionIfIdle(conversationID: id)
        #expect(notifications(transport).map(\.conversationId) == [id])
        #expect(notifications(transport).map(\.kind) == [.finished])
    }
}
