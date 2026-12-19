import Logging

/// Keeps credentials out of the log: every value the harness has resolved, whoever owns it, well-known token shapes,
/// and metadata fields such as `password` or `authorization`.
///
/// The harness wraps the loggers it is given. Wrap the handler you bootstrap too, so loggers that other code creates
/// are covered:
///
/// ```swift
/// LoggingSystem.bootstrap { label in
///     SecretRedactingLogHandler(wrapping: StreamLogHandler.standardOutput(label: label))
/// }
/// ```
public struct SecretRedactingLogHandler: LogHandler {
    private var base: any LogHandler
    private static let maximumDepth = 8

    public init(wrapping base: any LogHandler) {
        self.base = base
    }

    public var logLevel: Logger.Level {
        get { base.logLevel }
        set { base.logLevel = newValue }
    }

    public var metadata: Logger.Metadata {
        get { base.metadata }
        set { base.metadata = Self.scrub(newValue) }
    }

    public var metadataProvider: Logger.MetadataProvider? {
        get { base.metadataProvider }
        set { base.metadataProvider = newValue.map { provider in Logger.MetadataProvider { Self.scrub(provider.get()) } } }
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { base[metadataKey: key] }
        set { base[metadataKey: key] = newValue.map { Self.scrub($0, named: key) } }
    }

    public func log(event: LogEvent) {
        var event = event
        event.message = "\(Self.scrub(event.message.description))"
        event.metadata = event.metadata.map { Self.scrub($0) }
        if let error = event.error {
            let text = "\(error)"
            let scrubbed = Self.scrub(text)
            if scrubbed != text { event.error = RedactedError(description: scrubbed) }
        }
        base.log(event: event)
    }

    private struct RedactedError: Error, CustomStringConvertible {
        let description: String
    }

    private static func scrub(_ text: String) -> String {
        SecretPatterns.masking(SecretRedactionRegistry.scrubForOperator(text))
    }

    private static func scrub(_ metadata: Logger.Metadata, depth: Int = 0) -> Logger.Metadata {
        Dictionary(uniqueKeysWithValues: metadata.map { ($0, scrub($1, named: $0, depth: depth)) })
    }

    private static func scrub(_ value: Logger.Metadata.Value, named name: String? = nil, depth: Int = 0) -> Logger.Metadata.Value {
        if let name, SecretPatterns.isSensitiveField(name) { return .string(SecretPatterns.fieldMarker) }
        switch value {
        case .string(let text): return .string(scrub(text))
        case .stringConvertible(let item):
            let text = item.description
            let scrubbed = scrub(text)
            return scrubbed == text ? value : .string(scrubbed)
        case .array, .dictionary:
            guard depth < maximumDepth else { return .string(SecretScrubber.depthMarker) }
            if case .array(let items) = value { return .array(items.map { scrub($0, depth: depth + 1) }) }
            if case .dictionary(let items) = value { return .dictionary(scrub(items, depth: depth + 1)) }
            return value
        @unknown default: return .string(scrub("\(value)"))
        }
    }
}

extension Logger {
    /// This logger, writing through a ``SecretRedactingLogHandler``.
    func redactingSecrets() -> Logger {
        guard !(handler is SecretRedactingLogHandler) else { return self }
        var logger = self
        logger.handler = SecretRedactingLogHandler(wrapping: handler)
        return logger
    }
}
