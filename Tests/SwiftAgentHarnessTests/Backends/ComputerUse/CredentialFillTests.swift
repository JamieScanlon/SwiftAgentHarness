import CoreGraphics
import EasyJSON
import Foundation
import JavaScriptCore
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

/// A fake target that reports an origin and records fills, forwarding everything else to ``FakeDisplayTarget``.
actor FillingFakeTarget: DisplayTarget, CredentialFillingTarget {
    let inner: FakeDisplayTarget
    nonisolated var manifest: DisplayTargetManifest { inner.manifest }
    var origin: FillOrigin?
    var fields: [FillableField]
    var masking: FillMasking = .masksFields
    var outcome: FillWriteOutcome = .kept
    /// Each fill's field ids and values, as written.
    private(set) var fills: [[(field: String, value: String, mask: Bool)]] = []
    private(set) var writes: [[FillWrite]] = []
    private(set) var expectedOrigins: [FillOrigin] = []

    init(origin: FillOrigin?, fields: [FillableField]) {
        self.inner = FakeDisplayTarget(manifest: FakeDisplayTarget.vmManifest)
        self.origin = origin
        self.fields = fields
    }

    func set(origin: FillOrigin?) { self.origin = origin }
    func set(masking: FillMasking) { self.masking = masking }
    func set(outcome: FillWriteOutcome) { self.outcome = outcome }

    var fillMasking: FillMasking { masking }
    func fillOrigin(_ lease: Lease) async throws -> FillOrigin? { origin }
    func fillableFields(_ lease: Lease) async throws -> [FillableField] { fields }
    func fill(_ lease: Lease, writes: [FillWrite], expectedOrigin: FillOrigin) async throws -> FillWriteOutcome {
        expectedOrigins.append(expectedOrigin)
        self.writes.append(writes)
        fills.append(writes.map { ($0.fieldID, $0.value.utf8String ?? "", $0.mask) })
        return outcome
    }

    func lease(_ request: LeaseRequest) async throws -> Lease { try await inner.lease(request) }
    func release(_ lease: Lease, reason: ReleaseReason) async { await inner.release(lease, reason: reason) }
    func permissions() async -> PermissionSnapshot { await inner.permissions() }
    func describe(_ lease: Lease) async throws -> TargetLayout { try await inner.describe(lease) }
    func observe(_ lease: Lease, _ request: ObserveRequest) async throws -> DisplayObservation { try await inner.observe(lease, request) }
    func act(_ lease: Lease, _ batch: ActionBatch) async throws -> [ActionOutcome] { try await inner.act(lease, batch) }
    func events(_ lease: Lease) async -> AsyncStream<DisplayTargetEvent> { await inner.events(lease) }
    func takeover(_ lease: Lease, on: Bool) async throws { try await inner.takeover(lease, on: on) }
    func isLocked() async -> Bool { await inner.isLocked() }
}

enum CredentialFillFixtures {
    static let human = HumanChannel.operatorEntry(.settingsPage, operatorID: "op")!
    static let username = FillableField(id: "u", purpose: "username", inputType: "text", label: "Email")
    static let password = FillableField(id: "p", purpose: "current-password", inputType: "password", isSecure: true, label: "Password")
    static let loginFields = [username, password]

