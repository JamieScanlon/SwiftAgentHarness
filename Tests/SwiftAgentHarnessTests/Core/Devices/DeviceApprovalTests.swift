import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: who may decide an approval")
struct DeviceApprovalAuthorityTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let now = Date()

    private func error(_ device: ApprovingDevice, _ risk: RiskClass, approved: Bool = true, id: String = "a1") async -> DeviceError? {
        do {
            try await service.authorizeDecision(by: device, over: risk, approvalID: id, approved: approved, now: now)
            return nil
        } catch { return error as? DeviceError }
    }

    @Test("A device approves up to its ceiling, and may always say no")
    func ceiling() async throws {
        let phone = try await service.enrolled(
            name: "Phone", deviceClass: .phone, grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .write, stepUpAbove: .write)
        ).identity
        let device = ApprovingDevice(deviceId: phone.deviceId)
        for risk in [RiskClass.read, .write] { #expect(await error(device, risk) == nil) }
        for risk in [RiskClass.execute, .elevated] {
            #expect(await error(device, risk) == .notPermitted)
            #expect(await error(device, risk, approved: false) == nil)
        }
        #expect(await error(ApprovingDevice(deviceId: "dev_gone"), .read) == .unknownDevice)
    }

    @Test("A display can't decide anything, and neither can a device that was just revoked")
    func displayAndRevoked() async throws {
        let wall = try await service.enrolled(name: "Wall", deviceClass: .tablet, grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .elevated, surfaceOnly: true)).identity
        let mac = try await service.enrolled().identity
        try await service.revokeDevice(mac.deviceId, principal: mac.principal)
        for approved in [true, false] {
            #expect(await error(ApprovingDevice(deviceId: wall.deviceId), .read, approved: approved) == .notPermitted)
            #expect(await error(ApprovingDevice(deviceId: mac.deviceId), .read, approved: approved) == .revoked)
        }
    }

    @Test("Above the step-up line, only a fresh signature for this very answer will do")
    func stepUp() async throws {
        let (key, phone, _) = try await service.enrolled(
            name: "Phone", deviceClass: .phone, grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .elevated, stepUpAbove: .write)
        )
        func nonce(_ id: String = "a1") async -> String { await service.approvalNonce(id, deviceID: phone.deviceId) }
        func proof(
            _ id: String = "a1", approved: Bool = true, nonce given: String? = nil, age: Int = 10, by signer: TestDevice? = nil
        ) async -> ApprovingDevice {
            let signedAt = Int(now.timeIntervalSince1970) - age
            let nonce = if let given { given } else { await nonce(id) }
            let signature = (signer ?? key).sign(.approval(approvalID: id, approved: approved, nonce: nonce, signedAt: signedAt))
            return ApprovingDevice(
                deviceId: phone.deviceId,
                verification: .init(signature: signature.base64URLEncodedString(), nonce: nonce, signedAt: signedAt)
            )
        }
        #expect(await error(ApprovingDevice(deviceId: phone.deviceId), .execute) == .verificationRequired(nonce: nonce()))
        for bad in [await proof("a2"), await proof(approved: false), await proof(by: TestDevice())] {
            #expect(await error(bad, .execute) == .proofRejected)
        }
        var moved = await proof()
        moved.verification?.signedAt += 1
        #expect(await error(moved, .execute) == .proofRejected)

        let used = await proof()
        #expect(await error(used, .execute) == nil)
        // Neither a second time nor for the next approval, however soon.
        for (device, id) in [(used, "a1"), (await proof("a2", nonce: used.verification?.nonce), "a2")] {
            #expect(await error(device, .execute, id: id) == .verificationRequired(nonce: nonce(id)))
        }
        #expect(await error(proof(), .elevated) == nil)
        for age in [301, -120] {
            let stale = await proof(age: age)
            #expect(await error(stale, .execute) == .verificationRequired(nonce: nonce()))
            #expect(await nonce() != stale.verification?.nonce)
        }
    }

    @Test("A nonce belongs to one device and is gone once the approval is settled")
    func nonceScope() async {
        let first = await service.approvalNonce("a", deviceID: "one")
        #expect(await service.approvalNonce("a", deviceID: "one") == first)
        #expect(await service.approvalNonce("a", deviceID: "two") != first)
        #expect(await !service.spendApprovalNonce(first, approvalID: "a", deviceID: "two"))
        await service.forgetApprovalNonces("a")
        #expect(await !service.spendApprovalNonce(first, approvalID: "a", deviceID: "one"))
    }

    @Test("A device without an approval ceiling answers nothing, not even with no")
    func noCeiling() async throws {
        let server = try await service.enrolled(name: "Rack", deviceClass: .server).identity
        for approved in [true, false] {
            #expect(await error(ApprovingDevice(deviceId: server.deviceId), .read, approved: approved) == .notPermitted)
        }
    }

    @Test("Risk comes from the call first, then what the tool says, then the cautious guess")
    func risk() {
        let command = JSON.object(["command": .string("ls")])
        let elevated = JSON.object(["command": .string("ls"), "elevated": .boolean(true)])
        #expect(ToolCallPlacement.risk(of: nil, isElevated: false, arguments: command) == .execute)
        #expect(ToolCallPlacement.risk(of: nil, isElevated: false, arguments: elevated) == .elevated)
        #expect(ToolCallPlacement.risk(of: nil, isElevated: true, arguments: command) == .elevated)
        func shell(_ name: String, _ arguments: JSON) -> RiskClass {
            let entry = ToolRegistryEntry(definition: ToolDefinition(name: name, description: "", parameters: [], type: .function), source: .local)
            return ToolCallPlacement.risk(of: entry, isElevated: false, arguments: arguments)
        }
        #expect(shell("bash", command) == .read && shell("bash", elevated) == .elevated)
        #expect(shell("bash", .object(["command": .string("make")])) == .execute)
        #expect(shell("process", .object(["action": .string("kill")])) == .execute)
        #expect(shell("anything", command) == .execute)
        #expect(ToolCallPlacement(risk: .read).cardLine == "Runs on: the Gateway")
        #expect(ToolCallPlacement(risk: .read, deviceId: "dev_1", deviceName: "Mac").cardLine == "Runs on: Mac")
        for risk in RiskClass.allCases { #expect(RiskClass(policyTags: [risk.policyTag]) == risk) }
    }
}

