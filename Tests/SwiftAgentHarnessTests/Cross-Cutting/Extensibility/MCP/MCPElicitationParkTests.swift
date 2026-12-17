import EasyJSON
import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP
import Testing
@testable import SwiftAgentHarness

private struct NightlyAutomation: AutomationDefinitionLookup {
    static let reference = AutomationReference(kind: .schedule, id: "nightly")

    func definition(for reference: AutomationReference) async -> AutomationDefinition? {
        AutomationDefinition(reference: reference, name: "Nightly report", generation: 0, prompt: "p", senderVerdict: "system")
    }
}

/// A tool call an MCP server interrupts with a question, through the whole runtime.
@Suite("MCP elicitation through a parked call")
struct MCPElicitationParkTests {
    private static let requester = InputAdmissionHost.submitter("account-alice")
    private static let toolName = MCPToolNaming.registryName(server: "tracker", tool: "create")
    private static let stateMarker = "opaque-server-state-7f3a"
    private static let answerMarker = "payments-team-answer-91c2"

    private struct Setup {
        let store: RestartRecoveryStore
        let model: ApprovalScriptedLLM
        let session: FakeMCPServerSession
        let keys: URL

        init(url: String? = nil, steps: [FakeMCPServerSession.Step] = []) throws {
            store = try RestartRecoveryStore()
            model = ApprovalScriptedLLM(callToolName: MCPElicitationParkTests.toolName)
            let schema = JSONValue.object([
                "type": .string("object"),
                "properties": .object(["team": .object(["type": .string("string"), "title": .string("Team")])]),
                "required": .array([.string("team")]),
            ])
            session = FakeMCPServerSession("tracker", tools: [MCPToolDescriptor(name: "create")], steps: [
                .outcome(MCPCallToolOutcome(
                    resultType: "input_required",
                    inputRequests: ["q": .elicitation(message: "Which team owns it?", requestedSchema: url == nil ? schema : nil, url: url)],
                    requestState: MCPElicitationParkTests.stateMarker
                )),
            ] + steps)
            keys = FileManager.default.temporaryDirectory.appendingPathComponent("park-key-\(UUID().uuidString)/key")
        }

        func boot(createConversation: Bool = false, parkPolicy: ParkPolicy? = nil, keys: URL? = nil) async throws -> RestartHost {
            let provider = MCPHarnessToolProvider(servers: [MCPServerBinding(session: session)])
            // The key comes first: booting re-arms stored parks, which shows their cards again.
            let host = try await store.boot(
                createConversation: createConversation, model: model, parkPolicy: parkPolicy, tools: [provider],
                parkKeyProvider: FileSecretKeyProvider(url: keys ?? self.keys)
            )
            return host
        }

        func start(_ host: RestartHost, from submitter: InputSubmitter = MCPElicitationParkTests.requester) async throws -> (UUID, UUID) {
            let conversationID = try await host.conversationID()
            let outcome = try await host.append("file the ticket", conversationID: conversationID, from: submitter)
            return (conversationID, try #require(outcome.response.runId))
        }

        func card(_ host: RestartHost, _ conversationID: UUID, after id: String? = nil) async throws -> ElicitationCard {
            await waitUntil(timeoutMS: 10_000) {
                await host.host.pendingElicitations(conversationID: conversationID).contains { $0.id != id }
            }
            return try #require(await host.host.pendingElicitations(conversationID: conversationID).first { $0.id != id })
        }

        func cleanUp() { try? FileManager.default.removeItem(at: keys.deletingLastPathComponent()) }
    }

    private static func answer(
        _ host: RestartHost, _ card: ElicitationCard, _ answer: ElicitationAnswer, from submitter: InputSubmitter = requester
    ) async throws -> SignalDeliveryResult {
        await host.host.signalRun(
            conversationID: try #require(card.conversationID), runID: try #require(card.runID), key: card.id,
            value: answer.json, sender: .submitter(submitter)
        )
    }

