import EasyJSON
import Foundation

/// Which kind of automation a run belongs to.
public enum AutomationKind: String, Sendable, Codable, Equatable {
    case schedule
    case webhook
}

/// Names one automation: a scheduled task by id, or a webhook route by name.
public struct AutomationReference: Sendable, Codable, Hashable {
    public var kind: AutomationKind
    public var id: String

    public init(kind: AutomationKind, id: String) {
        self.kind = kind
        self.id = id
    }

    /// The rule scope a standing grant for this automation lives in.
    public var scope: String { "automation:\(id)" }

    /// The grant handle a run opened by this automation arrives under.
    public var authSource: InputAuthSource {
        InputAuthSource(kind: .trigger, ref: "\(kind.rawValue):\(id)")
    }

    /// The automation that fired `trigger`; `nil` for a source whose events belong to no definition (a channel
    /// message, a file event, an API call).
    public static func from(trigger: HarnessTrigger) -> AutomationReference? {
        let named: (AutomationKind, String?)? = switch trigger.source {
        case .cron: (.schedule, trigger.sourceMetadata["cronJobId"])
        case .webhook: (.webhook, trigger.sourceMetadata["routeName"])
        case .channel, .fileEvent, .api, .delegate, .device: nil
        }
        guard let (kind, id) = named, let id, !id.isEmpty else { return nil }
        return AutomationReference(kind: kind, id: id)
    }

    /// The automation whose delegated runs a trigger host conversation parents, from its session key:
    /// `cron:delegated:<taskId>` or `webhook:delegated:<route>`.
    static func delegating(sessionKey: String) -> AutomationReference? {
        let parts = sessionKey.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[1] == TriggerRoutingMode.delegated.rawValue else { return nil }
        return from(sessionKey: sessionKey)
    }

    /// Reads the automation from a trigger host conversation's session key: `cron:<mode>:<taskId>`,
    /// `webhook:<route>` or `webhook:delegated:<route>`.
    public static func from(sessionKey: String) -> AutomationReference? {
        let parts = sessionKey.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        switch parts.first {
        case "cron" where parts.count >= 3:
            let id = parts.dropFirst(2).joined(separator: ":")
            return id.isEmpty ? nil : AutomationReference(kind: .schedule, id: id)
        case "webhook" where parts.count == 2:
            return parts[1].isEmpty ? nil : AutomationReference(kind: .webhook, id: parts[1])
        case "webhook" where parts.count == 3 && parts[1] == "delegated":
            return parts[2].isEmpty ? nil : AutomationReference(kind: .webhook, id: parts[2])
        default:
            return nil
        }
    }
}

/// An automation as it is defined now: what a standing grant is checked against at each use.
public struct AutomationDefinition: Sendable, Equatable {
    public var reference: AutomationReference
    /// The automation's display name (its title, or its id).
    public var name: String
    public var generation: Int
    /// The automation's own prompt, which the reviewer judges an automation run's calls against.
    public var prompt: String
    public var ownerAccountID: UUID?
    /// The agent the automation runs as (a delegate profile), `nil` for the default agent.
    public var agent: String?
    /// The creator's sender verdict, as the trust level the automation runs under.
    public var senderVerdict: String
    /// The working directory its runs use, when it pins one.
    public var workingDirectory: String?

    public init(
        reference: AutomationReference,
        name: String,
        generation: Int,
        prompt: String,
        ownerAccountID: UUID? = nil,
        agent: String? = nil,
        senderVerdict: String,
        workingDirectory: String? = nil
    ) {
        self.reference = reference
        self.name = name
        self.generation = generation
        self.prompt = prompt
        self.ownerAccountID = ownerAccountID
        self.agent = agent
        self.senderVerdict = senderVerdict
        self.workingDirectory = workingDirectory
    }
}

/// Reads automation definitions for standing-grant checks. The triggers surface provides one over its task and
/// webhook stores.
public protocol AutomationDefinitionLookup: Sendable {
    func definition(for reference: AutomationReference) async -> AutomationDefinition?
}

public enum StandingGrantState: String, Sendable, Codable, Equatable {
    case active
    case expired
    case revoked
    case invalidated
}

public enum StandingGrantInvalidation: String, Sendable, Codable, Equatable {
    case definitionChanged = "definition-changed"
    case automationDeleted = "automation-deleted"
    /// The person who minted it lost approval authority over the automation, or the conversation the approval was
    /// raised in was deleted.
    case decisionWithdrawn = "decision-withdrawn"
}