@Suite("Devices: approvals on their screens")
struct DeviceApprovalDeliveryTests {
    private let service = DeviceService(store: TestDeviceStore())
    private let connections: DeviceConnections

    init() { connections = DeviceConnections(devices: service) }

    private func approvals(after delay: Duration) -> DeviceApprovals {
        let approvals = DeviceApprovals(devices: service, connections: connections, fanOutDelay: delay)
        connections.onJoin.install { [weak approvals] in await approvals?.joined($0) }
        return approvals
    }

    private func connect(_ identity: DeviceSessionIdentity, inUse: Bool = false) async throws -> (id: UUID, screen: RecordingTransport) {
        let screen = RecordingTransport()
        let id = try #require(await connections.connect(identity, over: screen.transport))
        if inUse { await connections.receive(.state(DeviceSurfaceState(foreground: true, idleSeconds: 0)), from: id) }
        return (id, screen)
    }

    /// The last list a screen was sent; `nil` when it was never sent one.
    private func shown(_ screen: RecordingTransport) -> [DeviceApprovalCard]? {
        screen.sent.compactMap { text in
            if case .approvals(let cards)? = DeviceServerFrame.decode(text) { cards } else { nil }
        }.last
    }

    private func card(_ id: String = "a1", _ risk: RiskClass = .execute) -> DeviceApprovalCard {
        DeviceApprovalCard(
            approvalId: id, conversationId: UUID(), title: "Run it", placement: ToolCallPlacement(risk: risk),
            requestedAt: Date(timeIntervalSince1970: 1_000), authority: .denied
        )
    }

