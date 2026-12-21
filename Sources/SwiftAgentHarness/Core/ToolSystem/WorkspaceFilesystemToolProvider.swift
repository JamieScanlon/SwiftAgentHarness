import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

public struct WorkspaceFilesystemToolProvider: ToolProvider, ToolDescriptorHinting {
    public static let readFileToolName = "read_file"
    public static let writeFileToolName = "write_file"
    public static let editFileToolName = "edit_file"
    public static let globToolName = "glob"
    public static let grepToolName = "grep"
    public static let bashToolName = "bash"
    public static let processToolName = "process"
    public static let processSendKeysToolName = "process_send_keys"
    public static let bashSandboxAdapterTag = "execution.environment.adapter:tool-env.local.sandbox"

    static let filePathParameterDescription =
        "Workspace-relative path (preferred) or absolute path under the workspace. Paths are resolved from the workspace root, not the shell home. Do not prefix with ~ or $HOME; use MyProject/src/File.swift instead of ~/Projects/MyProject/...."

    static let grepPathParameterDescription =
        "Optional workspace-relative subdirectory to search (same path rules as file_path: no ~ or $HOME)."

    private let workspaceRoot: String
    private let execRuntime: ExecRuntimeService
    private let runtimeContext: ExecRuntimeContext
    private let perCallElevationModes: [String: ElevatedMode]
    private let elevatedAllowlist: ElevatedAllowlist
    private let resolveSenderIdentity: @Sendable () async -> ExecSenderIdentity
    private let onMemoryWrite: (@Sendable (String) async -> Void)?
    private let validatePreCompactionFlushWrite: (@Sendable (String, String?, String) async throws -> Void)?
    /// Approves writes inside a memory directory (`path`, prior content, new content); throws to decline.
    private let validateMemoryWrite: (@Sendable (String, String?, String) async throws -> Void)?
    /// Takes credentials out of what is written inside a memory directory.
    private let memoryScrubber: SecretScrubber
    private let logger: Logger?
    private let bashRunnerFactory: @Sendable (ExecRuntimeContext) -> any BashShellRunning
    private let grepForceInProcess: Bool
    private let sessionStoreRoot: URL?
    private let sessionAgentId: String
    private let conversationID: UUID?
    /// Where commands go that leave the sandbox; `nil` for this machine.
    private let escapePath: DeviceEscapePath?

