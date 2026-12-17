import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

private func bashBinding(_ command: String) -> ToolCallApprovalBinding {
    ToolCallApprovalBinding.from(toolName: "bash", arguments: .object(["command": .string(command)]))
}

private func definition(_ id: String = "nightly", generation: Int = 0) -> AutomationDefinition {
    AutomationDefinition(
        reference: AutomationReference(kind: .schedule, id: id),
        name: "Nightly report",
        generation: generation,
        prompt: "summarise the night's reports",
        senderVerdict: "owner"
    )
}

private let alex = ApprovalDeciderIdentity(principal: .account(UUID()), unverifiedLabel: "alex")
private let sam = ApprovalDeciderIdentity(principal: .account(UUID()), unverifiedLabel: "sam")

private func decision(_ decider: ApprovalDeciderIdentity = .host) -> StandingGrantMintingDecision {
    StandingGrantMintingDecision(
        decidedBy: decider, decidedAt: Date(), approvalID: "approval-1", conversationID: UUID(), toolCallID: "c1"
    )
}

private let alwaysStands: @Sendable (StandingGrantMintingDecision, AutomationDefinition) async -> Bool = { _, _ in true }

@Suite("Automation references")
struct AutomationReferenceTests {
    @Test("Trigger session keys name their automation", arguments: [
        ("cron:isolated:nightly", AutomationReference(kind: .schedule, id: "nightly")),
        ("cron:threaded:a:b", AutomationReference(kind: .schedule, id: "a:b")),
        ("webhook:deploys", AutomationReference(kind: .webhook, id: "deploys")),
        ("webhook:delegated:deploys", AutomationReference(kind: .webhook, id: "deploys")),
    ])
    func parses(key: String, expected: AutomationReference) {
        #expect(AutomationReference.from(sessionKey: key) == expected)
        #expect(expected.scope == "automation:\(expected.id)")
    }

    @Test("A trigger names its automation only when a definition fired it")
    func fromTrigger() {
        func trigger(_ source: TriggerSource, _ metadata: [String: String]) -> HarnessTrigger {
            HarnessTrigger(
                id: "t", source: source, sourceMetadata: metadata, payload: "p",
                initiator: TriggerInitiator(kind: .system), trust: .system
            )
        }
        #expect(AutomationReference.from(trigger: trigger(.cron, ["cronJobId": "nightly"])) == AutomationReference(kind: .schedule, id: "nightly"))
        #expect(AutomationReference.from(trigger: trigger(.webhook, ["routeName": "deploys"])) == AutomationReference(kind: .webhook, id: "deploys"))
        #expect(AutomationReference.from(trigger: trigger(.cron, [:])) == nil)
        #expect(AutomationReference.from(trigger: trigger(.fileEvent, ["routeName": "deploys"])) == nil)
        #expect(AutomationReference.from(trigger: trigger(.channel, ["cronJobId": "nightly"])) == nil)
        #expect(AutomationReference(kind: .schedule, id: "nightly").authSource == InputAuthSource(kind: .trigger, ref: "schedule:nightly"))
    }

    @Test("Only a delegated host's session key names the automation its sub-agents work for")
    func delegating() {
        #expect(AutomationReference.delegating(sessionKey: "cron:delegated:nightly")?.id == "nightly")
        #expect(AutomationReference.delegating(sessionKey: "webhook:delegated:deploys")?.id == "deploys")
        #expect(AutomationReference.delegating(sessionKey: "cron:isolated:nightly") == nil)
        #expect(AutomationReference.delegating(sessionKey: "webhook:deploys") == nil)
    }

    @Test("Other session keys name none", arguments: ["", "cron:isolated:", "cron:x", "webhook:", "channel:slack:1", "webhook:a:b"])
    func rejects(key: String) {
        #expect(AutomationReference.from(sessionKey: key) == nil)
    }
}

@Suite("Standing grant eligibility")
struct StandingGrantEligibilityTests {
    @Test("Plain commands on fixed programs can be granted", arguments: [
        "git status", "ls -la build", "/usr/bin/git fetch origin", "swift build -c release", "rm -rf build",
    ])
    func grantable(command: String) {
        #expect(StandingGrantEligibility.isGrantable(command: command))
    }