    private static let accepted = ElicitationAnswer(action: .accept, content: .object(["team": .string(answerMarker)]))

    private static func outcomes(_ host: RestartHost, _ conversationID: UUID) async -> [ElicitationOutcome] {
        await host.publisher.surfaceIntents(for: conversationID).compactMap(\.elicitationOutcome)
    }

    @Test("The call waits for the person, the answer goes to the server, and neither it nor the server's state is written down")
    func parkAnswerComplete() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let host = try await setup.boot(createConversation: true)
        let (conversationID, runID) = try await setup.start(host)
        let card = try await setup.card(host, conversationID)
        #expect(card.heading == "The MCP server \"tracker\" asks for your input.")
        #expect(card.untrustedMessage == "Which team owns it?")
        #expect(card.fields.map(\.label) == ["Team"])
        #expect(card.conversationID == conversationID)
        #expect(card.runID == runID)
        #expect((card.expiresAtMs ?? 0) > Int64(Date().timeIntervalSince1970 * 1000))
        #expect((await host.runtime.modelConversation(id: conversationID))?.resourceRunStatus == .parked)
        await waitUntil { await host.publisher.surfaceIntents(for: conversationID).contains { $0.kind == .elicitationRequired } }
        #expect(await host.publisher.surfaceIntents(for: conversationID).first { $0.kind == .elicitationRequired }?.elicitation == card)

        // At rest, the park shows only what it waits on.
        let parked = String(decoding: try JSONEncoder().encode(try #require(await host.admissionRecord(conversationID))), as: UTF8.self)
        #expect(parked.contains(card.id))
        for hidden in [Self.stateMarker, "Which team owns it?"] { #expect(!parked.contains(hidden)) }

        #expect(try await Self.answer(host, card, Self.accepted, from: InputAdmissionHost.submitter("account-mallory")) == .forbidden)
        #expect(try await Self.answer(host, card, Self.accepted) == .delivered)
        let committed = try #require(await host.admissionRecord(conversationID))
        #expect(!String(decoding: try JSONEncoder().encode(committed), as: UTF8.self).contains(Self.answerMarker))
        await waitUntil(timeoutMS: 10_000) { await setup.model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)

        #expect(await setup.model.toolResults.first?.contains("ok") == true)
        let sent = try #require(setup.session.calls.withLock { $0.last })
        #expect(sent.state == Self.stateMarker)
        #expect(sent.responses == ["q": ["action": "accept", "content": ["team": .string(Self.answerMarker)]]])
        #expect(await host.host.pendingElicitations(conversationID: conversationID).isEmpty)
        await waitUntil { await Self.outcomes(host, conversationID) == [.answered] }
        #expect(await Self.outcomes(host, conversationID) == [.answered])

        let entries = try await host.runtime.deps.persistenceDomain.readTranscriptEntries(conversationID: conversationID, request: .full)
        let transcript = entries.map { "\($0.payloadJSON)" }.joined()
        let events = await host.publisher.allPayloadText()
        for hidden in [Self.stateMarker, Self.answerMarker] {
            #expect(!transcript.contains(hidden))
            #expect(!events.contains(hidden))
        }
    }

    @Test("A question outlives a restart: the next process shows it again and its answer finishes the call")
    func survivesRestart() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let first = try await setup.boot(createConversation: true)
        let (conversationID, _) = try await setup.start(first)
        let card = try await setup.card(first, conversationID)

        let second = try await setup.boot()
        #expect(try await setup.card(second, conversationID) == card)
        await waitUntil { await second.publisher.surfaceIntents(for: conversationID).contains { $0.elicitation?.id == card.id } }
        #expect(setup.session.callCount == 1)

        #expect(try await Self.answer(second, card, Self.accepted) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await setup.model.toolResults.count == 1 }
        await second.awaitIdle(conversationID)
        #expect(await setup.model.toolResults.first?.contains("ok") == true)
        #expect(setup.session.callCount == 2)
        #expect(setup.session.calls.withLock { $0.last?.state } == Self.stateMarker)
        await waitUntil { await Self.outcomes(second, conversationID) == [.answered] }
        #expect(await Self.outcomes(second, conversationID) == [.answered])
    }

    @Test("Without the key that sealed it, the wait can't be read: no card is shown and no answer is taken in the clear")
    func lostKey() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let first = try await setup.boot(createConversation: true)
        let (conversationID, _) = try await setup.start(first)
        let card = try await setup.card(first, conversationID)
        let otherKey = setup.keys.deletingLastPathComponent().appendingPathComponent("other")
        let second = try await setup.boot(keys: otherKey)
        #expect(await second.host.pendingElicitations(conversationID: conversationID).isEmpty)
        #expect(try await Self.answer(second, card, Self.accepted) == .delivered)
        await waitUntil(timeoutMS: 10_000) { await setup.model.toolResults.count == 1 }
        #expect(await setup.model.toolResults.first?.contains(MCPHarnessToolProvider.lostWaitText) == true)
        #expect(setup.session.callCount == 1)
    }