    public var name: String { "WorkspaceFilesystem" }
    public var descriptorHintsByToolName: [String: ToolDescriptorHints] { Self.descriptorHints }
    static let descriptorHints: [String: ToolDescriptorHints] = {
        [
            Self.readFileToolName: ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable),
            Self.writeFileToolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly),
            Self.editFileToolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly),
            Self.globToolName: ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable),
            Self.grepToolName: ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable),
            Self.bashToolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly),
            Self.processToolName: ToolDescriptorHints(effectClass: .readOnly, parallelHint: .parallelizable),
            Self.processSendKeysToolName: ToolDescriptorHints(effectClass: .mutating, parallelHint: .serialOnly),
        ]
    }()

    public init(
        workspaceRoot: String,
        execRuntime: ExecRuntimeService,
        runtimeContext: ExecRuntimeContext,
        perCallElevationModes: [String: ElevatedMode] = [:],
        elevatedAllowlist: ElevatedAllowlist = .cliDefault,
        resolveSenderIdentity: @escaping @Sendable () async -> ExecSenderIdentity = { .cliDefault },
        onMemoryWrite: (@Sendable (String) async -> Void)? = nil,
        validatePreCompactionFlushWrite: (@Sendable (String, String?, String) async throws -> Void)? = nil,
        validateMemoryWrite: (@Sendable (String, String?, String) async throws -> Void)? = nil,
        logger: Logger? = nil,
        grepForceInProcess: Bool = false,
        sessionStoreRoot: URL? = SessionPersistenceConfiguration.sessionStoreRoot,
        sessionAgentId: String = SessionPersistenceConfiguration.sessionAgentId,
        conversationID: UUID? = nil
    ) {
        self.init(
            workspaceRoot: workspaceRoot,
            execRuntime: execRuntime,
            runtimeContext: runtimeContext,
            perCallElevationModes: perCallElevationModes,
            elevatedAllowlist: elevatedAllowlist,
            resolveSenderIdentity: resolveSenderIdentity,
            onMemoryWrite: onMemoryWrite,
            validatePreCompactionFlushWrite: validatePreCompactionFlushWrite,
            validateMemoryWrite: validateMemoryWrite,
            logger: logger,
            escapePath: nil,
            grepForceInProcess: grepForceInProcess,
            sessionStoreRoot: sessionStoreRoot,
            sessionAgentId: sessionAgentId,
            conversationID: conversationID
        )
    }

    init(
        workspaceRoot: String,
        execRuntime: ExecRuntimeService,
        runtimeContext: ExecRuntimeContext,
        perCallElevationModes: [String: ElevatedMode] = [:],
        elevatedAllowlist: ElevatedAllowlist = .cliDefault,
        resolveSenderIdentity: @escaping @Sendable () async -> ExecSenderIdentity = { .cliDefault },
        onMemoryWrite: (@Sendable (String) async -> Void)? = nil,
        validatePreCompactionFlushWrite: (@Sendable (String, String?, String) async throws -> Void)? = nil,
        validateMemoryWrite: (@Sendable (String, String?, String) async throws -> Void)? = nil,
        logger: Logger? = nil,
        memoryScrubber: SecretScrubber = .patternsOnly,
        bashRunnerFactory: (@Sendable (ExecRuntimeContext) -> any BashShellRunning)? = nil,
        escapePath: DeviceEscapePath?,
        grepForceInProcess: Bool = false,
        sessionStoreRoot: URL? = SessionPersistenceConfiguration.sessionStoreRoot,
        sessionAgentId: String = SessionPersistenceConfiguration.sessionAgentId,
        conversationID: UUID? = nil
    ) {
        self.workspaceRoot = FilesystemCanonicalPath.resolve(workspaceRoot)
        self.execRuntime = execRuntime
        self.runtimeContext = runtimeContext
        self.perCallElevationModes = perCallElevationModes
        self.elevatedAllowlist = elevatedAllowlist
        self.resolveSenderIdentity = resolveSenderIdentity
        self.onMemoryWrite = onMemoryWrite
        self.validatePreCompactionFlushWrite = validatePreCompactionFlushWrite
        self.validateMemoryWrite = validateMemoryWrite
        self.memoryScrubber = memoryScrubber
        self.logger = logger
        self.grepForceInProcess = grepForceInProcess
        self.sessionStoreRoot = sessionStoreRoot
        self.sessionAgentId = sessionAgentId
        self.conversationID = conversationID
        self.escapePath = escapePath
        self.bashRunnerFactory = bashRunnerFactory ?? { context in
            LocalSandboxBashExecutor(execRuntime: execRuntime, runtimeContext: context)
        }
    }

    public func availableTools() async -> [ToolDefinition] {
        guard let escapePath else { return Self.toolDefinitions }
        return Self.toolDefinitions.map { $0.name == Self.bashToolName ? Self.bashDefinition(escapingTo: escapePath, $0) : $0 }
    }

    static func bashDefinition(escapingTo device: DeviceEscapePath, _ definition: ToolDefinition) -> ToolDefinition {
        ToolDefinition(
            name: definition.name,
            description: definition.description,
            parameters: definition.parameters.map { parameter in
                guard parameter.name == "elevated" else { return parameter }
                return .init(
                    name: parameter.name,
                    description: "Run this command on \(device.deviceName) outside any sandbox (requires approval), in "
                        + "\(device.directory ?? "its home folder"). Defaults to sandboxed, in the workspace.",
                    type: parameter.type,
                    required: false
                )
            },
            type: definition.type
        )
    }

    static let toolNames = Set(toolDefinitions.map { ToolNamePolicyNormalization.canonical($0.name) })

    static var toolDefinitions: [ToolDefinition] {
        [
            ToolDefinition(
                name: Self.readFileToolName,
                description: "Read a file from the workspace. Returns at most 256KB per call; use offset (1-based line) and limit (max lines) to read larger files in windows.",
                parameters: [
                    .init(name: "file_path", description: Self.filePathParameterDescription, type: "string", required: true),
                    .init(name: "offset", description: "Optional 1-based line number to start reading from", type: "integer", required: false),
                    .init(name: "limit", description: "Optional maximum number of lines to return", type: "integer", required: false),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.writeFileToolName,
                description: "Write a file in the workspace or memory directory.",
                parameters: [
                    .init(name: "file_path", description: Self.filePathParameterDescription, type: "string", required: true),
                    .init(name: "content", description: "Full file content", type: "string", required: true),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.editFileToolName,
                description: "Replace old_string with new_string in a file.",
                parameters: [
                    .init(name: "file_path", description: Self.filePathParameterDescription, type: "string", required: true),
                    .init(name: "old_string", description: "Exact text to replace", type: "string", required: true),
                    .init(name: "new_string", description: "Replacement text", type: "string", required: true),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.globToolName,
                description: "Glob files under workspace root using workspace-relative patterns (*, ?, **).",
                parameters: [
                    .init(name: "pattern", description: "Workspace-relative glob pattern", type: "string", required: true),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.grepToolName,
                description: "Search file contents under workspace root; returns path:line:content for each match.",
                parameters: [
                    .init(name: "pattern", description: "Regular expression", type: "string", required: true),
                    .init(name: "path", description: Self.grepPathParameterDescription, type: "string", required: false),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.bashToolName,
                description: "Run a shell command in the workspace sandbox.",
                parameters: [
                    .init(name: "command", description: "Shell command", type: "string", required: true),
                    .init(name: "run_in_background", description: "Run in background", type: "boolean", required: false),
                    .init(name: "use_pty", description: "Allocate a pseudo-terminal (makes isatty/ANSI colour work)", type: "boolean", required: false),
                    .init(name: "elevated", description: "Escape the sandbox for this call (requires approval). Defaults to sandboxed.", type: "boolean", required: false),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.processToolName,
                description: "Poll or kill a background process.",
                parameters: [
                    .init(name: "task_id", description: "Background task id", type: "string", required: true),
                    .init(name: "action", description: "poll or kill", type: "string", required: false),
                ],
                type: .function
            ),
            ToolDefinition(
                name: Self.processSendKeysToolName,
                description: "Send stdin to a background process.",
                parameters: [
                    .init(name: "task_id", description: "Background task id", type: "string", required: true),
                    .init(name: "keys", description: "Input to send", type: "string", required: true),
                ],
                type: .function
            ),
        ]
    }

    public func policyTags(for definition: ToolDefinition) async -> [ToolPolicyTag] {
        Self.policyTags(forToolNamed: definition.name)
    }

    static func policyTags(forToolNamed name: String) -> [ToolPolicyTag] {
        var tags = [ToolHost.workspace.policyTag]
        if name == readFileToolName { tags.append(ToolRegistryResultFormattingPolicy.exactContentObservationPolicyTag()) }
        if name == bashToolName { tags.append(ToolPolicyTag(rawValue: bashSandboxAdapterTag)) }
        if name == writeFileToolName || name == editFileToolName { tags.append(RiskClass.write.policyTag) }
        return tags
    }

    public func parallelSafety(for toolCall: ToolCall) async -> ToolParallelSafety { Self.parallelSafety(forCall: toolCall) }

    static func parallelSafety(forCall toolCall: ToolCall) -> ToolParallelSafety {
        switch toolCall.name {
        case Self.bashToolName, Self.processToolName:
            return ToolCallCapabilityClassifier.parallelSafety(for: toolCall.name, arguments: toolCall.arguments)
        default:
            guard let hints = descriptorHints[toolCall.name] else { return .unknown }
            if let parallelSafety = hints.parallelSafety {
                return parallelSafety
            }
            switch hints.parallelHint {
            case .parallelizable:
                return .parallelSafe
            case .serialOnly:
                return .mutating
            case .unknown:
                return .unknown
            }
        }
    }

    public func executeTool(_ toolCall: ToolCall) async throws -> ToolResult {
        switch toolCall.name {
        case Self.readFileToolName:
            return await readFile(toolCall)
        case Self.writeFileToolName:
            return await writeFile(toolCall)
        case Self.editFileToolName:
            return await editFile(toolCall)
        case Self.globToolName:
            return glob(toolCall)
        case Self.grepToolName:
            return await grep(toolCall)
        case Self.bashToolName:
            return try await bash(toolCall)
        case Self.processToolName:
            return await process(toolCall)
        case Self.processSendKeysToolName:
            return await processSendKeys(toolCall)
        default:
            return err(toolCall, "Unknown tool")
        }
    }

    private func readFile(_ toolCall: ToolCall) async -> ToolResult {
        let raw = extractString(from: toolCall.arguments, key: "file_path") ?? ""
        do {
            let offsetLine = extractInt(from: toolCall.arguments, key: "offset")
            let limitLines = extractInt(from: toolCall.arguments, key: "limit")
            if let spillContent = try readAllowlistedSpillFile(
                raw: raw,
                offsetLine: offsetLine,
                limitLines: limitLines
            ) {
                return ok(toolCall, spillContent)
            }
            let bridge = try await execRuntime.fsBridge(context: runtimeContext)
            _ = try resolveToolPath(raw: raw, requireExists: true)
            let data = try await bridge.readFile(path: raw)
            let fullContent = String(data: data, encoding: .utf8) ?? ""
            return formatReadFileContent(
                toolCall: toolCall,
                fullContent: fullContent,
                offsetLine: offsetLine,
                limitLines: limitLines
            )
        } catch {
            return err(toolCall, pathErrorMessage(error, raw: raw))
        }
    }

    private func formatReadFileContent(
        toolCall: ToolCall,
        fullContent: String,
        offsetLine: Int?,
        limitLines: Int?
    ) -> ToolResult {
        if ReadFileWindowing.requiresWindowing(
            content: fullContent,
            offsetLine: offsetLine,
            limitLines: limitLines
        ) {
            return err(toolCall, ReadFileWindowing.exceedsCapGuidance)
        }
        let content = ReadFileWindowing.sliceLines(
            content: fullContent,
            offsetLine: offsetLine,
            limitLines: limitLines
        )
        return ok(toolCall, content)
    }

    private func readAllowlistedSpillFile(
        raw: String,
        offsetLine: Int?,
        limitLines: Int?
    ) throws -> String? {
        guard let sessionStoreRoot,
              let conversationID else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let spillStore = SessionToolResultSpillStore(root: sessionStoreRoot, agentId: sessionAgentId)
        guard spillStore.isAllowlistedSpillPath(trimmed, conversationId: conversationID) else {
            return nil
        }
        let url = URL(fileURLWithPath: trimmed, isDirectory: false).standardizedFileURL
        let data = try Data(contentsOf: url)
        let fullContent = String(data: data, encoding: .utf8) ?? ""
        if ReadFileWindowing.requiresWindowing(
            content: fullContent,
            offsetLine: offsetLine,
            limitLines: limitLines
        ) {
            throw WorkspaceFilesystemError.readWindowRequired(ReadFileWindowing.exceedsCapGuidance)
        }
        return ReadFileWindowing.sliceLines(
            content: fullContent,
            offsetLine: offsetLine,
            limitLines: limitLines
        )
    }

    private func writeFile(_ toolCall: ToolCall) async -> ToolResult {
        let raw = extractString(from: toolCall.arguments, key: "file_path") ?? ""
        do {
            let bridge = try await execRuntime.fsBridge(context: runtimeContext)
            let requested = extractString(from: toolCall.arguments, key: "content") ?? ""
            let path = try resolveToolPath(raw: raw, requireExists: false)
            let content = isMemoryPath(path) ? memoryScrubber.scrub(requested) : requested
            try MemoryContentScanner.validateWriteIfSensitiveTarget(
                path: path,
                memoryDirectory: memoryDirectoryURL(),
                userMemoryDirectory: userMemoryDirectoryURL(),
                skillsDirectory: skillsDirectoryURL(),
                content: content
            ).get()
            try await validatePreCompactionFlushWriteIfNeeded(
                path: path,
                priorContent: nil,
                newContent: content
            )
            try await validateMemoryWriteIfNeeded(path: path, priorContent: nil, newContent: content)
            try await writeFileTakingMemoryLockIfNeeded(
                bridge: bridge,
                rawPath: raw,
                absolutePath: path,
                content: Data(content.utf8)
            )
            await notifyMemoryWrite(path)
            return ok(toolCall, "Wrote \(path)" + (content == requested ? "" : Self.maskedInMemoryNote))
        } catch {
            return err(toolCall, pathErrorMessage(error, raw: raw))
        }
    }

    private func editFile(_ toolCall: ToolCall) async -> ToolResult {
        let raw = extractString(from: toolCall.arguments, key: "file_path") ?? ""
        do {
            let bridge = try await execRuntime.fsBridge(context: runtimeContext)
            let oldString = extractString(from: toolCall.arguments, key: "old_string") ?? ""
            let newString = extractString(from: toolCall.arguments, key: "new_string") ?? ""
            let path = try resolveToolPath(raw: raw, requireExists: true)
            let fileData = try await bridge.readFile(path: raw)
            var content = String(data: fileData, encoding: .utf8) ?? ""
            let priorContent = content
            guard content.contains(oldString) else {
                return err(toolCall, "old_string not found")
            }
            let requested = content.replacingOccurrences(of: oldString, with: newString)
            content = isMemoryPath(path) ? memoryScrubber.scrub(requested) : requested
            try MemoryContentScanner.validateWriteIfSensitiveTarget(
                path: path,
                memoryDirectory: memoryDirectoryURL(),
                userMemoryDirectory: userMemoryDirectoryURL(),
                skillsDirectory: skillsDirectoryURL(),
                content: content
            ).get()
            try await validatePreCompactionFlushWriteIfNeeded(
                path: path,
                priorContent: priorContent,
                newContent: content
            )
            try await validateMemoryWriteIfNeeded(path: path, priorContent: priorContent, newContent: content)
            try await writeFileTakingMemoryLockIfNeeded(
                bridge: bridge,
                rawPath: raw,
                absolutePath: path,
                content: Data(content.utf8)
            )
            await notifyMemoryWrite(path)
            return ok(toolCall, "Edited \(path)" + (content == requested ? "" : Self.maskedInMemoryNote))
        } catch {
            return err(toolCall, pathErrorMessage(error, raw: raw))
        }
    }

    private static let maskedInMemoryNote = ". Credentials in it were masked: memory files never hold them."

    private func isMemoryPath(_ path: String) -> Bool {
        guard let memoryDirectory = memoryDirectoryURL() else { return false }
        return AgentMemoryPathResolver.isPathInsideAnyMemoryDirectory(
            path, projectMemoryDirectory: memoryDirectory, userMemoryDirectory: userMemoryDirectoryURL()
        )
    }

    /// Memory-directory writes share `.memory.lock` with dreaming sweeps.
    private func writeFileTakingMemoryLockIfNeeded(
        bridge: any SandboxFsBridge,
        rawPath: String,
        absolutePath: String,
        content: Data
    ) async throws {
        if let memoryDirectory = memoryDirectoryURL(), isMemoryPath(absolutePath) {
            let lockDirectory: URL
            if let userMemoryDirectory = userMemoryDirectoryURL(),
               AgentMemoryPathResolver.isPathInsideMemoryDirectory(absolutePath, memoryDirectory: userMemoryDirectory) {
                lockDirectory = userMemoryDirectory
            } else {
                lockDirectory = memoryDirectory
            }
            try await MemoryFileLock.withLockAsync(memoryDirectory: lockDirectory) {
                try await bridge.writeFile(path: rawPath, content: content)
            }
            return
        }
        try await bridge.writeFile(path: rawPath, content: content)
    }

    private func memoryDirectoryURL() -> URL? {
        runtimeContext.memoryDirectory.map { URL(fileURLWithPath: $0) }
    }

    private func userMemoryDirectoryURL() -> URL? {
        runtimeContext.userMemoryDirectory.map { URL(fileURLWithPath: $0) }
    }

    private func skillsDirectoryURL() -> URL? {
        runtimeContext.skillsDirectory.map { URL(fileURLWithPath: $0) }
    }

    private func validateMemoryWriteIfNeeded(path: String, priorContent: String?, newContent: String) async throws {
        guard let validateMemoryWrite,
              let memoryDirectory = memoryDirectoryURL(),
              AgentMemoryPathResolver.isPathInsideAnyMemoryDirectory(
                  path, projectMemoryDirectory: memoryDirectory, userMemoryDirectory: userMemoryDirectoryURL()
              )
        else { return }
        try await validateMemoryWrite(path, priorContent, newContent)
    }

    private func validatePreCompactionFlushWriteIfNeeded(
        path: String,
        priorContent: String?,
        newContent: String
    ) async throws {
        guard let validatePreCompactionFlushWrite else { return }
        try await validatePreCompactionFlushWrite(path, priorContent, newContent)
    }

    private func resolveToolPath(raw: String, requireExists: Bool) throws -> String {
        if runtimeContext.memoryWriteOnly, let memoryDirectory = memoryDirectoryURL() {
            return try PathPolicy.resolveTieredMemoryRelativePath(
                raw: raw,
                projectMemoryDirectory: memoryDirectory,
                userMemoryDirectory: userMemoryDirectoryURL(),
                requireExists: requireExists
            )
        }
        if requireExists {
            return try PathPolicy.resolveReadablePath(
                raw: raw,
                workspaceRoot: workspaceRoot,
                memoryDirectory: memoryDirectoryURL(),
                memoryWriteOnly: false
            )
        }
        return try PathPolicy.resolveWritablePath(
            raw: raw,
            workspaceRoot: workspaceRoot,
            memoryDirectory: memoryDirectoryURL(),
            memoryWriteOnly: false
        )
    }

    private func glob(_ toolCall: ToolCall) -> ToolResult {
        let pattern = extractString(from: toolCall.arguments, key: "pattern") ?? "*"
        let relativePaths = WorkspacePathEnumerator.sortedRegularFileRelativePaths(under: workspaceRoot)
        let matches = relativePaths
            .filter { WorkspaceGlobMatcher.matches(relativePath: $0, pattern: pattern) }
            .sorted()
            .prefix(200)
            .joined(separator: "\n")
        return ok(toolCall, matches)
    }

    private func grep(_ toolCall: ToolCall) async -> ToolResult {
        let pattern = extractString(from: toolCall.arguments, key: "pattern") ?? ""
        let rawPath = extractString(from: toolCall.arguments, key: "path")
        let sub: String
        do {
            sub = try PathPolicy.resolveSearchRoot(
                raw: rawPath,
                workspaceRoot: workspaceRoot,
                memoryDirectory: runtimeContext.memoryDirectory.map { URL(fileURLWithPath: $0) },
                memoryWriteOnly: runtimeContext.memoryWriteOnly
            )
        } catch {
            return err(toolCall, pathErrorMessage(error, raw: rawPath))
        }
        switch await WorkspaceGrepRunner.run(
            pattern: pattern,
            searchRoot: sub,
            workspaceRoot: workspaceRoot,
            execRuntime: execRuntime,
            runtimeContext: runtimeContext,
            forceInProcess: grepForceInProcess
        ) {
        case .success(let output):
            return ok(toolCall, output)
        case .failure(.invalidRegex(let reason)):
            return err(toolCall, "invalid regex: \(reason)")
        case .failure(.timedOut):
            return err(toolCall, "grep timed out after \(Int(WorkspaceGrepRunner.maxWallClockSeconds)) seconds")
        case .failure(.executionFailed(let reason)):
            return err(toolCall, "grep failed: \(reason)")
        }
    }

    private func bashRunner(for context: ExecRuntimeContext) -> any BashShellRunning {
        bashRunnerFactory(context)
    }

    private func bashExecutor(for context: ExecRuntimeContext) -> LocalSandboxBashExecutor {
        LocalSandboxBashExecutor(execRuntime: execRuntime, runtimeContext: context)
    }

    private func elevatedRuntimeContext(toolName: String, elevated: Bool) async -> ExecRuntimeContext {
        guard elevated, let mode = perCallElevationModes[toolName] else { return runtimeContext }
        let identity = await resolveSenderIdentity()
        let senderAllowed = ElevatedSenderResolver.isAllowed(identity: identity, allowlist: elevatedAllowlist)
        return ExecRuntimeContext(
            sessionKey: runtimeContext.sessionKey,
            agentID: runtimeContext.agentID,
            isMainSession: runtimeContext.isMainSession,
            memoryDirectory: runtimeContext.memoryDirectory,
            skillsDirectory: runtimeContext.skillsDirectory,
            memoryWriteOnly: runtimeContext.memoryWriteOnly,
            senderIdentity: identity,
            elevated: ElevatedExecContext(
                mode: mode, escapePath: escapePath.map { .device($0.deviceID) } ?? .gateway, senderAllowed: senderAllowed
            ),
            headless: runtimeContext.headless
        )
    }

    private func canEscalateSandboxDenial(toolName: String) async -> Bool {
        // A command denied here isn't quietly tried on another machine. The model can ask for that.
        guard escapePath == nil, perCallElevationModes[toolName] != nil else { return false }
        let identity = await resolveSenderIdentity()
        return ElevatedSenderResolver.isAllowed(identity: identity, allowlist: elevatedAllowlist)
    }

    private static func escalationUnavailableMessage() -> String {
        "Command requires elevated execution outside the sandbox, but elevation is not available for this tool or sender. Sandbox denied with exit 126."
    }

    private func bashSuccess(_ toolCall: ToolCall, _ result: ExecSupervisorResult) -> ToolResult {
        let withheld = result.withheldSecrets > 0
            ? "\n[\(result.withheldSecrets) stored credential(s) withheld: this sandbox can't route traffic through the egress proxy]"
            : ""
        if let taskID = result.backgroundTaskID {
            return ok(toolCall, "background task: \(taskID)" + withheld)
        }
        return ok(toolCall, result.stdout + withheld)
    }

    private func bash(_ toolCall: ToolCall) async throws -> ToolResult {
        let command = extractString(from: toolCall.arguments, key: "command") ?? ""
        let runInBackground = extractBool(from: toolCall.arguments, key: "run_in_background") ?? false
        let usePty = extractBool(from: toolCall.arguments, key: "use_pty") ?? false
        let elevated = extractBool(from: toolCall.arguments, key: "elevated") ?? false

        if elevated {
            return try await runBashElevated(
                toolCall: toolCall,
                command: command,
                runInBackground: runInBackground,
                usePty: usePty
            )
        }

        do {
            let context = await elevatedRuntimeContext(toolName: Self.bashToolName, elevated: false)
            let result = try await bashRunner(for: context).runBash(
                command: command,
                runInBackground: runInBackground,
                usePty: usePty,
                approvalContextLines: []
            )
            return bashSuccess(toolCall, result)
        } catch let error as SandboxBackendError where error.isSandboxExecDenial {
            if await canEscalateSandboxDenial(toolName: Self.bashToolName) {
                return try await runBashElevated(
                    toolCall: toolCall,
                    command: command,
                    runInBackground: runInBackground,
                    usePty: usePty,
                    sandboxDenial: error
                )
            }
            return err(toolCall, Self.escalationUnavailableMessage())
        } catch let error as SandboxBackendError {
            return err(toolCall, sandboxErrorMessage(error))
        } catch {
            return err(toolCall, "Sandbox execution failed: \(error.localizedDescription)")
        }
    }

    private func runBashElevated(
        toolCall: ToolCall,
        command: String,
        runInBackground: Bool,
        usePty: Bool,
        sandboxDenial: SandboxBackendError? = nil
    ) async throws -> ToolResult {
        let context = await elevatedRuntimeContext(toolName: Self.bashToolName, elevated: true)
        guard context.elevated.isActive else {
            if sandboxDenial != nil {
                return err(toolCall, Self.escalationUnavailableMessage())
            }
            return err(toolCall, "Elevated execution is not allowed for this sender or tool")
        }
        if let escapePath {
            return try await runBash(command, on: escapePath, inBackground: runInBackground, toolCall: toolCall, context: context)
        }
        let approvalContextLines = sandboxDenial != nil
            ? ["Sandbox denied execution with exit 126."]
            : []
        do {
            let result = try await bashRunner(for: context).runBash(
                command: command,
                runInBackground: runInBackground,
                usePty: usePty,
                approvalContextLines: approvalContextLines
            )
            return bashSuccess(toolCall, result)
        } catch let error as SandboxBackendError {
            return err(toolCall, sandboxErrorMessage(error))
        } catch {
            return err(toolCall, "Elevated execution failed: \(error.localizedDescription)")
        }
    }

    private func runBash(
        _ command: String,
        on device: DeviceEscapePath,
        inBackground: Bool,
        toolCall: ToolCall,
        context: ExecRuntimeContext
    ) async throws -> ToolResult {
        if inBackground {
            return err(toolCall, "Commands on \(device.deviceName) can't run in the background. A long one doesn't hold up anything else.")
        }
        if !DeviceEscapePath.isResuming {
            if let problem = await device.problem() { return err(toolCall, problem) }
            if ElevatedExecHost.requiresExecApproval(mode: context.elevated.mode) {
                do {
                    try await execRuntime.requestExecApproval(
                        command: command, context: context, approvalContextLines: ["Runs on \(device.deviceName) outside any sandbox."]
                    )
                } catch let error as SandboxBackendError {
                    return err(toolCall, sandboxErrorMessage(error))
                }
            }
        }
        return try await device.run(command, toolCallID: toolCall.id)
    }

    private func process(_ toolCall: ToolCall) async -> ToolResult {
        let taskID = extractString(from: toolCall.arguments, key: "task_id") ?? ""
        let action = extractString(from: toolCall.arguments, key: "action") ?? "poll"
        if action == "kill" {
            let killed = await bashExecutor(for: runtimeContext).killProcess(taskID: taskID)
            if killed {
                return ok(toolCall, "killed \(taskID)")
            }
            return err(toolCall, "task not found")
        }
        guard let session = await bashExecutor(for: runtimeContext).pollProcess(taskID: taskID) else {
            return err(toolCall, "task not found")
        }
        return ok(toolCall, "\(session.status)\n\(session.stdout)")
    }

    private func processSendKeys(_ toolCall: ToolCall) async -> ToolResult {
        let taskID = extractString(from: toolCall.arguments, key: "task_id") ?? ""
        let keys = extractString(from: toolCall.arguments, key: "keys") ?? ""
        do {
            try await bashExecutor(for: runtimeContext).sendKeys(taskID: taskID, keys: keys)
            return ok(toolCall, "sent keys")
        } catch let error as SandboxBackendError {
            return err(toolCall, sandboxErrorMessage(error))
        } catch {
            return err(toolCall, error.localizedDescription)
        }
    }

    private func ok(_ toolCall: ToolCall, _ content: String) -> ToolResult {
        ToolResult(success: true, content: content, metadata: .object(["source": .string("workspace_fs")]), toolCallId: toolCall.id)
    }

    private func err(_ toolCall: ToolCall, _ message: String) -> ToolResult {
        ToolResult(success: false, content: "", metadata: .object(["source": .string("workspace_fs")]), toolCallId: toolCall.id, error: message)
    }

    private func extractString(from arguments: JSON, key: String) -> String? {
        guard case .object(let dict) = arguments, let value = dict[key] else { return nil }
        if case .string(let s) = value { return s }
        return nil
    }

    private func extractBool(from arguments: JSON, key: String) -> Bool? {
        guard case .object(let dict) = arguments, let value = dict[key] else { return nil }
        if case .boolean(let b) = value { return b }
        return nil
    }

    private func extractInt(from arguments: JSON, key: String) -> Int? {
        guard case .object(let dict) = arguments, let value = dict[key] else { return nil }
        switch value {
        case .integer(let i):
            return i
        case .string(let s):
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private func notifyMemoryWrite(_ path: String) async {
        guard let memoryDirectory = runtimeContext.memoryDirectory,
              AgentMemoryPathResolver.isPathInsideAnyMemoryDirectory(
                  path,
                  projectMemoryDirectory: URL(fileURLWithPath: memoryDirectory),
                  userMemoryDirectory: userMemoryDirectoryURL()
              ) else {
            return
        }
        await onMemoryWrite?(path)
    }

    private func pathErrorMessage(_ error: Error, raw: String? = nil) -> String {
        let rawPath = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usesShellHomePrefix = rawPath.hasPrefix("~") || rawPath.contains("$HOME")
        switch error {
        case WorkspaceFilesystemError.outsideAllowedRoots:
            if usesShellHomePrefix {
                return "Path expands outside the workspace. Use a workspace-relative path from the workspace root shown in the Tools section (e.g. MyProject/src/File.swift). Do not use ~ or $HOME."
            }
            return "Path is outside the allowed workspace or memory directory"
        case WorkspaceFilesystemError.symlinkEscape:
            return "Path escapes allowed roots via symlink"
        case WorkspaceFilesystemError.symlinkLoop:
            return "Path contains a symlink loop"
        case WorkspaceFilesystemError.writeDenied:
            return "Path outside memory directory"
        case WorkspaceFilesystemError.invalidPath:
            return "Invalid path"
        case WorkspaceFilesystemError.invalidPathSyntax(let message):
            return message
        case WorkspaceFilesystemError.notFound(let path):
            return "File not found: \(path)"
        case WorkspaceFilesystemError.readWindowRequired(let message):
            return message
        case let error as PreCompactionFlushWriteToolError:
            return error.message
        case let error as MemoryWriteGateDeniedError:
            return error.description
        case let error as MemoryWriteScanError:
            switch error {
            case .threatsDetected(let threats):
                return "Write blocked: sensitive content detected (\(threats.joined(separator: ", ")))"
            }
        case SandboxBackendError.pathEscapes:
            return "Path escapes workspace boundary"
        default:
            return "Path not allowed"
        }
    }

    private func sandboxErrorMessage(_ error: SandboxBackendError) -> String {
        switch error {
        case .emptyCommand:
            return "Command is empty"
        case .sandboxUnavailable:
            return "Sandbox execution is unavailable (Seatbelt/bwrap tooling missing). Full host exec requires elevated: true on bash with approval policy."
        case .nonZeroExit(let code, let output):
            return "Command failed with exit \(code): \(output)"
        case .pathEscapes(let path):
            return "Path escapes boundary: \(path)"
        case .runtimeNotFound(let id):
            return "Runtime not found: \(id)"
        case .commandFailed(let reason):
            return reason
        case .notRegistered(let id):
            return "Backend not registered: \(id)"
        case .duplicateRegistration(let id):
            return "Duplicate backend: \(id)"
        case .hostToolMissing(let tool, let location):
            if location == "gateway" {
                return "SSH backend requires \(tool) on the gateway host"
            }
            return "SSH backend requires \(tool) on \(location)"
        }
    }
}