/// The decision a person made that minted a grant, copied in at mint time so pruning approval logs never kills the
/// grant. The grant dies when the decision is withdrawn.
public struct StandingGrantMintingDecision: Sendable, Codable, Equatable {
    public var decidedBy: ApprovalDeciderIdentity
    public var decidedAt: Date
    /// The approval that was answered, or the ledger's denied operation that was allowed.
    public var approvalID: String
    /// The conversation the approval was raised in.
    public var conversationID: UUID
    public var toolCallID: String?

    public init(
        decidedBy: ApprovalDeciderIdentity,
        decidedAt: Date,
        approvalID: String,
        conversationID: UUID,
        toolCallID: String?
    ) {
        self.decidedBy = decidedBy
        self.decidedAt = decidedAt
        self.approvalID = approvalID
        self.conversationID = conversationID
        self.toolCallID = toolCallID
    }
}

/// A person's *allow always* on one automation's exact operation: a rule in scope `automation:<id>` with its
/// generation and terms attached.
public struct StandingGrant: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var automation: AutomationReference
    /// The automation's name when the grant was minted, for the ledger and provenance notes.
    public var automationName: String
    public var generation: Int
    public var binding: ToolCallApprovalBinding
    /// A display line for the operation. The binding, never this, is what matches.
    public var operation: String
    public var agent: String?
    public var senderVerdict: String
    public var ownerAccountID: UUID?
    public var mintingDecision: StandingGrantMintingDecision
    public var mintedAt: Date
    /// Frozen at mint time; `nil` lasts until revoked.
    public var expiresAt: Date?
    public var useCount: Int
    public var lastUsedAt: Date?
    public var state: StandingGrantState
    public var invalidation: StandingGrantInvalidation?
    public var revokedAt: Date?
    public var revokedBy: ApprovalDeciderIdentity?
    /// The device the operation was approved for. Absent for the Gateway, and the grant covers no other machine.
    public var deviceID: String?
    /// How much the operation could change when it was approved. The grant decides nothing above it. Absent from grants
    /// made before it was recorded.
    public var risk: RiskClass?

    public var riskCeiling: RiskClass { risk ?? .execute }

    public var scope: String { automation.scope }

    public func isExpired(at now: Date) -> Bool {
        if let expiresAt { return now >= expiresAt }
        return false
    }
}

/// An operation an automation's run was denied because nobody could be asked. A person can allow it from the ledger,
/// which mints the grant answering the card would have.
public struct DeniedAutomationOperation: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var automation: AutomationReference
    public var automationName: String
    /// The definition that was denied. After an edit the row no longer stands for what the automation does.
    public var generation: Int
    public var binding: ToolCallApprovalBinding
    /// A display line for the operation. The binding, never this, is what a grant would match.
    public var operation: String
    public var ownerAccountID: UUID?
    /// What allowing it would do, in the words its card would have used.
    public var scopeLine: String
    /// `false` when no standing grant may cover the operation; such a row only informs.
    public var grantable: Bool
    /// The conversation the approval would have been raised in.
    public var conversationID: UUID
    public var toolCallID: String?
    public var firstDeniedAt: Date
    public var lastDeniedAt: Date
    public var denialCount: Int
    /// Where the operation would have run, and how much it can change.
    public var placement: ToolCallPlacement?
}

/// Where standing grants, and the denied operations listed beside them, are kept.
public protocol StandingGrantStoring: Sendable {
    func all() async -> [StandingGrant]
    func save(_ grants: [StandingGrant]) async
    func deniedOperations() async -> [DeniedAutomationOperation]
    func saveDeniedOperations(_ operations: [DeniedAutomationOperation]) async
}

public actor InMemoryStandingGrantStore: StandingGrantStoring {
    private var grants: [StandingGrant] = []
    private var denied: [DeniedAutomationOperation] = []

    public init(_ grants: [StandingGrant] = []) {
        self.grants = grants
    }

    public func deniedOperations() -> [DeniedAutomationOperation] { denied }

    public func saveDeniedOperations(_ operations: [DeniedAutomationOperation]) {
        denied = operations
    }

    public func all() -> [StandingGrant] { grants }

    public func save(_ grants: [StandingGrant]) {
        self.grants = grants
    }
}