    @Test("Commands whose effect the binding can't pin down never are", arguments: [
        "python3 -c 'print(1)'", "node -e 'x'", "bash deploy.sh", "python3 scripts/run.py", "sh -c 'ls'",
        "cat <<EOF > a\nx\nEOF", "env FOO=1 make", "xargs rm", "sudo rm -rf /tmp/x", "nohup ./server",
        "timeout 5 curl x", "./build.sh", "~/bin/tool", "ls && rm -rf a", "ls | sh", "echo $(whoami)",
        "echo `id`", "FOO=1 git push", "busybox rm a", "make release", "find . -delete",
    ])
    func notGrantable(command: String) {
        #expect(!StandingGrantEligibility.isGrantable(command: command))
    }

    @Test("Human-only and control-plane tools are never grantable")
    func humanOnlyTools() {
        #expect(!StandingGrantEligibility.isGrantable(toolName: "exit_plan_mode", arguments: .object([:])))
        #expect(!StandingGrantEligibility.isGrantable(toolName: "set_permission_mode", arguments: .object([:])))
        #expect(!StandingGrantEligibility.isGrantable(toolName: "write_file", arguments: .object([:]), isHumanOnly: true))
        #expect(StandingGrantEligibility.isGrantable(toolName: "write_file", arguments: .object(["path": .string("a.txt")])))
        #expect(!StandingGrantEligibility.isGrantable(toolName: "bash", arguments: .object(["command": .string("osascript -e 'x'")])))
    }
}

@Suite("Standing grant ledger")
struct StandingGrantLedgerTests {
    @Test("Minting records the terms; an identical mint returns the same grant")
    func mint() async {
        let ledger = StandingGrantLedger()
        let binding = bashBinding("git status")
        let expiry = Date().addingTimeInterval(3600)
        let grant = await ledger.mint(
            definition: definition(), binding: binding, operation: "`bash` `git status`",
            decision: decision(alex), expiresAt: expiry
        )
        #expect(grant.id.hasPrefix("g-"))
        #expect(grant.id.count == 10)
        #expect(grant.scope == "automation:nightly")
        #expect(grant.state == .active)
        #expect(grant.generation == 0)
        #expect(grant.expiresAt == expiry)
        #expect(grant.mintingDecision.decidedBy == alex)
        #expect(grant.mintingDecision.approvalID == "approval-1")
        let again = await ledger.mint(
            definition: definition(), binding: binding, operation: "x",
            decision: decision(sam), expiresAt: nil
        )
        #expect(again == grant)
        #expect(await ledger.list().count == 1)
    }

    @Test("A grant is usable only while unexpired, at its generation, with its automation and minting decision")
    func checks() async {
        let ledger = StandingGrantLedger()
        let reference = definition().reference
        let now = Date()
        let expiring = await ledger.mint(definition: definition(), binding: bashBinding("ls"), operation: "ls",
                                         decision: decision(), expiresAt: now.addingTimeInterval(60), now: now)
        let lasting = await ledger.mint(definition: definition(), binding: bashBinding("git status"), operation: "git",
                                        decision: decision(), expiresAt: nil, now: now)

        let fresh = await ledger.usableGrants(for: reference, definition: definition(), decisionStands: alwaysStands, now: now)
        #expect(Set(fresh.usable.map(\.id)) == [expiring.id, lasting.id])
        #expect(fresh.transitions.isEmpty)

        let later = await ledger.usableGrants(
            for: reference, definition: definition(), decisionStands: alwaysStands, now: now.addingTimeInterval(61)
        )
        #expect(later.usable.map(\.id) == [lasting.id])
        #expect(later.transitions.map(\.kind) == [.expired])
        #expect(await ledger.grant(id: expiring.id)?.state == .expired)

        let edited = await ledger.usableGrants(for: reference, definition: definition(generation: 1), decisionStands: alwaysStands)
        #expect(edited.usable.isEmpty)
        #expect(edited.transitions.map(\.grant.invalidation) == [.definitionChanged])
        // Restoring the old definition doesn't bring an invalidated grant back.
        #expect(await ledger.usableGrants(for: reference, definition: definition(), decisionStands: alwaysStands).usable.isEmpty)
    }

    @Test("Deleting the automation or withdrawing the minting decision invalidates its grants")
    func invalidation() async {
        let ledger = StandingGrantLedger()
        let reference = definition().reference
        let deletedCase = await ledger.mint(definition: definition(), binding: bashBinding("ls"), operation: "ls",
                                            decision: decision(), expiresAt: nil)
        let gone = await ledger.usableGrants(for: reference, definition: nil, decisionStands: alwaysStands)
        #expect(gone.transitions.map(\.grant.invalidation) == [.automationDeleted])
        #expect(await ledger.grant(id: deletedCase.id)?.state == .invalidated)

        let orphan = await ledger.mint(definition: definition(), binding: bashBinding("pwd"), operation: "pwd",
                                       decision: decision(), expiresAt: nil)
        let result = await ledger.usableGrants(for: reference, definition: definition(), decisionStands: { _, _ in false })
        #expect(result.usable.isEmpty)
        #expect(result.transitions.map(\.grant.id) == [orphan.id])
        #expect(result.transitions.map(\.grant.invalidation) == [.decisionWithdrawn])
    }

