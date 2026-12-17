import Foundation
import SwiftAgentKit
import SwiftAgentKitMCP
import Synchronization

/// A server asked for a sign-in during a connection that nobody is waiting in front of.
struct MCPSignInNeededError: LocalizedError {
    var errorDescription: String? { "It needs a person to sign in. Connect it again to start the sign-in." }
}

/// The sign-in step for servers whose host gave no handler of its own: it opens the browser and waits for the local
/// callback. A reconnect the harness makes on its own doesn't get that far, since nobody asked for a browser then.
final class MCPInteractiveSignIn: OAuthCallbackReceiver {
    typealias MakeReceiver = @Sendable (_ port: UInt16, _ path: String) -> any OAuthCallbackReceiver

    private let openPage: @Sendable (URL) -> Void
    private let makeReceiver: MakeReceiver
    private let redirect = Mutex<URL?>(nil)

    init(
        openPage: @escaping @Sendable (URL) -> Void = { OAuthCallbackServer.openAuthorizationURL($0) },
        makeReceiver: @escaping MakeReceiver = { OAuthCallbackServer(port: $0, callbackPath: $1) }
    ) {
        self.openPage = openPage
        self.makeReceiver = makeReceiver
    }

    func makeHandler(tokenStorage: (any OAuthTokenStorage)? = nil) -> MCPOAuthHandler {
        MCPOAuthHandler(tokenStorage: tokenStorage, authenticator: makeAuthenticator())
    }

    func makeAuthenticator() -> OAuthAuthenticator {
        OAuthAuthenticator(callbackReceiver: self, urlOpener: { [self] in open($0) })
    }

    private func open(_ page: URL) {
        guard !MCPServerConnections.isReconnectingOnItsOwn else { return }
        let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems
        let target = items?.first { $0.name == "redirect_uri" }?.value.flatMap(URL.init(string:))
        redirect.withLock { $0 = target }
        openPage(page)
    }

    func waitForCallback(timeout: TimeInterval) async throws -> OAuthCallbackServer.CallbackResult {
        guard !MCPServerConnections.isReconnectingOnItsOwn else { throw MCPSignInNeededError() }
        guard let target = redirect.withLock({ $0 }) else { throw OAuthError.invalidURL }
        let receiver = makeReceiver(UInt16(target.port ?? 8080), target.path.isEmpty ? "/oauth/callback" : target.path)
        return try await receiver.waitForCallback(timeout: timeout)
    }
}
