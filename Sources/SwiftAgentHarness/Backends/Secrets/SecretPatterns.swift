import Foundation

/// Credentials recognized by their shape or their label, for secrets the harness never resolved and so can't match
/// by value. Only what is a credential wherever it appears: ordinary prose and code must come through unchanged.
///
/// Regular expressions are too slow to run over whole transcripts, so a byte scan finds the few places a credential
/// or its label can start, and the patterns are only tried there.
enum SecretPatterns {
    static let marker = "[redacted]"
    static let fieldMarker = "[REDACTED]"

    // MARK: Fields

    private static let wholeField = try! NSRegularExpression(
        pattern: #"^(?i)(?:x[_-]?)?(?:password|passwd|passphrase|(?:client[_-]?)?secret|(?:(?:access|refresh|id|auth|bearer|session|api)[_-]?)?token|api[_-]?key|(?:proxy[_-]?)?authorization|private[_-]?key|secret[_-]?(?:access[_-]?)?key|(?:set[_-]?)?cookie)$"#
    )

    /// Whether a field's value is a credential whatever it looks like.
    static func isSensitiveField(_ name: String) -> Bool {
        name.utf8.count <= 32 && wholeField.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// Whether JSON text may have a field ``isSensitiveField(_:)`` matches, at any depth.
    static func mayHaveSensitiveField(_ json: String) -> Bool {
        let text = json as NSString
        return candidates(in: json).contains { offset in
            fieldLabel.firstMatch(in: json, options: options, range: NSRange(location: offset, length: text.length - offset)) != nil
        }
    }

    // MARK: Patterns

    /// Every pattern starts with one of these, in any case.
    private static let triggers = [
        "-----begin", "eyj", "sk-", "sk_", "rk_", "pk_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-",
        "xox", "sahd_", "sahl_", "akia", "aiza", "bearer", "basic", "://", "password", "passwd", "passphrase", "secret",
        "token", "apikey", "api_key", "api-key", "accesskey", "access_key", "access-key", "privatekey", "private_key",
        "private-key", "secretkey", "secret_key", "secret-key", "authorization", "cookie",
    ].map { Array($0.utf8) }
    private static let triggersByStart = Dictionary(grouping: triggers) { pair($0[0], $0[1]) }
    /// Whether two bytes can start a trigger, and whether two can be its second and third. Together they rule out
    /// nearly every position for one or two look-ups.
    private static let startsTrigger = table(of: triggers.map { ($0[0], $0[1]) })
    private static let continuesTrigger = table(of: triggers.map { ($0[1], $0[2]) })

    private static func table(of pairs: [(UInt8, UInt8)]) -> [Bool] {
        let wanted = Set(pairs.map { pair($0, $1) })
        var table = [Bool](repeating: false, count: 1 << 16)
        for first in UInt8.min...UInt8.max {
            for second in UInt8.min...UInt8.max { table[pair(first, second)] = wanted.contains(pair(lowercased(first), lowercased(second))) }
        }
        return table
    }

    private static func pair(_ first: UInt8, _ second: UInt8) -> Int { Int(first) << 8 | Int(second) }

    private static func lowercased(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }

    private static let options: NSRegularExpression.MatchingOptions = [.anchored, .withTransparentBounds]
    private static let keyWord = #"(?i:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)"#
    private static let fieldWord = #"(?i:(?<="(?:x|client|access|refresh|id|auth|bearer|session|api|proxy|secret|set)?[_-]?)(?:password|passwd|passphrase|secret|token|api[_-]?key|private[_-]?key|secret[_-]?(?:access[_-]?)?key|access[_-]?key|authorization|cookie))"#
    private static let keyLabel = keyWord + #"\\{0,3}["']?\s*[:=]\s*\\{0,3}["']?"#
    private static let userInfo = #"[^\s/@"'\\$<>{}\[\]]"#
    private static let fieldLabel = try! NSRegularExpression(pattern: fieldWord + #"\\{0,7}"\s*:"#)

    /// The named group is what gets masked; the rest of a match stays. Masking JSON text keeps it valid: no group
    /// takes an unescaped quote, and the markers hold nothing to escape.
    private static let shapes = try! NSRegularExpression(pattern: [
        #"(?<key>-----BEGIN [A-Z ]{0,40}PRIVATE KEY-----(?:[^"]{0,16384}?-----END [A-Z ]{0,40}PRIVATE KEY-----|(?:[A-Za-z0-9+/=\s]|\\[nr])*))"#,
        #"(?<token>"# + [
            #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
            #"\bsk-(?=[A-Za-z0-9_-]*[0-9])[A-Za-z0-9_-]{20,}"#,
            #"\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{16,}"#,
            #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
            #"\bglpat-[A-Za-z0-9_-]{20,}"#,
            #"\bxox[abeprs]-[A-Za-z0-9-]{10,}"#,
            #"\bsah[dl]_[A-Za-z0-9_-]{20,}"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\bAIza[0-9A-Za-z_-]{35}"#,
        ].joined(separator: "|") + ")",
        #"(?i:\b(?:bearer|basic))\s+(?<bearer>(?=[A-Za-z0-9._~+/-]*[0-9])[A-Za-z0-9._~+/-]{16,}=*)"#,
        "://(?<login>\(userInfo)*:\(userInfo)+)@",
        fieldWord + #""\s*:\s*"(?<field>(?:[^"\\]|\\.)+)"#,
        fieldWord + #"\\{1,7}"\s*:\s*\\{1,7}"(?<nested>[^"\\]+)"#,
        keyLabel + #"(?<value>(?=[^\s"'\\,;]{0,200}[0-9])(?=[^\s"'\\,;]{0,200}[A-Za-z])[^\s"'\\,;&()\[\]{}<>$]{12,})"#,
    ].joined(separator: "|"))

    /// A credential the end of the text cuts off, or that could still go on.
    private static let unfinished = try! NSRegularExpression(pattern: [
        #"(?<key>-----BEGIN [A-Z ]{0,40}(?:-{0,4}|PRIVATE KEY-----[^"]{0,16384})\z)"#,
        #"(?<token>\b(?:eyJ|sk-|(?:sk|rk|pk)_(?:live|test)_|gh[pousr]_|github_pat_|glpat-|xox[abeprs]-|sah[dl]_|AKIA|AIza)[A-Za-z0-9_.-]*\z)"#,
        #"(?i:\b(?:bearer|basic))\s+(?<bearer>[A-Za-z0-9._~+/=-]+\z)"#,
        "://(?<login>\(userInfo)+\\z)",
        fieldWord + #""\s*:\s*"(?<field>(?:[^"\\]|\\.)*\\?\z)"#,
        fieldWord + #"\\{1,7}"\s*:\s*\\{1,7}"(?<nested>[^"\\]+\z)"#,
        keyLabel + #"(?<value>[^\s"'\\,;&()\[\]{}<>$]+\z)"#,
    ].joined(separator: "|"))

    private static let groups = ["key", "token", "bearer", "login", "field", "nested", "value"]

    /// The UTF-16 offsets a pattern can start at.
    private static func candidates(in text: String) -> [Int] {
        var text = text
        let found = text.withUTF8 { bytes in
            startsTrigger.withUnsafeBufferPointer { starts in
                continuesTrigger.withUnsafeBufferPointer { continues -> [Int] in
                    guard bytes.count > 2, let byte = bytes.baseAddress, let starts = starts.baseAddress,
                          let continues = continues.baseAddress else { return [] }
                    var found: [Int] = []
                    // Every event and log line passes through here, and unoptimized builds pay for each call in this loop.
                    let last = bytes.count - 2
                    var first = Int(byte[0])
                    var index = 0
                    while index < last {
                        let second = Int(byte[index &+ 1])
                        if starts[first &<< 8 | second], continues[second &<< 8 | Int(byte[index &+ 2])],
                           isTrigger(byte + index, count: bytes.count - index) { found.append(index) }
                        first = second
                        index &+= 1
                    }
                    return found
                }
            }
        }
        guard !found.isEmpty, text.utf16.count != text.utf8.count else { return found }
        return found.map { text.utf16.distance(from: text.startIndex, to: text.utf8.index(text.startIndex, offsetBy: $0)) }
    }

    private static func isTrigger(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        (triggersByStart[pair(lowercased(bytes[0]), lowercased(bytes[1]))] ?? []).contains { trigger in
            count >= trigger.count && strncasecmp(bytes, trigger, trigger.count) == 0
        }
    }

    /// Each match from left to right, with the group that holds the credential.
    private static func credentials(_ pattern: NSRegularExpression, in text: String) -> [(group: String, range: Range<String.Index>)] {
        let candidates = candidates(in: text)
        guard !candidates.isEmpty else { return [] }
        let length = (text as NSString).length
        var found: [(String, Range<String.Index>)] = []
        var position = 0
        for offset in candidates where offset >= position {
            guard let match = pattern.firstMatch(in: text, options: options, range: NSRange(location: offset, length: length - offset)),
                  let group = groups.first(where: { match.range(withName: $0).location != NSNotFound }),
                  let range = Range(match.range(withName: group), in: text) else { continue }
            found.append((group, range))
            position = match.range.upperBound
        }
        return found
    }

    // MARK: Masking

    static func masking(_ text: String) -> String {
        masking(text, from: text.startIndex)
    }

    /// The part of `text` from `start` on, with every credential in it masked. A long one keeps its last characters,
    /// so two can be told apart.
    static func masking(_ text: String, from start: String.Index) -> String {
        var output = ""
        var position = start
        for (group, range) in credentials(shapes, in: text) where range.upperBound > position {
            let value = text[range]
            guard !value.lowercased().hasPrefix("[redacted") else { continue }
            output += text[position..<max(position, range.lowerBound)]
            switch group {
            case "field", "nested": output += fieldMarker
            case "token", "bearer", "value": output += value.count >= 24 ? "[redacted …\(value.suffix(4))]" : marker
            default: output += marker
            }
            position = range.upperBound
        }
        return output + text[position...]
    }

    /// Where the credential starts that the end of `text` may still be in the middle of, if any.
    static func unfinishedStart(in text: String) -> String.Index? {
        credentials(unfinished, in: text).first?.range.lowerBound
    }
}
