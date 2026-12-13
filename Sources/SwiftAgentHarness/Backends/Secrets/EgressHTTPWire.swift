import Foundation
import NIOCore

/// Reads HTTP/1.1 off a byte stream: a head up to the blank line, then a fixed-length or chunked body. Bytes past
/// what was asked for stay buffered for the next read. An actor, so the stream's iterator can be handed between tasks.
actor EgressByteReader<Base: AsyncIteratorProtocol> where Base.Element == ByteBuffer {
    enum Failure: Error, Equatable { case headTooLarge, truncated, malformedChunk, concurrentRead }

    private var base: Base?
    private var buffer = Data()

    init(_ base: sending Base) {
        self.base = base
    }

    /// The iterator is taken out for the duration of one `next`; reads on one reader never overlap.
    private func pull() async throws -> ByteBuffer? {
        guard var iterator = base.take() else { throw Failure.concurrentRead }
        do {
            let chunk = try await iterator.next(isolation: self)
            base = iterator
            return chunk
        } catch {
            base = iterator
            throw error
        }
    }

    var hasBuffered: Bool { !buffer.isEmpty }

    /// The next bytes, buffered ones first; nil at end of stream.
    func next() async throws -> Data? {
        if !buffer.isEmpty {
            defer { buffer.removeAll() }
            return buffer
        }
        guard let chunk = try await pull() else { return nil }
        return Data(chunk.readableBytesView)
    }

    /// The head, without its terminating blank line; nil if the stream ends before any byte.
    func readHead(limit: Int = 64 * 1024) async throws -> Data? {
        let terminator = Data("\r\n\r\n".utf8)
        while true {
            if let range = buffer.range(of: terminator) {
                let head = buffer[..<range.lowerBound]
                buffer = Data(buffer[range.upperBound...])
                return Data(head)
            }
            guard buffer.count <= limit else { throw Failure.headTooLarge }
            guard let chunk = try await pull() else {
                if buffer.isEmpty { return nil }
                throw Failure.truncated
            }
            buffer.append(contentsOf: chunk.readableBytesView)
        }
    }

    func read(exactly count: Int) async throws -> Data {
        while buffer.count < count {
            guard let chunk = try await pull() else { throw Failure.truncated }
            buffer.append(contentsOf: chunk.readableBytesView)
        }
        let out = buffer.prefix(count)
        buffer = Data(buffer.dropFirst(count))
        return Data(out)
    }

    private func readLine() async throws -> String {
        let crlf = Data("\r\n".utf8)
        while true {
            if let range = buffer.range(of: crlf) {
                let line = buffer[..<range.lowerBound]
                buffer = Data(buffer[range.upperBound...])
                return String(decoding: line, as: UTF8.self)
            }
            guard buffer.count <= 8 * 1024 else { throw Failure.malformedChunk }
            guard let chunk = try await pull() else { throw Failure.truncated }
            buffer.append(contentsOf: chunk.readableBytesView)
        }
    }

    /// The next decoded chunk of a chunked body; nil after the last chunk and any trailers.
    func readChunk() async throws -> Data? {
        let sizeLine = try await readLine()
        let sizeText = sizeLine.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard let size = Int(sizeText, radix: 16), size >= 0 else { throw Failure.malformedChunk }
        if size == 0 {
            while try await !readLine().isEmpty {}
            return nil
        }
        let data = try await read(exactly: size)
        guard try await readLine().isEmpty else { throw Failure.malformedChunk }
        return data
    }
}

/// A parsed request head, before the destination is fixed.
struct EgressRequestHead: Sendable, Equatable {
    var method: String
    var target: String
    var version: String
    var headers: [EgressHeader]

    struct EgressHeader: Sendable, Equatable {
        var name: String
        var value: String
    }

