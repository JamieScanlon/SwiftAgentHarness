import Foundation

/// Labels why a tool name may be excluded from the **model-facing** tool list (harness gateway-style gate).
/// Filtering logic lives in `DefaultToolSystemGateway.effectiveToolsForConversation`; this enum is for diagnostics,
/// tests, and future structured logging — not a second policy implementation.
public enum ToolAvailabilityBlockReason: String, Sendable, CaseIterable, Equatable {
    /// `HarnessRuntimeSession.Configuration.enableTools` is false for this send.
    case toolsDisabledForSend
    /// A2A-registered tool and `enableAgents` is false.
    case agentsDisabledForRemoteAgentTool
    /// Mode profile `tools.allow` rejects this tool (PromptConfig / mode overlay).
    case promptConfigAllowlist
    /// Mode profile `tools.deny` rejects this tool for the current mode.
    case promptConfigDenylist
    /// Tool is marked escalation-required and this invocation is not elevated.
    case escalationRequired
    /// Tool requires explicit approval (or is elevated) and no pre-approval exists for this run.
    case approvalRequired
    /// Tool blocked by execution-environment policy (transport/isolation constraints).
    case executionEnvironmentPolicyDenied
    /// Delegate tool blocked because current conversation depth reached the delegate recursion limit.
    case recursionDepthExceeded
    /// Delegate tool blocked by configured hosting/routing policy isolation.
    case hostingRoutingPolicyDenied
    /// Conversation-level `routing.toolWhitelist` intersection rejects this tool.
    case routingToolWhitelist
    /// A `defer-loading` tool the conversation hasn't loaded through `tool_search` yet. Not a policy block: once
    /// loaded it is offered as policy allows.
    case deferredUntilLoaded
    /// The tool's `callers` exclude the model: other tools and programs may call it, but it is never offered. Not a
    /// policy block.
    case modelNotACaller
    /// Code mode is on: programs call this tool through `code`, so it isn't offered to the model directly. With code
    /// mode off, the `code` tool itself carries this reason. Not a policy block.
    case behindCodeMode
}
