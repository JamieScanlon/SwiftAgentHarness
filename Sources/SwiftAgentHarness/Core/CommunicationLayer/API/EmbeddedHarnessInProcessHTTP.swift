import Foundation
import NIOCore
import Vapor

/// What the harness knows about an input it submits to itself: how far to trust it, and who or what sent it.
struct InProcessInputSource: Sendable, Equatable {
    var trust: TrustLevel?
    var surface: String?
    var senderID: String?
    var automation: AutomationReference?
}

/// Only ``EmbeddedHarnessInProcessHTTP`` stores this, so a handler that finds one knows the harness itself sent the
/// request. The same facts in a request body are claims.
private struct RequestInputSourceKey: StorageKey {
    typealias Value = InProcessInputSource
}

extension Request {
    var inProcessInputSource: InProcessInputSource? { storage[RequestInputSourceKey.self] }

    /// Whether the harness's own process sent this request, with no wire in between.
    var isInProcess: Bool { storage[InProcessRequestKey.self] == true }
}

private struct InProcessRequestKey: StorageKey {
    typealias Value = Bool
}

/// Dispatches HTTP requests through a Vapor application's route pipeline without a listen socket.
enum EmbeddedHarnessInProcessHTTP {
    static func perform(
        app: Application,
        method: HTTPMethod,
        path: String,
        headers: HTTPHeaders,
        body: ByteBuffer,
        source: InProcessInputSource? = nil
    ) async throws -> EmbeddedLoopbackHTTPResponse {
        try await app.asyncBoot()

        var requestHeaders = headers
        requestHeaders.replaceOrAdd(
            name: .contentLength,
            value: body.readableBytes.description
        )

        let eventLoop = app.eventLoopGroup.next()
        let request = Request(
            application: app,
            method: method,
            url: URI(path: path),
            headers: requestHeaders,
            collectedBody: body.readableBytes == 0 ? nil : body,
            remoteAddress: nil,
            logger: app.logger,
            on: eventLoop
        )
        request.storage[RequestInputSourceKey.self] = source
        request.storage[InProcessRequestKey.self] = true

        let response = try await app.responder.respond(to: request).get()
        let responseBody = try await response.body.collect(on: eventLoop).get()
            ?? ByteBufferAllocator().buffer(capacity: 0)

        return EmbeddedLoopbackHTTPResponse(
            status: response.status,
            headers: response.headers,
            body: responseBody
        )
    }
}
