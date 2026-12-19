import EasyJSON
import Foundation

/// The agent a delegate call hands its work to.
public struct ToolCallAgent: Codable, Sendable, Equatable {
    public var name: String
    /// `a2a`, `acp-stdio`, `custom-endpoint`, `device` or `in-process`.
    public var transport: String
    /// Where the work is sent, without credentials or a query. Only for an agent reached over the network.
    public var endpoint: String?

    init(name: String, transport: SubAgentTransportKind, endpoint: URL? = nil) {
        self.name = name
        self.transport = transport.rawValue
        self.endpoint = endpoint.flatMap(Self.shown)
    }

    private static func shown(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string
    }

    var leavesHarness: Bool {
        switch SubAgentTransportKind(rawOrAlias: transport) {
        case .a2a, .customEndpoint, .unknown: true
        case .acpStdio, .device, .inProcess: false
        }
    }
}

/// Where a tool call runs and how much it can change, settled before anyone is asked about it.
public struct ToolCallPlacement: Codable, Sendable, Equatable {
    public var risk: RiskClass
    /// The device the call runs on. Absent for the Gateway.
    public var deviceId: String?
    public var deviceName: String?
    /// The agent that gets the work, when the call delegates.
    public var agent: ToolCallAgent?

    init(risk: RiskClass, deviceId: String? = nil, deviceName: String? = nil, agent: ToolCallAgent? = nil) {
        self.risk = risk
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.agent = agent
    }

    static func risk(of entry: ToolRegistryEntry?, isElevated: Bool, arguments: JSON) -> RiskClass {
        if isElevated { return .elevated }
        if case .object(let fields) = arguments, case .boolean(true)? = fields["elevated"] { return .elevated }
        return entry?.riskClass(for: arguments) ?? .execute
    }

    func isForAnotherAgent(than other: ToolCallPlacement) -> Bool {
        guard let agent, let another = other.agent else { return false }
        return agent != another
    }

    var cardLine: String {
        if let agent, agent.leavesHarness {
            return "Sends work to: the agent \"\(agent.name)\" at \(agent.endpoint ?? "an address it didn't give")"
        }
        let machine = "Runs on: \(deviceName ?? deviceId ?? "the Gateway")"
        return agent.map { "\(machine), by the agent \"\($0.name)\"" } ?? machine
    }
}

/// An open question on a device's screen.
public struct DeviceApprovalCard: Codable, Sendable, Equatable {
    public enum Authority: String, Codable, Sendable {
        case allowed
        /// The person has to verify themselves on this device first; see ``DeviceSignedMessage/approval(approvalID:approved:nonce:signedAt:)``.
        case needsVerification
        /// Shown here because the person is here. Another device has to answer.
        case denied
    }

    /// The same on every device. The first answer to it wins.
    public var approvalId: String
    public var conversationId: UUID
    public var runId: UUID?
    public var toolCallId: String?
    public var title: String
    public var presentation: ApprovalPresentation?
    public var placement: ToolCallPlacement
    public var requestedAt: Date
    public var expiresAt: Date?
    /// What this device may do about it.
    public var authority: Authority
    /// With ``Authority/needsVerification``: what the device signs along with the answer. It works once.
    public var nonce: String?
}

