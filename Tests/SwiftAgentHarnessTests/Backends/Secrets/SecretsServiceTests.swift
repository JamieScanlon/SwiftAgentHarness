import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Masked credential requests")
struct SecretsServiceTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    private func context(headless: Bool = false, subAgent: Bool = false, owner: SecretOwnerScope = SecretOwnerScope(accountID: UUID())) -> SecretRunContext {
        SecretRunContext(conversationID: UUID(), runID: UUID(), owner: owner, headless: headless, isSubAgent: subAgent)
    }

    private final class Delivery: Sendable {
        let blocks = Mutex<[SecretInputBlock]>([])
        let events = Mutex<[SecretRequestEvent]>([])
        var lastBlock: SecretInputBlock? { blocks.withLock { $0.last } }
    }

    private func service(store: InMemorySecretStore = InMemorySecretStore(), delivers: Bool = true, gate: SleepGate? = nil) async -> (SecretsService, Delivery) {
        let service = SecretsService(store: store, sleep: { _ in
            if let gate { try await gate.wait() } else { try await Task.sleep(for: .seconds(3600)) }
        })
        let delivery = Delivery()
        await service.install(
            present: { block, _ in delivery.blocks.withLock { $0.append(block) }; return delivers },
            onEvent: { event, _, _ in delivery.events.withLock { $0.append(event) } },
            answerURL: { id, conversation in "https://harness.local/c/\(conversation)/secrets/\(id)" }
        )
        return (service, delivery)
    }

    private func waitForBlock(_ delivery: Delivery) async throws -> SecretInputBlock {
        for _ in 0..<200 {
            if let block = delivery.lastBlock { return block }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }

    @Test("An answer is stored with the human's destinations, added to the run's snapshot, and reported from a fresh read")
    func answered() async throws {
        let store = InMemorySecretStore()
        let (service, delivery) = await service(store: store)
        let ctx = context()
        let snapshotBefore = try await service.snapshot(for: ctx)
        #expect(snapshotBefore.meta(named: "STRIPE_API_KEY") == nil)
        let task = Task { await service.request(name: "STRIPE_API_KEY", reason: "Create test products", hosts: ["api.stripe.com", "*.stripe.com"], origins: [], timeoutSeconds: nil, context: ctx) }
        let block = try await waitForBlock(delivery)
        #expect(block.destinations.hosts == ["api.stripe.com"])
        #expect(block.destinations.editable)
        #expect(block.fields == [.init(id: .secret, masked: true)])
        #expect(block.textFallback.contains("https://harness.local/"))
        #expect(!block.textFallback.lowercased().contains("paste"))
        try await service.answer(
            requestID: block.requestId,
            conversationID: ctx.conversationID,
            answer: SecretRequestAnswer(value: SecretBytes("sk_test_typed"), hosts: ["api.stripe.com", "files.stripe.com"], origins: []),
            answeredBy: SecretPrincipal(kind: .human, id: "u1")
        )
        let outcome = await task.value
        #expect(outcome == .stored(ref: .store("STRIPE_API_KEY"), hosts: ["api.stripe.com", "files.stripe.com"], origins: [], refreshFailure: nil))
        #expect(delivery.events.withLock { $0 } == [.requested, .answered])
        let snapshotAfter = try await service.snapshot(for: ctx)
        #expect(try store.resolve(snapshotAfter, name: "STRIPE_API_KEY", capability: .egressProxy).utf8String == "sk_test_typed")
        #expect(await service.redactor.scrub("echo sk_test_typed", owner: ctx.owner) == "echo [redacted secret STRIPE_API_KEY]")
        let other = try await service.snapshot(for: SecretRunContext(conversationID: ctx.conversationID, runID: UUID(), owner: ctx.owner, headless: false, isSubAgent: false))
        #expect(other.meta(named: "STRIPE_API_KEY")?.updatedBy == SecretPrincipal(kind: .human, id: "u1"))
    }

    @Test("Skips and timeouts return no_answer; the timeout is clamped to 30–3600 seconds")
    func noAnswer() async throws {
        let gate = SleepGate()
        let (service, delivery) = await service(gate: gate)
        let ctx = context()
        let skipped = Task { await service.request(name: "TOKEN_A", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: ctx) }
        let block = try await waitForBlock(delivery)
        try await service.skip(requestID: block.requestId, conversationID: ctx.conversationID)
        if case .noAnswer = await skipped.value {} else { Issue.record("expected no_answer") }

        delivery.blocks.withLock { $0 = [] }
        let expired = Task { await service.request(name: "TOKEN_B", reason: "r", hosts: [], origins: [], timeoutSeconds: 1, context: ctx) }
        _ = try await waitForBlock(delivery)
        await gate.release()
        if case .noAnswer = await expired.value {} else { Issue.record("expected no_answer on expiry") }
        #expect(delivery.events.withLock { $0 }.contains(.expired))
        #expect(SecretsService.clampedTimeout(1) == 30)
        #expect(SecretsService.clampedTimeout(99_999) == 3600)
        #expect(SecretsService.clampedTimeout(nil) == 900)
    }

    @Test("Headless runs, sub-agents and readable entries can't request; no surface means cancelled")
    func refusals() async throws {
        let store = InMemorySecretStore()
        let (service, delivery) = await service(store: store)
        if case .unavailable = await service.request(name: "X_KEY", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: context(headless: true)) {} else { Issue.record("headless") }
        if case .unavailable = await service.request(name: "X_KEY", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: context(subAgent: true)) {} else { Issue.record("sub-agent") }
        let ctx = context()
        _ = try await store.write(scope: ctx.owner, entry: SecretWrite(name: "BASE_URL", kind: .readable, value: SecretBytes("https://x")), via: human)
        if case .unavailable = await service.request(name: "BASE_URL", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: ctx) {} else { Issue.record("readable") }
        #expect(delivery.blocks.withLock { $0 }.isEmpty)
        let (silent, _) = await self.service(delivers: false)
        if case .cancelled = await silent.request(name: "X_KEY", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: ctx) {} else { Issue.record("no surface") }
    }

    @Test("When the run ends the prompt is cancelled and a late answer is refused")
    func runEnd() async throws {
        let (service, delivery) = await service()
        let ctx = context()
        let task = Task { await service.request(name: "LATE_KEY", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: ctx) }
        let block = try await waitForBlock(delivery)
        await service.runEnded(ctx.runID)
        if case .cancelled = await task.value {} else { Issue.record("expected cancelled") }
        await #expect(throws: SecretAnswerError.runEnded) {
            try await service.answer(requestID: block.requestId, conversationID: ctx.conversationID, answer: SecretRequestAnswer(value: SecretBytes("v"), hosts: [], origins: []), answeredBy: SecretPrincipal(kind: .human, id: "u"))
        }
    }

    @Test("Answers from another conversation are refused; a failed client refresh is reported alongside the stored value")
    func answerChecks() async throws {
        let (service, delivery) = await service()
        await service.install(
            present: { block, _ in delivery.blocks.withLock { $0.append(block) }; return true },
            onStored: { _ in throw CancellationError() }
        )
        let ctx = context()
        let task = Task { await service.request(name: "PROVIDER_KEY", reason: "r", hosts: [], origins: [], timeoutSeconds: nil, context: ctx) }
        let block = try await waitForBlock(delivery)
        await #expect(throws: SecretAnswerError.wrongConversation) {
            try await service.answer(requestID: block.requestId, conversationID: UUID(), answer: SecretRequestAnswer(value: SecretBytes("v"), hosts: [], origins: []), answeredBy: SecretPrincipal(kind: .human, id: "u"))
        }
        try await service.answer(requestID: block.requestId, conversationID: ctx.conversationID, answer: SecretRequestAnswer(value: SecretBytes("value"), hosts: [], origins: []), answeredBy: SecretPrincipal(kind: .human, id: "u"))
        guard case .stored(_, _, _, let failure) = await task.value else { Issue.record("expected stored"); return }
        #expect(failure != nil)
    }
}

