import Foundation
import Testing
@testable import SwiftAgentHarness

@Suite("Project registry")
struct ProjectRegistryTests {
    private struct Fixture {
        let base = URL(fileURLWithPath: ProjectIdentity.canonicalPath(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("projects-\(UUID().uuidString)")
        let persistence = InMemoryHarnessSessionPersistence()
        var configHome: URL { base.appendingPathComponent("config") }
        var registry: ProjectRegistry { ProjectRegistry(persistence: persistence, configHome: configHome) }

        func folder(_ name: String) throws -> String {
            let url = base.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url.path
        }

        func write(_ text: String, _ path: String) throws {
            let url = configHome.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        func read(_ path: String) -> String? {
            try? String(contentsOf: configHome.appendingPathComponent(path), encoding: .utf8)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    @Test("A folder without a repository gets one id and keeps it")
    func mintedOnce() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let a = try fixture.folder("a"), b = try fixture.folder("b")
        let first = fixture.registry.attach(.gateway(root: a + "/"))
        #expect(first.root == a)
        #expect(first.projectId != nil)
        #expect(fixture.registry.attach(.gateway(root: a)) == first)
        #expect(fixture.registry.attach(.gateway(root: b)).projectId != first.projectId)
        #expect(try fixture.persistence.projectLocations().map(\.source) == [.minted, .minted])
    }

    @Test("Another device's workspace uses the id it reported, or one of its own")
    func otherDevices() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let reported = WorkspaceRef(deviceId: "laptop", root: "/code/app", projectId: "example.test/app")
        #expect(fixture.registry.attach(reported) == reported)
        // Known from before, so it doesn't have to be reported again.
        #expect(fixture.registry.attach(WorkspaceRef(deviceId: "laptop", root: "/code/app")) == reported)
        // Nothing is made up for a workspace whose device can't be asked.
        #expect(fixture.registry.attach(WorkspaceRef(deviceId: "desktop", root: "/code/app")).projectId == nil)
    }

    @Test("What a device says about a checkout names the project, for its worktrees too, and takes over earlier memory")
    func deviceCheckout() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let workspace = WorkspaceRef(deviceId: "laptop", root: "/code/side")
        try fixture.write("early", "projects/\(workspace.projectDirectoryKey)/memory/note.md")
        let main = DeviceCheckout(projectRoot: "/code/app", projectId: "example.test/app")
        let attached = fixture.registry.attach(workspace, checkout: main)
        #expect(attached.projectId == "example.test/app" && attached.root == "/code/side")
        #expect(fixture.read("projects/\(attached.projectDirectoryKey)/memory/note.md") == "early")
        #expect(fixture.registry.attach(WorkspaceRef(deviceId: "laptop", root: "/code/app")).projectId == "example.test/app")
        // A folder without a repository still gets an id of its own once the device has been asked.
        let plain = DeviceCheckout(projectRoot: "/notes", projectId: nil)
        let notes = fixture.registry.attach(WorkspaceRef(deviceId: "laptop", root: "/notes"), checkout: plain)
        #expect(notes.projectId?.hasPrefix("project-") == true)
        #expect(fixture.registry.attach(WorkspaceRef(deviceId: "laptop", root: "/notes"), checkout: plain) == notes)
    }

    @Test("An id the user chose replaces the one that was worked out")
    func userChoice() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let path = try fixture.folder("a")
        _ = fixture.registry.attach(.gateway(root: path))
        _ = try fixture.registry.assign(projectID: "mine", deviceID: WorkspaceRef.gatewayDeviceID, root: path)
        #expect(fixture.registry.attach(.gateway(root: path)).projectId == "mine")
        #expect(try fixture.persistence.projectLocations().count == 1)
    }

    @Test("The memory command finds the folder a running Gateway uses, and records nothing itself")
    func commandLineLookup() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let path = try fixture.folder("a"), unknown = try fixture.folder("unknown")
        let store = fixture.base.appendingPathComponent("sessions")
        let persistence = try LocalHarnessSessionPersistence(root: store, agentId: SessionPersistenceConfiguration.sessionAgentId)
        let attached = ProjectRegistry(persistence: persistence, configHome: fixture.configHome).attach(.gateway(root: path))
        #expect(try MemoryCLI.workspace(at: path + "/", sessionStoreRoot: store) == attached)
        #expect(try MemoryCLI.workspace(at: unknown, sessionStoreRoot: store) == .gateway(root: unknown))
        #expect(try MemoryCLI.workspace(at: path, sessionStoreRoot: nil) == .gateway(root: path))
        #expect(try persistence.projectLocations().map(\.root) == [path])
    }

