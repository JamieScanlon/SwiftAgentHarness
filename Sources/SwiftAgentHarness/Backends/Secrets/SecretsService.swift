import Foundation
import Logging

/// Who is asking, as the runtime knows it. A run with no attached user is headless.
public struct SecretRunContext: Sendable, Equatable {
    public var conversationID: UUID
    public var runID: UUID
    public var owner: SecretOwnerScope
    public var agentName: String
    public var headless: Bool
    public var isSubAgent: Bool

    public init(conversationID: UUID, runID: UUID, owner: SecretOwnerScope, agentName: String = "agent", headless: Bool, isSubAgent: Bool) {
        self.conversationID = conversationID
        self.runID = runID
        self.owner = owner
        self.agentName = agentName
        self.headless = headless
        self.isSubAgent = isSubAgent
    }
}

extension SecretRunContext {
    /// Trigger- and schedule-started runs have no attached user, so they can't ask.
    static func make(conversation: ModelConversation, runID: UUID, origin: RunLaneOriginKind?, isSubAgent: Bool) -> SecretRunContext {
        let headless: Bool
        switch origin {
        case .trigger?: headless = true
        default: headless = conversation.origin == .system && conversation.parentConversationID == nil
        }
        return SecretRunContext(
            conversationID: conversation.id,
            runID: runID,
            owner: SecretOwnerScope(accountID: conversation.ownerAccountID),
            agentName: conversation.model.modelName,
            headless: headless,
            isSubAgent: isSubAgent || conversation.lineageKind == .subAgent
        )
    }
}

/// What the event stream sees of a masked request. Never the answer.
public enum SecretRequestEvent: String, Sendable, Codable {
    case requested, answered, skipped, expired, cancelled
}

/// The result of a masked credential request, as the tool reports it.
public enum SecretRequestOutcome: Sendable, Equatable {
    /// Stored. `hosts` and `origins` come from a fresh metadata read after the write, or nil when unavailable.
    case stored(ref: SecretRef, hosts: [String]?, origins: [String]?, refreshFailure: String?)
    case noAnswer(guidance: String)
    case cancelled(guidance: String)
    case unavailable(guidance: String)
}

/// A human's answer to a masked prompt, as the answer route received it.
public struct SecretRequestAnswer: Sendable {
    public var value: SecretBytes
    public var identifier: String?
    public var hosts: [String]
    public var origins: [String]

    public init(value: SecretBytes, identifier: String? = nil, hosts: [String], origins: [String]) {
        self.value = value
        self.identifier = identifier
        self.hosts = hosts
        self.origins = origins
    }
}

public enum SecretAnswerError: Error, Equatable, CustomStringConvertible {
    case unknownRequest
    case wrongConversation
    case runEnded

    public var description: String {
        switch self {
        case .unknownRequest: return "No pending secret request has that id."
        case .wrongConversation: return "That secret request belongs to another conversation."
        case .runEnded: return "The run that asked for this secret has ended; the answer was not saved."
        }
    }
}