/// Puts open approvals on the owner's devices: the one in use first, then, when no answer comes, every device that may
/// decide. Which device is in use changes only the order. Grants alone say who may answer.
actor DeviceApprovals {
    private struct Pending {
        var card: DeviceApprovalCard
        var principal: String
        var shownOn: Set<String> = []
        var isEverywhere = false
        var fanOut: Task<Void, Never>?
    }

    private let devices: DeviceService
    private let connections: DeviceConnections
    private let fanOutDelay: Duration
    private var pending: [String: Pending] = [:]

    init(devices: DeviceService, connections: DeviceConnections, fanOutDelay: Duration = .seconds(15)) {
        self.devices = devices
        self.connections = connections
        self.fanOutDelay = fanOutDelay
    }

    deinit {
        for entry in pending.values { entry.fanOut?.cancel() }
    }

    func asked(_ card: DeviceApprovalCard, principal: String) async {
        guard pending[card.approvalId] == nil else { return }
        pending[card.approvalId] = Pending(card: card, principal: principal)
        guard let attended = await connections.attendedDevice(principal: principal) else {
            return await showEverywhere(card.approvalId)
        }
        let canDecide = await authority(of: attended.deviceId, over: card) != .denied
        guard pending[card.approvalId] != nil else { return }
        pending[card.approvalId]?.shownOn = [attended.deviceId]
        guard canDecide else {
            // The person is here, so this device says what waits. There is no point in giving it time to answer.
            await refresh([attended.deviceId], principal: principal)
            return await showEverywhere(card.approvalId)
        }
        pending[card.approvalId]?.fanOut = Task { [weak self, fanOutDelay] in
            try? await Task.sleep(for: fanOutDelay)
            guard !Task.isCancelled else { return }
            await self?.showEverywhere(card.approvalId)
        }
        await refresh([attended.deviceId], principal: principal)
    }

    /// The approval was decided, or nobody waits for it any more.
    func settled(_ approvalID: String) async {
        guard let entry = pending.removeValue(forKey: approvalID) else { return }
        entry.fanOut?.cancel()
        await devices.forgetApprovalNonces(approvalID)
        await refresh(entry.shownOn, principal: entry.principal)
    }

    /// A new connection knows of no approvals, so it is told the open ones that concern it.
    func joined(_ identity: DeviceSessionIdentity) async {
        for (id, entry) in pending where entry.principal == identity.principal && entry.isEverywhere {
            if await authority(of: identity.deviceId, over: entry.card) != .denied { pending[id]?.shownOn.insert(identity.deviceId) }
        }
        guard pending.values.contains(where: { $0.principal == identity.principal && $0.shownOn.contains(identity.deviceId) }) else { return }
        await refresh([identity.deviceId], principal: identity.principal)
    }

    private func showEverywhere(_ approvalID: String) async {
        guard let entry = pending[approvalID] else { return }
        var added: Set<String> = []
        for device in (try? await devices.devices(principal: entry.principal)) ?? [] where !entry.shownOn.contains(device.deviceId) {
            if await authority(of: device.deviceId, over: entry.card) != .denied { added.insert(device.deviceId) }
        }
        pending[approvalID]?.isEverywhere = true
        pending[approvalID]?.shownOn.formUnion(added)
        await refresh(added, principal: entry.principal)
    }

    private func authority(of deviceID: String, over card: DeviceApprovalCard) async -> DeviceApprovalCard.Authority {
        guard let device = try? await devices.device(deviceID), !device.isRevoked else { return .denied }
        return switch device.grants.approvalAuthority(over: card.placement.risk) {
        case .allowed: .allowed
        case .needsVerification: .needsVerification
        case .denied: .denied
        }
    }

    /// Sends each device its whole list, so one that missed a change is right again with the next.
    private func refresh(_ deviceIDs: Set<String>, principal: String) async {
        for deviceID in deviceIDs {
            var cards: [DeviceApprovalCard] = []
            for entry in pending.values where entry.principal == principal && entry.shownOn.contains(deviceID) {
                var card = entry.card
                card.authority = await authority(of: deviceID, over: card)
                card.nonce = card.authority == .needsVerification
                    ? await devices.approvalNonce(card.approvalId, deviceID: deviceID) : nil
                cards.append(card)
            }
            // Something may have been settled while the grants were looked up.
            cards = cards.filter { pending[$0.approvalId] != nil }.sorted { ($0.requestedAt, $0.approvalId) < ($1.requestedAt, $1.approvalId) }
            await connections.send(.approvals(cards), to: deviceID)
        }
    }
}

extension DeviceService {
    /// Refuses a decision the device's grants don't cover. Saying no needs no more than being allowed to answer at all.
    func authorizeDecision(
        by device: ApprovingDevice,
        over risk: RiskClass,
        approvalID: String,
        approved: Bool,
        now: Date = Date()
    ) async throws {
        guard let record = try await self.device(device.deviceId) else { throw DeviceError.unknownDevice }
        guard !record.isRevoked else { throw DeviceError.revoked }
        guard record.grants.mayAnswerApprovals else { throw DeviceError.notPermitted }
        guard approved else { return }
        switch record.grants.approvalAuthority(over: risk) {
        case .allowed: return
        case .denied: throw DeviceError.notPermitted
        case .needsVerification:
            guard let verification = device.verification else {
                throw DeviceError.verificationRequired(nonce: approvalNonce(approvalID, deviceID: device.deviceId))
            }
            let statement = DeviceSignedMessage.approval(
                approvalID: approvalID, approved: approved, nonce: verification.nonce, signedAt: verification.signedAt
            )
            guard let signature = Data(base64URL: verification.signature), record.publicKey.verifies(signature, of: statement) else {
                throw DeviceError.proofRejected
            }
            let age = now.timeIntervalSince1970 - Double(verification.signedAt)
            guard spendApprovalNonce(verification.nonce, approvalID: approvalID, deviceID: device.deviceId), (-60...300).contains(age) else {
                throw DeviceError.verificationRequired(nonce: approvalNonce(approvalID, deviceID: device.deviceId))
            }
        }
    }
}