    @Test("The device in use is asked first, then every other that may decide, and all are cleared by one answer")
    func attendedFirst() async throws {
        let approvals = approvals(after: .milliseconds(300))
        let mac = try await service.enrolled().identity
        let laptop = try await service.enrolled(name: "Laptop", deviceClass: .laptop).identity
        let watch = try await service.enrolled(name: "Watch", grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .read)).identity
        let (_, macScreen) = try await connect(mac, inUse: true)
        let (_, laptopScreen) = try await connect(laptop)
        let (_, watchScreen) = try await connect(watch)

        await approvals.asked(card(), principal: mac.principal)
        #expect(shown(macScreen)?.map(\.approvalId) == ["a1"])
        #expect(shown(laptopScreen) == nil)
        await waitUntil { shown(laptopScreen) != nil }
        #expect(shown(laptopScreen)?.map(\.approvalId) == ["a1"])
        #expect(shown(watchScreen) == nil, "its grants don't reach this risk")

        await approvals.settled("a1")
        #expect(shown(macScreen) == [] && shown(laptopScreen) == [])
    }

    @Test("Being in use gives no authority: the card says the device can't decide it")
    func attentionIsNotAuthority() async throws {
        let approvals = approvals(after: .seconds(60))
        let watch = try await service.enrolled(name: "Watch", grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .read)).identity
        let phone = try await service.enrolled(name: "Phone", grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .elevated, stepUpAbove: .write)).identity
        let (_, watchScreen) = try await connect(watch, inUse: true)
        await approvals.asked(card(), principal: watch.principal)
        #expect(shown(watchScreen)?.first?.authority == .denied && shown(watchScreen)?.first?.nonce == nil)
        // It couldn't answer, so the others weren't kept waiting.
        let (_, phoneScreen) = try await connect(phone, inUse: true)
        #expect(shown(phoneScreen)?.map(\.approvalId) == ["a1"])
        await approvals.asked(card("a2"), principal: phone.principal)
        let cards = shown(phoneScreen) ?? []
        #expect(cards.map(\.authority) == [.needsVerification, .needsVerification])
        #expect(Set(cards.compactMap(\.nonce)).count == 2)
        #expect(await service.approvalNonce("a2", deviceID: phone.deviceId) == cards.first { $0.approvalId == "a2" }?.nonce)
    }

    @Test("With nobody at any device, all that may decide are asked at once, including one that connects later")
    func unattended() async throws {
        let approvals = approvals(after: .seconds(60))
        let mac = try await service.enrolled().identity
        let laptop = try await service.enrolled(name: "Laptop", deviceClass: .laptop).identity
        let (_, macScreen) = try await connect(mac)
        await approvals.asked(card(), principal: mac.principal)
        #expect(shown(macScreen)?.count == 1)
        let (_, laptopScreen) = try await connect(laptop)
        #expect(shown(laptopScreen)?.map(\.approvalId) == ["a1"])
        await approvals.settled("a1")
        let (_, again) = try await connect(laptop)
        #expect(shown(again) == nil)
    }

    @Test("Another owner's devices hear nothing")
    func otherOwner() async throws {
        let approvals = approvals(after: .milliseconds(1))
        let mac = try await service.enrolled().identity
        let (_, screen) = try await connect(mac, inUse: true)
        await approvals.asked(card(), principal: "account:someone-else")
        #expect(shown(screen) == nil)
    }
}

@Suite("Devices: answering approvals in a run")
struct DeviceApprovalRunTests {
    private struct Fixture {
        let session: HarnessRuntimeSession
        let service: ToolApprovalRuntimeService
        let id: UUID
        let run = UUID()
    }