    static func make(
        origin: FillOrigin? = .web("https://github.com"),
        fields: [FillableField] = loginFields,
        userPresent: Bool = true,
        approvals: (any ExecApprovalDelivering)? = nil
    ) async throws -> (FillingFakeTarget, ComputerUseSession, SecretsService, SecretRunContext) {
        let target = FillingFakeTarget(origin: origin, fields: fields)
        let lease = try await target.lease(LeaseRequest(
            target: target.manifest.id,
            agentID: "agent",
            grants: ComputerUseSessionFixtures.grants,
            budgets: ComputerUseBudgets(steps: 100, noProgressSteps: 100, maxDuration: .seconds(3600)),
            initiator: .operator,
            userPresent: userPresent
        ))
        let session = ComputerUseSession(
            target: target,
            lease: lease,
            configuration: ComputerUseSessionConfiguration(task: ComputerUseTaskContext(userRequest: ["Sign in."])),
            approvals: approvals,
            now: { ComputerUseFixtures.epoch }
        )
        let store = InMemorySecretStore()
        let owner = SecretOwnerScope(accountID: UUID())
        _ = try await store.write(scope: owner, entry: SecretWrite(
            name: "GITHUB_LOGIN", value: SecretBytes("hunter2-password"), bindings: SecretBindings(origins: ["https://github.com"]),
            form: .login, loginIdentifier: "octo@example.com"
        ), via: human)
        _ = try await store.write(scope: owner, entry: SecretWrite(
            name: "VISA", value: SecretBytes(#"{"cc-number":"4111111111111111","cc-exp":"12/29","cc-csc":"123"}"#),
            bindings: SecretBindings(origins: ["https://github.com"]), form: .card
        ), via: human)
        _ = try await store.write(scope: owner, entry: SecretWrite(
            name: "GITHUB_TOTP", value: SecretBytes("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"), bindings: SecretBindings(origins: ["https://github.com"]), form: .totpSeed
        ), via: human)
        _ = try await store.write(scope: owner, entry: SecretWrite(name: "API_TOKEN", value: SecretBytes("tok_abcdef"), bindings: SecretBindings(hosts: ["api.github.com"]), form: .token), via: human)
        let service = SecretsService(store: store)
        let context = SecretRunContext(conversationID: UUID(), runID: UUID(), owner: owner, headless: !userPresent, isSubAgent: false)
        return (target, session, service, context)
    }

    static func source(_ service: SecretsService, _ context: SecretRunContext) -> CredentialFillSource {
        CredentialFillSource(
            meta: { name in try await service.snapshot(for: context).metas.first { $0.name == name } },
            resolve: { name in try await service.resolve(name, in: service.snapshot(for: context), capability: .fillPath) },
            register: { value, name in await service.registerFilledField(value, name: name, owner: context.owner) }
        )
    }
}

@Suite("Credential fill policy and field choice")
struct CredentialFillPolicyTests {
    let bound = SecretBindings(origins: ["https://github.com"])

    @Test("A bound origin allows login, TOTP and address fills; an unbound one is refused with the binding fix")
    func bindings() {
        for kind in [CredentialFillKind.login, .totp, .address] {
            #expect(CredentialFillPolicy.decide(kind: kind, name: "X", origin: .web("https://github.com"), bindings: bound, userPresent: false, masking: .none) == .allow)
        }
        guard case .refuse(let reason) = CredentialFillPolicy.decide(kind: .login, name: "X", origin: .web("https://github.com.evil.example"), bindings: bound, userPresent: true, masking: .masksFields) else {
            Issue.record("expected a refusal"); return
        }
        #expect(reason.contains("--allow-origin https://github.com.evil.example"))
        // Exact match only: a subdomain or another scheme isn't the bound origin.
        #expect(!CredentialFillPolicy.isBound(.web("https://gist.github.com"), bound))
        #expect(!CredentialFillPolicy.isBound(.web("http://github.com"), bound))
        #expect(CredentialFillPolicy.isBound(.web("https://GitHub.com:443"), bound))
    }

    @Test("Card fills always ask, are refused headless, and are refused on a target that can't mask captures")
    func cards() {
        #expect(CredentialFillPolicy.decide(kind: .card, name: "V", origin: .web("https://github.com"), bindings: bound, userPresent: true, masking: .masksFields) == .ask)
        #expect(CredentialFillPolicy.decide(kind: .card, name: "V", origin: .web("https://github.com"), bindings: bound, userPresent: true, masking: .suspendsCapture) == .ask)
        if case .refuse = CredentialFillPolicy.decide(kind: .card, name: "V", origin: .web("https://github.com"), bindings: bound, userPresent: false, masking: .masksFields) {} else { Issue.record("headless card fill wasn't refused") }
        if case .refuse = CredentialFillPolicy.decide(kind: .card, name: "V", origin: .web("https://github.com"), bindings: bound, userPresent: true, masking: .none) {} else { Issue.record("unmaskable card fill wasn't refused") }
    }

    @Test("App fills match bundle id and code-signing identity together")
    func apps() {
        let app = SecretAppIdentity(bundleID: "com.example.bank", codeSigningIdentity: "TEAM123")
        let bindings = SecretBindings(apps: [app])
        #expect(CredentialFillPolicy.isBound(.app(app), bindings))
        #expect(!CredentialFillPolicy.isBound(.app(SecretAppIdentity(bundleID: "com.example.bank", codeSigningIdentity: "OTHER")), bindings))
    }

