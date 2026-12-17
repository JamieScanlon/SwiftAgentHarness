import CryptoKit
import Foundation
import Synchronization

/// Encrypts what a sealed park stores: its checkpoint, its card and the signal value that answers it. The key is
/// loaded the first time a park needs it, and lives outside the catalog so it outlasts a restart.
final class ParkSealer: Sendable {
    private struct State {
        var provider: any SecretStoreKeyProviding
        var key: SymmetricKey?
    }

    private let state: Mutex<State>

    init(provider: any SecretStoreKeyProviding = ParkSealer.defaultKeyProvider) {
        state = Mutex(State(provider: provider))
    }

    static var defaultKeyProvider: any SecretStoreKeyProviding {
        DefaultSecretKeyProvider(
            fallbackKeyURL: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".swiftAgentHarness/park-key"),
            account: "park-key"
        )
    }

    func setKeyProvider(_ provider: any SecretStoreKeyProviding) {
        state.withLock { $0 = State(provider: provider) }
    }

    /// `runID` is bound to the ciphertext, so a value copied into another run's record doesn't open there.
    func seal(_ text: String, runID: UUID) throws -> String {
        let box = try AES.GCM.seal(Data(text.utf8), using: key(), authenticating: Data(runID.uuidString.utf8))
        guard let combined = box.combined else { throw SecretStoreError.backendFailure }
        return combined.base64EncodedString()
    }

    func open(_ sealed: String, runID: UUID) throws -> String {
        guard let data = Data(base64Encoded: sealed) else { throw SecretStoreError.backendFailure }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key(), authenticating: Data(runID.uuidString.utf8))
        return String(decoding: plain, as: UTF8.self)
    }

    private func key() throws -> SymmetricKey {
        try state.withLock { state in
            if let key = state.key { return key }
            let key = try state.provider.loadOrCreateKey()
            state.key = key
            return key
        }
    }
}
