import Foundation
import Synchronization

/// What an authority check knows about the conversation a captured requester acts in.
public struct RequesterAuthorityContext: Sendable {
    public var conversationID: UUID
    public var ownerAccountID: UUID?
    public var lifecycle: ConversationLifecycleState
    /// For a delegation: whether the parent's run chain is still recoverable (`nil` when it can't be told).
    public var parentChainState: DelegationChainState?

    public init(
        conversationID: UUID,
        ownerAccountID: UUID?,
        lifecycle: ConversationLifecycleState,
        parentChainState: DelegationChainState? = nil
    ) {
        self.conversationID = conversationID
        self.ownerAccountID = ownerAccountID
        self.lifecycle = lifecycle
        self.parentChainState = parentChainState
    }
}

/// The parent chain a delegated child's authority depends on.
public enum DelegationChainState: Sendable, Equatable {
    /// The parent's chain is running, parked, or was continued.
    case active
    /// The parent's own recovery is deferred; the child defers with it.
    case deferred
    /// The parent's chain was refused, cancelled, or closed with its conversation.
    case ended(reason: String)
}

/// Checks a captured requester's authority against current state: the principal, the grant behind `authSource`,
/// access to the conversation, and the sender verdict, resolved again.
///
/// Hosts with an identity service, an API key store, or channel bindings plug in a checker that consults them. A
/// check that can't reach its service answers `.unavailable`, never `.revoked`.
public protocol RequesterAuthorityChecking: Sendable {
    func check(_ capture: RequesterCapture, context: RequesterAuthorityContext) async -> RequesterAuthorityVerdict
}

/// The authority check for a host with no grant store of its own. There is nothing to revoke a session, a key, or a
/// binding against, so those hold. The owner verdict is resolved again from the conversation's owner account for an
/// account principal, and is `nil` (no claim) for everyone else. A delegation holds only while its parent chain does.
public struct DefaultRequesterAuthorityChecker: RequesterAuthorityChecking {
    public init() {}

    public func check(_ capture: RequesterCapture, context: RequesterAuthorityContext) async -> RequesterAuthorityVerdict {
        if capture.authSource.kind == .delegation {
            switch context.parentChainState {
            case .ended(let reason)?:
                return .revoked(reason: "delegation_\(reason)")
            case .deferred?:
                return .unavailable(reason: "parent_recovery_deferred")
            case .active?, nil:
                return .holds(ownerVerdict: nil)
            }
        }
        return .holds(ownerVerdict: Self.resolvedOwnerVerdict(principal: capture.principal, ownerAccountID: context.ownerAccountID))
    }

    /// The sender verdict from the principal alone: an account principal is the owner exactly when it owns the
    /// conversation. Any other principal makes no claim.
    public static func resolvedOwnerVerdict(principal: String, ownerAccountID: UUID?) -> Bool? {
        guard principal.hasPrefix("account:"),
              let account = UUID(uuidString: String(principal.dropFirst("account:".count)))
        else { return nil }
        return ConversationOwnerResolution.isOwner(
            conversationOwnerAccountID: ownerAccountID,
            authenticatedOwnerAccountID: account
        )
    }
}

/// Bounded concurrency for restart continuations, so a host restarting with many interrupted runs works through
/// them steadily without starving new work.
actor RecoveryLane {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            waiters.removeFirst().resume()
        }
    }

    var inUse: Int { active }
}

/// Opens once startup has finished restoring conversations. Work recovery schedules waits for it, so nothing it
/// starts races the rest of startup.
actor StartupGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// Process-wide restart recovery state: this process's lifetime, the shutdown fence, the host's recovery policy,
/// the authority check, and the recovery lane.
final class RestartRecoveryEnvironment: Sendable {
    static let defaultRecoveryLaneLimit = 2
    static let shutdownRetryAfterSeconds = 5

    let lifetimes: ProcessLifetimeRegistry
    let recoveryLane: RecoveryLane
    let startupFinished = StartupGate()
    let parkSealer = ParkSealer()
    private let fence = Mutex(false)
    private let loadingRecords = Mutex(false)
    private let policy: Mutex<RestartRecoveryPolicy>
    private let parks = Mutex(ParkPolicy())
    private let cancelHooks = Mutex<[String: ToolParkCancelHook]>([:])
    private let authority: Mutex<any RequesterAuthorityChecking>
    private let clock: Mutex<@Sendable () -> Date>
    private let recoveryRuns = Mutex<Set<UUID>>([])

    init(
        lifetimes: ProcessLifetimeRegistry = ProcessLifetimeRegistry(),
        policy: RestartRecoveryPolicy = RestartRecoveryPolicy(),
        authority: any RequesterAuthorityChecking = DefaultRequesterAuthorityChecker(),
        recoveryLaneLimit: Int = RestartRecoveryEnvironment.defaultRecoveryLaneLimit,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.lifetimes = lifetimes
        self.recoveryLane = RecoveryLane(limit: recoveryLaneLimit)
        self.policy = Mutex(policy)
        self.authority = Mutex(authority)
        self.clock = Mutex(now)
    }

    var epoch: String { lifetimes.epoch }

    var now: Date { clock.withLock { $0 }() }

    func setClock(_ now: @escaping @Sendable () -> Date) {
        clock.withLock { $0 = now }
    }

    /// Admission is fenced once a graceful shutdown starts: new input gets `503 ShuttingDown`.
    var isShuttingDown: Bool { fence.withLock { $0 } }

    /// Startup has begun and the catalog's records aren't installed yet: nothing can be said about any run.
    var isLoadingRecords: Bool { loadingRecords.withLock { $0 } }

    func setLoadingRecords(_ loading: Bool) {
        loadingRecords.withLock { $0 = loading }
    }

    func beginShutdown() {
        fence.withLock { $0 = true }
    }

    var basePolicy: RestartRecoveryPolicy {
        get { policy.withLock { $0 } }
    }

    func setBasePolicy(_ newValue: RestartRecoveryPolicy) {
        policy.withLock { $0 = newValue }
    }

    var resumeScope: String? { basePolicy.resumeScope }

    var baseParkPolicy: ParkPolicy { parks.withLock { $0 } }

    func setBaseParkPolicy(_ newValue: ParkPolicy) {
        parks.withLock { $0 = newValue }
    }

    func parkCancelHook(toolName: String) -> ToolParkCancelHook? {
        cancelHooks.withLock { $0[toolName] }
    }

    func setParkCancelHook(toolName: String, _ hook: ToolParkCancelHook?) {
        cancelHooks.withLock { $0[toolName] = hook }
    }

    var authorityChecker: any RequesterAuthorityChecking {
        authority.withLock { $0 }
    }

    func setAuthorityChecker(_ checker: any RequesterAuthorityChecking) {
        authority.withLock { $0 = checker }
    }

    /// Marks `runID` as holding a recovery lane slot.
    func noteRecoveryRun(_ runID: UUID) {
        _ = recoveryRuns.withLock { $0.insert(runID) }
    }

    /// Whether `runID` held a recovery lane slot, which the caller now releases.
    func finishRecoveryRun(_ runID: UUID) -> Bool {
        recoveryRuns.withLock { $0.remove(runID) != nil }
    }
}
