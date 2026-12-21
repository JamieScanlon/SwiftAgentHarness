import CryptoKit
import Foundation

/// Where a fill would land, as the target itself reports it: never taken from the model.
public enum FillOrigin: Sendable, Equatable, CustomStringConvertible {
    /// `scheme://host[:port]`, from the browser's own state.
    case web(String)
    /// A native app: bundle id plus code-signing identity, from the OS.
    case app(SecretAppIdentity)

    public var description: String {
        switch self {
        case .web(let origin): origin
        case .app(let app): "\(app.bundleID) (\(app.codeSigningIdentity))"
        }
    }
}

/// An input the target found on the current page, described structurally.
public struct FillableField: Sendable, Equatable {
    public var id: String
    /// The last token of the field's `autocomplete` attribute (`current-password`, `cc-number`).
    public var purpose: String?
    public var inputType: String?
    /// The target reports the field renders its value hidden (`type=password`, an accessibility secure-text role).
    public var isSecure: Bool
    public var label: String?

    public init(id: String, purpose: String? = nil, inputType: String? = nil, isSecure: Bool = false, label: String? = nil) {
        self.id = id
        self.purpose = purpose
        self.inputType = inputType
        self.isSecure = isSecure
        self.label = label
    }
}

/// One value to write.
public struct FillWrite: Sendable {
    public var fieldID: String
    public var value: SecretBytes
    /// Keep it out of every capture until the field no longer holds it or the page goes.
    public var mask: Bool
    /// The autocomplete token that says how the page may reformat the value and still have kept it. `nil` compares
    /// exactly.
    public var purpose: String? = nil
    /// The value isn't secret, so the target may type it when the page discards a direct write.
    public var mayType = false
}

public enum FillWriteOutcome: String, Sendable, Equatable {
    /// Every value was written and the page still held them a moment later.
    case kept
    case reverted
    case originChanged
    case fieldMissing
    /// The page moved focus away while a value was being typed. A value written directly doesn't depend on focus.
    case focusMoved
}

/// How a target keeps values filled into plain fields out of captures.
public enum FillMasking: Sendable, Equatable {
    /// Every captured frame hides the filled fields until they change or the page navigates.
    case masksFields
    /// Capture pauses from the fill until submit or navigation.
    case suspendsCapture
    /// Neither: values in plain fields will be visible.
    case none
}

/// A display target that can report a page origin and write a value straight into a field. Targets that can't (pixel
/// only, no control channel) don't adopt it, and fills on them are refused in favor of a handoff.
public protocol CredentialFillingTarget: Sendable {
    var fillMasking: FillMasking { get async }
    func fillOrigin(_ lease: Lease) async throws -> FillOrigin?
    func fillableFields(_ lease: Lease) async throws -> [FillableField]
    /// Asserts `expectedOrigin` inside the page immediately before writing, writes each value into the field's value
    /// (not as keystrokes, except one that ``FillWrite/mayType``), and confirms the page kept them.
    func fill(_ lease: Lease, writes: [FillWrite], expectedOrigin: FillOrigin) async throws -> FillWriteOutcome
}

enum CredentialFillKind: String, Sendable, Equatable {
    case login, card, address, totp

    init?(form: SecretForm?) {
        switch form {
        case nil, .login?: self = .login
        case .card?: self = .card
        case .address?: self = .address
        case .totpSeed?: self = .totp
        case .token?: return nil
        }
    }
}

/// Which fields a fill writes, chosen by structure: autocomplete tokens first, then input type, then label.
enum CredentialFillPlanner {
    static let excludedPasswordPurposes: Set<String> = ["new-password", "one-time-code"]
    static let cardPurposes = ["cc-number", "cc-exp", "cc-exp-month", "cc-exp-year", "cc-csc", "cc-name", "cc-given-name", "cc-family-name"]
    static let addressPurposes = [
        "name", "given-name", "family-name", "organization", "street-address", "address-line1", "address-line2", "address-line3",
        "address-level1", "address-level2", "address-level3", "postal-code", "country", "country-name", "tel", "email",
    ]

    /// The current-password control, then a secure field that isn't for a new password or a code, then a secure field
    /// labelled as a password. Never a plain field.
    static func passwordField(in fields: [FillableField]) -> FillableField? {
        let secure = fields.filter(\.isSecure)
        if let current = secure.first(where: { $0.purpose == "current-password" }) { return current }
        let candidates = secure.filter { field in
            guard !excludedPasswordPurposes.contains(field.purpose ?? "") else { return false }
            let label = (field.label ?? "").lowercased()
            return !(label.contains("confirm") || label.contains("new ") || label.hasPrefix("new") || label.contains("repeat"))
        }
        return candidates.first(where: { $0.inputType == "password" }) ?? candidates.first
    }

