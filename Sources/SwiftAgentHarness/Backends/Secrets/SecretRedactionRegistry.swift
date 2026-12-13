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
    /// Values shorter than this aren't scrubbed: they would erase ordinary text.
    static let minimumScrubLength = 4
    static let placeholderMarker = "[secret placeholder]"

    init(capacityPerOwner: Int = 512) {
        self.capacityPerOwner = capacityPerOwner
    }

    func register(_ value: SecretBytes, name: String, owner: SecretOwnerScope) {
        guard let text = value.utf8String else { return }
        var forms = [text, text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        forms.append(trimmed)
        var list = values[owner] ?? []
        for form in Set(forms) where form.utf8.count >= Self.minimumScrubLength {
            list.removeAll { $0.bytes == form }
            list.append(Value(bytes: form, name: name))
        }
        if list.count > capacityPerOwner { list.removeFirst(list.count - capacityPerOwner) }
        values[owner] = list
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
