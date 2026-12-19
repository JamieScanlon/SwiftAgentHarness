import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
import Vapor
import VaporTesting
@testable import SwiftAgentHarness

actor InputRouteRecorder {
    var commands: [AppendInputCommand] = []
    var cancels: [(InputSubmitter?, CancelPendingInputs)] = []
    var withdrawRequesters: [InputSubmitter] = []
    var signals: [(runID: UUID, key: String, value: JSON, sender: SignalSender)] = []

    func record(_ command: AppendInputCommand) { commands.append(command) }
    func recordCancel(_ canceller: InputSubmitter?, _ pending: CancelPendingInputs) { cancels.append((canceller, pending)) }
    func recordWithdraw(_ requester: InputSubmitter) { withdrawRequesters.append(requester) }
    func recordSignal(_ runID: UUID, _ key: String, _ value: JSON, _ sender: SignalSender) { signals.append((runID, key, value, sender)) }
    var runControls: [(action: String, runID: UUID, until: Date?, requestID: String?)] = []
    func recordRunControl(_ action: String, _ runID: UUID, _ until: Date?, _ requestID: String?) {
        runControls.append((action, runID, until, requestID))
    }
}

/// Answers `appendInput` with a scripted outcome or error and records what the route sent.
final class InputRouteRuntimeStub: APILayerChatRuntimeManaging, Sendable {
    let recorder = InputRouteRecorder()
    let appendResult: @Sendable (AppendInputCommand) throws -> AppendInputOutcome
    let pending: [PendingInput]
    let withdrawError: InputAdmissionError?
    let returnedOnCancel: [UUID]
    let signalResult: SignalDeliveryResult
    let elicitations: [ElicitationCard]
    let runControlError: RunControlError?

    init(
        pending: [PendingInput] = [],
        withdrawError: InputAdmissionError? = nil,
        returnedOnCancel: [UUID] = [],
        signalResult: SignalDeliveryResult = .notFound,
        elicitations: [ElicitationCard] = [],
        runControlError: RunControlError? = nil,
        appendResult: @escaping @Sendable (AppendInputCommand) throws -> AppendInputOutcome
    ) {
        self.pending = pending
        self.withdrawError = withdrawError
        self.returnedOnCancel = returnedOnCancel
        self.signalResult = signalResult
        self.elicitations = elicitations
        self.runControlError = runControlError
        self.appendResult = appendResult
    }

    func apiMessageStream(for conversationID: UUID?) async throws -> AsyncStream<[Message]> {
        _ = conversationID
        return AsyncStream { $0.finish() }
    }

    func apiSendMessageAndStreamResponse(
        conversationID: UUID,
        _ text: String,
        images: [Message.Image],
        enableTools: Bool,
        enableAgents: Bool,
        expectedPreviousTailHarnessMessageID: UUID?,
        inputTrustRaw: String?,
        resolvedInputTrustClass: TrustPolicyClass? = nil,
        systemReminder: String?,
        originSurface: String? = nil,
        originSenderID: String? = nil,
        originSenderIsOwner: Bool? = nil
    ) async throws -> ChatStreamResponse {
        throw APILayerConversationAPIError.unsupported
    }

    func apiCancelMessageStream() async {}
    func apiSetOrchestrationStateTopicRefreshHandler(_ handler: @escaping @Sendable (UUID, ConversationOrchestrationState) async -> Void) async {
        _ = handler
    }
    func apiClearOrchestrationStateTopicRefreshHandler() async {}
    func apiCancelRun(conversationID: UUID, runID: UUID) async throws { _ = (conversationID, runID) }
    func apiListConversationRuns(conversationID: UUID, filter: ConversationRunListFilter) async -> ConversationRunListResponse {
        _ = (conversationID, filter)
        return ConversationRunListResponse(runs: [], cursor: nil, total: 0)
    }
    func apiGetConversationRun(conversationID: UUID, runID: UUID, includeProjectionDetail: Bool) async -> ConversationRunInfo? {
        _ = (conversationID, runID, includeProjectionDetail)
        return nil
    }

    func apiAppendInput(_ command: AppendInputCommand) async throws -> AppendInputOutcome {
        await recorder.record(command)
        return try appendResult(command)
    }

