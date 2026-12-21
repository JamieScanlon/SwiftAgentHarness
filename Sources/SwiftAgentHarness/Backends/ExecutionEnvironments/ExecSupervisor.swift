import Foundation

public struct ExecSupervisorResult: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let timedOut: Bool
    public let backgroundTaskID: String?
    /// Protected credentials the process didn't get: the backend can't route through the egress proxy.
    public var withheldSecrets: Int = 0
}

public enum ExecSupervisor {
    public static func runForeground(
        sessionSlug: String,
        handle: any SandboxBackendHandle,
        params: SandboxBuildExecSpecParams,
        budgetSeconds: TimeInterval? = nil,
        timeoutSeconds: TimeInterval? = nil,
        registry: BashProcessRegistry = .shared,
        revokeEgress: (@Sendable () async -> Void)? = nil
    ) async throws -> ExecSupervisorResult {
        let spec: SandboxBackendExecSpec
        do { spec = try await handle.buildExecSpec(params: params) } catch {
            await revokeEgress?()
            throw error
        }
        if let budgetSeconds {
            let budgetResult = try await registry.runWithForegroundBudget(
                sessionSlug: sessionSlug,
                argv: spec.argv,
                env: spec.env,
                cwd: spec.cwd,
                budgetSeconds: budgetSeconds,
                usePty: spec.usePty,
                inheritHostEnvironment: spec.inheritHostEnvironment,
                timeoutSeconds: timeoutSeconds,
                revokeEgress: revokeEgress
            )
            switch budgetResult.outcome {
            case .completed(let stdout, let stderr, let exitCode):
                let status: SandboxExecStatus = exitCode == 0 ? .completed : .failed
                try await handle.finalizeExec(params: SandboxFinalizeExecParams(status: status, exitCode: exitCode, timedOut: false))
                return ExecSupervisorResult(stdout: stdout, stderr: stderr, exitCode: exitCode, timedOut: false, backgroundTaskID: nil)
            case .backgrounded(let taskID):
                return ExecSupervisorResult(stdout: "", stderr: "", exitCode: 0, timedOut: false, backgroundTaskID: taskID)
            case .timedOut:
                try await handle.finalizeExec(params: SandboxFinalizeExecParams(status: .failed, exitCode: nil, timedOut: true))
                throw SandboxBackendError.commandFailed("timed out")
            }
        }
        let stdin: Data? = spec.stdinMode == .pipe ? Data() : nil
        let result: ShellProcessRunner.RunResult
        do {
            result = try await ShellProcessRunner.runSupervised(
                argv: spec.argv,
                env: spec.env,
                cwd: spec.cwd,
                stdin: stdin,
                timeoutSeconds: timeoutSeconds,
                usePty: spec.usePty,
                inheritHostEnvironment: spec.inheritHostEnvironment
            )
        } catch {
            await revokeEgress?()
            throw error
        }
        await revokeEgress?()
        let status: SandboxExecStatus = result.exitCode == 0 ? .completed : .failed
        try await handle.finalizeExec(params: SandboxFinalizeExecParams(status: status, exitCode: result.exitCode, timedOut: false))
        return ExecSupervisorResult(
            stdout: String(decoding: result.stdout, as: UTF8.self),
            stderr: String(decoding: result.stderr, as: UTF8.self),
            exitCode: result.exitCode,
            timedOut: false,
            backgroundTaskID: nil
        )
    }

    public static func runBackground(
        sessionSlug: String,
        handle: any SandboxBackendHandle,
        params: SandboxBuildExecSpecParams,
        registry: BashProcessRegistry = .shared,
        revokeEgress: (@Sendable () async -> Void)? = nil
    ) async throws -> ExecSupervisorResult {
        let spec: SandboxBackendExecSpec
        do { spec = try await handle.buildExecSpec(params: params) } catch {
            await revokeEgress?()
            throw error
        }
        let taskID = try await registry.register(
            sessionSlug: sessionSlug,
            argv: spec.argv,
            env: spec.env,
            cwd: spec.cwd,
            usePty: spec.usePty,
            inheritHostEnvironment: spec.inheritHostEnvironment,
            revokeEgress: revokeEgress
        )
        return ExecSupervisorResult(stdout: "", stderr: "", exitCode: 0, timedOut: false, backgroundTaskID: taskID)
    }
}