    private func fixture(workspace: WorkspaceRef? = nil) async throws -> Fixture {
        let session = HarnessRuntimeSession(
            container: try section6Container(), harnessSessionPersistenceOverride: InMemoryHarnessSessionPersistence()
        )
        let id = try await session.createConversation(with: section6Model(), userSystemPrompt: "s", workspace: workspace)
        return Fixture(session: session, service: await session.services.toolApprovalRuntimeService, id: id)
    }

    private func bash(_ command: String) -> ToolCallRequest {
        ToolCallRequest(id: "c1", name: "bash", arguments: .object(["command": .string(command)]))
    }

    @discardableResult
    private func ask(_ fixture: Fixture, _ call: ToolCallRequest, run: UUID? = nil) async -> PlacedToolCall {
        let placed = await fixture.service.placeCall(
            call, entry: nil, isElevated: false, conversationID: fixture.id, approvalConversationID: fixture.id,
            runID: run ?? fixture.run, route: .user
        )
        _ = await fixture.service.registerPendingToolApproval(
            conversationID: fixture.id, runID: run ?? fixture.run, call: call, route: .user, isElevated: false
        )
        return placed
    }

    private func answer(
        _ fixture: Fixture, _ status: ToolApprovalResolutionStatus, id: String? = nil, durable: Bool = false,
        arguments: JSON? = nil, by device: String? = nil
    ) async throws {
        try await fixture.service.resolveToolApprovalForAPI(
            conversationID: fixture.id, runID: fixture.run, toolName: "bash", route: .user, status: status, source: "test", reason: nil,
            durable: durable, arguments: arguments,
            decidedBy: ApprovalDeciderIdentity(principal: .host, device: device.map { ApprovingDevice(deviceId: $0) }), approvalID: id
        )
    }

    private func isApproved(_ fixture: Fixture, _ call: ToolCallRequest, run: UUID? = nil) async -> Bool {
        let configuration = await fixture.service.configurationApplyingToolApprovals(
            HarnessRuntimeSession.Configuration(), conversationID: fixture.id, runID: run ?? fixture.run
        )
        return configuration.preApprovedCallBindings.contains(.from(call: call))
            || configuration.preApprovedToolNames.contains(call.name)
            || configuration.preApprovedToolRules.contains { $0.canonicalToolName == call.name }
    }

    private func offering(_ session: HarnessRuntimeSession, name: String) async throws -> (DeviceSessionIdentity, WorkspaceRef) {
        let identity = try await session.devices.enrolled(name: name).identity
        try await session.devices.publish(DeviceCapabilities(workspaces: [.init(root: "/code")]), by: identity)
        return (identity, WorkspaceRef(deviceId: identity.deviceId, root: "/code"))
    }

