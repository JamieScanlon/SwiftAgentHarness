import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
import Vapor
import VaporTesting
@testable import SwiftAgentHarness

private struct OneAutomationLookup: AutomationDefinitionLookup {
    func definition(for reference: AutomationReference) async -> AutomationDefinition? {
        guard reference == AutomationReference(kind: .schedule, id: "nightly") else { return nil }
        return AutomationDefinition(
            reference: reference, name: "Nightly report", generation: 0, prompt: "report", senderVerdict: "system"
        )
    }
}

@Suite("APILayer standing grant and overrule routes")
struct APILayerStandingGrantsRouteTests {
    private let nightly = AutomationReference(kind: .schedule, id: "nightly")
    private let arguments = JSON.object(["command": .string("git status")])

    /// A runtime session with an automation's host conversation and one pending approval on it.
    private func automationSession(gate: ToolApprovalClassifierGate? = nil) async throws -> (HarnessRuntimeSession, UUID, Model) {
        let container = try APILayerRESTRouteTestSupport.makeContainer()
        let model = APILayerRESTRouteTestSupport.makeTestModel()
        let session = HarnessRuntimeSession(
            container: container,
            harnessSessionPersistenceOverride: HarnessConversationTestFixtures.sharedInMemoryHarness(for: container),
            toolApprovalClassifierGate: gate
        )
        await session.installAutomationDefinitionLookup(OneAutomationLookup())
        let hostID = try await session.createConversation(with: model, userSystemPrompt: "automation", origin: .system)
        try await session.stampTriggerHostConversation(
            conversationID: hostID,
            trigger: HarnessTrigger(
                id: "nightly-1", source: .cron, payload: "report",
                initiator: TriggerInitiator(kind: .system), trust: .system
            ),
            sessionKey: "cron:isolated:nightly"
        )
        return (session, hostID, model)
    }

