import Foundation
import Testing

@Suite("Harness workspace ambient fallback invariants (LS2)")
struct HarnessWorkspaceAmbientFallbackInvariantTests {
    private static let repositoryRoot: URL = {
        let fileURL = URL(fileURLWithPath: #filePath)
        return fileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }()

    private static let sourcesRoot = repositoryRoot.appendingPathComponent("Sources/SwiftAgentHarness")

    /// Each of these uses the process's directory only when the host's policy allows it.
    private static let allowedRelativePaths: Set<String> = [
        "Core/ContextEngine/DefaultContextEngine.swift",
        "Core/ConversationManager/HarnessRuntimeSession.swift",
        "Core/ConversationManager/HarnessWorkspaceResolver.swift",
    ]

    @Test("the process's own directory is only looked up behind the workspace policy")
    func ambientLookupInventory() throws {
        #expect(try Self.findViolations(pattern: "ambientIfKnown(") == [])
    }

    private static func findViolations(pattern: String) throws -> [String] {
        let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: nil
        )
        var violations: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let relative = url.path.replacingOccurrences(of: sourcesRoot.path + "/", with: "")
            if allowedRelativePaths.contains(relative) { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(pattern) {
                violations.append(relative)
            }
        }
        return violations.sorted()
    }
}
