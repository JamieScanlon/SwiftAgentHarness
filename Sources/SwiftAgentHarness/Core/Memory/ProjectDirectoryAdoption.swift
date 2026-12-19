import CryptoKit
import Foundation
import Logging

/// Moves a project's folder from the name it had when folders were named after paths.
///
/// Two checkouts of one project used to have a folder each, so the new folder may already hold files. Nothing is
/// overwritten or dropped: indexes and logs are joined, and any other file that differs is kept under a new name.
enum ProjectDirectoryAdoption {
    private static let lock = NSLock()

    static func adopt(
        legacyKey: String,
        into key: String,
        configHome: URL,
        fileManager: FileManager = .default,
        logger: Logger? = nil
    ) {
        guard legacyKey != key else { return }
        lock.lock()
        defer { lock.unlock() }
        let owners = configHome.appendingPathComponent("owners", isDirectory: true)
        let ownerBases = (try? fileManager.contentsOfDirectory(at: owners, includingPropertiesForKeys: nil)) ?? []
        for base in [configHome] + ownerBases {
            let projects = base.appendingPathComponent("projects", isDirectory: true)
            let old = projects.appendingPathComponent(legacyKey, isDirectory: true)
            guard fileManager.fileExists(atPath: old.path) else { continue }
            let new = projects.appendingPathComponent(key, isDirectory: true)
            do {
                if fileManager.fileExists(atPath: new.path) {
                    try merge(old, into: new, legacyKey: legacyKey, fileManager: fileManager)
                } else {
                    try fileManager.moveItem(at: old, to: new)
                }
            } catch {
                logger?.error("[ProjectDirectoryAdoption] \(old.lastPathComponent) was not fully moved: \(error)")
            }
        }
    }

    private static func merge(_ old: URL, into new: URL, legacyKey: String, fileManager: FileManager) throws {
        let suffix = SHA256.hash(data: Data(legacyKey.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        var renamed: [String: String] = [:]
        // Indexes go last, because their links follow the files that had to be renamed.
        let files = try regularFiles(in: old, fileManager: fileManager).sorted {
            (isIndex($0) ? 1 : 0, $0) < (isIndex($1) ? 1 : 0, $1)
        }
        for relative in files {
            let source = old.appendingPathComponent(relative)
            let target = new.appendingPathComponent(relative)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: target.path), !isIndex(relative) {
                try fileManager.moveItem(at: source, to: target)
            } else if isIndex(relative) || relative.hasSuffix(".jsonl") {
                try joinLines(of: source, onto: target, renamed: isIndex(relative) ? renamed : [:], fileManager: fileManager)
                try fileManager.removeItem(at: source)
            } else if fileManager.contentsEqual(atPath: source.path, andPath: target.path) {
                try fileManager.removeItem(at: source)
            } else if relative.hasSuffix(".md") {
                let name = "\(source.deletingPathExtension().lastPathComponent)-\(suffix).md"
                try fileManager.moveItem(at: source, to: target.deletingLastPathComponent().appendingPathComponent(name))
                renamed[source.lastPathComponent] = name
            } else {
                let kept = new.appendingPathComponent("imported/\(legacyKey)/\(relative)")
                try fileManager.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fileManager.moveItem(at: source, to: kept)
            }
        }
        if try regularFiles(in: old, fileManager: fileManager).isEmpty {
            try fileManager.removeItem(at: old)
        }
    }

    private static func isIndex(_ relative: String) -> Bool {
        (relative as NSString).lastPathComponent == "MEMORY.md"
    }

    private static func joinLines(
        of source: URL,
        onto target: URL,
        renamed: [String: String],
        fileManager: FileManager
    ) throws {
        var incoming = try String(contentsOf: source, encoding: .utf8)
        for (from, to) in renamed {
            incoming = incoming.replacingOccurrences(of: "(\(from))", with: "(\(to))")
        }
        guard fileManager.fileExists(atPath: target.path) else {
            return try incoming.write(to: target, atomically: true, encoding: .utf8)
        }
        var existing = try String(contentsOf: target, encoding: .utf8)
        let present = Set(existing.split(separator: "\n"))
        let added = incoming.split(separator: "\n").filter { !present.contains($0) }
        guard !added.isEmpty else { return }
        if !existing.isEmpty, !existing.hasSuffix("\n") { existing += "\n" }
        existing += added.joined(separator: "\n") + "\n"
        try existing.write(to: target, atomically: true, encoding: .utf8)
    }

    private static func regularFiles(in directory: URL, fileManager: FileManager) throws -> [String] {
        try fileManager.subpathsOfDirectory(atPath: directory.path).filter { relative in
            var isDirectory: ObjCBool = false
            let path = directory.appendingPathComponent(relative).path
            return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    }
}
