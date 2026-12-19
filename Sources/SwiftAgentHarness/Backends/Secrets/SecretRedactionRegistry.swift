import Foundation

/// Exact-value redaction, the backstop behind the delivery paths. Every value the harness resolves is registered here
/// before its first use, with the forms a consumer normalizes it to. Memory only, keyed by owner, bounded.
actor SecretRedactionRegistry {
    static let shared = SecretRedactionRegistry()

    private struct Value: Hashable {
        var bytes: String
        var name: String
    }

    private var values: [SecretOwnerScope: [Value]] = [:]
    private let capacityPerOwner: Int
    /// Values shorter than this aren't scrubbed: a postal code, an expiry date or a one-time code would erase
    /// unrelated text for the rest of the run.
    static let minimumScrubLength = 8
    static let placeholderMarker = "[secret placeholder]"

    init(capacityPerOwner: Int = 512) {
        self.capacityPerOwner = capacityPerOwner
    }

    func register(_ value: SecretBytes, name: String, owner: SecretOwnerScope) {
        guard let text = value.utf8String else { return }
        var list = values[owner] ?? []
        for form in Self.forms(of: text) {
            list.removeAll { $0.bytes == form }
            list.append(Value(bytes: form, name: name))
        }
        if list.count > capacityPerOwner { list.removeFirst(list.count - capacityPerOwner) }
        values[owner] = list
    }

    /// The value and what a consumer normalizes it to, without any form too short to scrub: text fields drop line
    /// breaks, and card fields group digits.
    static func forms(of text: String) -> Set<String> {
        var forms: Set<String> = [
            text,
            text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: ""),
            text.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        let digits = text.filter { !$0.isWhitespace && $0 != "-" }
        if (12...19).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            forms.insert(digits)
            for sizes in [[4, 4, 4, 4, 4], [4, 6, 5]] where sizes.reduce(0, +) >= digits.count {
                var rest = digits[...]
                let groups = sizes.map { size in
                    defer { rest = rest.dropFirst(size) }
                    return String(rest.prefix(size))
                }.filter { !$0.isEmpty }
                forms.insert(groups.joined(separator: " "))
                forms.insert(groups.joined(separator: "-"))
            }
        }
        return forms.filter { $0.utf8.count >= minimumScrubLength }
    }

    /// `text` with every registered value for `owner` and every placeholder replaced by a marker.
    func scrub(_ text: String, owner: SecretOwnerScope) -> String {
        Self.scrub(text, values: (values[owner] ?? []).map { ($0.bytes, $0.name) })
    }

    func registeredCount(owner: SecretOwnerScope) -> Int { values[owner]?.count ?? 0 }

    var isEmpty: Bool { values.values.allSatisfy(\.isEmpty) }

    func forget(owner: SecretOwnerScope) { values[owner] = nil }

    static func scrub(_ text: String, values: [(bytes: String, name: String)]) -> String {
        var result = text
        for value in values.sorted(by: { $0.bytes.count > $1.bytes.count }) where result.contains(value.bytes) {
            result = result.replacingOccurrences(of: value.bytes, with: "[redacted secret \(value.name)]")
        }
        return scrubPlaceholders(result)
    }

    static func scrubPlaceholders(_ text: String) -> String {
        guard text.contains(EgressPlaceholderCodec.prefix) else { return text }
        var output = ""
        for piece in EgressPlaceholderScanner.scanAll(Data(text.utf8)) {
            switch piece {
            case .bytes(let data): output += String(decoding: data, as: UTF8.self)
            case .placeholder, .malformed: output += placeholderMarker
            }
        }
        return output
    }
}