    @Test("The password goes to the current-password field, never a new-password, confirm or plain field")
    func passwordField() {
        let newPassword = FillableField(id: "n", purpose: "new-password", inputType: "password", isSecure: true)
        let confirm = FillableField(id: "c", inputType: "password", isSecure: true, label: "Confirm password")
        let plain = FillableField(id: "t", inputType: "text", label: "Password")
        let current = FillableField(id: "p", inputType: "password", isSecure: true, label: "Password")
        #expect(CredentialFillPlanner.passwordField(in: [newPassword, confirm, plain, current])?.id == "p")
        #expect(CredentialFillPlanner.passwordField(in: [newPassword, confirm, plain]) == nil)
        let tagged = FillableField(id: "cp", purpose: "current-password", inputType: "password", isSecure: true)
        #expect(CredentialFillPlanner.passwordField(in: [current, tagged])?.id == "cp")
        #expect(CredentialFillPlanner.identifierField(in: [plain, FillableField(id: "e", inputType: "email")])?.id == "e")
        #expect(CredentialFillPlanner.oneTimeCodeField(in: [plain, FillableField(id: "o", purpose: "one-time-code")])?.id == "o")
    }

    @Test("TOTP codes match RFC 6238's SHA-1 vectors")
    func totp() {
        // RFC 6238 appendix B: seed "12345678901234567890" (base32 below), 8 digits.
        let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
        #expect(TOTPGenerator.code(seed: seed, at: Date(timeIntervalSince1970: 59), digits: 8) == "94287082")
        #expect(TOTPGenerator.code(seed: seed, at: Date(timeIntervalSince1970: 1_111_111_109), digits: 8) == "07081804")
        #expect(TOTPGenerator.code(seed: seed, at: Date(timeIntervalSince1970: 20_000_000_000), digits: 8) == "65353130")
        #expect(TOTPGenerator.code(seed: "not base32!", at: Date()) == nil)
    }
}

@Suite("Credential fills in a computer-use session")
struct CredentialFillSessionTests {
    @Test("A bound login fills the identifier and password, registers the password first, and asserts the origin")
    func login() async throws {
        let (target, session, service, context) = try await CredentialFillFixtures.make()
        let outcome = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context))
        guard case .filled(let result) = outcome else { Issue.record("\(outcome)"); return }
        #expect(result.filled == 2 && result.identifierFilled && result.origin == "https://github.com")
        let fills = await target.fills
        #expect(fills.count == 1)
        #expect(fills[0].map(\.field) == ["u", "p"])
        #expect(fills[0].map(\.value) == ["octo@example.com", "hunter2-password"])
        #expect(await target.expectedOrigins == [.web("https://github.com")])
        #expect(await target.writes.first?.map(\.mayType) == [true, false], "only the identifier may be typed")
        #expect(await target.writes.first?.map(\.purpose) == [nil, nil])
        #expect(await session.knownSecrets().contains("hunter2-password"))
        #expect(await service.redactor.scrub("echo hunter2-password", owner: context.owner) == "echo [redacted secret GITHUB_LOGIN]")
    }

    @Test("Without include_identifier only the password is written")
    func passwordOnly() async throws {
        let (target, session, service, context) = try await CredentialFillFixtures.make()
        let outcome = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: false, source: CredentialFillFixtures.source(service, context))
        guard case .filled(let result) = outcome else { Issue.record("\(outcome)"); return }
        #expect(result.filled == 1 && !result.identifierFilled)
        #expect(await target.fills.first?.map(\.field) == ["p"])
    }

    @Test("An unbound origin is refused before anything is resolved or written")
    func unbound() async throws {
        let (target, session, service, context) = try await CredentialFillFixtures.make(origin: .web("https://github.com.login-check.example"))
        let outcome = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context))
        guard case .refused(let reason) = outcome else { Issue.record("filled an unbound origin"); return }
        #expect(reason.contains("--allow-origin"))
        #expect(await target.fills.isEmpty)
        #expect(await service.redactor.registeredCount(owner: context.owner) == 0)
    }

    @Test("A target that can't report an origin refuses and points to a handoff")
    func noOrigin() async throws {
        let (target, session, service, context) = try await CredentialFillFixtures.make(origin: nil)
        let outcome = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context))
        guard case .refused(let reason) = outcome else { Issue.record("filled without an origin"); return }
        #expect(reason.contains("computer_handoff"))
        #expect(await target.fills.isEmpty)
    }

    @Test("A page with only a plain password-labelled field gets no password")
    func plainFieldRefused() async throws {
        let plain = FillableField(id: "t", inputType: "text", label: "Password")
        let (target, session, service, context) = try await CredentialFillFixtures.make(fields: [CredentialFillFixtures.username, plain])
        let outcome = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context))
        guard case .refused = outcome else { Issue.record("filled a plain field"); return }
        #expect(await target.fills.isEmpty)
    }

    @Test("Tokens aren't filled into pages, and unknown names are refused")
    func tokensAndUnknown() async throws {
        let (_, session, service, context) = try await CredentialFillFixtures.make()
        guard case .refused(let token) = await session.fillCredential(name: "API_TOKEN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context)) else {
            Issue.record("filled a token"); return
        }
        #expect(token.contains("token"))
        guard case .refused = await session.fillCredential(name: "NOPE", includeIdentifier: true, source: CredentialFillFixtures.source(service, context)) else {
            Issue.record("filled an unknown name"); return
        }
    }

    @Test("A page that navigates away or drops the values doesn't count as filled")
    func originChangeAndRevert() async throws {
        let (target, session, service, context) = try await CredentialFillFixtures.make()
        await target.set(outcome: .originChanged)
        guard case .refused(let moved) = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context)) else {
            Issue.record("counted a fill after the origin changed"); return
        }
        #expect(moved.contains("left https://github.com"))
        await target.set(outcome: .reverted)
        guard case .refused(let reverted) = await session.fillCredential(name: "GITHUB_LOGIN", includeIdentifier: true, source: CredentialFillFixtures.source(service, context)) else {
            Issue.record("counted a reverted fill"); return
        }
        #expect(reverted.contains("didn't keep"))
    }

    @Test("A one-time code is generated from the seed into the code field; the seed never reaches the page")
    func totp() async throws {
        let code = FillableField(id: "o", purpose: "one-time-code", inputType: "text")
        let (target, session, service, context) = try await CredentialFillFixtures.make(fields: [code])
        let outcome = await session.fillCredential(name: "GITHUB_TOTP", includeIdentifier: true, source: CredentialFillFixtures.source(service, context), at: Date(timeIntervalSince1970: 59))
        guard case .filled(let result) = outcome else { Issue.record("\(outcome)"); return }
        #expect(result.filled == 1)
        #expect(await target.fills.first?.map(\.value) == ["287082"])
    }

    @Test("A card fill asks a person, masks the plain card fields, and registers each value")
    func cardConfirmed() async throws {
        let approvals = RecordingComputerUseApprovals(.approved)
        let fields = [
            FillableField(id: "n", purpose: "cc-number", inputType: "text"),
            FillableField(id: "x", purpose: "cc-exp", inputType: "text"),
            FillableField(id: "c", purpose: "cc-csc", inputType: "text"),
        ]
        let (target, session, service, context) = try await CredentialFillFixtures.make(fields: fields, approvals: approvals)
        let outcome = await session.fillCredential(name: "VISA", includeIdentifier: true, source: CredentialFillFixtures.source(service, context))
        guard case .filled(let result) = outcome else { Issue.record("\(outcome)"); return }
        #expect(result.filled == 3 && !result.visibleValues)
        let requests = await approvals.requests
        #expect(requests.count == 1)
        #expect(requests.first?.title.contains("VISA") == true && requests.first?.allowsDurableBypass == false)
        #expect(await target.fills.first?.allSatisfy(\.mask) == true)
        let scrubbed = await service.redactor.scrub("card 4111111111111111 csc", owner: context.owner)
        #expect(!scrubbed.contains("4111111111111111"))
        #expect(await session.knownSecrets().contains("4111111111111111"))
        #expect(await service.redactor.scrub("4111 1111 1111 1111, 12/29, 123", owner: context.owner) == "[redacted secret VISA], 12/29, 123")
        #expect(await target.writes.first?.map(\.purpose) == ["cc-csc", "cc-exp", "cc-number"])
        #expect(await target.writes.first?.contains(where: \.mayType) == false)
    }

    @Test("A denied or headless card fill writes nothing")
    func cardDeniedAndHeadless() async throws {
        let fields = [FillableField(id: "n", purpose: "cc-number", inputType: "text")]
        let denying = RecordingComputerUseApprovals(.denied("no"))
        let (target, session, service, context) = try await CredentialFillFixtures.make(fields: fields, approvals: denying)
        guard case .refused = await session.fillCredential(name: "VISA", includeIdentifier: true, source: CredentialFillFixtures.source(service, context)) else {
            Issue.record("filled a denied card"); return
        }
        #expect(await target.fills.isEmpty)
        #expect(await service.redactor.registeredCount(owner: context.owner) == 0)

        let approving = RecordingComputerUseApprovals(.approved)
        let (headlessTarget, headless, headlessService, headlessContext) = try await CredentialFillFixtures.make(fields: fields, userPresent: false, approvals: approving)
        guard case .refused(let reason) = await headless.fillCredential(name: "VISA", includeIdentifier: true, source: CredentialFillFixtures.source(headlessService, headlessContext)) else {
            Issue.record("filled a card headless"); return
        }
        #expect(reason.contains("nobody attached"))
        #expect(await approving.requests.isEmpty)
        #expect(await headlessTarget.fills.isEmpty)
    }
}

