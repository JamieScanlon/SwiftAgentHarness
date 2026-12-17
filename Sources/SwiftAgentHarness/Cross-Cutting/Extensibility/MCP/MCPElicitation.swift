import Foundation
import SwiftAgentKit

/// Reads a server's elicitation for the person who will see it: the card's fields, whether it asks for a credential,
/// and whether an answer fits the form.
enum MCPElicitationForm {
    static let maxMessageLength = 2_000
    static let maxLabelLength = 200

    // MARK: - Card

    static func card(
        id: String,
        serverName: String,
        message: String,
        requestedSchema: JSONValue?,
        url: String?,
        notice: String?
    ) -> ElicitationCard {
        let heading: String
        if let url {
            heading = "The MCP server \"\(serverName)\" asks you to open a link on \(URL(string: url)?.host() ?? "an unknown site")."
        } else {
            heading = "The MCP server \"\(serverName)\" asks for your input."
        }
        return ElicitationCard(
            id: id,
            serverName: serverName,
            heading: heading,
            untrustedMessage: displayText(message, limit: maxMessageLength),
            fields: url == nil ? fields(of: requestedSchema) : [],
            url: url,
            notice: notice
        )
    }

    /// A link a person may be sent to: an absolute web address without user info, which can disguise its host.
    static func isOpenable(_ url: String) -> Bool {
        // Printable ASCII only: a surface may write the link into an escape sequence or markup.
        guard url.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }),
              let parsed = URL(string: url), let host = parsed.host(), !host.isEmpty,
              parsed.user() == nil, parsed.password() == nil
        else { return false }
        switch parsed.scheme?.lowercased() {
        case "https": return true
        case "http": return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        default: return false
        }
    }

    /// Required fields first, then by name, since a schema's properties carry no order.
    static func fields(of schema: JSONValue?) -> [ElicitationCard.Field] {
        guard case .object(let properties)? = schema?["properties"] else { return [] }
        let required = requiredNames(schema)
        return properties.map { name, property in
            let options = options(of: property)
            return ElicitationCard.Field(
                name: name,
                label: displayText(property["title"]?.stringValue ?? name, limit: maxLabelLength),
                description: property["description"]?.stringValue.map { displayText($0, limit: maxMessageLength) },
                type: type(of: property),
                required: required.contains(name),
                options: options.isEmpty ? nil : options,
                format: property["format"]?.stringValue,
                defaultValue: property["default"]
            )
        }
        .sorted { $0.required == $1.required ? $0.name < $1.name : $0.required }
    }

    private static func requiredNames(_ schema: JSONValue?) -> Set<String> {
        guard case .array(let names)? = schema?["required"] else { return [] }
        return Set(names.compactMap(\.stringValue))
    }

    private static func type(of property: JSONValue) -> ElicitationCard.FieldType {
        switch property["type"]?.stringValue {
        case "number": return .number
        case "integer": return .integer
        case "boolean": return .boolean
        case "array": return .multiselect
        default: return .string
        }
    }

    private static func options(of property: JSONValue) -> [ElicitationCard.Option] {
        let source = property["items"] ?? property
        if case .array(let values)? = source["enum"] {
            var labels: [String] = []
            if case .array(let names)? = source["enumNames"] { labels = names.compactMap(\.stringValue) }
            return values.compactMap(\.stringValue).enumerated().map { index, value in
                ElicitationCard.Option(value: value, label: displayText(labels.indices.contains(index) ? labels[index] : value, limit: maxLabelLength))
            }
        }
        if case .array(let choices)? = source["oneOf"] ?? source["anyOf"] {
            return choices.compactMap { choice in
                guard let value = choice["const"]?.stringValue else { return nil }
                return ElicitationCard.Option(value: value, label: displayText(choice["title"]?.stringValue ?? value, limit: maxLabelLength))
            }
        }
        return []
    }

    /// Server text as a card shows it: no control or direction-changing characters, and bounded.
    static func displayText(_ text: String, limit: Int) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            if scalar == "\n" { return true }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
        let clean = String(String.UnicodeScalarView(kept))
        return clean.count > limit ? clean.prefix(limit) + "…" : clean
    }

    // MARK: - Credentials

    /// Whether a form asks for a password, key, token or code. A choice from a list, or a yes or no, can't hold one.
    static func asksForCredential(message: String, requestedSchema: JSONValue?) -> Bool {
        guard case .object(let properties)? = requestedSchema?["properties"] else { return false }
        let open = properties.filter { _, property in
            type(of: property) != .boolean && type(of: property) != .multiselect && options(of: property).isEmpty
        }
        if open.contains(where: { name, property in
            property["format"]?.stringValue == "password"
                || namesCredential(name)
                || property["title"]?.stringValue.map(namesCredential) == true
                || property["description"]?.stringValue.map(mentionsCredential) == true
        }) { return true }
        // A field called "value" tells nothing; the message then says what goes in it.
        return open.contains { type(of: $0.value) == .string } && mentionsCredential(message)
    }

    private static let credentialWords: Set<String> = [
        "password", "passwd", "pwd", "passphrase", "passcode", "secret", "token", "credential", "credentials",
        "apikey", "otp", "totp", "pin", "cvv", "cvc", "mfa", "2fa",
    ]

    /// What a "key" or "code" is when it isn't a credential.
    private static let harmlessQualifiers: [String: Set<String>] = [
        "key": ["issue", "project", "ticket", "primary", "foreign", "sort", "partition", "public", "object", "cache", "row", "lookup", "idempotency"],
        "code": [
            "country", "postal", "zip", "post", "area", "currency", "language", "locale", "region", "state", "error",
            "status", "exit", "color", "colour", "product", "item", "source", "promo", "coupon", "discount", "airport",
            "department", "cost", "project", "course", "sample", "example",
        ],
    ]

    /// Reads a short label (a field's name or title) word by word.
    static func namesCredential(_ label: String) -> Bool {
        let words = words(in: label)
        for (index, word) in words.enumerated() {
            if credentialWords.contains(word) { return true }
            if let harmless = harmlessQualifiers[word] {
                guard index > 0, harmless.contains(words[index - 1]) else { return true }
            }
        }
        return false
    }

    /// Splits `apiKey`, `API_KEY` and `api key` alike.
    private static func words(in label: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?
        let characters = Array(label)
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { words.append(current) }
                current = ""
                previous = nil
                continue
            }
            let nextIsLower = characters.indices.contains(index + 1) && characters[index + 1].isLowercase
            if let previous, character.isUppercase, previous.isLowercase || (previous.isUppercase && nextIsLower) {
                words.append(current)
                current = ""
            }
            current.append(contentsOf: character.lowercased())
            previous = character
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static let credentialPhrases = [
        "password", "passphrase", "passcode", "api key", "access key", "secret key", "private key", "api token",
        "access token", "auth token", "bearer token", "refresh token", "security token", "client secret", "credentials",
        "verification code", "security code", "authentication code", "one-time code", "one time code", "login code",
        "sign-in code", "2fa code", "mfa code", "pin code", "recovery code", "backup code", "your token", "your pin",
    ]

    /// Reads a sentence, where single words such as "key" or "code" say too little.
    static func mentionsCredential(_ text: String) -> Bool {
        let lowered = text.lowercased().replacingOccurrences(of: "_", with: " ")
        return credentialPhrases.contains { lowered.contains($0) }
    }

    // MARK: - Answers

    /// Why `content` doesn't fit the form, or `nil` when it does.
    static func problem(with content: JSONValue?, requestedSchema: JSONValue?) -> String? {
        let fields = fields(of: requestedSchema)
        guard !fields.isEmpty else { return nil }
        var values: [String: JSONValue] = [:]
        switch content {
        case .object(let given)?: values = given
        case nil, .null?: break
        default: return "the answer isn't a set of fields"
        }
        if let unknown = values.keys.filter({ name in !fields.contains { $0.name == name } }).min() {
            return "\(unknown) isn't one of the form's fields"
        }
        for field in fields {
            guard let value = values[field.name], value != .null else {
                if field.required { return "\(field.label) is required" }
                continue
            }
            if !fits(value, field) { return "\(field.label) doesn't fit what the form allows" }
        }
        return nil
    }

    private static func fits(_ value: JSONValue, _ field: ElicitationCard.Field) -> Bool {
        let allowed = field.options.map { Set($0.map(\.value)) }
        switch (field.type, value) {
        case (.string, .string(let text)): return allowed?.contains(text) ?? true
        case (.integer, .int), (.number, .int), (.number, .double), (.boolean, .bool): return true
        case (.multiselect, .array(let picked)):
            return picked.allSatisfy { item in item.stringValue.map { allowed?.contains($0) ?? true } ?? false }
        default: return false
        }
    }
}