/// The secrets backend's runtime side: run snapshots, masked requests, deletes, and resolution for the three
/// components allowed to resolve.
public actor SecretsService {
    struct PendingRequest {
        var id: String
        var context: SecretRunContext
        var name: String
        var reason: String
        var hosts: [String]
        var origins: [String]
        var form: SecretForm?
        var continuation: CheckedContinuation<SecretRequestOutcome, Never>?
        var timeout: Task<Void, Never>?
    }

    public static let minimumTimeoutSeconds: Double = 30
    public static let maximumTimeoutSeconds: Double = 3600
    public static let defaultTimeoutSeconds: Double = 900

    let store: any SecretStoreBackend
    let redactor: SecretRedactionRegistry
    let grants: EgressGrantTable
    private let logger: Logger?
    private let sleep: @Sendable (Double) async throws -> Void
    private var runSnapshots: [UUID: SecretSnapshot] = [:]
    private var pending: [String: PendingRequest] = [:]
    /// Requests whose run ended while the prompt was open; a late submission is refused by name.
    private var cancelledByRunEnd: Set<String> = []
    private var present: (@Sendable (SecretInputBlock, SecretRunContext) async -> Bool)?
    private var onEvent: (@Sendable (SecretRequestEvent, String, SecretRunContext) async -> Void)?
    private var onStored: (@Sendable (SecretMeta) async throws -> Void)?
    private var answerURL: (@Sendable (String, UUID) -> String?)?
    private var egressSettings = EgressSettings()
    private var proxy: EgressProxyServer?
    private var proxyFailure: String?
    private let makeProxy: (@Sendable (EgressGrantTable, EgressSettings, SecretsService) throws -> EgressProxyServer)?

    public init(store: any SecretStoreBackend, logger: Logger? = nil) {
        self.store = store
        self.redactor = SecretRedactionRegistry()
        self.grants = EgressGrantTable()
        self.logger = logger
        self.sleep = { try await Task.sleep(for: .seconds($0)) }
        self.makeProxy = nil
    }

    init(
        store: any SecretStoreBackend,
        redactor: SecretRedactionRegistry = SecretRedactionRegistry(),
        grants: EgressGrantTable = EgressGrantTable(),
        logger: Logger? = nil,
        sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        makeProxy: (@Sendable (EgressGrantTable, EgressSettings, SecretsService) throws -> EgressProxyServer)? = nil
    ) {
        self.store = store
        self.redactor = redactor
        self.grants = grants
        self.logger = logger
        self.sleep = sleep
        self.makeProxy = makeProxy
    }

    /// How masked prompts reach a surface (`false` when none can show one), where the event stream hears about them,
    /// what refreshes dependent clients after a write, and the trusted link a surface without a masked field gets.
    public func install(
        present: (@Sendable (SecretInputBlock, SecretRunContext) async -> Bool)?,
        onEvent: (@Sendable (SecretRequestEvent, String, SecretRunContext) async -> Void)? = nil,
        onStored: (@Sendable (SecretMeta) async throws -> Void)? = nil,
        answerURL: (@Sendable (String, UUID) -> String?)? = nil
    ) {
        self.present = present
        self.onEvent = onEvent
        self.onStored = onStored
        self.answerURL = answerURL
    }

    /// Delivers masked prompts as surface intents, unless a host installed its own delivery.
    func installSurfaceDeliveryIfNeeded(publish: @escaping @Sendable (ClientSurfaceIntent, UUID) async -> Void) {
        guard present == nil else { return }
        present = { block, context in
            await publish(.secretInputRequired(block), context.conversationID)
            return true
        }
        onEvent = { event, id, context in
            guard event != .requested else { return }
            await publish(.secretInputCleared(requestID: id), context.conversationID)
        }
    }

    // MARK: Egress

    /// Traffic policy for proxies started from now on. Defaults to lockdown: only hosts a secret is bound to.
    public func configureEgress(_ settings: EgressSettings) {
        egressSettings = settings
    }

    public var egressHealth: EgressProxyHealth? { proxy?.health }

    /// Placeholders and proxy settings for one process, from the run's snapshot. Backends that can't route through the
    /// proxy, and a proxy that won't start, get nothing: no placeholders and never real values.
    func provisionExec(_ request: ExecEgressRequest, context: SecretRunContext) async throws -> ExecEgressProvision? {
        let snapshot = try await snapshot(for: context)
        let protected = snapshot.metas.filter { $0.kind == .protected }
        guard !protected.isEmpty else { return nil }
        guard request.capability == .proxied, let server = await startedProxy(), let port = server.health.port else {
            return ExecEgressProvision(egress: nil, withheld: protected.count, revoke: {})
        }
        let names = Set(protected.flatMap { [$0.name] + $0.aliases })
        let colliding = EgressChildEnvironment.collisions(overlayKeys: request.overlayKeys, placeholderNames: names)
        guard colliding.isEmpty else { throw EgressLaunchRefusal(collidingKeys: colliding) }
        let (grant, placeholders) = await grants.create(processID: request.processID, snapshot: snapshot)
        guard let proxyURL = server.proxyURL(for: grant) else {
            await grants.revoke(grant.id)
            return ExecEgressProvision(egress: nil, withheld: protected.count, revoke: {})
        }
        let git = grant.entries.flatMap { entry in entry.gitHosts.map { EgressChildEnvironment.GitCredential(host: $0, variable: entry.name) } }
        let paths = server.authority.paths
        let env = EgressChildEnvironment.build(
            placeholders: placeholders,
            gitCredentials: git,
            proxyURL: proxyURL,
            caCertificatePath: paths.caCertificate,
            combinedBundlePath: paths.combinedBundle
        )
        let grants = self.grants
        let id = grant.id
        return ExecEgressProvision(
            egress: SandboxExecEgress(env: env, proxyHost: server.configuration.bindHost, proxyPort: port, readablePaths: [paths.caCertificate, paths.combinedBundle]),
            withheld: 0,
            revoke: { await grants.revoke(id) }
        )
    }

    private func startedProxy() async -> EgressProxyServer? {
        if let proxy { return proxy }
        guard proxyFailure == nil else { return nil }
        do {
            let server = try makeProxy?(grants, egressSettings, self) ?? defaultProxy()
            try await server.start()
            proxy = server
            return server
        } catch {
            proxyFailure = "\(error)"
            logger?.error("Egress proxy failed to start; commands get no protected secrets until restart")
            return nil
        }
    }

    private func defaultProxy() throws -> EgressProxyServer {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sah-egress-\(UUID().uuidString)")
        let authority = try EgressCertificateAuthority(directory: directory)
        let store = self.store
        let redactor = self.redactor
        let logger = self.logger
        return EgressProxyServer(
            grants: grants,
            authority: authority,
            configuration: .init(traffic: egressSettings.traffic),
            resolve: { grant, entry in try store.resolve(grant.snapshot, name: entry.name, capability: .egressProxy) },
            register: { value, name, owner in await redactor.register(value, name: name, owner: owner) },
            audit: { record in
                logger?.info("egress", metadata: [
                    "grant": .string(record.grantID?.uuidString ?? "-"),
                    "process": .string(record.processID ?? "-"),
                    "host": .string(record.host),
                    "substituted": .string(record.substituted.joined(separator: ",")),
                    "outcome": .string(record.outcome),
                    "bytes": .string(String(record.bytes)),
                ])
            },
            logger: logger
        )
    }

    /// Revokes every grant, stops the proxy and removes its CA. Processes still running lose protected egress.
    public func shutdown() async {
        await proxy?.stop()
        proxy = nil
        await grants.revokeAll()
    }

    // MARK: Listing and deleting

    public func list(owner: SecretOwnerScope) async throws -> [SecretMeta] {
        try await store.list(scope: owner)
    }

    public func delete(name: String, owner: SecretOwnerScope, by principal: SecretPrincipal) async throws {
        try await store.delete(scope: owner, name: name, by: principal)
    }

    // MARK: Run snapshots

    /// The run's one snapshot, taken at first use.
    func snapshot(for context: SecretRunContext) async throws -> SecretSnapshot {
        if let existing = runSnapshots[context.runID] { return existing }
        let taken = try await store.snapshot(scope: context.owner, names: nil)
        runSnapshots[context.runID] = taken
        return taken
    }

    /// The run ended: its open prompts are cancelled and its snapshot dropped.
    public func runEnded(_ runID: UUID) async {
        runSnapshots[runID] = nil
        for (id, request) in pending where request.context.runID == runID {
            cancelledByRunEnd.insert(id)
            await finish(id, outcome: .cancelled(guidance: "The run ended before the credential was entered."), event: .cancelled)
        }
    }

    /// Resolves a name for one of the three resolving components, registering the value with the redactor first.
    func resolve(_ name: String, in snapshot: SecretSnapshot, capability: SecretResolutionCapability) async throws -> SecretBytes {
        let value = try store.resolve(snapshot, name: name, capability: capability)
        await redactor.register(value, name: name, owner: snapshot.owner)
        return value
    }

    /// Resolves a config reference from a fresh read of the store, registering the value with the redactor first.
    func resolveReference(_ ref: SecretRef, owner: SecretOwnerScope) async throws -> SecretBytes {
        let snapshot = try await store.snapshot(scope: owner, names: [ref.id])
        return try await resolve(ref.id, in: snapshot, capability: .credentialResolver)
    }

    func registerFilledField(_ value: SecretBytes, name: String, owner: SecretOwnerScope) async {
        await redactor.register(value, name: name, owner: owner)
    }

    // MARK: Masked requests

    public static func clampedTimeout(_ seconds: Double?) -> Double {
        min(max(seconds ?? defaultTimeoutSeconds, minimumTimeoutSeconds), maximumTimeoutSeconds)
    }

    /// Blocks until the human answers, skips, the timeout passes or the run ends.
    public func request(
        name: String,
        reason: String,
        hosts: [String],
        origins: [String],
        form: SecretForm? = nil,
        timeoutSeconds: Double?,
        context: SecretRunContext
    ) async -> SecretRequestOutcome {
        guard !context.headless else {
            return .unavailable(guidance: "This run has no attached user, so it can't ask for a credential. Report that \(name) is missing; an operator can store it with `secrets store set \(name)`.")
        }
        guard !context.isSubAgent else {
            return .unavailable(guidance: "Delegated agents can't ask for credentials. Report that \(name) is needed to your parent agent.")
        }
        guard SecretValidation.isValidName(name) else {
            return .unavailable(guidance: "\"\(name)\" isn't a valid secret name; use UPPER_SNAKE_CASE.")
        }
        let existing = try? await store.list(scope: context.owner).first { $0.name == name }
        if let existing, existing.kind == .readable {
            return .unavailable(guidance: "\(name) is a readable entry, visible through secrets_list. Only protected entries can be requested.")
        }
        let id = UUID().uuidString.lowercased()
        let block = SecretInputBlock(
            requestId: id,
            label: form == .login ? "Login for \(name)" : "Value for \(name)",
            requester: .init(agent: context.agentName, conversation: context.conversationID.uuidString),
            reason: reason,
            destinations: .init(hosts: SecretValidation.normalizedHosts(hosts), origins: SecretValidation.normalizedOrigins(origins)),
            existing: existing.map { .init(updatedAt: $0.updatedAt, updatedBy: $0.updatedBy.id) },
            fields: form == .login ? [.init(id: .identifier, masked: false), .init(id: .secret, masked: true)] : [.init(id: .secret, masked: true)],
            answerURL: answerURL?(id, context.conversationID)
        )
        guard let present, await present(block, context) else {
            return .cancelled(guidance: "No surface can show a masked prompt and there is no trusted link to send. Ask the operator to store \(name) with the CLI or the settings page.")
        }
        await onEvent?(.requested, id, context)
        let timeout = Self.clampedTimeout(timeoutSeconds)
        return await withTaskCancellationHandler {
            await wait(id: id, name: name, reason: reason, block: block, form: form, context: context, timeout: timeout)
        } onCancel: {
            Task { [weak self] in
                await self?.finish(id, outcome: .cancelled(guidance: "The request was cancelled."), event: .cancelled)
            }
        }
    }

    private func wait(id: String, name: String, reason: String, block: SecretInputBlock, form: SecretForm?, context: SecretRunContext, timeout: Double) async -> SecretRequestOutcome {
        if Task.isCancelled { return .cancelled(guidance: "The request was cancelled.") }
        return await withCheckedContinuation { continuation in
            pending[id] = PendingRequest(
                id: id,
                context: context,
                name: name,
                reason: reason,
                hosts: block.destinations.hosts,
                origins: block.destinations.origins,
                form: form,
                continuation: continuation,
                timeout: Task { [weak self, sleep] in
                    do { try await sleep(timeout) } catch { return }
                    guard !Task.isCancelled else { return }
                    await self?.finish(id, outcome: .noAnswer(guidance: "Nobody entered \(name) in time. Say what's blocked, or carry on without it."), event: .expired)
                }
            )
        }
    }

    public func pendingRequestIDs(conversationID: UUID) -> [String] {
        pending.values.filter { $0.context.conversationID == conversationID }.map(\.id)
    }

    /// The answer route: writes through a masked-prompt channel, adds the entry to the run's snapshot, and resumes the
    /// tool. Nothing here reaches the event stream but `answered`.
    public func answer(requestID: String, conversationID: UUID, answer: SecretRequestAnswer, answeredBy: SecretPrincipal) async throws {
        guard let request = pending[requestID] else {
            throw cancelledByRunEnd.contains(requestID) ? SecretAnswerError.runEnded : SecretAnswerError.unknownRequest
        }
        guard request.context.conversationID == conversationID else { throw SecretAnswerError.wrongConversation }
        let write = SecretWrite(
            name: request.name,
            kind: .protected,
            value: answer.value,
            bindings: SecretBindings(hosts: answer.hosts, origins: answer.origins),
            form: request.form,
            loginIdentifier: answer.identifier
        )
        let meta = try await store.write(scope: request.context.owner, entry: write, via: .maskedPromptAnswer(answeredBy: answeredBy))
        await redactor.register(answer.value, name: request.name, owner: request.context.owner)
        if let snapshot = runSnapshots[request.context.runID] {
            runSnapshots[request.context.runID] = snapshot.replacing(request.name, meta: meta, value: answer.value)
        }
        var refreshFailure: String?
        do { try await onStored?(meta) } catch {
            refreshFailure = "The value was saved, but refreshing the clients that use it failed. Repair the provider and reload; don't ask again."
        }
        let fresh = try? await store.list(scope: request.context.owner).first { $0.name == request.name }
        await finish(
            requestID,
            outcome: .stored(ref: .store(request.name), hosts: fresh?.bindings.hosts, origins: fresh?.bindings.origins, refreshFailure: refreshFailure),
            event: .answered
        )
    }

    public func skip(requestID: String, conversationID: UUID) async throws {
        guard let request = pending[requestID] else { throw SecretAnswerError.unknownRequest }
        guard request.context.conversationID == conversationID else { throw SecretAnswerError.wrongConversation }
        await finish(requestID, outcome: .noAnswer(guidance: "The person skipped entering \(request.name). Say what's blocked, or carry on without it."), event: .skipped)
    }

    private func finish(_ id: String, outcome: SecretRequestOutcome, event: SecretRequestEvent) async {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout?.cancel()
        request.continuation?.resume(returning: outcome)
        await onEvent?(event, id, request.context)
        logger?.info("[Secrets] request \(id) for \(request.name) \(event.rawValue)")
    }
}