/// Keeps standing grants in one JSON file, with the denied operations in `<name>-denied.json` beside it. Defaults to
/// `~/.swiftAgentHarness/approvals/standing-grants.json`.
public actor FileStandingGrantStore: StandingGrantStoring {
    private let fileURL: URL
    private let deniedFileURL: URL
    private var cache: [StandingGrant]?
    private var deniedCache: [DeniedAutomationOperation]?

    public init(fileURL: URL? = nil) {
        let url = fileURL ?? FileManager.default.sahHomeDirectory
            .appendingPathComponent(".swiftAgentHarness", isDirectory: true)
            .appendingPathComponent("approvals", isDirectory: true)
            .appendingPathComponent("standing-grants.json", isDirectory: false)
        self.fileURL = url
        self.deniedFileURL = url.deletingLastPathComponent()
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent + "-denied.json", isDirectory: false)
    }

    public func all() -> [StandingGrant] {
        if let cache { return cache }
        let loaded: [StandingGrant] = Self.load(fileURL)
        cache = loaded
        return loaded
    }

    public func save(_ grants: [StandingGrant]) {
        cache = grants
        Self.write(grants, to: fileURL)
    }

    public func deniedOperations() -> [DeniedAutomationOperation] {
        if let deniedCache { return deniedCache }
        let loaded: [DeniedAutomationOperation] = Self.load(deniedFileURL)
        deniedCache = loaded
        return loaded
    }

    public func saveDeniedOperations(_ operations: [DeniedAutomationOperation]) {
        deniedCache = operations
        Self.write(operations, to: deniedFileURL)
    }

    private static func load<T: Decodable>(_ url: URL) -> [T] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder.sahISO8601.decode([T].self, from: $0) } ?? []
    }

    /// On failure the cached copy keeps serving this process.
    private static func write<T: Encodable>(_ rows: [T], to url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder.sahISO8601.encode(rows).write(to: url, options: .atomic)
        } catch {}
    }
}

/// Which operations a standing grant may cover. A grant replays an exact binding with nobody looking, so anything
/// whose effect the binding can't pin down is never grantable.
public enum StandingGrantEligibility {
    /// Programs that run other programs named in their arguments.
    static let launchers: Set<String> = [
        "env", "xargs", "sudo", "doas", "su", "nohup", "exec", "timeout", "nice", "ionice", "watch", "time",
        "command", "builtin", "eval", "source", ".", "open", "osascript", "npx", "bunx", "pnpx", "uvx", "pipx",
        "find", "parallel", "ssh", "script", "chroot", "flock", "setsid", "stdbuf", "caffeinate",
    ]
    static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "fish", "python", "python3", "python2", "node", "deno", "bun", "ruby",
        "perl", "php", "lua", "pwsh", "powershell", "Rscript", "julia", "tclsh", "awk", "gawk", "make",
    ]
    /// Directories whose executables aren't writable by the agent, so a path there can be bound without a hash.
    static let systemExecutableDirectories = [
        "/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/", "/opt/homebrew/bin/",
    ]

    public static func isGrantable(toolName: String, arguments: JSON, isHumanOnly: Bool = false) -> Bool {
        let canonical = ToolNamePolicyNormalization.canonical(toolName)
        if isHumanOnly { return false }
        if ToolControlPlaneClassification.isControlPlane(canonical) { return false }
        if ApprovalHumanOnlyClasses.contains(toolName: canonical, arguments: arguments, strictInlineEval: true) {
            return false
        }
        guard let command = ApprovalOperationSummary.shellCommand(arguments) else { return true }
        return isGrantable(command: command)
    }

    public static func isGrantable(command: String) -> Bool {
        if !ApprovalBindingCompleteness.isComplete(command: command) { return false }
        if command.contains("<<") || command.contains("$(") || command.contains("`") { return false }
        let words = ApprovalCommandWords.split(command)
        guard let first = words.first else { return false }
        if ApprovalHumanOnlyClasses.isInlineEval(words) { return false }
        let program = ApprovalCommandWords.basename(first)
        if launchers.contains(program) { return false }
        // An interpreter runs a file whose content the binding doesn't hash.
        if interpreters.contains(program) || interpreters.contains(where: { program.hasPrefix($0) && program.dropFirst($0.count).allSatisfy { $0.isNumber || $0 == "." } }) {
            return false
        }
        if first.contains("/"), !systemExecutableDirectories.contains(where: first.hasPrefix) { return false }
        // Compound commands can hide any of the above in a later segment.
        if command.contains(";") || command.contains("&&") || command.contains("||") || command.contains("|") {
            return false
        }
        return true
    }
}

