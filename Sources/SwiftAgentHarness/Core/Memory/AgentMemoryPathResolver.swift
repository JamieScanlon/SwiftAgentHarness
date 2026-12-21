import Foundation

enum MemoryConfigHome {
    static func resolve(fileManager: FileManager = .default) -> URL {
        HarnessHostPaths.applicationSupportDirectory(fileManager: fileManager)
    }

    static func userSettingsURL(fileManager: FileManager = .default) -> URL {
        HarnessHostPaths.userSettingsURL(fileManager: fileManager)
    }
}

enum AgentMemoryPathResolver {
    static let overrideEnvKey = "SAH_MEMORY_PATH_OVERRIDE"

    static func resolveMemoryDirectory(
        projectKey: String,
        ownerAccountID: UUID? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        fileManager: FileManager = .default
    ) throws -> URL {
        if tenancyPolicy.requireAuthenticatedOwnerOnMutations, ownerAccountID == nil {
            throw MemoryPathValidationError.ownerAccountIDRequiredUnderStrictTenancy
        }
        if let override = HarnessEnvironmentOverride.string(overrideEnvKey),
           !override.isEmpty {
            return try validateAbsoluteDirectory((override as NSString).expandingTildeInPath, fileManager: fileManager)
        }
        if let fromSettings = readTrustedAutoMemoryDirectory(fileManager: fileManager) {
            return try validateAbsoluteDirectory(fromSettings, fileManager: fileManager)
        }
        var base = MemoryConfigHome.resolve(fileManager: fileManager)
        if tenancyPolicy.requireAuthenticatedOwnerOnMutations, let ownerAccountID {
            base = base
                .appendingPathComponent("owners", isDirectory: true)
                .appendingPathComponent(ownerSegment(ownerAccountID), isDirectory: true)
        }
        let dir = base
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(projectKey, isDirectory: true)
            .appendingPathComponent("memory", isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func resolveUserMemoryDirectory(
        ownerAccountID: UUID? = nil,
        tenancyPolicy: TenancyPolicySettings = .disabled,
        fileManager: FileManager = .default
    ) throws -> URL {
        if tenancyPolicy.requireAuthenticatedOwnerOnMutations, ownerAccountID == nil {
            throw MemoryPathValidationError.ownerAccountIDRequiredUnderStrictTenancy
        }
        var base = MemoryConfigHome.resolve(fileManager: fileManager)
        if tenancyPolicy.requireAuthenticatedOwnerOnMutations, let ownerAccountID {
            base = base
                .appendingPathComponent("owners", isDirectory: true)
                .appendingPathComponent(ownerSegment(ownerAccountID), isDirectory: true)
        }
        let dir = base
            .appendingPathComponent("memory", isDirectory: true)
            .appendingPathComponent("user", isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func ownerSegment(_ ownerAccountID: UUID) -> String {
        ownerAccountID.uuidString.lowercased()
    }

    /// Names a folder after a path. Used where no project id can be worked out, and to find folders named this way before.
    static func pathKey(canonicalGitRoot: String?, cwd: String) -> String {
        let basis = canonicalGitRoot ?? cwd
        let normalized = (basis as NSString).standardizingPath
        let slug = normalized
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "_")
        let hash = MemoryPathHashing.sha1Prefix(normalized)
        return "\(slug)-\(hash)"
    }

    static func validateAbsoluteDirectory(_ path: String, fileManager: FileManager) throws -> URL {
        if path.contains("\0") { throw MemoryPathValidationError.nullByte }
        if path.hasPrefix("\\\\") { throw MemoryPathValidationError.uncPath }
        if path.hasPrefix("~/.") || path.hasPrefix("~/..") { throw MemoryPathValidationError.unsafeTildeExpansion }
        if !path.hasPrefix("/") { throw MemoryPathValidationError.relativePath }
        let normalized = (path as NSString).standardizingPath
        if normalized == "/" || normalized == "/private" || normalized == "/System" {
            throw MemoryPathValidationError.rootOrNearRoot
        }
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: normalized, isDirectory: &isDir) {
            guard isDir.boolValue else { throw MemoryPathValidationError.invalidPath("not a directory") }
        } else {
            try fileManager.createDirectory(atPath: normalized, withIntermediateDirectories: true)
        }
        return URL(fileURLWithPath: normalized, isDirectory: true)
    }

    static func isPathInsideMemoryDirectory(_ path: String, memoryDirectory: URL) -> Bool {
        WorkspacePathPolicy.isPathInsideRoot(path, root: memoryDirectory.standardizedFileURL.path)
    }

    static func isPathInsideAnyMemoryDirectory(
        _ path: String,
        projectMemoryDirectory: URL,
        userMemoryDirectory: URL?
    ) -> Bool {
        if isPathInsideMemoryDirectory(path, memoryDirectory: projectMemoryDirectory) {
            return true
        }
        if let userMemoryDirectory,
           isPathInsideMemoryDirectory(path, memoryDirectory: userMemoryDirectory) {
            return true
        }
        return false
    }

    private static func readTrustedAutoMemoryDirectory(fileManager: FileManager) -> String? {
        let url = MemoryConfigHome.userSettingsURL(fileManager: fileManager)
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = json["autoMemoryDirectory"] as? String,
              !value.isEmpty else { return nil }
        return (value as NSString).expandingTildeInPath
    }
}

enum MemoryPathHashing {
    static func sha1Prefix(_ input: String) -> String {
        let hash = input.utf8.reduce(into: UInt64(5381)) { acc, byte in
            acc = ((acc << 5) &+ acc) &+ UInt64(byte)
        }
        return String(format: "%012llx", hash & 0xFFFFFFFFFFFF)
    }
}
