import Foundation
import SwiftAgentKitMCP

/// A server's tool list as fetched, with the freshness hints of its pages.
public struct MCPToolCatalog: Sendable, Equatable {
    public var tools: [MCPToolDescriptor]
    /// The smallest `ttlMs` across the pages; `nil` when no page set one.
    public var ttlMs: Int?
    /// Private when any page was private.
    public var cacheScope: MCPCacheScope

    public init(tools: [MCPToolDescriptor], ttlMs: Int? = nil, cacheScope: MCPCacheScope = .shared) {
        self.tools = tools
        self.ttlMs = ttlMs
        self.cacheScope = cacheScope
    }

    /// Reads every page of `tools/list`.
    public static func fetch(from session: any MCPServerSession, maxPages: Int = 100) async throws -> MCPToolCatalog {
        var tools: [MCPToolDescriptor] = []
        var ttl: Int?
        var scope = MCPCacheScope.shared
        var cursor: String?
        for _ in 0..<maxPages {
            let page = try await session.listTools(cursor: cursor)
            tools.append(contentsOf: page.items)
            if let pageTTL = page.ttlMs { ttl = min(ttl ?? pageTTL, pageTTL) }
            if page.cacheScope == .private { scope = .private }
            guard let next = page.nextCursor, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return MCPToolCatalog(tools: tools, ttlMs: ttl, cacheScope: scope)
    }
}

/// When to fetch a server's catalog again (the server's call: after `ttlMs`, or on `listChanged`), kept apart from
/// when the model's tool block changes (the harness's call: only when the sorted, policy-filtered catalog differs).
/// A private result is cached per principal and never served to another.
public actor MCPCatalogFreshness {
    public struct StoreOutcome: Sendable, Equatable {
        /// Whether the sorted, filtered catalog this caller is offered differs from before.
        public var offeredChanged: Bool
        public var ttlMs: Int?
    }

    private struct Entry {
        var catalog: MCPToolCatalog
        var fetchedAt: Date
        var offeredFingerprint: String
    }

    private let offered: @Sendable (MCPToolDescriptor) -> Bool
    private var shared: Entry?
    private var privateByPrincipal: [String: Entry] = [:]
    /// How many times the server said its list changed, and how many of those the stored list is newer than.
    public private(set) var changes = 0
    private var changesSeen = 0
    private let backoff: MCPRetryBackoff
    /// A list is read at most this often, however short the server's `ttlMs`: one turn asks for it several times.
    private let minimumInterval: TimeInterval
    private var failures = 0
    private var failedAt = Date.distantPast

    /// `offered` is the policy filter: whether a tool would be declared to the model.
    public init(
        minimumInterval: Duration = .seconds(1),
        backoff: MCPRetryBackoff = MCPRetryBackoff(),
        offered: @escaping @Sendable (MCPToolDescriptor) -> Bool = { _ in true }
    ) {
        self.minimumInterval = minimumInterval / .seconds(1)
        self.backoff = backoff
        self.offered = offered
    }

    /// The cached catalog for this caller, shared first and then the caller's own private one.
    public func catalog(principal: String?) -> MCPToolCatalog? {
        entry(principal: principal)?.catalog
    }

    public func needsRefetch(principal: String?, now: Date = Date()) -> Bool {
        if failures > 0, now.timeIntervalSince(failedAt) < backoff.delay(afterFailures: failures) / .seconds(1) { return false }
        if changes != changesSeen { return true }
        guard let entry = entry(principal: principal) else { return true }
        guard let ttl = entry.catalog.ttlMs else { return false }
        return now.timeIntervalSince(entry.fetchedAt) >= max(Double(ttl) / 1000, minimumInterval)
    }

    /// Reading the list failed: it is tried again after a backoff, and the last good list stays.
    public func recordFailure(now: Date = Date()) {
        failures += 1
        failedAt = now
    }

    /// A `listChanged` notification arrived, or the server was connected again: the next read fetches again.
    public func markListChanged() {
        changes += 1
        failures = 0
    }

    /// `asOf` is ``changes`` as it was before the list was read, so a change announced meanwhile isn't lost.
    public func store(_ catalog: MCPToolCatalog, principal: String?, asOf seen: Int? = nil, now: Date = Date()) -> StoreOutcome {
        let previous = entry(principal: principal)?.offeredFingerprint
        let fingerprint = offeredFingerprint(catalog.tools)
        let entry = Entry(catalog: catalog, fetchedAt: now, offeredFingerprint: fingerprint)
        switch catalog.cacheScope {
        case .shared:
            shared = entry
        case .private:
            privateByPrincipal[principal ?? ""] = entry
            if shared != nil { shared = nil }
        }
        changesSeen = seen ?? changes
        failures = 0
        return StoreOutcome(offeredChanged: previous != fingerprint, ttlMs: catalog.ttlMs)
    }

    private func entry(principal: String?) -> Entry? {
        shared ?? privateByPrincipal[principal ?? ""]
    }

    /// Order-insensitive: the same tools in another order are the same offered block.
    private func offeredFingerprint(_ tools: [MCPToolDescriptor]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return tools.filter(offered).sorted { $0.name < $1.name }.map { tool in
            let schema = (try? encoder.encode(tool.inputSchema)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return "\(tool.name)\u{1F}\(tool.title ?? "")\u{1F}\(tool.description ?? "")\u{1F}\(schema)"
        }.joined(separator: "\u{1E}")
    }
}

/// Backoff for connecting a server again, or reading its tool list again, after that failed: doubling from `initial`,
/// capped at `maximum`.
public struct MCPRetryBackoff: Sendable, Equatable {
    public var initial: Duration
    public var maximum: Duration

    public init(initial: Duration = .seconds(1), maximum: Duration = .seconds(60)) {
        self.initial = initial
        self.maximum = maximum
    }

    public func delay(afterFailures failures: Int) -> Duration {
        guard failures > 0 else { return .zero }
        var delay = initial
        for _ in 1..<failures {
            delay *= 2
            if delay >= maximum { return maximum }
        }
        return min(delay, maximum)
    }
}