    func apiListPendingInputs(conversationID: UUID) async -> [PendingInput] {
        _ = conversationID
        return pending
    }

    func apiWithdrawPendingInput(conversationID: UUID, inputID: UUID, requester: InputSubmitter) async throws -> PendingInput {
        await recorder.recordWithdraw(requester)
        if let withdrawError { throw withdrawError }
        return try #require(pending.first { $0.inputId == inputID })
    }

    func apiCancelRun(conversationID: UUID, runID: UUID, canceller: InputSubmitter?, pending: CancelPendingInputs) async throws -> [UUID] {
        _ = (conversationID, runID)
        await recorder.recordCancel(canceller, pending)
        return returnedOnCancel
    }

    func apiSignalRun(conversationID: UUID, runID: UUID, key: String, value: JSON, sender: SignalSender, requestId: String?) async -> SignalDeliveryResult {
        _ = (conversationID, requestId)
        await recorder.recordSignal(runID, key, value, sender)
        return signalResult
    }

    func apiPendingElicitations(conversationID: UUID) async -> [ElicitationCard] {
        _ = conversationID
        return elicitations
    }

    func apiPauseRun(conversationID: UUID, runID: UUID, until: Date?, requester: InputSubmitter, requestId: String?) async throws -> RunControlResponse {
        _ = (conversationID, requester)
        await recorder.recordRunControl("pause", runID, until, requestId)
        if let runControlError { throw runControlError }
        return RunControlResponse(runId: runID, state: .pauseRequested, until: until)
    }

    func apiResumeRun(conversationID: UUID, runID: UUID, requester: InputSubmitter, requestId: String?) async throws -> RunControlState {
        _ = (conversationID, requester)
        await recorder.recordRunControl("resume", runID, nil, requestId)
        if let runControlError { throw runControlError }
        return .running
    }
}

enum InputRouteSupport {
    static func conversation(id: UUID, currentRunID: UUID? = nil) -> ModelConversation {
        var conversation = ModelConversation(
            id: id,
            model: APILayerRESTRouteTestSupport.makeTestModel(),
            systemPrompt: "sys",
            interactionMode: .chat,
            modeProfileID: InteractionMode.chat.rawValue
        )
        conversation.currentRunID = currentRunID
        return conversation
    }

    static func pendingInput(conversationID: UUID, principal: String, text: String) -> PendingInput {
        PendingInput(
            conversationId: conversationID,
            delivery: .followup,
            content: PendingInputContent(text: text),
            submitter: InputSubmitter(principal: principal, inputTrustRaw: nil, senderIsOwner: nil, origin: .interactive),
            idempotencyKey: "k-\(text)",
            acceptedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    static func withRoutes(
        conversationID: UUID,
        currentRunID: UUID? = nil,
        runtime: InputRouteRuntimeStub,
        strictPreconditions: Bool = false,
        _ body: @escaping @Sendable (Application) async throws -> Void
    ) async throws {
        let conversation = ProtocolOnlyConversationGatewayStub(
            conversationsByID: [conversationID: Self.conversation(id: conversationID, currentRunID: currentRunID)]
        )
        let api = APILayer(port: 0)
        if strictPreconditions {
            await api.setHTTPPreconditionPolicySettings(.init(strictMode: true))
        }
        try await withApp { app in
            await api.configureRoutesForTesting(
                app: app,
                conversation: conversation,
                runtime: runtime,
                modelProvider: APILayerRESTStubModelProvider(models: [APILayerRESTRouteTestSupport.makeTestModel()])
            )
            try await body(app)
        }
    }

    static func json(_ res: TestingHTTPResponse) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(res.body.readableBytesView)) as? [String: Any])
    }
}

