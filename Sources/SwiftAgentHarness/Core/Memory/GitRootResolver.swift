import Foundation

enum GitRootResolver {
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [String: String?] = [:]

    static func canonicalGitRoot(for cwd: String, fileManager: FileManager = .default) -> String? {
        let normalized = (cwd as NSString).standardizingPath
        cacheLock.lock()
        if let cached = cache[normalized] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let resolved = resolveGitRoot(for: normalized, fileManager: fileManager)
        cacheLock.lock()
        cache[normalized] = resolved
        cacheLock.unlock()
        return resolved
    }

    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    private static func resolveGitRoot(for cwd: String, fileManager: FileManager) -> String? {
        GitCommand.output(["rev-parse", "--show-toplevel"], in: cwd, fileManager: fileManager)
            .map { ($0 as NSString).standardizingPath }
    }

    static func isInsideCanonicalGitRoot(path: String, canonicalRoot: String) -> Bool {
        let normalizedPath = (path as NSString).standardizingPath
        let normalizedRoot = (canonicalRoot as NSString).standardizingPath
        return normalizedPath == normalizedRoot || normalizedPath.hasPrefix(normalizedRoot + "/")
    }
}