/// One grant's change of state, for the `approval.grant_*` events.
public struct StandingGrantTransition: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case minted, used, revoked, invalidated, expired
    }

    public var kind: Kind
    public var grant: StandingGrant
}

/// The standing-grant ledger: mints, checks, counts uses, revokes. Every state change is returned to the caller so
/// it can emit the matching event.
public actor StandingGrantLedger {
    private let store: any StandingGrantStoring
    private let idGenerator: @Sendable () -> String

    public init(
        store: any StandingGrantStoring = InMemoryStandingGrantStore(),
        idGenerator: @escaping @Sendable () -> String = {
            "g-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8)
        }
    ) {
        self.store = store
        self.idGenerator = idGenerator
    }

    /// Mints a grant for `definition`'s exact operation. An identical active grant is returned instead of a second.
    public func mint(
        definition: AutomationDefinition,
        binding: ToolCallApprovalBinding,
        operation: String,
        decision: StandingGrantMintingDecision,
        expiresAt: Date?,
        deviceID: String? = nil,
        risk: RiskClass = .execute,
        now: Date = Date()
    ) async -> StandingGrant {
        var grants = await store.all()
        if let existing = grants.first(where: {
            $0.state == .active && $0.automation == definition.reference && $0.binding == binding
                && $0.generation == definition.generation && $0.deviceID == deviceID && $0.riskCeiling >= risk
                && !$0.isExpired(at: now)
        }) {
            return existing
        }
        let grant = StandingGrant(
            id: idGenerator(),
            automation: definition.reference,
            automationName: definition.name,
            generation: definition.generation,
            binding: binding,
            operation: operation,
            agent: definition.agent,
            senderVerdict: definition.senderVerdict,
            ownerAccountID: definition.ownerAccountID,
            mintingDecision: decision,
            mintedAt: now,
            expiresAt: expiresAt,
            useCount: 0,
            lastUsedAt: nil,
            state: .active,
            invalidation: nil,
            revokedAt: nil,
            revokedBy: nil,
            deviceID: deviceID,
            risk: risk
        )
        grants.append(grant)
        await store.save(grants)
        return grant
    }

    /// The grants for `reference` that may authorize a start now, after expiring and invalidating the ones that
    /// can't. `definition` is `nil` when the automation no longer exists; `decisionStands` says whether the decision
    /// that minted a grant still stands.
    public func usableGrants(
        for reference: AutomationReference,
        definition: AutomationDefinition?,
        decisionStands: @Sendable (StandingGrantMintingDecision, AutomationDefinition) async -> Bool,
        now: Date = Date()
    ) async -> (usable: [StandingGrant], transitions: [StandingGrantTransition]) {
        var usable: [StandingGrant] = []
        var transitions: [StandingGrantTransition] = []
        for var grant in await store.all() where grant.automation == reference && grant.state == .active {
            if grant.isExpired(at: now) {
                grant.state = .expired
                transitions.append(StandingGrantTransition(kind: .expired, grant: grant))
            } else if let invalidation = await invalidation(of: grant, definition: definition, decisionStands: decisionStands) {
                grant.state = .invalidated
                grant.invalidation = invalidation
                transitions.append(StandingGrantTransition(kind: .invalidated, grant: grant))
            } else {
                usable.append(grant)
            }
        }
        guard !transitions.isEmpty else { return (usable, []) }
        // The checks above may have suspended, so the new states go onto the ledger as it is now.
        var current = await store.all()
        for transition in transitions {
            guard let index = current.firstIndex(where: { $0.id == transition.grant.id && $0.state == .active }) else { continue }
            current[index].state = transition.grant.state
            current[index].invalidation = transition.grant.invalidation
        }
        await store.save(current)
        return (usable, transitions)
    }

    private func invalidation(
        of grant: StandingGrant,
        definition: AutomationDefinition?,
        decisionStands: @Sendable (StandingGrantMintingDecision, AutomationDefinition) async -> Bool
    ) async -> StandingGrantInvalidation? {
        guard let definition else { return .automationDeleted }
        if definition.generation != grant.generation { return .definitionChanged }
        return await decisionStands(grant.mintingDecision, definition) ? nil : .decisionWithdrawn
    }

    /// Counts one start. Returns `nil` when the grant is no longer active: a revocation lands at the next start.
    public func recordUse(_ grantID: String, now: Date = Date()) async -> StandingGrant? {
        var grants = await store.all()
        guard let index = grants.firstIndex(where: { $0.id == grantID }), grants[index].state == .active else {
            return nil
        }
        grants[index].useCount += 1
        grants[index].lastUsedAt = now
        await store.save(grants)
        return grants[index]
    }

    /// Revokes an active grant. Revoking twice is a no-op that returns the grant unchanged.
    public func revoke(_ grantID: String, by actor: ApprovalDeciderIdentity? = nil, now: Date = Date()) async -> (grant: StandingGrant, changed: Bool)? {
        var grants = await store.all()
        guard let index = grants.firstIndex(where: { $0.id == grantID }) else { return nil }
        guard grants[index].state == .active else { return (grants[index], false) }
        grants[index].state = .revoked
        grants[index].revokedAt = now
        grants[index].revokedBy = actor
        await store.save(grants)
        return (grants[index], true)
    }

    /// The ledger rows, newest first, optionally for one automation or one owner. Expired grants read as expired.
    public func list(
        automation: AutomationReference? = nil,
        ownerAccountID: UUID? = nil,
        now: Date = Date()
    ) async -> [StandingGrant] {
        await store.all()
            .filter { automation == nil || $0.automation == automation }
            .filter { ownerAccountID == nil || $0.ownerAccountID == ownerAccountID }
            .map { grant in
                var grant = grant
                if grant.state == .active, grant.isExpired(at: now) { grant.state = .expired }
                return grant
            }
            .sorted { $0.mintedAt > $1.mintedAt }
    }

    public func grant(id: String) async -> StandingGrant? {
        await store.all().first { $0.id == id }
    }

    // MARK: - Denied operations

    /// Denied rows kept per automation, and how long one stays "recent".
    static let deniedOperationLimit = 50
    static let deniedOperationLifetime: TimeInterval = 30 * 24 * 60 * 60

    /// Lists a call that was denied because nobody could be asked. The same operation again updates its row.
    @discardableResult
    public func recordDenied(
        definition: AutomationDefinition,
        binding: ToolCallApprovalBinding,
        operation: String,
        scopeLine: String,
        grantable: Bool,
        conversationID: UUID,
        toolCallID: String?,
        placement: ToolCallPlacement? = nil,
        now: Date = Date()
    ) async -> DeniedAutomationOperation {
        var rows = await store.deniedOperations()
        let earlier = rows.first {
            $0.automation == definition.reference && $0.generation == definition.generation && $0.binding == binding
        }
        let row = DeniedAutomationOperation(
            id: earlier?.id ?? "d-" + idGenerator().drop { $0 != "-" }.dropFirst(),
            automation: definition.reference,
            automationName: definition.name,
            generation: definition.generation,
            binding: binding,
            operation: operation,
            ownerAccountID: definition.ownerAccountID,
            scopeLine: scopeLine,
            grantable: grantable,
            conversationID: conversationID,
            toolCallID: toolCallID,
            firstDeniedAt: earlier?.firstDeniedAt ?? now,
            lastDeniedAt: now,
            denialCount: (earlier?.denialCount ?? 0) + 1,
            placement: placement
        )
        rows.removeAll { $0.id == row.id || now.timeIntervalSince($0.lastDeniedAt) > Self.deniedOperationLifetime }
        rows.append(row)
        let mine = rows.filter { $0.automation == definition.reference }
        if mine.count > Self.deniedOperationLimit {
            let dropped = Set(mine.prefix(mine.count - Self.deniedOperationLimit).map(\.id))
            rows.removeAll { dropped.contains($0.id) }
        }
        await store.saveDeniedOperations(rows)
        return row
    }

    /// The recent denied operations, latest first, optionally for one automation or one owner.
    public func deniedOperations(
        automation: AutomationReference? = nil,
        ownerAccountID: UUID? = nil,
        now: Date = Date()
    ) async -> [DeniedAutomationOperation] {
        await store.deniedOperations()
            .filter { automation == nil || $0.automation == automation }
            .filter { ownerAccountID == nil || $0.ownerAccountID == ownerAccountID }
            .filter { now.timeIntervalSince($0.lastDeniedAt) <= Self.deniedOperationLifetime }
            .sorted { $0.lastDeniedAt > $1.lastDeniedAt }
    }

    /// Takes a row off the list once a grant covers it.
    func removeDenied(automation: AutomationReference, binding: ToolCallApprovalBinding) async {
        var rows = await store.deniedOperations()
        let count = rows.count
        rows.removeAll { $0.automation == automation && $0.binding == binding }
        if rows.count != count { await store.saveDeniedOperations(rows) }
    }
}