@Suite("APILayer input admission routes")
struct APILayerInputAdmissionRouteTests {
    @Test("POST /messages returns 202 with the applied disposition and position when queued")
    func queuedReturns202() async throws {
        let conversationID = UUID()
        let inputID = UUID()
        let liveRunID = UUID()
        let runtime = InputRouteRuntimeStub { _ in
            AppendInputOutcome(
                response: AppendInputResponseBody(.queued(delivery: .steer, inputID: inputID, targetRunID: liveRunID, position: 0))
            )
        }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: liveRunID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                req.headers.contentType = .json
                req.headers.replaceOrAdd(name: .ifMatch, value: "\"run-\(liveRunID.uuidString.lowercased())\"")
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: "key-1")
                req.body = .init(string: #"{"message":"actually use v2","delivery":"steer","runOptions":{"model":"fast"}}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .accepted)
                let body = try InputRouteSupport.json(res)
                #expect(body["disposition"] as? String == "steer")
                #expect(body["inputId"] as? String == inputID.uuidString)
                #expect(body["targetRunId"] as? String == liveRunID.uuidString)
                #expect(body["position"] as? Int == 0)
                #expect(body["messageId"] == nil)
            })
        }
        let command = try #require(await runtime.recorder.commands.first)
        #expect(command.delivery == .steer)
        #expect(command.expectedRunID == liveRunID)
        #expect(command.idempotencyKey == "key-1")
        #expect(command.bodyDigest?.isEmpty == false)
        #expect(command.runOptions?.modelSlug == "fast")
        #expect(command.submitter.principal == InputSubmitter.localPrincipal)
        #expect(command.submitter.origin == .interactive)
    }

    @Test("POST /messages returns 201 with started disposition, runId, and messageId")
    func startedReturns201() async throws {
        let conversationID = UUID()
        let inputID = UUID()
        let runID = UUID()
        let messageID = UUID()
        let runtime = InputRouteRuntimeStub { _ in
            AppendInputOutcome(response: AppendInputResponseBody(.started(inputID: inputID, runID: runID, messageID: messageID)))
        }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(string: #"{"message":"hi","originSenderID":"u-7","inputOrigin":"channel"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .created)
                let body = try InputRouteSupport.json(res)
                #expect(body["disposition"] as? String == "started")
                #expect(body["runId"] as? String == runID.uuidString)
                #expect(body["messageId"] as? String == messageID.uuidString)
            })
        }
        let command = try #require(await runtime.recorder.commands.first)
        #expect(command.submitter.principal == InputSubmitter.localPrincipal)
        #expect(command.configuration.originSenderID == nil)
        #expect(command.submitter.origin == .channel)
    }

    @Test("A client can't claim its message was fired by an automation")
    func automationClaimIgnored() async throws {
        let conversationID = UUID()
        let runtime = InputRouteRuntimeStub { _ in
            AppendInputOutcome(response: AppendInputResponseBody(.started(inputID: UUID(), runID: UUID(), messageID: UUID())))
        }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(string: #"{"message":"hi","inputOrigin":"trigger","originSurface":"cron","automation":{"kind":"schedule","id":"nightly"}}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .created)
            })
        }
        let command = try #require(await runtime.recorder.commands.first)
        #expect(command.submitter.automation == nil)
        #expect(command.submitter.authSource == .embeddedHost)
    }

    @Test("A network caller can lower its own trust but not raise it, and can't claim how it was authenticated")
    func trustClaims() async throws {
        let conversationID = UUID()
        let claims: [(claim: String?, trust: String?)] = [
            (nil, nil), ("system", nil), ("user-direct", nil), ("owner", "unknown-party"), ("direct_user_entry", nil),
            ("known-party", "known-party"), ("unknown-party", "unknown-party"), ("made-up", "unknown-party"),
            ("automation", "user-deferred"),
        ]
        for (claim, expected) in claims {
            let runtime = InputRouteRuntimeStub { _ in
                AppendInputOutcome(response: AppendInputResponseBody(.started(inputID: UUID(), runID: UUID(), messageID: UUID())))
            }
            let trust = claim.map { #""inputTrust":"\#($0)","# } ?? ""
            let body = #"{"message":"hi",\#(trust)"originSurface":"cli","originSenderID":"u-7"}"#
            let path = "/api/conversations/\(conversationID.uuidString)/messages"
            try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
                try await app.testing().test(.POST, path, beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = .init(string: body)
                }, afterResponse: { res async throws in
                    #expect(res.status == .created)
                })
            }
            let submitter = try #require(await runtime.recorder.commands.first).submitter
            #expect(submitter.inputTrustRaw == expected, "\(claim ?? "none")")
            #expect(submitter.principal == InputSubmitter.localPrincipal)
            #expect(submitter.authSource == .embeddedHost)
            let sent = try #require(await runtime.recorder.commands.first).configuration
            let restamped = MessageOutputTurnConfiguration.applyingInteractiveSendDefaults(to: sent)
            #expect(restamped.inputTrustRaw == expected, "naming a first-party surface raises nothing")
        }
    }

    @Test("The in-process caller's trust and sender are taken as given")
    func inProcessTrust() {
        let source = InProcessInputSource(trust: .system, surface: "telegram", senderID: "u-7")
        #expect(APIInputAdmissionHTTP.trust(claimed: "unknown-party", source: source) == .system)
        #expect(APIInputAdmissionHTTP.authSource(source: source, origin: .channel) == InputAuthSource(kind: .channelBinding, ref: "telegram:u-7"))
        #expect(APIInputAdmissionHTTP.authSource(source: source, origin: .trigger) == InputAuthSource(kind: .trigger, ref: "telegram"))
        let owner = UUID()
        APISessionContext.$authenticatedOwnerAccountID.withValue(owner) {
            #expect(APIInputAdmissionHTTP.trust(claimed: nil, source: nil) == .userDirect)
            #expect(APIInputAdmissionHTTP.trust(claimed: "system", source: nil) == .userDirect)
            #expect(APIInputAdmissionHTTP.trust(claimed: "unknown-party", source: nil) == .unknownParty)
            #expect(APIInputAdmissionHTTP.authSource(source: nil, origin: .interactive).kind == .session)
        }
    }

    @Test("The in-process client names the automation that fired, outside the request body")
    func automationOverLoopback() async throws {
        let conversationID = UUID()
        let nightly = AutomationReference(kind: .schedule, id: "nightly")
        let runtime = InputRouteRuntimeStub { _ in
            AppendInputOutcome(response: AppendInputResponseBody(.started(inputID: UUID(), runID: UUID(), messageID: UUID())))
        }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            var headers = HTTPHeaders()
            headers.contentType = .json
            let response = try await EmbeddedHarnessInProcessHTTP.perform(
                app: app,
                method: .POST,
                path: "/api/conversations/\(conversationID.uuidString)/messages",
                headers: headers,
                body: ByteBuffer(string: #"{"message":"hi","inputOrigin":"trigger"}"#),
                source: InProcessInputSource(automation: nightly)
            )
            #expect(response.status == .created)
        }
        let submitter = try #require(await runtime.recorder.commands.first).submitter
        #expect(submitter.automation == nightly)
        #expect(submitter.authSource == nightly.authSource)
    }

    @Test("Without a loopback client the submitter still names the automation, through to the run's requester")
    func automationSubmitter() {
        let nightly = AutomationReference(kind: .schedule, id: "nightly")
        func submitter(_ automation: AutomationReference?) -> InputSubmitter {
            HarnessEmbeddedMutation.triggerSubmitter(
                originSurface: "cron", originSenderID: "job-1", senderIsOwner: nil, inputTrustRaw: nil, automation: automation
            )
        }
        let capture = RequesterCapture(submitter: submitter(nightly))
        #expect(capture.automation == nightly)
        #expect(capture.authSource == nightly.authSource)
        #expect(RequesterCapture(submitter: submitter(nil)).automation == nil)
    }

    @Test("POST /messages maps admission errors to their status and code")
    func admissionErrorsMapToHTTP() async throws {
        let conversationID = UUID()
        let activeRunID = UUID()
        let cases: [(InputAdmissionError, HTTPStatus, String)] = [
            (.runInProgress(activeRunID: activeRunID), .conflict, "RunInProgress"),
            (.runNotInFlight, .conflict, "RunNotInFlight"),
            (.inputQueueFull(maxPending: 20), .conflict, "InputQueueFull"),
            (.nothingToContinue, .conflict, "NothingToContinue"),
            (.continueForbidden, .forbidden, "ContinueForbidden"),
            (.idempotencyKeyReused, .unprocessableEntity, "IdempotencyKeyReused"),
            (.conversationNotActive(lifecycle: .archived), .conflict, "ConversationNotActive"),
            (.inputBlocked(guardrailIDs: ["secrets"]), .unprocessableEntity, "InputBlocked"),
            (.requesterNotAuthorized(reason: "no_requester_capture"), .forbidden, "RequesterNotAuthorized"),
            (.authorityUnavailable(retryAfterSeconds: 5), .serviceUnavailable, "AuthorityUnavailable"),
        ]
        for (error, status, code) in cases {
            let runtime = InputRouteRuntimeStub { _ in throw error }
            try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
                try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = .init(string: #"{"message":"hi"}"#)
                }, afterResponse: { res async throws in
                    #expect(res.status == status)
                    let body = try InputRouteSupport.json(res)
                    #expect(body["code"] as? String == code)
                    if case .runInProgress = error {
                        #expect(body["activeRunId"] as? String == activeRunID.uuidString)
                    }
                    if case .inputQueueFull = error {
                        #expect(body["maxPending"] as? Int == 20)
                    }
                    if case .inputBlocked = error {
                        // This caller has no owner verdict, so it isn't told which check fired.
                        #expect(body["guardrailIds"] == nil)
                        #expect((body["message"] as? String)?.contains("secrets") == false)
                    }
                    if case .requesterNotAuthorized = error {
                        #expect(body["reason"] as? String == "no_requester_capture")
                    }
                    if case .authorityUnavailable = error {
                        #expect(res.headers.first(name: .retryAfter) == "5")
                    }
                })
            }
        }
    }

    @Test("Strict mode takes If-Match: * only with a request id, from the header or the body")
    func strictWildcardNeedsRequestID() async throws {
        let conversationID = UUID()
        let cases: [(header: String?, body: String, status: HTTPStatus)] = [
            (nil, #"{"message":"hi"}"#, .preconditionRequired),
            ("r-1", #"{"message":"hi"}"#, .conflict),
            (nil, #"{"message":"hi","requestId":"r-1"}"#, .conflict),
        ]
        for (header, json, status) in cases {
            let runtime = InputRouteRuntimeStub { _ in throw InputAdmissionError.nothingToContinue }
            try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime, strictPreconditions: true) { app in
                try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                    req.headers.contentType = .json
                    req.headers.replaceOrAdd(name: .ifMatch, value: "*")
                    if let header { req.headers.replaceOrAdd(name: "Idempotency-Key", value: header) }
                    req.body = .init(string: json)
                }, afterResponse: { res async throws in
                    #expect(res.status == status)
                })
            }
        }
    }

    @Test("guardrail ids go only to a known owner")
    func guardrailIDsAreOwnerOnly() throws {
        for (verdict, expected) in [(true, ["secrets"]), (false, nil), (nil, nil)] as [(Bool?, [String]?)] {
            let response = try #require(APIInputAdmissionHTTP.errorResponse(
                for: InputAdmissionError.inputBlocked(guardrailIDs: ["secrets"]),
                conversationID: UUID(), resourceURL: "/", ifMatch: nil, callerIsOwner: verdict
            ))
            let body = try JSONDecoder().decode(InputAdmissionErrorBody.self, from: #require(response.body.data))
            #expect(body.guardrailIds == expected)
        }
    }

    @Test("POST /messages with a stale run If-Match returns 412 naming the run in flight")
    func runPreconditionFailedIs412() async throws {
        let conversationID = UUID()
        let currentRunID = UUID()
        let runtime = InputRouteRuntimeStub { _ in throw InputAdmissionError.runPreconditionFailed(currentRunID: currentRunID) }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                req.headers.contentType = .json
                req.headers.replaceOrAdd(name: .ifMatch, value: "\"run-\(UUID().uuidString.lowercased())\"")
                req.body = .init(string: #"{"message":"hi"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .preconditionFailed)
                let body = try InputRouteSupport.json(res)
                #expect((body["currentVersion"] as? String)?.contains(currentRunID.uuidString.lowercased()) == true)
            })
        }
    }

    @Test("POST /messages rejects a continue with content and a message without it")
    func kindContentValidation() async throws {
        let conversationID = UUID()
        let runtime = InputRouteRuntimeStub { _ in throw InputAdmissionError.nothingToContinue }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            for body in [#"{"kind":"continue","message":"go on"}"#, #"{"message":"   "}"#] {
                try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = .init(string: body)
                }, afterResponse: { res async throws in
                    #expect(res.status == .badRequest)
                })
            }
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/messages", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(string: #"{"kind":"continue"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .conflict)
            })
        }
        let kinds = await runtime.recorder.commands.map(\.kind)
        #expect(kinds == [.continue])
    }

    @Test("trigger-class trust cannot claim an interactive origin")
    func triggerTrustNarrowsOrigin() {
        #expect(APIInputAdmissionHTTP.origin(requested: .interactive, inputTrustRaw: TrustLevel.userDeferred.rawValue) == .trigger)
        #expect(APIInputAdmissionHTTP.origin(requested: .trigger, inputTrustRaw: nil) == .trigger)
        #expect(APIInputAdmissionHTTP.origin(requested: .channel, inputTrustRaw: nil) == .channel)
        #expect(APIInputAdmissionHTTP.origin(requested: nil, inputTrustRaw: nil) == .interactive)
        #expect(InputOrigin.forTriggerDispatch(originSurface: "cron") == .trigger)
        #expect(InputOrigin.forTriggerDispatch(originSurface: "telegram") == .channel)
    }

    @Test("GET /inputs lists the queue with no-cache and a representation ETag, hiding others' content")
    func listInputsHidesOthersContent() async throws {
        let conversationID = UUID()
        let mine = InputRouteSupport.pendingInput(conversationID: conversationID, principal: InputSubmitter.localPrincipal, text: "mine")
        let theirs = InputRouteSupport.pendingInput(conversationID: conversationID, principal: "sender:bob", text: "theirs")
        let runtime = InputRouteRuntimeStub(pending: [mine, theirs]) { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            var etag = ""
            try await app.testing().test(.GET, "/api/conversations/\(conversationID.uuidString)/inputs", afterResponse: { res async throws in
                #expect(res.status == .ok)
                #expect(res.headers.first(name: .cacheControl) == "no-cache")
                etag = res.headers.first(name: .eTag) ?? ""
                #expect(etag.hasPrefix("\"inputs-"))
                let body = try InputRouteSupport.json(res)
                let inputs = try #require(body["inputs"] as? [[String: Any]])
                #expect(inputs.count == 2)
                let mineRow = try #require(inputs.first { $0["inputId"] as? String == mine.inputId.uuidString })
                let theirsRow = try #require(inputs.first { $0["inputId"] as? String == theirs.inputId.uuidString })
                #expect((mineRow["content"] as? [String: Any])?["text"] as? String == "mine")
                #expect(theirsRow["content"] == nil)
                #expect(theirsRow["idempotencyKey"] == nil)
                #expect(theirsRow["principal"] as? String == "sender:bob")
                #expect(theirsRow["acceptedAt"] as? Int == 1_700_000_000_000)
            })
            try await app.testing().test(.GET, "/api/conversations/\(conversationID.uuidString)/inputs", beforeRequest: { req in
                req.headers.replaceOrAdd(name: .ifNoneMatch, value: etag)
            }, afterResponse: { res async throws in
                #expect(res.status == .notModified)
            })
        }
    }

    @Test("DELETE /inputs/:id withdraws, and maps pinned and forbidden to 409 and 403")
    func withdrawInput() async throws {
        let conversationID = UUID()
        let input = InputRouteSupport.pendingInput(conversationID: conversationID, principal: InputSubmitter.localPrincipal, text: "drop me")
        let runtime = InputRouteRuntimeStub(pending: [input]) { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            try await app.testing().test(.DELETE, "/api/conversations/\(conversationID.uuidString)/inputs/\(input.inputId.uuidString)", afterResponse: { res async throws in
                #expect(res.status == .ok)
                let body = try InputRouteSupport.json(res)
                #expect(body["disposition"] as? String == "withdrawn")
                #expect(body["inputId"] as? String == input.inputId.uuidString)
            })
        }
        for (error, status) in [
            (InputAdmissionError.inputPinned(inputID: input.inputId), HTTPStatus.conflict),
            (.withdrawForbidden(inputID: input.inputId), .forbidden),
            (.inputNotFound(inputID: input.inputId), .notFound),
        ] {
            let failing = InputRouteRuntimeStub(pending: [input], withdrawError: error) { _ in throw InputAdmissionError.runNotInFlight }
            try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: failing) { app in
                try await app.testing().test(.DELETE, "/api/conversations/\(conversationID.uuidString)/inputs/\(input.inputId.uuidString)", afterResponse: { res async throws in
                    #expect(res.status == status)
                })
            }
        }
    }

    @Test("POST /cancel forwards pending and returns returnedInputIds")
    func cancelReturnsInputIDs() async throws {
        let conversationID = UUID()
        let runID = UUID()
        let returnedID = UUID()
        let runtime = InputRouteRuntimeStub(returnedOnCancel: [returnedID]) { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: runID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/cancel", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(string: #"{"runId":"\#(runID.uuidString)","pending":"keep"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                let body = try InputRouteSupport.json(res)
                #expect(body["returnedInputIds"] as? [String] == [returnedID.uuidString])
                #expect(body["outcome"] as? String == "cancelled")
            })
        }
        let cancel = try #require(await runtime.recorder.cancels.first)
        #expect(cancel.1 == .keep)
        #expect(cancel.0?.principal == InputSubmitter.localPrincipal)
    }

    @Test("GET /elicitations lists the questions waiting for a person, with the key that answers each")
    func elicitationsRoute() async throws {
        let conversationID = UUID()
        let runtime = InputRouteRuntimeStub(elicitations: [ElicitationCard(
            id: "elicitation-1", serverName: "tracker", heading: "h", untrustedMessage: "Which team?",
            fields: [ElicitationCard.Field(name: "team", label: "Team", required: true)], expiresAtMs: 5
        )]) { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, runtime: runtime) { app in
            try await app.testing().test(.GET, "/api/conversations/\(conversationID.uuidString)/elicitations", afterResponse: { res async throws in
                #expect(res.status == .ok)
                #expect(res.headers.first(name: .cacheControl) == "no-store")
                let cards = try InputRouteSupport.json(res)["elicitations"] as? [[String: Any]]
                #expect(cards?.first?["id"] as? String == "elicitation-1")
                #expect(cards?.first?["untrustedMessage"] as? String == "Which team?")
                #expect(cards?.first?["expiresAtMs"] as? Int == 5)
            })
            try await app.testing().test(.GET, "/api/conversations/\(UUID().uuidString)/elicitations", afterResponse: { res async throws in
                #expect(res.status == .notFound)
            })
            try await app.testing().test(.GET, "/api/conversations/nope/elicitations", afterResponse: { res async throws in
                #expect(res.status == .badRequest)
            })
        }
    }

    @Test("POST /runs/{runId}/signals/{key} delivers the value as the caller and maps each result")
    func signalRoute() async throws {
        let conversationID = UUID()
        let runID = UUID()
        let path = "/api/conversations/\(conversationID.uuidString)/runs/\(runID.uuidString)/signals/job:1"
        let delivered = InputRouteRuntimeStub(signalResult: .delivered) { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: runID, runtime: delivered) { app in
            try await app.testing().test(.POST, path, beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(string: #"{"value":{"jobId":"j-9"}}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                #expect(try InputRouteSupport.json(res)["result"] as? String == "delivered")
            })
        }
        let sent = try #require(await delivered.recorder.signals.first)
        #expect(sent.runID == runID)
        #expect(sent.key == "job:1")
        if case .object(let fields) = sent.value, case .string(let jobID)? = fields["jobId"] {
            #expect(jobID == "j-9")
        } else {
            Issue.record("value not forwarded")
        }
        if case .submitter(let submitter) = sent.sender {
            #expect(submitter.principal == InputSubmitter.localPrincipal)
        } else {
            Issue.record("sender not the caller")
        }

        for (result, status, code) in [
            (SignalDeliveryResult.duplicate, HTTPStatus.ok, nil as String?),
            (.closed, .conflict, "signal_closed"),
            (.notFound, .notFound, nil),
            (.forbidden, .forbidden, nil),
        ] {
            let runtime = InputRouteRuntimeStub(signalResult: result) { _ in throw InputAdmissionError.runNotInFlight }
            try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: runID, runtime: runtime) { app in
                try await app.testing().test(.POST, path, beforeRequest: { req in
                    req.headers.contentType = .json
                    req.body = .init(string: #"{"value":"done"}"#)
                }, afterResponse: { res async throws in
                    #expect(res.status == status)
                    if let code {
                        #expect(try InputRouteSupport.json(res)["code"] as? String == code)
                    }
                })
            }
        }
    }

    @Test("POST /pause asks for the pause (202) with until in milliseconds; POST /resume answers 200 running")
    func pauseAndResumeRoutes() async throws {
        let conversationID = UUID()
        let runID = UUID()
        let runtime = InputRouteRuntimeStub { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: runID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/pause", beforeRequest: { req in
                req.headers.contentType = .json
                req.body = .init(string: #"{"runId":"\#(runID.uuidString)","until":1800000000000,"requestId":"pause-1"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .accepted)
                let body = try InputRouteSupport.json(res)
                #expect(body["state"] as? String == "pause-requested")
                #expect(body["runId"] as? String == runID.uuidString)
            })
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/resume", beforeRequest: { req in
                req.headers.contentType = .json
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: "resume-1")
                req.body = .init(string: #"{"runId":"\#(runID.uuidString)"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .ok)
                #expect(try InputRouteSupport.json(res)["state"] as? String == "running")
            })
        }
        let controls = await runtime.recorder.runControls
        #expect(controls.map(\.action) == ["pause", "resume"])
        #expect(controls.first?.until == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(controls.first?.requestID == "pause-1")
        #expect(controls.last?.requestID == "resume-1")
    }

    @Test("pause and resume map their refusals to 409 codes, 400, 403, 422 and 503 with Retry-After")
    func runControlRefusals() async throws {
        let conversationID = UUID()
        let runID = UUID()
        for (error, status, code) in [
            (RunControlError.runNotInFlight, HTTPStatus.conflict, "run_not_in_flight" as String?),
            (.runParked, .conflict, "run_parked"),
            (.runNotPaused, .conflict, "run_not_paused"),
            (.forbidden, .forbidden, nil),
            (.invalidUntil, .badRequest, nil),
            (.requestIdReused, .unprocessableEntity, "idempotency_key_reused"),
            (.shuttingDown(retryAfterSeconds: 5), .serviceUnavailable, nil),
        ] {
            for path in ["pause", "resume"] {
                let runtime = InputRouteRuntimeStub(runControlError: error) { _ in throw InputAdmissionError.runNotInFlight }
                try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: runID, runtime: runtime) { app in
                    try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/\(path)", beforeRequest: { req in
                        req.headers.contentType = .json
                        req.body = .init(string: #"{"runId":"\#(runID.uuidString)"}"#)
                    }, afterResponse: { res async throws in
                        #expect(res.status == status, "\(path) \(error)")
                        if let code {
                            #expect(try InputRouteSupport.json(res)["code"] as? String == code)
                        }
                        if case .shuttingDown = error {
                            #expect(res.headers.first(name: .retryAfter) == "5")
                        }
                    })
                }
            }
        }
    }

    @Test("a pause whose If-Match names another run is refused with 412")
    func pausePrecondition() async throws {
        let conversationID = UUID()
        let runID = UUID()
        let runtime = InputRouteRuntimeStub { _ in throw InputAdmissionError.runNotInFlight }
        try await InputRouteSupport.withRoutes(conversationID: conversationID, currentRunID: runID, runtime: runtime) { app in
            try await app.testing().test(.POST, "/api/conversations/\(conversationID.uuidString)/pause", beforeRequest: { req in
                req.headers.contentType = .json
                req.headers.replaceOrAdd(name: .ifMatch, value: "\"run-\(UUID().uuidString)\"")
                req.body = .init(string: #"{"runId":"\#(runID.uuidString)"}"#)
            }, afterResponse: { res async throws in
                #expect(res.status == .preconditionFailed)
            })
        }
        #expect(await runtime.recorder.runControls.isEmpty)
    }
}
