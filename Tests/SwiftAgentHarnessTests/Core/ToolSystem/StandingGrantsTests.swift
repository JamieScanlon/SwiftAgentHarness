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

private func record(_ conversationID: UUID = UUID()) -> StandingGrantMintingRecord {
    StandingGrantMintingRecord(conversationID: conversationID, toolCallID: "c1", decidedAt: Date())
}

private let recordAlwaysExists: @Sendable (StandingGrantMintingRecord) async -> Bool = { _ in true }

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
            mintingRecord: record(), mintedBy: "alex", expiresAt: expiry
        )
        #expect(grant.id.hasPrefix("g-"))
        #expect(grant.id.count == 10)
        #expect(grant.scope == "automation:nightly")
        #expect(grant.state == .active)
        #expect(grant.generation == 0)
        #expect(grant.expiresAt == expiry)
        #expect(grant.mintedBy == "alex")
        let again = await ledger.mint(
            definition: definition(), binding: binding, operation: "x",
            mintingRecord: record(), mintedBy: "sam", expiresAt: nil
        )
        #expect(again == grant)
        #expect(await ledger.list().count == 1)
    }

    @Test("A grant is usable only while unexpired, at its generation, with its automation and minting record")
    func checks() async {
        let ledger = StandingGrantLedger()
        let reference = definition().reference
        let now = Date()
        let expiring = await ledger.mint(definition: definition(), binding: bashBinding("ls"), operation: "ls",
                                         mintingRecord: record(), mintedBy: nil, expiresAt: now.addingTimeInterval(60), now: now)
        let lasting = await ledger.mint(definition: definition(), binding: bashBinding("git status"), operation: "git",
                                        mintingRecord: record(), mintedBy: nil, expiresAt: nil, now: now)

        let fresh = await ledger.usableGrants(for: reference, definition: definition(), recordExists: recordAlwaysExists, now: now)
        #expect(Set(fresh.usable.map(\.id)) == [expiring.id, lasting.id])
        #expect(fresh.transitions.isEmpty)

        let later = await ledger.usableGrants(
            for: reference, definition: definition(), recordExists: recordAlwaysExists, now: now.addingTimeInterval(61)
        )
        #expect(later.usable.map(\.id) == [lasting.id])
        #expect(later.transitions.map(\.kind) == [.expired])
        #expect(await ledger.grant(id: expiring.id)?.state == .expired)

        let edited = await ledger.usableGrants(for: reference, definition: definition(generation: 1), recordExists: recordAlwaysExists)
        #expect(edited.usable.isEmpty)
        #expect(edited.transitions.map(\.grant.invalidation) == [.definitionChanged])
        // Restoring the old definition doesn't bring an invalidated grant back.
        #expect(await ledger.usableGrants(for: reference, definition: definition(), recordExists: recordAlwaysExists).usable.isEmpty)
    }

    @Test("Deleting the automation or its minting record invalidates its grants")
    func invalidation() async {
        let ledger = StandingGrantLedger()
        let reference = definition().reference
        let deletedCase = await ledger.mint(definition: definition(), binding: bashBinding("ls"), operation: "ls",
                                            mintingRecord: record(), mintedBy: nil, expiresAt: nil)
        let gone = await ledger.usableGrants(for: reference, definition: nil, recordExists: recordAlwaysExists)
        #expect(gone.transitions.map(\.grant.invalidation) == [.automationDeleted])
        #expect(await ledger.grant(id: deletedCase.id)?.state == .invalidated)

        let orphan = await ledger.mint(definition: definition(), binding: bashBinding("pwd"), operation: "pwd",
                                       mintingRecord: record(), mintedBy: nil, expiresAt: nil)
        let result = await ledger.usableGrants(for: reference, definition: definition(), recordExists: { _ in false })
        #expect(result.usable.isEmpty)
        #expect(result.transitions.map(\.grant.id) == [orphan.id])
        #expect(result.transitions.map(\.grant.invalidation) == [.mintingRecordGone])
    }

    @Test("Grants for other automations are untouched")
    func scoping() async {
        let ledger = StandingGrantLedger()
        let other = await ledger.mint(definition: definition("other"), binding: bashBinding("ls"), operation: "ls",
                                      mintingRecord: record(), mintedBy: nil, expiresAt: nil)
        let result = await ledger.usableGrants(for: definition().reference, definition: nil, recordExists: recordAlwaysExists)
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
                                      mintingRecord: record(), mintedBy: nil, expiresAt: nil)
        #expect(await ledger.recordUse(grant.id)?.useCount == 1)
        #expect(await ledger.recordUse(grant.id)?.useCount == 2)
        let revoked = await ledger.revoke(grant.id, by: "alex")
        #expect(revoked?.changed == true)
        #expect(revoked?.grant.state == .revoked)
        #expect(revoked?.grant.revokedBy == "alex")
        let twice = await ledger.revoke(grant.id, by: "sam")
        #expect(twice?.changed == false)
        #expect(twice?.grant.revokedBy == "alex")
        #expect(await ledger.recordUse(grant.id) == nil)
        #expect(await ledger.revoke("g-missing") == nil)
        #expect(await ledger.usableGrants(for: definition().reference, definition: definition(), recordExists: recordAlwaysExists).usable.isEmpty)
    }

    @Test("The list reads expired grants as expired and can filter by owner")
    func listing() async {
        let owner = UUID()
        var owned = definition()
        owned.ownerAccountID = owner
        let ledger = StandingGrantLedger()
        let now = Date()
        _ = await ledger.mint(definition: owned, binding: bashBinding("ls"), operation: "ls",
                              mintingRecord: record(), mintedBy: nil, expiresAt: now.addingTimeInterval(-1), now: now.addingTimeInterval(-10))
        _ = await ledger.mint(definition: definition(), binding: bashBinding("pwd"), operation: "pwd",
                              mintingRecord: record(), mintedBy: nil, expiresAt: nil, now: now)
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
                                     mintingRecord: record(), mintedBy: "alex", expiresAt: nil)
        _ = await first.recordUse(grant.id)
        let second = StandingGrantLedger(store: FileStandingGrantStore(fileURL: url))
        let reloaded = await second.grant(id: grant.id)
        #expect(reloaded?.useCount == 1)
        #expect(reloaded?.binding == grant.binding)
        #expect(reloaded?.automation == grant.automation)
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
