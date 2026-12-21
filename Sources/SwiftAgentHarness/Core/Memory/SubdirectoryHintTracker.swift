import Foundation

actor SubdirectoryHintTracker {
    private var visitedDirectories = Set<String>()

    /// - Parameter root: What relative paths are relative to. Without it they are passed over, because the process's own
    ///   directory has nothing to do with the conversation.
    func appendHintsIfNeeded(
        toolName: String,
        toolArgumentsJSON: String?,
        toolResultContent: String,
        root: String? = nil,
        fileManager: FileManager = .default
    ) -> String {
        let files = newInstructionFiles(toolName: toolName, toolArgumentsJSON: toolArgumentsJSON, root: root, fileManager: fileManager)
        return Self.appending(files, to: toolResultContent)
    }

    /// Adds the files that pass the content scan.
    static func appending(_ files: [(path: String, content: String)], to toolResultContent: String) -> String {
        let hints = files.filter { ProjectInstructionContentScanner.scan($0.content).isClean }.map { file in
            """
[Subdirectory instruction hint from \(file.path)]
\(ProjectInstructionLoader.truncateIfNeeded(file.content, path: file.path))
"""
        }
        guard !hints.isEmpty else { return toolResultContent }
        return toolResultContent + "\n\n" + hints.joined(separator: "\n\n")
    }

    /// The instruction files in directories this call is the first to touch.
    func newInstructionFiles(
        toolName: String,
        toolArgumentsJSON: String?,
        root: String?,
        fileManager: FileManager = .default
    ) -> [(path: String, content: String)] {
        guard isPathObservingTool(toolName) else { return [] }
        var files: [(path: String, content: String)] = []
        for named in extractPaths(from: toolArgumentsJSON) {
            guard let path = named.hasPrefix("/") ? named : root.map({ ($0 as NSString).appendingPathComponent(named) }) else { continue }
            let directory = pathIsDirectory(path, fileManager: fileManager)
                ? path
                : (path as NSString).deletingLastPathComponent
            let normalized = (directory as NSString).standardizingPath
            guard !normalized.isEmpty, normalized != "/" else { continue }
            guard !visitedDirectories.contains(normalized) else { continue }
            visitedDirectories.insert(normalized)
            let discovered = ProjectInstructionDiscovery.discoverInDirectory(normalized, fileManager: fileManager)
            for filePath in discovered {
                guard let content = try? String(contentsOfFile: filePath, encoding: .utf8) else { continue }
                files.append((filePath, content))
            }
        }
        return files
    }

    func reset() {
        visitedDirectories.removeAll()
    }

    private func isPathObservingTool(_ name: String) -> Bool {
        switch name {
        case "read_file", "write_file", "edit_file", "glob", "grep", "bash":
            return true
        default:
            return false
        }
    }

    private func pathIsDirectory(_ path: String, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private func extractPaths(from json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var paths: [String] = []
        for key in ["file_path", "path", "directory", "target_directory", "pattern"] {
            if let value = object[key] as? String, !value.isEmpty { paths.append(value) }
        }
        if let command = object["command"] as? String {
            paths.append(contentsOf: tokenizePaths(from: command))
        }
        return paths
    }

    private func tokenizePaths(from command: String) -> [String] {
        command.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { $0.hasPrefix("/") || $0.hasPrefix(".") || $0.contains("/") }
    }
}