@Suite("fill_credential tool")
struct CredentialFillToolProviderTests {
    @Test("The tool is model-only, returns counts and the origin, and never the value")
    func tool() async throws {
        let (_, session, service, context) = try await CredentialFillFixtures.make()
        let provider = CredentialFillToolProvider(session: session, service: service) { context }
        let tags = await provider.policyTags(for: ToolDefinition(name: CredentialFillToolProvider.toolName, description: "", parameters: [], type: .function))
        #expect(ToolCallers.declared(fromPolicyTags: tags) == [.model])
        #expect(tags.contains(RiskClass.write.policyTag))
        let result = try await provider.executeTool(ToolCall(name: "fill_credential", arguments: .object(["handle": .string("store:GITHUB_LOGIN")]), id: "1"))
        #expect(result.success)
        let structured = try #require(ToolResultChannels.structuredOutput(of: result))
        #expect(structured[wire: "filled"]?.wireInt == 2)
        if case .boolean(true)? = structured[wire: "identifierFilled"] {} else { Issue.record("identifierFilled") }
        #expect(structured[wire: "origin"]?.wireString == "https://github.com")
        let encoded = String(decoding: try JSONEncoder().encode(structured), as: UTF8.self) + result.content
        #expect(!encoded.contains("hunter2-password"))
        #expect(result.content.contains("Nothing was submitted"))
    }