    @Test("Grants for other automations are untouched")
    func scoping() async {
        let ledger = StandingGrantLedger()
        let other = await ledger.mint(definition: definition("other"), binding: bashBinding("ls"), operation: "ls",
                                      decision: decision(), expiresAt: nil)
        let result = await ledger.usableGrants(for: definition().reference, definition: nil, decisionStands: alwaysStands)
        #expect(result.usable.isEmpty)
        #expect(result.transitions.isEmpty)
        #expect(await ledger.grant(id: other.id)?.state == .active)
        #expect(await ledger.list(automation: definition("other").reference).map(\.id) == [other.id])
        #expect(await ledger.list(automation: definition().reference).isEmpty)
    }

    @Test("Uses are counted; revoking is idempotent and stops further uses")
    func usesAndRevoke() async {
        let ledger = StandingGrantLedger()
        let grant = await ledger.mint(definition: definition(), binding: bashBinding("ls"), operation: "ls",
                                      decision: decision(), expiresAt: nil)
        #expect(await ledger.recordUse(grant.id)?.useCount == 1)
        #expect(await ledger.recordUse(grant.id)?.useCount == 2)
        let revoked = await ledger.revoke(grant.id, by: alex)
        #expect(revoked?.changed == true)
        #expect(revoked?.grant.state == .revoked)
        #expect(revoked?.grant.revokedBy == alex)
        let twice = await ledger.revoke(grant.id, by: sam)
        #expect(twice?.changed == false)
        #expect(twice?.grant.revokedBy == alex)
        #expect(await ledger.recordUse(grant.id) == nil)
        #expect(await ledger.revoke("g-missing") == nil)
        #expect(await ledger.usableGrants(for: definition().reference, definition: definition(), decisionStands: alwaysStands).usable.isEmpty)
    }

    @Test("The list reads expired grants as expired and can filter by owner")
    func listing() async {
        let owner = UUID()
        var owned = definition()
        owned.ownerAccountID = owner
        let ledger = StandingGrantLedger()
        let now = Date()
        _ = await ledger.mint(definition: owned, binding: bashBinding("ls"), operation: "ls",
                              decision: decision(), expiresAt: now.addingTimeInterval(-1), now: now.addingTimeInterval(-10))
        _ = await ledger.mint(definition: definition(), binding: bashBinding("pwd"), operation: "pwd",
                              decision: decision(), expiresAt: nil, now: now)
        let all = await ledger.list(now: now)
        #expect(all.map(\.operation) == ["pwd", "ls"])
        #expect(all.last?.state == .expired)
        #expect(await ledger.list(ownerAccountID: owner).map(\.operation) == ["ls"])
    }

    @Test("The file store keeps grants across instances")
    func fileStore() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("grants-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = StandingGrantLedger(store: FileStandingGrantStore(fileURL: url))
        let grant = await first.mint(definition: definition(), binding: bashBinding("ls"), operation: "ls",
                                     decision: decision(alex), expiresAt: nil)
        _ = await first.recordUse(grant.id)
        let second = StandingGrantLedger(store: FileStandingGrantStore(fileURL: url))
        let reloaded = await second.grant(id: grant.id)
        #expect(reloaded?.useCount == 1)
        #expect(reloaded?.binding == grant.binding)
        #expect(reloaded?.automation == grant.automation)
    }
}

@Suite("Denied operations in the grants ledger")
struct DeniedAutomationOperationTests {
    private func deny(
        _ ledger: StandingGrantLedger, _ command: String, _ definition: AutomationDefinition, at now: Date = Date()
    ) async -> DeniedAutomationOperation {
        await ledger.recordDenied(
            definition: definition, binding: bashBinding(command), operation: command, scopeLine: "line",
            grantable: true, conversationID: UUID(), toolCallID: "c1", now: now
        )
    }

    @Test("Denying the same operation again updates its row")
    func deduplicates() async {
        let ledger = StandingGrantLedger()
        let start = Date()
        let first = await deny(ledger, "git status", definition(), at: start)
        let again = await deny(ledger, "git status", definition(), at: start.addingTimeInterval(60))
        #expect(first.id.hasPrefix("d-"))
        #expect(again.id == first.id)
        #expect(again.denialCount == 2)
        #expect(again.firstDeniedAt == start)
        #expect(await ledger.deniedOperations(now: start.addingTimeInterval(60)) == [again])
        let edited = await deny(ledger, "git status", definition(generation: 1), at: start)
        #expect(edited.id != first.id)
    }