@Suite("Secrets tools")
struct SecretsToolProviderTests {
    private let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!

    @Test("The list tool returns names and bindings, never values; delete asks and is human-only; request is model-only")
    func listAndPolicy() async throws {
        let store = InMemorySecretStore()
        let service = SecretsService(store: store)
        let owner = SecretOwnerScope(accountID: UUID())
        _ = try await store.write(scope: owner, entry: SecretWrite(name: "GITHUB_TOKEN", value: SecretBytes("ghp_value_123"), bindings: SecretBindings(hosts: ["api.github.com"])), via: human)
        let ctx = SecretRunContext(conversationID: UUID(), runID: UUID(), owner: owner, headless: false, isSubAgent: false)
        let provider = SecretsToolProvider(service: service) { ctx }
        let result = try await provider.executeTool(ToolCall(name: SecretsToolProvider.listToolName, arguments: .object([:]), id: "1"))
        #expect(result.success)
        #expect(result.content.contains("GITHUB_TOKEN"))
        let encoded = String(decoding: try JSONEncoder().encode(ToolResultChannels.structuredOutput(of: result)), as: UTF8.self)
        #expect(encoded.contains("api.github.com") && !encoded.contains("ghp_value_123"))
        let names = await provider.availableTools().map(\.name)
        #expect(names == ["secrets_list", "secrets_request", "secrets_delete"])
        let deleteTags = await provider.policyTags(for: ToolDefinition(name: "secrets_delete", description: "", parameters: [], type: .function)).map(\.rawValue)
        #expect(deleteTags.contains("requiresApproval") && deleteTags.contains("human-only"))
        let requestTags = await provider.policyTags(for: ToolDefinition(name: "secrets_request", description: "", parameters: [], type: .function))
        #expect(ToolCallers.declared(fromPolicyTags: requestTags) == [.model])
        let deleted = try await provider.executeTool(ToolCall(name: SecretsToolProvider.deleteToolName, arguments: .object(["name": .string("GITHUB_TOKEN")]), id: "2"))
        #expect(deleted.success)
        #expect(try await store.list(scope: owner).isEmpty)
    }

