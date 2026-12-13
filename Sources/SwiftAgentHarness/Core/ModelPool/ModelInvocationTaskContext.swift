import Foundation

enum ModelInvocationTaskContext {
    @TaskLocal static var callID: UUID?
    @TaskLocal static var logicalRequestID: UUID?
    @TaskLocal static var promptCacheExpectsRead: Bool?
    /// Set while a cache-warming refresh is in flight: no retries, no continuation state.
    @TaskLocal static var isCacheWarm = false
}
