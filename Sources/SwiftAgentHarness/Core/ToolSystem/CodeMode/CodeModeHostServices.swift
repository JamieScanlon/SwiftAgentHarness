import EasyJSON
import Foundation
import Synchronization

/// One stored value, as JSON text, with whether it came from untrusted content.
struct CodeModeStoreValue: Sendable, Equatable, Codable {
    var valueJSON: String
    var untrusted: Bool
}

/// A successful program's store writes, committed as one raw journal event on the conversation's branch.
struct CodeModeStoreCommittedEventPayload: Sendable, Equatable, Codable {
    var outerCallID: String
    var entries: [String: CodeModeStoreValue]
}

enum CodeModeStore {
    static let maxValueBytes = 256 * 1_024
    static let maxTotalBytes = 1_024 * 1_024

    /// The store as of the last commit: later writes to a key replace earlier ones.
    static func fold(_ commits: [CodeModeStoreCommittedEventPayload]) -> [String: CodeModeStoreValue] {
        var state: [String: CodeModeStoreValue] = [:]
        for commit in commits {
            state.merge(commit.entries) { _, new in new }
        }
        return state
    }

    static func totalBytes(_ state: [String: CodeModeStoreValue]) -> Int {
        state.reduce(0) { $0 + $1.key.utf8.count + $1.value.valueJSON.utf8.count }
    }
}

/// Reads and commits a conversation's code-mode store.
protocol CodeModeStorePersisting: Sendable {
    func committedStore(conversationID: UUID) async -> [String: CodeModeStoreValue]
    func commitStore(_ entries: [String: CodeModeStoreValue], outerCallID: String, conversationID: UUID) async throws
}

/// Whether an execution has seen untrusted content: a nested result or a stored value that carried it.
final class CodeModeProvenance: Sendable {
    private let tainted = Atomic<Bool>(false)

    var isUntrusted: Bool { tainted.load(ordering: .relaxed) }

    func markUntrusted() {
        tainted.store(true, ordering: .relaxed)
    }
}

/// Answers a program's discovery, `store` and `load` requests. Writes are buffered; ``pendingWrites`` is committed
/// only when the program succeeds.
final class CodeModeHostServices: ProgramHostServices {
    let catalog: CodeModeCatalog
    let provenance: CodeModeProvenance
    private let base: [String: CodeModeStoreValue]
    private let writes = Mutex<[String: CodeModeStoreValue]>([:])

    init(catalog: CodeModeCatalog, committedStore: [String: CodeModeStoreValue], provenance: CodeModeProvenance) {
        self.catalog = catalog
        self.base = committedStore
        self.provenance = provenance
    }

    var pendingWrites: [String: CodeModeStoreValue] {
        writes.withLock { $0 }
    }

    func respond(to request: JSON) -> Result<String?, ProgramServiceError> {
        guard case .object(let fields) = request, case .string(let op)? = fields["op"] else {
            return .failure(ProgramServiceError(message: "Malformed request."))
        }
        switch op {
        case "listTools":
            return .success(Self.text(catalog.list(namespace: Self.string(fields["namespace"]))))
        case "searchTools":
            let queries = Self.strings(fields["query"])
            guard !queries.isEmpty else { return .failure(ProgramServiceError(message: "searchTools() needs a query.")) }
            var namespace: String?
            var limit = 5
            if case .object(let options)? = fields["options"] {
                namespace = Self.string(options["namespace"])
                if case .integer(let value)? = options["limit"] { limit = value }
                if case .double(let value)? = options["limit"] { limit = Int(value) }
            }
            return .success(Self.text(catalog.search(queries: queries, namespace: namespace, limit: limit)))
        case "describeTool":
            let names = Self.strings(fields["names"])
            guard !names.isEmpty else { return .failure(ProgramServiceError(message: "describeTool() needs a tool name.")) }
            return catalog.describe(names: names).map(Self.text)
        case "store":
            guard let key = Self.string(fields["key"]), let value = Self.string(fields["value"]) else {
                return .failure(ProgramServiceError(message: "store() takes a key and a JSON value."))
            }
            return store(key: key, valueJSON: value)
        case "load":
            guard let key = Self.string(fields["key"]) else { return .failure(ProgramServiceError(message: "load() takes a key.")) }
            guard let value = writes.withLock({ $0[key] }) ?? base[key] else { return .success(nil) }
            if value.untrusted { provenance.markUntrusted() }
            return .success(Self.text(.string(value.valueJSON)))
        default:
            return .failure(ProgramServiceError(message: "\(op) is not available."))
        }
    }

    private func store(key: String, valueJSON: String) -> Result<String?, ProgramServiceError> {
        let size = valueJSON.utf8.count
        guard size <= CodeModeStore.maxValueBytes else {
            return .failure(ProgramServiceError(message: "store(\"\(key)\") is \(size) bytes; a value may be at most \(CodeModeStore.maxValueBytes)."))
        }
        let value = CodeModeStoreValue(valueJSON: valueJSON, untrusted: provenance.isUntrusted)
        return writes.withLock { writes in
            var next = base.merging(writes) { _, new in new }
            next[key] = value
            let total = CodeModeStore.totalBytes(next)
            guard total <= CodeModeStore.maxTotalBytes else {
                return .failure(ProgramServiceError(message: "The store would hold \(total) bytes; it may hold at most \(CodeModeStore.maxTotalBytes)."))
            }
            writes[key] = value
            return .success(nil)
        }
    }

    private static func string(_ value: JSON?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    private static func strings(_ value: JSON?) -> [String] {
        switch value {
        case .string(let text)?: return [text]
        case .array(let items)?: return items.compactMap { if case .string(let text) = $0 { return text } else { return nil } }
        default: return []
        }
    }

    private static func text(_ value: JSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

extension ConversationPersistenceDomain: CodeModeStorePersisting {
    func committedStore(conversationID: UUID) async -> [String: CodeModeStoreValue] {
        CodeModeStore.fold(codeStoreCommits(conversationID: conversationID))
    }

    func commitStore(_ entries: [String: CodeModeStoreValue], outerCallID: String, conversationID: UUID) async throws {
        guard !entries.isEmpty else { return }
        try appendCodeStoreCommittedEvent(
            conversationID: conversationID,
            payload: CodeModeStoreCommittedEventPayload(outerCallID: outerCallID, entries: entries)
        )
    }
}