    @Test("The first answer stands; a later one hears what it was and changes nothing")
    func firstAnswerWins() async throws {
        let fixture = try await fixture()
        let call = bash("make")
        let placed = await ask(fixture, call)
        #expect(ToolApprovalTarget(approvalID: placed.approvalID)?.toolName == "bash")
        try await answer(fixture, .denied, id: placed.approvalID)
        for (id, arguments) in [(placed.approvalID, nil), (nil, call.arguments), (nil, nil)] as [(String?, JSON?)] {
            await #expect(throws: ToolApprovalResolutionError.alreadyAnswered(.denied)) {
                try await answer(fixture, .approved, id: id, durable: true, arguments: arguments)
            }
        }
        #expect(await !isApproved(fixture, call))
        #expect(await !isApproved(fixture, call, run: UUID()), "the losing allow-always left no rule behind")
    }

    @Test("Of many answers at once, exactly one is taken")
    func racingAnswers() async throws {
        let fixture = try await fixture()
        let placed = await ask(fixture, bash("make"))
        let taken = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<20 {
                group.addTask { (try? await answer(fixture, index.isMultiple(of: 2) ? .approved : .denied, id: placed.approvalID)) != nil }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(taken == 1)
    }

    @Test("An answer names the device it came from, and a device beyond its grants leaves the approval open")
    func recordsDevice() async throws {
        let fixture = try await fixture()
        let call = bash("make")
        let placed = await ask(fixture, call)
        let watch = try await fixture.session.devices.enrolled(name: "Watch", grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .write)).identity
        let mac = try await fixture.session.devices.enrolled().identity
        await #expect(throws: DeviceError.notPermitted) { try await answer(fixture, .approved, id: placed.approvalID, by: watch.deviceId) }
        // Naming the arguments, as a decision ahead of the call would, is no way around it.
        await #expect(throws: DeviceError.notPermitted) { try await answer(fixture, .approved, arguments: call.arguments, by: watch.deviceId) }
        try await answer(fixture, .approved, id: placed.approvalID, by: mac.deviceId)
        let resolution = await fixture.service.toolApprovalResolution(
            conversationID: fixture.id, runID: fixture.run, binding: .from(call: call)
        )
        #expect(resolution?.decidedBy?.device?.deviceId == mac.deviceId)
    }

    @Test("Deciding ahead of the call still works, within the device's grants")
    func aheadOfTheCall() async throws {
        let fixture = try await fixture()
        let watch = try await fixture.session.devices.enrolled(name: "Watch", grants: DeviceGrants(hostCapabilities: false, approvalCeiling: .execute)).identity
        let elevated = JSON.object(["command": .string("make"), "elevated": .boolean(true)])
        await #expect(throws: DeviceError.notPermitted) { try await answer(fixture, .approved, arguments: elevated, by: watch.deviceId) }
        try await answer(fixture, .approved, arguments: bash("make").arguments, by: watch.deviceId)
        #expect(await isApproved(fixture, bash("make")))
        try await answer(fixture, .denied, arguments: bash("make").arguments)
        #expect(await !isApproved(fixture, bash("make")), "nobody was asked, so the decision may still change")
    }

    @Test("What was allowed on one machine is asked about again on another", arguments: [true, false])
    func boundToTheMachine(durable: Bool) async throws {
        let fixture = try await fixture()
        let call = bash("make")
        await ask(fixture, call)
        try await answer(fixture, .approved, durable: durable)
        #expect(await isApproved(fixture, call))

        let (mac, macFolder) = try await offering(fixture.session, name: "Mac")
        let (_, laptopFolder) = try await offering(fixture.session, name: "Laptop")
        func move(_ folder: WorkspaceRef) async throws {
            _ = try await fixture.session.persistenceDomain.recordWorkspace(conversationID: fixture.id, workspace: folder, initiatedBy: "test")
        }
        try await move(macFolder)
        #expect(await !isApproved(fixture, call))
        let placed = await ask(fixture, call)
        #expect(placed.placement.deviceId == mac.deviceId && placed.placement.deviceName == "Mac")
        try await answer(fixture, .approved, id: placed.approvalID, durable: durable)
        #expect(await isApproved(fixture, call))
        #expect(await isApproved(fixture, call, run: UUID()) == durable)
        try await move(laptopFolder)
        #expect(await !isApproved(fixture, call))
    }

    @Test("A standing grant for one machine doesn't cover another")
    func standingGrantKeepsItsDevice() async throws {
        let ledger = StandingGrantLedger(store: InMemoryStandingGrantStore())
        let reference = AutomationReference(kind: .schedule, id: "nightly")
        let definition = AutomationDefinition(reference: reference, name: "N", generation: 0, prompt: "p", senderVerdict: "owner")
        let decision = StandingGrantMintingDecision(
            decidedBy: .host, decidedAt: Date(), approvalID: "a", conversationID: UUID(), toolCallID: nil
        )
        func mint(_ device: String?) async -> StandingGrant {
            await ledger.mint(
                definition: definition, binding: .from(call: bash("make")), operation: "make", decision: decision, expiresAt: nil, deviceID: device
            )
        }
        let gateway = await mint(nil)
        let mac = await mint("dev_mac")
        #expect(gateway.id != mac.id && mac.deviceID == "dev_mac")
        #expect(await mint("dev_mac").id == mac.id)
    }
}