    @Test("Rows are bounded per automation and drop off when they stop being recent")
    func bounded() async {
        let ledger = StandingGrantLedger()
        let start = Date()
        _ = await deny(ledger, "pwd", definition("other"), at: start)
        for index in 0..<(StandingGrantLedger.deniedOperationLimit + 5) {
            _ = await deny(ledger, "git show \(index)", definition(), at: start.addingTimeInterval(Double(index)))
        }
        let mine = await ledger.deniedOperations(automation: definition().reference, now: start)
        #expect(mine.count == StandingGrantLedger.deniedOperationLimit)
        #expect(mine.first?.operation == "git show \(StandingGrantLedger.deniedOperationLimit + 4)")
        #expect(await ledger.deniedOperations(automation: definition("other").reference, now: start).count == 1)
        let later = start.addingTimeInterval(StandingGrantLedger.deniedOperationLifetime + 3600)
        #expect(await ledger.deniedOperations(now: later).isEmpty)
    }

    @Test("The file store keeps denied operations beside the grants")
    func fileStore() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("grants-\(UUID().uuidString).json")
        let denied = url.deletingPathExtension().path + "-denied.json"
        defer { try? FileManager.default.removeItem(atPath: denied) }
        let row = await deny(StandingGrantLedger(store: FileStandingGrantStore(fileURL: url)), "git status", definition())
        let reloaded = await StandingGrantLedger(store: FileStandingGrantStore(fileURL: url)).deniedOperations()
        #expect(reloaded.map(\.id) == [row.id])
        #expect(reloaded.first?.binding == row.binding)
    }
}

@Suite("Who decided an approval")
struct ApprovalDeciderIdentityTests {
    @Test("A client's name is a cleaned label that never changes the principal")
    func label() {
        let identity = ApprovalDeciderIdentity(principal: .host, unverifiedLabel: " al\nex ")
        #expect(identity.unverifiedLabel == "al ex")
        #expect(identity.principal == .host)
        #expect(ApprovalDeciderIdentity(principal: .host, unverifiedLabel: "  ").unverifiedLabel == nil)
        #expect(ApprovalDeciderIdentity(principal: .host, unverifiedLabel: String(repeating: "x", count: 500)).unverifiedLabel?.count == 80)
        #expect(!identity.principal.displayName.contains("al"))
    }

    @Test("Ownership decides authority: an account over its own automations, or those nobody owns")
    func ownership() async {
        let owner = UUID()
        var owned = definition()
        owned.ownerAccountID = owner
        let authority = OwnershipAutomationApprovalAuthority()
        #expect(await authority.holdsApprovalAuthority(.account(owner), over: owned))
        #expect(await !authority.holdsApprovalAuthority(.account(UUID()), over: owned))
        #expect(await authority.holdsApprovalAuthority(.account(UUID()), over: definition()))
        #expect(await authority.holdsApprovalAuthority(.host, over: owned))
    }
}

@Suite("Trigger host metadata is harness-owned")
struct TriggerHostMetadataProtectionTests {
    @Test("Clients can't write the keys that mark an automation's conversation")
    func stripped() {
        let incoming: JSON = .object([
            TriggerHostConversationMetadata.triggerHostKey: .boolean(true),
            TriggerHostConversationMetadata.sessionKeyKey: .string("cron:isolated:nightly"),
            TriggerHostConversationMetadata.triggerFingerprintKey: .string("x"),
            "label": .string("mine"),
        ])
        guard case .object(let stripped)? = ConversationHarnessMetadataKeys.strippingClientControlledKeys(from: incoming) else {
            Issue.record("expected object")
            return
        }
        #expect(Array(stripped.keys) == ["label"])
        let existing: JSON = .object([TriggerHostConversationMetadata.sessionKeyKey: .string("webhook:deploys")])
        let merged = ConversationHarnessMetadataKeys.mergingPreservingHarnessKeys(existing: existing, incoming: incoming)
        guard case .object(let object) = merged else {
            Issue.record("expected object")
            return
        }
        guard case .string(let key)? = object[TriggerHostConversationMetadata.sessionKeyKey] else {
            Issue.record("expected the existing session key to survive")
            return
        }
        #expect(key == "webhook:deploys")
        #expect(object[TriggerHostConversationMetadata.triggerHostKey] == nil)
    }
}