    @Test("Outside a run the tool refuses")
    func outsideRun() async throws {
        let (_, session, service, _) = try await CredentialFillFixtures.make()
        let provider = CredentialFillToolProvider(session: session, service: service) { nil }
        let result = try await provider.executeTool(ToolCall(name: "fill_credential", arguments: .object(["handle": .string("GITHUB_LOGIN")]), id: "1"))
        #expect(!result.success)
    }
}

@Suite("Fill normalization and capture masks")
struct CredentialFillMaskTests {
    @Test("Values compare after the field type's normalization", arguments: [
        ("cc-number", "4242424242424242", "4242 4242 4242 4242", true),
        ("cc-number", "4242424242424242", "4242 4242 4242 4241", false),
        ("cc-csc", "123", " 123 ", true),
        ("one-time-code", "287082", "287-082", true),
        ("cc-exp", "12/29", "12 / 2029", true),
        ("cc-exp", "12/29", "2029-12", true),
        ("cc-exp", "1229", "12/29", true),
        ("cc-exp", "12/29", "11/29", false),
        ("cc-exp-month", "9", "09", true),
        ("cc-exp-year", "2029", "29", true),
        ("tel", "4155550100", "(415) 555-0100", true),
        ("street-address", "1 Main St\nApt 2", "1  Main St Apt 2 ", true),
        ("street-address", "1 Main St", "2 Main St", false),
        ("", "hunter2 ", "hunter2", false),
    ])
    func normalization(purpose: String, stored: String, shown: String, kept: Bool) throws {
        let context = try #require(JSContext())
        let normalize = try #require(context.evaluateScript(ManagedBrowserFillScript.normalize))
        let left = normalize.call(withArguments: [purpose, stored])?.toString()
        let right = normalize.call(withArguments: [purpose, shown])?.toString()
        #expect((left == right) == kept, "\(left ?? "nil") vs \(right ?? "nil")")
    }

    static func whitePNG(_ width: Int, _ height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        return try #require(ComputerUseImageEncoding.encode(image, as: .png))
    }

    /// Red channel at a pixel counted from the top left.
    static func red(_ data: Data, _ x: Int, _ y: Int) throws -> UInt8 {
        let image = try #require(ComputerUseImageEncoding.decode(data))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return pixel[0]
    }

    @Test("Exposed fields are covered where they are in the capture, at its scale, and nothing else is")
    func cover() throws {
        let captured = DisplayRect(x: 100, y: 50, width: 100, height: 50)
        let png = try Self.whitePNG(200, 100)
        let field = DisplayRect(x: 120, y: 60, width: 20, height: 10)
        let masked = try #require(CaptureMask.cover([field], of: captured, in: png))
        #expect(try Self.red(masked, 60, 30) == 0)
        #expect(try Self.red(masked, 60, 70) == 255)
        #expect(try Self.red(masked, 120, 30) == 255)
        #expect(CaptureMask.cover([DisplayRect(x: 0, y: 0, width: 20, height: 10)], of: captured, in: png) == png, "a field outside the region changes nothing")
        #expect(CaptureMask.cover([field], of: captured, in: Data([1, 2, 3])) == nil, "an image that can't be masked isn't returned")
    }
}
