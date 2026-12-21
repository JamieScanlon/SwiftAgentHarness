import Foundation
import Synchronization

/// Provider credentials an auth-profiles file names by ``SecretRef``, resolved once when the harness activates so a
/// store outage shows up then, as unresolved references, rather than in the middle of a turn.
public final class AuthSecretSnapshot: Sendable {
    struct State {
        var values: [SecretRef: String] = [:]
        var unresolved: [SecretRef: String] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    func value(for ref: SecretRef) -> String? {
        state.withLock { $0.values[ref] }
    }

    /// References that didn't resolve at the last activation, with why. A profile that names one isn't offered.
    public var unresolvedReferences: [SecretRef: String] {
        state.withLock { $0.unresolved }
    }

    /// Replaces the snapshot with what `refs` resolve to now.
    func activate(_ refs: [SecretRef], resolve: @Sendable (SecretRef) async throws -> SecretBytes) async {
        var next = State()
        for ref in Set(refs) {
            guard ref.source == "store" else {
                next.unresolved[ref] = "the \(ref.source) secret source isn't available"
                continue
            }
            do {
                guard let text = try await resolve(ref).utf8String, !text.isEmpty else {
                    next.unresolved[ref] = "the stored value isn't text"
                    continue
                }
                next.values[ref] = text
            } catch SecretStoreError.notFound(_) {
                next.unresolved[ref] = "no stored secret named \(ref.id)"
            } catch {
                next.unresolved[ref] = "the secret store couldn't be read"
            }
        }
        state.withLock { $0 = next }
    }
}

extension SecretRef {
    /// `{"source": "store", "provider": "builtin", "id": "OPENAI_API_KEY"}`; `source` and `provider` default.
    init?(authProfileValue raw: Any?) {
        guard let object = raw as? [String: Any], let id = object["id"] as? String, !id.isEmpty else { return nil }
        self.init(
            source: (object["source"] as? String) ?? "store",
            provider: (object["provider"] as? String) ?? "builtin",
            id: id
        )
    }
}