    @Test("A declined question reaches the server as declined, and the events say only that")
    func declined() async throws {
        let setup = try Setup(url: "https://login.example.com/start")
        defer { setup.cleanUp() }
        let host = try await setup.boot(createConversation: true)
        let (conversationID, _) = try await setup.start(host)
        let card = try await setup.card(host, conversationID)
        #expect(card.url == "https://login.example.com/start")
        #expect(card.fields.isEmpty)
        #expect(try await Self.answer(host, card, ElicitationAnswer(action: .decline)) == .delivered)
        await host.awaitIdle(conversationID)
        #expect(setup.session.calls.withLock { $0.last?.responses } == ["q": ["action": "decline"]])
        await waitUntil { await Self.outcomes(host, conversationID) == [.declined] }
        #expect(await Self.outcomes(host, conversationID) == [.declined])
    }

    @Test("An answer that doesn't fit is asked again, and the next one finishes the call")
    func askedAgain() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let host = try await setup.boot(createConversation: true)
        let (conversationID, _) = try await setup.start(host)
        let card = try await setup.card(host, conversationID)
        #expect(try await Self.answer(host, card, ElicitationAnswer(action: .accept)) == .delivered)
        let again = try await setup.card(host, conversationID, after: card.id)
        #expect(again.notice == "The last answer wasn't sent: Team is required.")
        #expect(try await Self.answer(host, card, Self.accepted) == .duplicate)
        #expect(try await Self.answer(host, again, Self.accepted) == .delivered)
        await host.awaitIdle(conversationID)
        #expect(setup.session.callCount == 2)
    }