    private func body(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    @Test("Answering allow always with an expiry mints a grant the ledger lists; revoking is idempotent")
    func ledgerRoundTrip() async throws {
        let (session, hostID, model) = try await automationSession()
        let runID = await AutomationRunTestSupport.openRun(session, conversationID: hostID, automation: nightly)
        _ = await session.services.toolApprovalRuntimeService.registerPendingToolApproval(
            conversationID: hostID, runID: runID,
            call: ToolCallRequest(id: "c1", name: "bash", arguments: arguments), route: .user, isElevated: false
        )
        let expiry = "2027-01-01T00:00:00Z"
        let answer = try body([
            "runID": runID.uuidString, "toolName": "bash", "status": "approved", "durable": true,
            "arguments": ["command": "git status"], "decidedBy": "alex", "expiresAt": expiry,
        ])
        let api = APILayer(port: 0)
        var grantID = ""
        try await withApp { app in
            await api.configureRoutesForTesting(app: app, runtimeSession: session, modelProvider: APILayerRESTStubModelProvider(models: [model]))
            try await app.testing().test(.POST, "/api/conversations/\(hostID.uuidString)/tool-approvals", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(data: answer)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })
            try await app.testing().test(.GET, "/api/approvals/grants?automation=nightly", afterResponse: { res async throws in
                #expect(res.status == .ok)
                let json = try JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]
                let grants = try #require(json?["grants"] as? [[String: Any]])
                #expect(grants.count == 1)
                grantID = grants.first?["id"] as? String ?? ""
                let decision = try #require(grants.first?["mintingDecision"] as? [String: Any])
                let decider = try #require(decision["decidedBy"] as? [String: Any])
                #expect((decider["principal"] as? [String: Any])?["kind"] as? String == "host")
                #expect(decider["unverifiedLabel"] as? String == "alex")
                #expect(decision["conversationID"] as? String == hostID.uuidString)
                #expect(grants.first?["expiresAt"] as? String == expiry)
                #expect(grants.first?["state"] as? String == "active")
            })
            try await app.testing().test(.GET, "/api/approvals/grants?automation=other", afterResponse: { res async throws in
                let json = try JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]
                #expect((json?["grants"] as? [Any])?.isEmpty == true)
            })
            for _ in 0..<2 {
                try await app.testing().test(.DELETE, "/api/approvals/grants/\(grantID)", afterResponse: { res async throws in
                    #expect(res.status == .ok)
                    let json = try JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]
                    #expect(json?["state"] as? String == "revoked")
                    let revoker = json?["revokedBy"] as? [String: Any]
                    #expect((revoker?["principal"] as? [String: Any])?["kind"] as? String == "host")
                })
            }
            try await app.testing().test(.DELETE, "/api/approvals/grants/g-missing", afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
    }

    @Test("An operation denied with nobody to ask is listed and can be allowed from the ledger, once")
    func allowFromLedger() async throws {
        let (session, hostID, model) = try await automationSession()
        await session.installAutomationApprovalRouter(StaticAutomationApprovalRouter(available: false))
        let runID = await AutomationRunTestSupport.openRun(session, conversationID: hostID, automation: nightly)
        let service = await session.services.toolApprovalRuntimeService
        for command in ["git status", "python3 -c 1"] {
            let call = ToolCallRequest(id: command, name: "bash", arguments: .object(["command": .string(command)]))
            let context = try #require(await service.automationApprovalContext(
                conversationID: hostID, runID: runID, call: call, route: .user, isHumanOnly: false
            ))
            await service.recordUnansweredAutomationCall(context, conversationID: hostID, call: call)
        }
        let allow = try body(["decidedBy": "alex", "expiresAt": "2027-01-01T00:00:00Z"])
        let api = APILayer(port: 0)
        try await withApp { app in
            await api.configureRoutesForTesting(app: app, runtimeSession: session, modelProvider: APILayerRESTStubModelProvider(models: [model]))
            var ids: [Bool: String] = [:]
            try await app.testing().test(.GET, "/api/approvals/grants?automation=nightly", afterResponse: { res async throws in
                let json = try JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]
                #expect((json?["grants"] as? [Any])?.isEmpty == true)
                let denied = try #require(json?["denied"] as? [[String: Any]])
                #expect(denied.count == 2)
                for row in denied {
                    ids[row["grantable"] as? Bool ?? false] = row["id"] as? String
                }
                #expect(denied.contains { ($0["scopeLine"] as? String)?.contains("run `git status`") == true })
            })
            let grantable = try #require(ids[true])
            let refused = try #require(ids[false])
            try await app.testing().test(.POST, "/api/approvals/grants/denied/\(refused)/allow-always", afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
            try await app.testing().test(.POST, "/api/approvals/grants/denied/\(grantable)/allow-always", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(data: allow)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let json = try JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any]
                #expect(json?["state"] as? String == "active")
                #expect((json?["mintingDecision"] as? [String: Any])?["approvalID"] as? String == grantable)
                #expect(json?["expiresAt"] as? String == "2027-01-01T00:00:00Z")
            })
            try await app.testing().test(.POST, "/api/approvals/grants/denied/\(grantable)/allow-always", afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
        #expect(await session.standingGrants().map(\.binding) == [ToolCallApprovalBinding.from(toolName: "bash", arguments: arguments)])
    }

    @Test("An expiry that isn't ISO-8601 is refused")
    func badExpiry() async throws {
        let (session, hostID, model) = try await automationSession()
        let answer = try body([
            "toolName": "bash", "status": "approved", "durable": true,
            "arguments": ["command": "git status"], "expiresAt": "tomorrow",
        ])
        let api = APILayer(port: 0)
        try await withApp { app in
            await api.configureRoutesForTesting(app: app, runtimeSession: session, modelProvider: APILayerRESTStubModelProvider(models: [model]))
            try await app.testing().test(.POST, "/api/conversations/\(hostID.uuidString)/tool-approvals", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(data: answer)
            }, afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
        #expect(await session.standingGrants().isEmpty)
    }

    @Test("A person overrules a reviewer denial once over REST; with no denial there is nothing to overrule")
    func overrule() async throws {
        var configuration = ToolApprovalClassifierConfiguration(
            policy: GatekeeperFixtures.policy(), denyPolicy: GatekeeperFixtures.denyPolicy()
        )
        configuration.includeUnstampedUserMessages = true
        let gate = ToolApprovalClassifierGate(
            dispatcher: GatekeeperFixtures.dispatcher(provider: GatekeeperFixtures.provider(pClear: 0.02, concern: .destructive)),
            configuration: configuration
        )
        let (session, hostID, model) = try await automationSession(gate: gate)
        let call = ToolCallRequest(id: "c1", name: "bash", arguments: .object(["command": .string("rm -rf build")]))
        let decision = await session.services.toolApprovalRuntimeService.reviewFlaggedCall(
            conversationID: hostID, runID: nil, call: call, route: .user, isElevated: false, risk: .execute,
            transcript: [GatekeeperFixtures.userMessage("tidy up")]
        )
        guard case .deny? = decision else {
            Issue.record("expected the reviewer to deny, got \(String(describing: decision))")
            return
        }
        let overrule = try body(["toolName": "bash", "arguments": ["command": "rm -rf build"], "decidedBy": "alex"])
        let api = APILayer(port: 0)
        try await withApp { app in
            await api.configureRoutesForTesting(app: app, runtimeSession: session, modelProvider: APILayerRESTStubModelProvider(models: [model]))
            try await app.testing().test(.POST, "/api/conversations/\(hostID.uuidString)/tool-approvals/overrule", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(data: overrule)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
            })
            try await app.testing().test(.POST, "/api/conversations/\(hostID.uuidString)/tool-approvals/overrule", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(data: overrule)
            }, afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
        }
        let resolution = await session.services.toolApprovalRuntimeService.toolApprovalResolution(
            conversationID: hostID, runID: nil, binding: ToolCallApprovalBinding.from(call: call)
        )
        #expect(resolution?.decider == .person(ApprovalDeciderIdentity(principal: .host, unverifiedLabel: "alex")))
        #expect(resolution?.isSingleUse == true)
    }
}
