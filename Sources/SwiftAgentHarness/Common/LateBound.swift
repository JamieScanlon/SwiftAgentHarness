import Synchronization

/// A value one part of the harness provides after another part that uses it was built.
final class LateBound<Value: Sendable>: Sendable {
    private let stored = Mutex<Value?>(nil)
    init() {}
    var value: Value? { stored.withLock { $0 } }
    func install(_ value: Value) { stored.withLock { $0 = value } }
}
