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
    case mintingRecordGone = "minting-record-gone"
}

/// The approval a person answered that minted a grant. It stays the authorization owner: the grant dies with it.
public struct StandingGrantMintingRecord: Sendable, Codable, Equatable {
    /// The automation's host conversation where the approval was raised.
    public var conversationID: UUID
    public var toolCallID: String?
    public var decidedAt: Date

    public init(conversationID: UUID, toolCallID: String?, decidedAt: Date) {
        self.conversationID = conversationID
        self.toolCallID = toolCallID
        self.decidedAt = decidedAt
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
    public var mintingRecord: StandingGrantMintingRecord
    public var mintedBy: String?
    public var mintedAt: Date
    /// Frozen at mint time; `nil` lasts until revoked.
    public var expiresAt: Date?
    public var useCount: Int
    public var lastUsedAt: Date?
    public var state: StandingGrantState
    public var invalidation: StandingGrantInvalidation?
    public var revokedAt: Date?
    public var revokedBy: String?

    public var scope: String { automation.scope }

    public func isExpired(at now: Date) -> Bool {
        if let expiresAt { return now >= expiresAt }
        return false
    }
}

/// Where standing grants are kept.
public protocol StandingGrantStoring: Sendable {
    func all() async -> [StandingGrant]
    func save(_ grants: [StandingGrant]) async
}

public actor InMemoryStandingGrantStore: StandingGrantStoring {
    private var grants: [StandingGrant] = []

    public init(_ grants: [StandingGrant] = []) {
        self.grants = grants
    }

    public func all() -> [StandingGrant] { grants }

    public func save(_ grants: [StandingGrant]) {
        self.grants = grants
    }
}

/// Keeps standing grants in one JSON file. Defaults to `~/.swiftAgentHarness/approvals/standing-grants.json`.
public actor FileStandingGrantStore: StandingGrantStoring {
    private let fileURL: URL
    private var cache: [StandingGrant]?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.sahHomeDirectory
            .appendingPathComponent(".swiftAgentHarness", isDirectory: true)
            .appendingPathComponent("approvals", isDirectory: true)
            .appendingPathComponent("standing-grants.json", isDirectory: false)
    }

    public func all() -> [StandingGrant] {
        if let cache { return cache }
        let loaded = (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder.sahISO8601.decode([StandingGrant].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    public func save(_ grants: [StandingGrant]) {
        cache = grants
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder.sahISO8601.encode(grants).write(to: fileURL, options: .atomic)
        } catch {
            // The cached copy keeps serving this process.
        }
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
        mintingRecord: StandingGrantMintingRecord,
        mintedBy: String?,
        expiresAt: Date?,
        now: Date = Date()
    ) async -> StandingGrant {
        var grants = await store.all()
        if let existing = grants.first(where: {
            $0.state == .active && $0.automation == definition.reference && $0.binding == binding
                && $0.generation == definition.generation && !$0.isExpired(at: now)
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
            mintingRecord: mintingRecord,
            mintedBy: mintedBy,
            mintedAt: now,
            expiresAt: expiresAt,
            useCount: 0,
            lastUsedAt: nil,
            state: .active,
            invalidation: nil,
            revokedAt: nil,
            revokedBy: nil
        )
        grants.append(grant)
        await store.save(grants)
        return grant
    }

    /// The grants for `reference` that may authorize a start now, after expiring and invalidating the ones that
    /// can't. `definition` is `nil` when the automation no longer exists; `recordExists` says whether a grant's
    /// minting approval record still exists.
    public func usableGrants(
        for reference: AutomationReference,
        definition: AutomationDefinition?,
        recordExists: @Sendable (StandingGrantMintingRecord) async -> Bool,
        now: Date = Date()
    ) async -> (usable: [StandingGrant], transitions: [StandingGrantTransition]) {
        var grants = await store.all()
        var usable: [StandingGrant] = []
        var transitions: [StandingGrantTransition] = []
        for index in grants.indices where grants[index].automation == reference && grants[index].state == .active {
            var grant = grants[index]
            if grant.isExpired(at: now) {
                grant.state = .expired
                transitions.append(StandingGrantTransition(kind: .expired, grant: grant))
            } else if definition == nil {
                grant.state = .invalidated
                grant.invalidation = .automationDeleted
                transitions.append(StandingGrantTransition(kind: .invalidated, grant: grant))
            } else if definition?.generation != grant.generation {
                grant.state = .invalidated
                grant.invalidation = .definitionChanged
                transitions.append(StandingGrantTransition(kind: .invalidated, grant: grant))
            } else if !(await recordExists(grant.mintingRecord)) {
                grant.state = .invalidated
                grant.invalidation = .mintingRecordGone
                transitions.append(StandingGrantTransition(kind: .invalidated, grant: grant))
            } else {
                usable.append(grant)
            }
            grants[index] = grant
        }
        if !transitions.isEmpty { await store.save(grants) }
        return (usable, transitions)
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
    public func revoke(_ grantID: String, by actor: String? = nil, now: Date = Date()) async -> (grant: StandingGrant, changed: Bool)? {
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
}
