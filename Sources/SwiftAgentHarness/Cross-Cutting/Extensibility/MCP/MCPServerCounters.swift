import Foundation
import Logging
import SwiftAgentKitMCP

/// One server's MCP counters, for wherever operators inspect servers.
public struct MCPServerCounterSnapshot: Sendable, Equatable {
    public var era: MCPProtocolEra?
    public var version: String?
    public var eraSource: MCPEraSource?
    public var detectionAttempts = 0
    public var detectionElapsed: Duration?
    public var refetches = 0
    public var refetchesThatChangedCatalog = 0
    public var lastHonoredTTLMs: Int?
    public var inputRounds = 0
    /// How input loops ended, by `MCPInputLoopEnding` raw value.
    public var inputLoopEndings: [String: Int] = [:]
    public var refusedInputRequests: [String: Int] = [:]
    public var outcomeUnknownCalls = 0
    public var resentCalls = 0
    public var demotedTools = 0
    public var blocksPassed: [String: Int] = [:]
    public var blocksConverted: [String: Int] = [:]
    public var blocksSpilled: [String: Int] = [:]
    public var blocksMarked: [String: Int] = [:]
}

/// Counts what each MCP server did: era detection, refetches, input rounds and how they ended,
/// and the block types of every projected result. A server that starts sending a new block type shows up here
/// first.
public actor MCPServerCounters {
    private var snapshots: [String: MCPServerCounterSnapshot] = [:]
    private let logger: Logger?

    public init(logger: Logger? = nil) {
        self.logger = logger
    }

    public func snapshot(server: String) -> MCPServerCounterSnapshot {
        snapshots[server] ?? MCPServerCounterSnapshot()
    }

    public func recordConnection(server: String, info: MCPServerConnectionInfo) {
        update(server) {
            $0.era = info.era
            $0.version = info.protocolVersion
            $0.eraSource = info.detection.source
            $0.detectionAttempts = info.detection.attempts.count
            $0.detectionElapsed = info.detection.elapsed
        }
        logger?.info("[MCP] \(server) era=\(info.era.rawValue) version=\(info.protocolVersion) source=\(info.detection.source.rawValue) attempts=\(info.detection.attempts.count)")
    }

    public func recordRefetch(server: String, ttlMs: Int?, offeredChanged: Bool) {
        update(server) {
            $0.refetches += 1
            if offeredChanged { $0.refetchesThatChangedCatalog += 1 }
            $0.lastHonoredTTLMs = ttlMs
        }
    }

    public func recordInputLoop(server: String, rounds: [MCPInputRound], ending: MCPInputLoopEnding) {
        update(server) {
            $0.inputRounds += rounds.count
            $0.inputLoopEndings[ending.rawValue, default: 0] += 1
            for kind in rounds.flatMap(\.refused) {
                $0.refusedInputRequests[kind, default: 0] += 1
            }
        }
    }

    /// A request a legacy server sent during a call, which the harness refused.
    public func recordRefusedRequest(server: String, kind: String) {
        update(server) { $0.refusedInputRequests[kind, default: 0] += 1 }
        logger?.warning("[MCP] \(server) asked for \(kind) during a call, which is refused on its protocol version")
    }

    public func recordOutcomeUnknown(server: String, resent: Bool) {
        update(server) {
            if resent { $0.resentCalls += 1 } else { $0.outcomeUnknownCalls += 1 }
        }
    }

    public func recordDemotion(server: String, tool: String, reason: String) {
        update(server) { $0.demotedTools += 1 }
        logger?.warning("[MCP] \(server) tool \(tool) is offered to programs only: \(reason)")
    }

    public func recordProjection(server: String, counts: MCPProjectionCounts) {
        update(server) {
            $0.blocksPassed.merge(counts.passed, uniquingKeysWith: +)
            $0.blocksConverted.merge(counts.converted, uniquingKeysWith: +)
            $0.blocksSpilled.merge(counts.spilled, uniquingKeysWith: +)
            $0.blocksMarked.merge(counts.markers, uniquingKeysWith: +)
        }
    }

    private func update(_ server: String, _ change: (inout MCPServerCounterSnapshot) -> Void) {
        var snapshot = snapshots[server] ?? MCPServerCounterSnapshot()
        change(&snapshot)
        snapshots[server] = snapshot
    }
}
