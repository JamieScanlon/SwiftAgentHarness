import Foundation
import Synchronization

/// Exact-value redaction, the backstop behind the delivery paths. Every value the harness resolves is registered here
/// before its first use, with the forms a consumer normalizes it to. Memory only, keyed by owner, bounded.
final class SecretRedactionRegistry: Sendable {
    private struct Value {
        var bytes: String
        var name: String
    }

    private struct Reference {
        weak var registry: SecretRedactionRegistry?
    }

    private let values = Mutex<[SecretOwnerScope: [Value]]>([:])
    private let capacityPerOwner: Int
    /// Every registry in the process that was given a value. Log lines don't say whose they are, so they are checked
    /// against all of them.
    private static let holdingValues = Mutex<[Reference]>([])
    /// Values shorter than this aren't scrubbed: a postal code, an expiry date or a one-time code would erase
    /// unrelated text for the rest of the run.
    static let minimumScrubLength = 8
    static let placeholderMarker = "[secret placeholder]"

    init(capacityPerOwner: Int = 512) {
        self.capacityPerOwner = capacityPerOwner
    }

    func register(_ value: SecretBytes, name: String, owner: SecretOwnerScope) {
        guard let text = value.utf8String else { return }
        let forms = Self.forms(of: text)
        values.withLock { values in
            var list = values[owner] ?? []
            list.removeAll { forms.contains($0.bytes) }
            list += forms.map { Value(bytes: $0, name: name) }
            if list.count > capacityPerOwner { list.removeFirst(list.count - capacityPerOwner) }
            values[owner] = list
        }
        Self.holdingValues.withLock { registries in
            registries.removeAll { $0.registry == nil }
            if !registries.contains(where: { $0.registry === self }) { registries.append(Reference(registry: self)) }
        }
    }

    /// The value and what a consumer normalizes it to, without any form too short to scrub: text fields drop line
    /// breaks, card fields group digits, and JSON escapes quotes, backslashes and slashes, twice over when JSON holds JSON.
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
        for _ in 0..<2 {
            forms.formUnion(forms.flatMap { [jsonEscaped($0, slashes: false), jsonEscaped($0, slashes: true)] })
        }
        return forms.filter { $0.utf8.count >= minimumScrubLength }
    }

    private static func jsonEscaped(_ text: String, slashes: Bool) -> String {
        let encoder = JSONEncoder()
        if !slashes { encoder.outputFormatting = .withoutEscapingSlashes }
        guard let data = try? encoder.encode(text) else { return text }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// `text` with every registered value for `owner` and every placeholder replaced by a marker.
    func scrub(_ text: String, owner: SecretOwnerScope) -> String {
        Self.scrub(text, values: registered(for: owner).map { ($0.bytes, $0.name) })
    }

    /// `text` with every owner's values replaced, for text that goes to the operator and no tenant.
    static func scrubForOperator(_ text: String) -> String {
        let registries = holdingValues.withLock { $0.compactMap(\.registry) }
        let values = registries.flatMap { registry in registry.values.withLock { Array($0.values.joined()) } }
        return scrub(text, values: values.map { ($0.bytes, $0.name) })
    }

    /// Where a value, or a placeholder, starts that the end of `text` may still be in the middle of.
    func unfinishedStart(in text: String, owner: SecretOwnerScope) -> String.Index? {
        let tail = Array(text.utf8)
        let longest = (registered(for: owner).map(\.bytes) + [EgressPlaceholderCodec.prefix]).reduce(0) { longest, form in
            let form = Array(form.utf8)
            var length = min(form.count - 1, tail.count)
            while length > longest, !tail.suffix(length).elementsEqual(form.prefix(length)) { length -= 1 }
            return max(longest, length)
        }
        return longest == 0 ? nil : text.utf8.index(text.utf8.endIndex, offsetBy: -longest)
    }

    private func registered(for owner: SecretOwnerScope) -> [Value] {
        values.withLock { $0[owner] ?? [] }
    }

    func registeredCount(owner: SecretOwnerScope) -> Int { registered(for: owner).count }

    var isEmpty: Bool { values.withLock { $0.values.allSatisfy(\.isEmpty) } }

    func forget(owner: SecretOwnerScope) { values.withLock { $0[owner] = nil } }

    static func scrub(_ text: String, values: [(bytes: String, name: String)]) -> String {
        var result = text
        for value in values.sorted(by: { $0.bytes.count > $1.bytes.count }) where result.range(of: value.bytes, options: .literal) != nil {
            result = result.replacingOccurrences(of: value.bytes, with: "[redacted secret \(value.name)]", options: .literal)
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