    #if os(macOS) || os(Linux)
    @Test("Clones and worktrees share an id, which survives a renamed remote")
    func clonesShare() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let one = try GitFixture(), two = try GitFixture()
        defer { one.remove(); two.remove() }
        for repo in [one, two] {
            try repo.commit("first")
            try repo.git("remote", "add", "origin", "https://example.test/team/app.git")
        }
        let worktree = one.base.appendingPathComponent("linked").path
        try one.git("worktree", "add", "-q", "-b", "side", worktree)
        let ids = [one.root.path, two.root.path, worktree].map { fixture.registry.attach(.gateway(root: $0)).projectId }
        #expect(ids == Array(repeating: "example.test/team/app", count: 3))

        try one.git("remote", "set-url", "origin", "https://example.test/team/renamed.git")
        #expect(fixture.registry.attach(.gateway(root: one.root.path)).projectId == "example.test/team/app")
        // The worktree isn't a location of its own.
        #expect(try Set(fixture.persistence.projectLocations().map(\.root)) == [one.root.path, two.root.path])
    }

    @Test("Folders named after paths are joined under the project without losing a file")
    func adoptsOldFolders() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let one = try GitFixture(), two = try GitFixture()
        defer { one.remove(); two.remove() }
        let owner = "owners/\(UUID().uuidString.lowercased())/"
        for (repo, name) in [(one, "one"), (two, "two")] {
            try repo.git("remote", "add", "origin", "https://example.test/team/app.git")
            let key = AgentMemoryPathResolver.pathKey(canonicalGitRoot: repo.root.path, cwd: repo.root.path)
            let memory = "projects/\(key)/memory/"
            try fixture.write("- [Shared](shared.md)\n- [Topic](topic.md) from \(name)\n", memory + "MEMORY.md")
            try fixture.write("same", memory + "shared.md")
            try fixture.write("topic from \(name)", memory + "topic.md")
            try fixture.write("only \(name)", memory + "\(name).md")
            try fixture.write("{\"from\":\"\(name)\"}\n", "projects/\(key)/skill-workshop/proposals.jsonl")
            try fixture.write("state \(name)", memory + ".state/data.json")
            try fixture.write("owner \(name)", owner + "projects/\(key)/memory/\(name).md")
            _ = fixture.registry.attach(.gateway(root: repo.root.path))
        }

        let key = ProjectIdentity.directoryKey(forProjectID: "example.test/team/app")
        let projects = try FileManager.default.contentsOfDirectory(atPath: fixture.configHome.appendingPathComponent("projects").path)
        #expect(projects == [key])
        let memory = "projects/\(key)/memory/"
        #expect(fixture.read(memory + "topic.md") == "topic from one")
        #expect(fixture.read(memory + "one.md") == "only one")
        #expect(fixture.read(memory + "two.md") == "only two")
        #expect(fixture.read(memory + "shared.md") == "same")
        let index = try #require(fixture.read(memory + "MEMORY.md"))
        #expect(index.components(separatedBy: "[Shared](shared.md)").count == 2)
        #expect(index.contains("(topic.md) from one"))
        // The second topic was renamed, and the index entry that came with it points at the new name.
        let renamed = try #require(index.split(separator: "\n").first { $0.hasSuffix("from two") })
        let name = try #require(renamed.split(whereSeparator: { "()".contains($0) }).dropFirst().first)
        #expect(name != "topic.md")
        #expect(fixture.read(memory + name) == "topic from two")
        #expect(fixture.read("projects/\(key)/skill-workshop/proposals.jsonl") == "{\"from\":\"one\"}\n{\"from\":\"two\"}\n")
        #expect(fixture.read(memory + ".state/data.json") == "state one")
        let kept = try FileManager.default.subpathsOfDirectory(
            atPath: fixture.configHome.appendingPathComponent("projects/\(key)/imported").path
        )
        #expect(kept.contains { $0.hasSuffix("memory/.state/data.json") })
        #expect(fixture.read(owner + memory + "one.md") == "owner one")
        #expect(fixture.read(owner + memory + "two.md") == "owner two")
    }
    #endif
}