    @Test("A message from the person instead of an answer abandons the question")
    func superseded() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let host = try await setup.boot(createConversation: true)
        let (conversationID, _) = try await setup.start(host)
        _ = try await setup.card(host, conversationID)
        _ = try await host.runtime.appendInput(AppendInputCommand(
            conversationID: conversationID, text: "never mind", delivery: .steer, submitter: Self.requester,
            configuration: AgentRuntimeTurnConfiguration(originSurface: InteractiveSurfaceID.rest)
        ))
        await host.awaitIdle(conversationID)
        #expect(await host.host.pendingElicitations(conversationID: conversationID).isEmpty)
        await waitUntil { await Self.outcomes(host, conversationID) == [.superseded] }
        #expect(await Self.outcomes(host, conversationID) == [.superseded])
        #expect(setup.session.callCount == 1)
    }

    @Test("Nobody answers by the deadline: the call fails saying so")
    func expired() async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let host = try await setup.boot(createConversation: true, parkPolicy: ParkPolicy(maxParkDuration: 0.5))
        let (conversationID, _) = try await setup.start(host)
        await waitUntil(timeoutMS: 10_000) { await setup.model.toolResults.count == 1 }
        await host.awaitIdle(conversationID)
        #expect(await setup.model.toolResults.first?.contains(MCPInputRequestLoop.expiredText) == true)
        #expect(await Self.outcomes(host, conversationID) == [.expired])
        #expect(setup.session.callCount == 1)
    }

    @Test("An automation whose owner can't be reached fails the call at once; one who can is asked", arguments: [false, true])
    func automation(reachable: Bool) async throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let host = try await setup.boot(createConversation: true)
        await host.host.installAutomationDefinitionLookup(NightlyAutomation())
        await host.host.installAutomationApprovalRouter(StaticAutomationApprovalRouter(available: reachable))
        var fire = Self.requester
        fire.automation = NightlyAutomation.reference
        let (conversationID, _) = try await setup.start(host, from: fire)
        if reachable {
            let card = try await setup.card(host, conversationID)
            #expect(try await Self.answer(host, card, Self.accepted) == .delivered)
            await waitUntil(timeoutMS: 10_000) { await setup.model.toolResults.count == 1 }
            #expect(await setup.model.toolResults.first?.contains("ok") == true)
        } else {
            await waitUntil(timeoutMS: 10_000) { await setup.model.toolResults.count == 1 }
            #expect(await setup.model.toolResults.first?.contains(MCPInputRequestLoop.unattendedText) == true)
            #expect(!(await host.publisher.surfaceIntents(for: conversationID)).contains { $0.kind == .elicitationRequired })
            #expect(!(await host.transcriptMarkers(conversationID)).contains { $0.customType == "run_parked" })
        }
        await host.awaitIdle(conversationID)
    }
}

@Suite("Sealed parks")
struct ParkSealerTests {
    @Test("A sealed value opens only with its key and for its run")
    func sealing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("park-sealer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let runID = UUID()
        let provider = FileSecretKeyProvider(url: directory.appendingPathComponent("key"))
        let sealed = try ParkSealer(provider: provider).seal("secret text", runID: runID)
        #expect(!sealed.contains("secret"))
        // A later process loads the same key.
        let later = ParkSealer(provider: provider)
        #expect(try later.open(sealed, runID: runID) == "secret text")
        #expect(throws: (any Error).self) { try later.open(sealed, runID: UUID()) }
        let other = ParkSealer(provider: FileSecretKeyProvider(url: directory.appendingPathComponent("other")))
        #expect(throws: (any Error).self) { try other.open(sealed, runID: runID) }
        #expect(throws: (any Error).self) { try later.open("not sealed", runID: runID) }
    }
}

@Suite("Elicitation inside a program")
struct NestedElicitationTests {
    @Test("A nested call's question parks the program's call with its card, its encryption and its rules, and wakes the nested call")
    func outerPark() throws {
        let card = ElicitationCard(id: "k", serverName: "s", heading: "h", untrustedMessage: "m")
        let nested = ToolPark(
            signals: ["k"], checkpoint: .object(["a": .integer(1)]), onInput: .supersede,
            signalRules: ["k": .approvalAuthority], sealed: true, elicitation: card
        )
        let carried = try #require(ToolPark(result: CodeToolProvider.outerPark(nested, nestedCallID: "call.c0").toolResult(toolCallId: "call")))
        #expect(carried.sealed)
        #expect(carried.elicitation == card)
        #expect(carried.onInput == .supersede)
        #expect(carried.signalRules == ["k": .approvalAuthority])
        let resume = try #require(CodeToolProvider.resume(from: ToolParkWake(reason: .deadline, checkpoint: carried.checkpoint, nobodyToAsk: true)))
        #expect(resume.nestedCallID == "call.c0")
        #expect(resume.wake.nobodyToAsk)
        #expect(resume.wake.checkpoint.map(JSONValue.init) == .object(["a": .int(1)]))
    }
}