    static func parse(_ data: Data) -> EgressRequestHead? {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: true) ?? []
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
        var headers: [EgressHeader] = []
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  !line[line.startIndex..<colon].contains(where: \.isWhitespace) else { return nil }
            headers.append(EgressHeader(name: String(line[..<colon]), value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        return EgressRequestHead(method: String(parts[0]), target: String(parts[1]), version: String(parts[2]), headers: headers)
    }

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Request framing per RFC 9112: chunked wins over a length; conflicting or invalid lengths are refused.
    var framing: EgressRequest.Framing? {
        if let encoding = header("Transfer-Encoding") {
            guard encoding.lowercased().split(separator: ",").last?.trimmingCharacters(in: .whitespaces) == "chunked" else { return nil }
            return .chunked
        }
        let lengths = Set(headers.filter { $0.name.caseInsensitiveCompare("Content-Length") == .orderedSame }.map(\.value))
        guard !lengths.isEmpty else { return EgressRequest.Framing.none }
        guard lengths.count == 1, let length = Int(lengths.first!), length >= 0 else { return nil }
        return .fixed(length)
    }
}

enum EgressHTTPWire {
    /// Hop-by-hop headers the proxy never forwards; it frames the upstream request itself.
    static let hopByHop: Set<String> = [
        "connection", "keep-alive", "proxy-authorization", "proxy-authenticate", "proxy-connection", "te", "trailer", "expect",
    ]

    /// The upstream request head. The connection closes after one exchange; an upgrade request keeps its upgrade.
    static func serialize(_ request: EgressRequest) -> Data {
        let upgrade = request.header("Upgrade")
        var text = "\(request.method) \(request.target) HTTP/1.1\r\n"
        var sawHost = false
        for header in request.headers {
            let lower = header.name.lowercased()
            if hopByHop.contains(lower) { continue }
            if lower == "upgrade" && upgrade == nil { continue }
            if lower == "host" { sawHost = true }
            text += "\(header.name): \(header.value)\r\n"
        }
        if !sawHost { text = text.replacingOccurrences(of: " HTTP/1.1\r\n", with: " HTTP/1.1\r\nHost: \(hostHeader(request))\r\n", options: [], range: text.range(of: " HTTP/1.1\r\n")) }
        text += upgrade == nil ? "Connection: close\r\n\r\n" : "Connection: Upgrade\r\n\r\n"
        return Data(text.utf8)
    }

    static func hostHeader(_ request: EgressRequest) -> String {
        let defaultPort = request.scheme == "https" ? 443 : 80
        let host = request.host.contains(":") ? "[\(request.host)]" : request.host
        return request.port == defaultPort ? host : "\(host):\(request.port)"
    }

    static func chunk(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        var out = Data((String(data.count, radix: 16) + "\r\n").utf8)
        out.append(data)
        out.append(Data("\r\n".utf8))
        return out
    }

    static let lastChunk = Data("0\r\n\r\n".utf8)

    /// A response the proxy writes itself: a refusal or the CONNECT acknowledgement.
    static func response(status: Int, reason: String, body: String = "", extraHeaders: [String] = [], close: Bool = true) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for header in extraHeaders { text += header + "\r\n" }
        if !body.isEmpty || close {
            text += "Content-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
        }
        if close { text += "Connection: close\r\n" }
        text += "\r\n" + body
        return Data(text.utf8)
    }

    static func refusal(_ refusal: EgressRefusal) -> Data {
        let reasons = [400: "Bad Request", 403: "Forbidden", 407: "Proxy Authentication Required", 413: "Content Too Large", 415: "Unsupported Media Type", 502: "Bad Gateway", 503: "Service Unavailable"]
        let extra = refusal.status == 407 ? ["Proxy-Authenticate: Basic realm=\"egress\""] : []
        return response(status: refusal.status, reason: reasons[refusal.status] ?? "Error", body: refusal.message + "\n", extraHeaders: extra)
    }

    /// The response head with `Connection: close` added, so the client doesn't reuse a connection the proxy ends.
    static func closingResponseHead(_ head: Data) -> (head: Data, status: Int) {
        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let status = lines.first.flatMap { $0.split(separator: " ").dropFirst().first }.flatMap { Int($0) } ?? 0
        if status != 101 {
            lines.removeAll { line in
                let name = line.split(separator: ":", maxSplits: 1).first.map { $0.lowercased() }
                return name == "connection" || name == "keep-alive"
            }
            lines.append("Connection: close")
        }
        return (Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8), status)
    }
}
