import Foundation

enum ProjectInstructionLoader {
    static let maxFileBytes = 40_960
    private static let headFraction = 0.7

    struct LoadedInstructions: Sendable {
        let text: String
        let loadedPaths: [String]
        let blockedPaths: [(path: String, threats: [String])]
    }

    /// - Parameter device: The project's files as the device that holds them sent them. Used in place of `cwd`.
    static func load(
        cwd: String?,
        canonicalGitRoot: String?,
        managedPath: String?,
        userConfigDir: URL,
        device: DeviceWorkspaces.Instructions? = nil,
        fileManager: FileManager = .default
    ) -> LoadedInstructions {
        var discovered = ProjectInstructionDiscovery.discoverFiles(
            cwd: device == nil ? cwd : nil,
            canonicalGitRoot: canonicalGitRoot,
            managedPath: managedPath,
            userConfigDir: userConfigDir,
            fileManager: fileManager
        )
        var sent: [String: String] = [:]
        for file in device?.files ?? [] {
            sent[file.path] = file.content
            discovered.append(ProjectInstructionFile(
                path: file.path, layer: file.scope == .local ? .local : .project, isLocal: file.scope == .local
            ))
        }
        if device != nil { discovered.sort { ($0.layer, $0.path) < ($1.layer, $1.path) } }
        let projectAndLocal = discovered.filter { $0.layer == .project || $0.layer == .local }
        let outer = discovered.filter { $0.layer == .managed || $0.layer == .user }
        let reversedProject = projectAndLocal.reversed()
        let ordered = outer + reversedProject

        var parts: [String] = [ProjectInstructionDiscovery.instructionFramingHeader]
        var loadedPaths: [String] = []
        var blocked: [(path: String, threats: [String])] = []
        var notes: [String] = []
        if let device, device.isMissing {
            notes.append("\(device.deviceName) holds this workspace and hasn't been reached yet, so its project instructions aren't shown.")
        } else if let device, let staleSince = device.staleSince {
            notes.append("\(device.deviceName) holds this workspace and is offline. Its project instructions below were read at \(staleSince.ISO8601Format()) and may be out of date.")
        }
        parts += notes

        for file in ordered {
            let isRemote = device != nil && file.layer >= .project
            guard let raw = isRemote ? sent[file.path] : try? String(contentsOfFile: file.path, encoding: .utf8) else { continue }
            let scan = ProjectInstructionContentScanner.scan(raw)
            if !scan.isClean {
                blocked.append((file.path, scan.matchedThreatIDs))
                continue
            }
            // A device truncates before it sends, which adds a line to the limit.
            let truncated = isRemote && raw.utf8.count <= maxFileBytes + 1024 ? raw : truncateIfNeeded(raw, path: file.path)
            parts.append("<!-- \(file.path) -->\n\(truncated)")
            loadedPaths.append(file.path)
        }
        let text = parts.count > 1 ? parts.joined(separator: "\n\n") : ""
        return LoadedInstructions(text: text, loadedPaths: loadedPaths, blockedPaths: blocked)
    }

    static func truncateIfNeeded(_ content: String, path: String) -> String {
        let data = Data(content.utf8)
        guard data.count > maxFileBytes else { return content }
        let headBytes = Int(Double(maxFileBytes) * headFraction)
        let tailBytes = maxFileBytes - headBytes - 80
        let head = String(decoding: data.prefix(headBytes), as: UTF8.self)
        let tail = String(decoding: data.suffix(max(0, tailBytes)), as: UTF8.self)
        return """
\(head)

[... truncated \(path): \(data.count) bytes total; use file tools to read the remainder ...]

\(tail)
"""
    }
}
