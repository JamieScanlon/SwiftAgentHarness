import Foundation
import Testing
@testable import SwiftAgentHarness

@Suite("Project identity")
struct ProjectIdentityTests {
    @Test("Every way of writing a remote names the same project", arguments: [
        "https://github.com/Owner/repo.git",
        "https://user:secret@GitHub.com/Owner/repo",
        "git@github.com:Owner/repo.git",
        "ssh://git@github.com:22/Owner/repo.git/",
        "git://github.com/Owner/repo",
    ])
    func remotesNormalize(url: String) {
        #expect(ProjectIdentity.normalizedRemoteURL(url) == "github.com/Owner/repo")
    }

    @Test("A port that isn't the default is part of the name")
    func otherPorts() {
        #expect(ProjectIdentity.normalizedRemoteURL("https://git.example.test:8443/a/b.git") == "git.example.test:8443/a/b")
    }

    @Test("A remote that is a path on disk names nothing", arguments: [
        "/srv/git/repo.git", "../repo", "~/repo", "file:///srv/git/repo.git", "", "https://host-only.test",
    ])
    func localRemotes(url: String) {
        #expect(ProjectIdentity.normalizedRemoteURL(url) == nil)
    }

    @Test("Directory names are safe and differ when only the case of an id differs")
    func directoryKeys() {
        let upper = ProjectIdentity.directoryKey(forProjectID: "github.com/Owner/repo")
        let lower = ProjectIdentity.directoryKey(forProjectID: "github.com/owner/repo")
        #expect(upper.lowercased() != lower.lowercased())
        #expect(upper.hasPrefix("github.com-Owner-repo-"))
        let hostile = ProjectIdentity.directoryKey(forProjectID: "../../etc")
        #expect(!hostile.contains("/") && !hostile.hasPrefix("."))
    }

    #if os(macOS) || os(Linux)
    @Test("A repository is named by its remote, and its worktrees share the name")
    func worktreesShare() throws {
        let repo = try GitFixture()
        defer { repo.remove() }
        try repo.commit("first")
        try repo.git("remote", "add", "upstream", "https://example.test/fork/app.git")
        try repo.git("remote", "add", "origin", "git@example.test:team/app.git")
        let worktree = repo.base.appendingPathComponent("linked").path
        try repo.git("worktree", "add", "-q", "-b", "side", worktree)

        let main = ProjectIdentity.checkout(at: repo.root.path)
        let linked = ProjectIdentity.checkout(at: worktree)
        #expect(linked == main)
        #expect(ProjectIdentity.derive(from: linked) == .init(id: "example.test/team/app", source: .remote))
    }

    @Test("Without a usable remote, the root commit names it, from any folder inside")
    func rootCommit() throws {
        let repo = try GitFixture()
        defer { repo.remove() }
        try repo.commit("first")
        let first = try repo.git("rev-parse", "HEAD")
        try repo.commit("second")
        try repo.git("remote", "add", "origin", repo.base.path)
        let folder = repo.root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        #expect(ProjectIdentity.derive(from: ProjectIdentity.checkout(at: folder.path)) == .init(id: first, source: .rootCommit))
    }

    @Test("A shallow clone isn't named by the commit it was cut at")
    func shallowClone() throws {
        let repo = try GitFixture()
        defer { repo.remove() }
        try repo.commit("first")
        try repo.commit("second")
        let clone = repo.base.appendingPathComponent("clone").path
        try repo.git("clone", "-q", "--depth", "1", "file://\(repo.root.path)", clone)
        let checkout = ProjectIdentity.checkout(at: clone)
        #expect(checkout.isShallow)
        #expect(ProjectIdentity.derive(from: checkout) == nil)
    }
    #endif

    @Test("A folder that isn't a repository has no id of its own")
    func plainFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let checkout = ProjectIdentity.checkout(at: folder.path)
        #expect(!checkout.isGit)
        #expect(ProjectIdentity.derive(from: checkout) == nil)
        #expect(ProjectIdentity.mint() != ProjectIdentity.mint())
    }
}

#if os(macOS) || os(Linux)
/// A throwaway repository that ignores the machine's own git configuration.
struct GitFixture {
    let base: URL
    let root: URL

    init() throws {
        base = URL(fileURLWithPath: ProjectIdentity.canonicalPath(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("git-fixture-\(UUID().uuidString)")
        root = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q")
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    func commit(_ message: String) throws {
        try git("commit", "-q", "--allow-empty", "-m", message)
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=Test", "-c", "user.email=test@example.test",
                             "-c", "commit.gpgsign=false"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"]
        ) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