    @Test("Delegated sub-agents aren't offered the request tool, and a headless request reports unavailable")
    func subAgentsAndHeadless() async throws {
        let service = SecretsService(store: InMemorySecretStore())
        let provider = SecretsToolProvider(service: service) {
            SecretRunContext(conversationID: UUID(), runID: UUID(), owner: .local, headless: true, isSubAgent: false)
        }
        let scope = ConversationScope(selfID: UUID(), parentID: UUID(), rootID: UUID(), lineageKind: .subAgent, origin: .system, depth: 1)
        let names = await ConversationScope.$current.withValue(scope) { await provider.availableTools().map(\.name) }
        #expect(!names.contains("secrets_request"))
        let result = try await provider.executeTool(ToolCall(name: SecretsToolProvider.requestToolName, arguments: .object(["name": .string("X_KEY"), "reason": .string("r")]), id: "3"))
        guard case .object(let object)? = ToolResultChannels.structuredOutput(of: result), case .string(let status)? = object["status"] else {
            Issue.record("missing status"); return
        }
        #expect(status == "unavailable")
    }

    @Test("Tool results are scrubbed in every channel against the owner's registered values and placeholders")
    func resultRedaction() async throws {
        let registry = SecretRedactionRegistry()
        let owner = SecretOwnerScope(accountID: UUID())
        await registry.register(SecretBytes("hunter2-password"), name: "LOGIN_PW", owner: owner)
        let token = EgressPlaceholderCodec().encode(entryID: UUID(), grantID: UUID())
        let result = ToolResultChannels.replacingStructuredOutput(
            .object(["out": .array([.string("pw=hunter2-password")]), "env": .string(token)]),
            in: ToolResult(success: false, content: "printed hunter2-password", metadata: .object([:]), toolCallId: "t", error: "fail: hunter2-password")
        )
        #expect(SecretResultRedaction.mayCarryPlaceholder(result))
        let scrubbed = await SecretResultRedaction.scrub(result, owner: owner, registry: registry)
        #expect(scrubbed.content == "printed [redacted secret LOGIN_PW]")
        #expect(scrubbed.error == "fail: [redacted secret LOGIN_PW]")
        let encoded = String(decoding: try JSONEncoder().encode(ToolResultChannels.structuredOutput(of: scrubbed)), as: UTF8.self)
        #expect(!encoded.contains("hunter2-password") && !encoded.contains("hp-sent-v1"))
        let foreign = await SecretResultRedaction.scrub(ToolResult(success: true, content: "hunter2-password", metadata: .object([:]), toolCallId: "t"), owner: SecretOwnerScope(accountID: UUID()), registry: registry)
        #expect(foreign.content == "hunter2-password")
    }
}

@Suite("Secret-input block")
struct SecretInputBlockTests {
    private let block = SecretInputBlock(
        requestId: "r1",
        label: "Value for STRIPE_API_KEY",
        requester: .init(agent: "agent", conversation: "c"),
        reason: "Create products",
        destinations: .init(hosts: ["api.stripe.com"], origins: []),
        answerURL: "https://harness.local/answer/r1"
    )

    @Test("Round-trips as a `secret-input` block, and degrades to a link — never a text prompt")
    func codableAndFallback() throws {
        let data = try JSONEncoder().encode(MessageBlock.secretInput(block))
        #expect(String(decoding: data, as: UTF8.self).contains("\"secret-input\""))
        #expect(try JSONDecoder().decode(MessageBlock.self, from: data) == .secretInput(block))
        let presentation = MessagePresentation(blocks: [.secretInput(block)])
        #expect(presentation.textFallback().contains("https://harness.local/answer/r1"))
        var linkless = block
        linkless.answerURL = nil
        #expect(linkless.textFallback.contains("cancelled"))
        let intent = ClientSurfaceIntent.secretInputRequired(block)
        #expect(intent.kind == .secretInputRequired && intent.approvalID == "r1")
    }
}
