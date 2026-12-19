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
        var status: CodeModeNestedCallRecord.Status
    }

    /// A call the program made whose result the VM hasn't seen.
    struct Unsettled: Sendable, Equatable, Codable {
        enum State: String, Sendable, Codable {
            /// Dispatched. Found in this state on a replay, its effects are unknown.
            case running
            /// Waiting on someone's decision; it never ran.
            case awaitingApproval
            /// The tool ran and parked itself.
            case parked
        }

        var callID: Int
        var tool: String
        var argumentsHash: String
        var state: State
    }

    var start: Start
    var deliveries: [Delivery] = []
    /// Keyed by the VM's call id.
    var unsettled: [Int: Unsettled] = [:]
    /// The approvals people were asked for, keyed by the VM's call id.
    var approvalIDs: [Int: String] = [:]
    /// How many times the program has been started: once, plus every replay.
    var attempts: Int = 0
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

/// Journals in the catalog's `state_meta` table: run state that nothing evicting derived artifacts reaches. A
/// conversation has one value, holding the journals of its unsettled `code` calls.
struct CatalogCodeModeJournalStore: CodeModeJournalStoring {
    let persistence: any HarnessSessionPersistence

    static func key(for conversationID: UUID) -> String {
        "code_journals.\(conversationID.uuidString.lowercased())"
    }

    func journal(conversationID: UUID, outerCallID: String) -> CodeModeJournal? {
        (try? journals(conversationID))?[outerCallID]
    }

    func save(_ journal: CodeModeJournal, conversationID: UUID) throws {
        var journals = try journals(conversationID)
        journals[journal.start.outerCallID] = journal
        try write(journals, conversationID: conversationID)
    }

    func remove(conversationID: UUID, outerCallID: String) {
        guard var journals = try? journals(conversationID), journals.removeValue(forKey: outerCallID) != nil else { return }
        try? write(journals, conversationID: conversationID)
    }

    private func journals(_ conversationID: UUID) throws -> [String: CodeModeJournal] {
        guard let raw = try persistence.getStateMetaValue(key: Self.key(for: conversationID)) else { return [:] }
        return try JSONDecoder().decode([String: CodeModeJournal].self, from: Data(raw.utf8))
    }

    private func write(_ journals: [String: CodeModeJournal], conversationID: UUID) throws {
        let key = Self.key(for: conversationID)
        guard !journals.isEmpty else { return try persistence.removeStateMetaValue(key: key) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try persistence.setStateMetaValue(key: key, value: String(decoding: try encoder.encode(journals), as: UTF8.self))
    }
}

/// The catalog's journals behind the persistence domain, which makes each change one step.
struct PersistedCodeModeJournalStore: CodeModeJournalStoring {
    let domain: ConversationPersistenceDomain

    func journal(conversationID: UUID, outerCallID: String) async -> CodeModeJournal? {
        await domain.codeModeJournal(conversationID: conversationID, outerCallID: outerCallID)
    }

    func save(_ journal: CodeModeJournal, conversationID: UUID) async throws {
        try await domain.saveCodeModeJournal(journal, conversationID: conversationID)
    }

    func remove(conversationID: UUID, outerCallID: String) async {
        await domain.removeCodeModeJournal(conversationID: conversationID, outerCallID: outerCallID)
    }
}
