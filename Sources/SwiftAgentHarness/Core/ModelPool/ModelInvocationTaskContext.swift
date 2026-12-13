import Foundation

enum ModelInvocationTaskContext {
    @TaskLocal static var callID: UUID?
    @TaskLocal static var logicalRequestID: UUID?
    @TaskLocal static var promptCacheExpectsRead: Bool?
    /// Set while a cache-warming refresh is in flight: no retries, no continuation state.
    @TaskLocal static var isCacheWarm = false
    /// Set while a cache-sharing internal call (a compaction summary) is in flight: its reply is never replayed, so it
    /// neither uses nor replaces continuation state.
    @TaskLocal static var isCacheSharedSideRequest = false
}
