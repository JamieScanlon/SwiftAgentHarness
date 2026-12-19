import Foundation
import SQLite3
import Testing
@testable import SwiftAgentHarness

@Suite("Catalog schema v19: workspaces, trust and projects")
struct SessionCatalogSchemaV19Tests {
    private func columns(of db: OpaquePointer) -> Set<String> {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(conversations);", -1, &statement, nil) == SQLITE_OK else { return [] }
        var names: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW { names.insert(String(cString: sqlite3_column_text(statement, 1))) }
        return names
    }

    private func execute(_ sql: String, on db: OpaquePointer) throws {
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-v19-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Stored paths become Gateway workspaces and stored trust takes the new names")
    func migrates() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.sqlite")

        // Take a current catalog back to the shape version 18 had.
        let rows: [(id: UUID, cwd: String?, trust: String?)] = [
            (UUID(), "/work/app", "user"),
            (UUID(), "  ", "automation"),
            (UUID(), nil, nil),
            (UUID(), "/work/app", "something-else"),
        ]
        do {
            let catalog = try SQLiteSessionCatalog(fileURL: url)
            for row in rows {
                try catalog.insertConversation(SessionCatalogRecord(
                    id: row.id, topic: nil, description: nil, messageCount: 0, updatedAt: Date(), createdAt: Date(),
                    modelName: "m", interactionModeRaw: "chat"
                ))
            }
        }
        var handle: OpaquePointer?
        try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
        let db = try #require(handle)
        defer { sqlite3_close(db) }
        try execute("DROP INDEX idx_conversations_project; DROP TABLE project_locations;", on: db)
        for column in ["origin_trust", "workspace_device_id", "workspace_root", "project_id"] {
            try execute("ALTER TABLE conversations DROP COLUMN \(column);", on: db)
        }
        try execute("ALTER TABLE conversations ADD COLUMN cwd TEXT; ALTER TABLE conversations ADD COLUMN trust_class TEXT;", on: db)
        for row in rows {
            let cwd = row.cwd.map { "'\($0)'" } ?? "NULL"
            let trust = row.trust.map { "'\($0)'" } ?? "NULL"
            try execute("UPDATE conversations SET cwd = \(cwd), trust_class = \(trust) WHERE id = '\(row.id.uuidString)';", on: db)
        }
        try execute("UPDATE schema_version SET version = 18 WHERE id = 1;", on: db)

        for _ in 0..<2 {
            let catalog = try SQLiteSessionCatalog(fileURL: url)
            #expect(try catalog.exposedSchemaVersionForRecoveryIndex() == 20)
            let migrated = try rows.map { try #require(try catalog.fetchCatalogConversation(id: $0.id)) }
            #expect(migrated.map(\.workspace) == [.gateway(root: "/work/app"), nil, nil, .gateway(root: "/work/app")])
            #expect(migrated.map(\.originTrust) == [.userDirect, .userDeferred, nil, .unknownParty])
        }
        #expect(columns(of: db).isDisjoint(with: ["cwd", "trust_class"]))
        #expect(columns(of: db).isSuperset(of: ["origin_trust", "workspace_device_id", "workspace_root", "project_id"]))
    }

    @Test("A workspace and its project id are stored, changed, cleared and filtered on")
    func roundTrip() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for persistence in [try LocalHarnessSessionPersistence(root: directory), InMemoryHarnessSessionPersistence()] as [any HarnessSessionPersistence] {
            let laptop = WorkspaceRef(deviceId: "laptop", root: "/code/app", projectId: "example.test/app")
            let desktop = WorkspaceRef(deviceId: "desktop", root: "/code/app", projectId: "example.test/app")
            func create(_ workspace: WorkspaceRef?) throws -> SessionCatalogRecord {
                try persistence.createConversation(SessionConversationCreationParams(
                    agentId: SessionPersistenceLayout.defaultAgentId, source: "cli", originTrust: .knownParty,
                    workspace: workspace, modelName: "m", interactionModeRaw: "chat", createdAt: Date()
                ))
            }
            let first = try create(laptop)
            let second = try create(desktop)
            let third = try create(nil)
            #expect(try persistence.catalogConversation(id: first.id)?.workspace == laptop)
            #expect(try persistence.catalogConversation(id: first.id)?.originTrust == .knownParty)

            func ids(_ filter: SessionConversationListFilter) throws -> Set<UUID> {
                Set(try persistence.listConversations(filter, limit: 10, cursor: nil).records.map(\.id))
            }
            #expect(try ids(.init(workspace: WorkspaceRef(deviceId: "laptop", root: "/code/app"))) == [first.id])
            #expect(try ids(.init(projectID: "example.test/app")) == [first.id, second.id])

            var patch = SessionConversationUpdatePatch()
            patch.workspace = .set(desktop)
            _ = try persistence.updateSessionConversation(conversationID: third.id, patch: patch, expectedRevision: nil)
            patch.workspace = .set(nil)
            _ = try persistence.updateSessionConversation(conversationID: first.id, patch: patch, expectedRevision: nil)
            #expect(try persistence.catalogConversation(id: third.id)?.workspace == desktop)
            #expect(try persistence.catalogConversation(id: first.id)?.workspace == nil)
        }
    }
}