    static func identifierField(in fields: [FillableField]) -> FillableField? {
        let plain = fields.filter { !$0.isSecure }
        if let tagged = plain.first(where: { $0.purpose == "username" || $0.purpose == "email" }) { return tagged }
        if let email = plain.first(where: { $0.inputType == "email" }) { return email }
        return plain.first { field in
            let label = (field.label ?? "").lowercased()
            return ["user", "email", "login", "account"].contains(where: label.contains)
        }
    }

    static func oneTimeCodeField(in fields: [FillableField]) -> FillableField? {
        if let tagged = fields.first(where: { $0.purpose == "one-time-code" }) { return tagged }
        return fields.first { field in
            let label = (field.label ?? "").lowercased()
            return label.contains("one-time") || label.contains("verification code") || label.contains("authentication code") || label == "code"
        }
    }

    /// Fields carrying one of `purposes`, at most one per purpose.
    static func tagged(_ purposes: [String], in fields: [FillableField]) -> [String: FillableField] {
        var out: [String: FillableField] = [:]
        for purpose in purposes {
            if let field = fields.first(where: { $0.purpose == purpose }) { out[purpose] = field }
        }
        return out
    }
}

enum CredentialFillDecision: Equatable {
    case allow
    /// A human must confirm; floored here for cards, whatever the mode.
    case ask
    case refuse(String)
}

/// The fill rows of the permissions table: a binding is a prior decision, cards always ask, headless runs never fill
/// cards, and an unbound origin is refused rather than escalated.
enum CredentialFillPolicy {
    static func decide(kind: CredentialFillKind, name: String, origin: FillOrigin, bindings: SecretBindings, userPresent: Bool, masking: FillMasking) -> CredentialFillDecision {
        guard isBound(origin, bindings) else {
            switch origin {
            case .web(let web):
                return .refuse("\(name) isn't bound to \(web), so it isn't filled there. To allow it: secrets store set \(name) --allow-origin \(web)")
            case .app(let app):
                return .refuse("\(name) isn't bound to the app \(app.bundleID). A person can add it to the entry's apps.")
            }
        }
        guard kind == .card else { return .allow }
        guard userPresent else { return .refuse("Card fills need someone to confirm them, and this run has nobody attached.") }
        guard masking != .none else { return .refuse("This target can't keep card values out of its screenshots, so it doesn't fill cards.") }
        return .ask
    }

    static func isBound(_ origin: FillOrigin, _ bindings: SecretBindings) -> Bool {
        switch origin {
        case .web(let web):
            guard let normalized = SecretOrigin.normalize(web) else { return false }
            return bindings.origins.compactMap(SecretOrigin.normalize).contains(normalized)
        case .app(let app):
            return bindings.apps.contains(app)
        }
    }
}

/// RFC 6238 codes from a base32 seed: six digits, 30-second steps, HMAC-SHA1, as authenticator apps use.
enum TOTPGenerator {
    static func code(seed: String, at date: Date, digits: Int = 6, period: TimeInterval = 30) -> String? {
        guard let key = base32Decode(seed), !key.isEmpty else { return nil }
        var counter = UInt64(date.timeIntervalSince1970 / period).bigEndian
        let message = Data(bytes: &counter, count: 8)
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let binary = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16) | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        var modulus: UInt32 = 1
        for _ in 0..<digits { modulus *= 10 }
        let value = String(binary % modulus)
        return String(repeating: "0", count: max(0, digits - value.count)) + value
    }

    static func base32Decode(_ text: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var buffer: UInt64 = 0
        var bits = 0
        var out = Data()
        for character in text.uppercased() where character != "=" && character != " " && character != "-" {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | UInt64(index)
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> UInt64(bits)) & 0xff))
            }
        }
        return out
    }
}

/// What the model learns from a fill: counts and the origin, never a value.
public struct CredentialFillResult: Sendable, Equatable {
    public var filled: Int
    public var identifierFilled: Bool
    public var origin: String
    /// Values went into plain fields and will be visible in captures.
    public var visibleValues: Bool
    public var captureSuspended: Bool
}

/// The secrets a specialist may fill, from its run's snapshot.
public struct CredentialFillSource: Sendable {
    var meta: @Sendable (String) async throws -> SecretMeta?
    /// Resolves through the fill path's capability, registering the value with the redactor first.
    var resolve: @Sendable (String) async throws -> SecretBytes
    /// Registers one field of a structured entry (a card number, a street) under the entry's name.
    var register: @Sendable (SecretBytes, String) async -> Void
}
