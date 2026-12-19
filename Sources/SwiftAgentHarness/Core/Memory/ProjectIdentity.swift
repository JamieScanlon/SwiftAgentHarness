import CryptoKit
import Foundation

/// Names a project the same way on every machine that has a copy of it.
enum ProjectIdentity {
    /// How a project id was decided.
    enum Source: String, Sendable, Codable {
        case remote
        case rootCommit = "root-commit"
        case minted
        /// Reported by the device that holds the checkout.
        case device
        /// Set by the user, to separate two projects that would otherwise share an id.
        case user
    }

    struct Derived: Sendable, Equatable {
        let id: String
        let source: Source
    }

    /// A workspace path resolved to the checkout that holds it.
    struct Checkout: Sendable, Equatable {
        /// The main repository's root for a git checkout, linked worktrees included, and the path itself otherwise.
        let projectRoot: String
        let isGit: Bool
        let isShallow: Bool
    }

    // MARK: - Finding the checkout

    static func checkout(at path: String, fileManager: FileManager = .default) -> Checkout {
        let root = canonicalPath(path)
        guard let output = GitCommand.output(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--is-shallow-repository"],
            in: root,
            fileManager: fileManager
        ) else {
            return Checkout(projectRoot: root, isGit: false, isShallow: false)
        }
        let lines = output.split(separator: "\n").map(String.init)
        guard lines.count == 3 else { return Checkout(projectRoot: root, isGit: false, isShallow: false) }
        // A linked worktree's common directory is the main repository's `.git`. A submodule's isn't named `.git`,
        // and a submodule is a project of its own.
        let commonDirectory = lines[1] as NSString
        let projectRoot = commonDirectory.lastPathComponent == ".git" ? commonDirectory.deletingLastPathComponent : lines[0]
        return Checkout(projectRoot: canonicalPath(projectRoot), isGit: true, isShallow: lines[2] == "true")
    }

    static func canonicalPath(_ path: String) -> String {
        ((path as NSString).expandingTildeInPath as NSString).resolvingSymlinksInPath
    }

    // MARK: - Deriving the id

    /// The id that follows from the repository itself: its primary remote, else its root commit.
    static func derive(from checkout: Checkout, fileManager: FileManager = .default) -> Derived? {
        guard checkout.isGit else { return nil }
        if let url = primaryRemoteURL(in: checkout.projectRoot, fileManager: fileManager),
           let id = normalizedRemoteURL(url) {
            return Derived(id: id, source: .remote)
        }
        // The oldest commit a shallow clone can see is where the clone was cut, which differs between clones.
        guard !checkout.isShallow,
              let roots = GitCommand.output(
                  ["rev-list", "--max-parents=0", "HEAD"],
                  in: checkout.projectRoot,
                  fileManager: fileManager
              ),
              let oldest = roots.split(separator: "\n").last else { return nil }
        return Derived(id: String(oldest), source: .rootCommit)
    }

    static func mint() -> String {
        "project-\(UUID().uuidString.lowercased())"
    }

    private static func primaryRemoteURL(in root: String, fileManager: FileManager) -> String? {
        guard let names = GitCommand.output(["remote"], in: root, fileManager: fileManager)?
            .split(separator: "\n").map(String.init), let first = names.first else { return nil }
        let name = names.contains("origin") ? "origin" : first
        return GitCommand.output(["config", "--get", "remote.\(name).url"], in: root, fileManager: fileManager)
    }

    /// `host/path` with the scheme, credentials, default port and `.git` suffix removed and the host lowercased.
    ///
    /// Returns `nil` for a remote that is a path on disk, because that only names the project on one machine.
    static func normalizedRemoteURL(_ raw: String) -> String? {
        var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return nil }
        var scheme: String?
        if let separator = rest.range(of: "://") {
            scheme = rest[..<separator.lowerBound].lowercased()
            rest = String(rest[separator.upperBound...])
        } else if !rest.hasPrefix("/"), !rest.hasPrefix("."), !rest.hasPrefix("~"),
                  let colon = rest.firstIndex(of: ":"),
                  !rest[..<colon].contains("/") {
            // The short form ssh accepts: user@host:path.
            rest = String(rest[..<colon]) + "/" + rest[rest.index(after: colon)...].drop { $0 == "/" }
            scheme = "ssh"
        }
        guard let scheme, scheme != "file" else { return nil }
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) { rest = String(rest[..<cut]) }
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var host = String(rest[..<slash])
        var path = rest[rest.index(after: slash)...].split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        host = host.lowercased()
        let defaultPorts = ["ssh": ":22", "https": ":443", "http": ":80", "git": ":9418"]
        if let port = defaultPorts[scheme], host.hasSuffix(port) { host.removeLast(port.count) }
        if path.lowercased().hasSuffix(".git") { path.removeLast(4) }
        guard !host.isEmpty, !path.isEmpty else { return nil }
        return "\(host)/\(path)"
    }

    // MARK: - Directory names

    /// The name of the project's directory under `projects/`. Two ids never share one, even where file names ignore case.
    static func directoryKey(forProjectID id: String) -> String {
        let slug = String(id.map { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "." || character == "_")
                ? character : "-"
        }.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        let digest = SHA256.hash(data: Data(id.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return slug.isEmpty ? digest : "\(slug)-\(digest)"
    }

    /// The directory name for a path on this machine whose project id may not be recorded yet.
    static func directoryKey(projectID: String?, gatewayPath: String, fileManager: FileManager = .default) -> String {
        if let projectID { return directoryKey(forProjectID: projectID) }
        if let derived = derive(from: checkout(at: gatewayPath, fileManager: fileManager), fileManager: fileManager) {
            return directoryKey(forProjectID: derived.id)
        }
        return AgentMemoryPathResolver.pathKey(
            canonicalGitRoot: GitRootResolver.canonicalGitRoot(for: gatewayPath, fileManager: fileManager),
            cwd: gatewayPath
        )
    }
}

extension WorkspaceRef {
    /// The name of this workspace's directory under `projects/`.
    var projectDirectoryKey: String {
        if let gatewayRoot { return ProjectIdentity.directoryKey(projectID: projectId, gatewayPath: gatewayRoot) }
        return ProjectIdentity.directoryKey(forProjectID: projectId ?? "\(deviceId):\(root)")
    }
}
