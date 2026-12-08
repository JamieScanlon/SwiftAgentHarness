import CryptoKit
import EasyJSON
import Foundation

/// Everything needed to replay a program after a restart or a park: the start data, written once before the VM
/// starts, and every result in the order the VM saw it, each written before the VM saw it.
struct CodeModeJournal: Sendable, Equatable, Codable {
    struct Start: Sendable, Equatable, Codable {
        var outerCallID: String
        var start: ProgramStart
        var engineFingerprint: String
        /// Hash of the tool declarations the program was written against.
        var declarationsHash: String
    }

    struct Delivery: Sendable, Equatable, Codable {
        /// 1, 2, 3… in the order the VM applied results.
        var sequence: Int
        var callID: Int
        var tool: String
        var argumentsHash: String
        var clock: Date
        /// Calls the VM had issued when it applied this result. Replay requires the same count.
        var issuedCount: Int
        var outcome: ProgramCallOutcome
        /// The result came from network or third-party content.
        var untrusted: Bool
        var durationMilliseconds: Int
    }

    var start: Start
    var deliveries: [Delivery] = []
    /// Wall time the program has spent running across attempts; time parked doesn't count.
    var activeMilliseconds: Int = 0

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Durable storage for journals, keyed by conversation and outer call. A journal lives only while its call does.
protocol CodeModeJournalStoring: Sendable {
    func journal(conversationID: UUID, outerCallID: String) async -> CodeModeJournal?
    func save(_ journal: CodeModeJournal, conversationID: UUID) async throws
    func remove(conversationID: UUID, outerCallID: String) async
}

actor InMemoryCodeModeJournalStore: CodeModeJournalStoring {
    private var journals: [String: CodeModeJournal] = [:]

    func journal(conversationID: UUID, outerCallID: String) -> CodeModeJournal? {
        journals[Self.key(conversationID, outerCallID)]
    }

    func save(_ journal: CodeModeJournal, conversationID: UUID) {
        journals[Self.key(conversationID, journal.start.outerCallID)] = journal
    }

    func remove(conversationID: UUID, outerCallID: String) {
        journals[Self.key(conversationID, outerCallID)] = nil
    }

    private static func key(_ conversationID: UUID, _ outerCallID: String) -> String {
        "\(conversationID.uuidString)/\(outerCallID)"
    }
}

/// Journals as JSON files under a root directory, one per outer call, replaced atomically on every save.
struct FileCodeModeJournalStore: CodeModeJournalStoring {
    let root: URL

    func journal(conversationID: UUID, outerCallID: String) async -> CodeModeJournal? {
        guard let data = try? Data(contentsOf: url(conversationID, outerCallID)) else { return nil }
        return try? JSONDecoder().decode(CodeModeJournal.self, from: data)
    }

    func save(_ journal: CodeModeJournal, conversationID: UUID) async throws {
        let target = url(conversationID, journal.start.outerCallID)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(journal).write(to: target, options: .atomic)
    }

    func remove(conversationID: UUID, outerCallID: String) async {
        try? FileManager.default.removeItem(at: url(conversationID, outerCallID))
    }

    private func url(_ conversationID: UUID, _ outerCallID: String) -> URL {
        let safe = outerCallID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return root
            .appendingPathComponent(conversationID.uuidString, isDirectory: true)
            .appendingPathComponent("code-journal", isDirectory: true)
            .appendingPathComponent(String(safe) + ".json")
    }
}

/// Journals kept with the conversation's persisted artifacts, so they work on every persistence backend and are
/// deleted with the conversation.
struct PersistedCodeModeJournalStore: CodeModeJournalStoring {
    let domain: ConversationPersistenceDomain

    func journal(conversationID: UUID, outerCallID: String) async -> CodeModeJournal? {
        guard let data = try? await domain.getEngineArtifact(conversationID: conversationID, key: Self.key(outerCallID)) else {
            return nil
        }
        return try? JSONDecoder().decode(CodeModeJournal.self, from: data)
    }

    func save(_ journal: CodeModeJournal, conversationID: UUID) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try await domain.putEngineArtifact(
            conversationID: conversationID,
            key: Self.key(journal.start.outerCallID),
            data: try encoder.encode(journal)
        )
    }

    func remove(conversationID: UUID, outerCallID: String) async {
        try? await domain.evictEngineArtifacts(conversationID: conversationID, key: Self.key(outerCallID))
    }

    static func key(_ outerCallID: String) -> String {
        "code-journal-" + String(outerCallID.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }
}
