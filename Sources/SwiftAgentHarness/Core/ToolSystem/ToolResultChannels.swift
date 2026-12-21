import EasyJSON
import Foundation
import SwiftAgentKit

/// A tool result's three audiences: `content` for the model on a direct call, `structuredOutput` for programs and
/// other tools that call this one, and display data for surfaces.
///
/// `structuredOutput` rides in ``ToolResult/metadata`` under ``structuredOutputKey``. A tool that declares an
/// `outputSchema` must return it on success; the harness validates it and, if it is missing or invalid, removes it
/// and records why under ``structuredOutputErrorKey``, so programs see the failure while the model still gets the
/// content.
enum ToolResultChannels {
    static let structuredOutputKey = "structuredOutput"
    static let structuredOutputErrorKey = "structuredOutputError"
    static let outputSchemaTagPrefix = "output-schema:"
    /// The most structured output one result may carry to a program.
    static let maxStructuredOutputBytes = 1_048_576

    // MARK: - Declaring an output schema

    /// Declares a tool's `outputSchema` through its policy tags.
    static func outputSchemaTag(_ schema: JSON) -> ToolPolicyTag {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(schema)) ?? Data("{}".utf8)
        return ToolPolicyTag(rawValue: outputSchemaTagPrefix + String(decoding: data, as: UTF8.self))
    }

    static func outputSchema(fromPolicyTags tags: [ToolPolicyTag]) -> JSON? {
        for tag in tags where tag.rawValue.hasPrefix(outputSchemaTagPrefix) {
            let raw = tag.rawValue.dropFirst(outputSchemaTagPrefix.count)
            if let schema = try? JSONDecoder().decode(JSON.self, from: Data(raw.utf8)), case .object = schema {
                return schema
            }
        }
        return nil
    }

    // MARK: - Reading and writing the structured channel

    static func structuredOutput(of result: ToolResult) -> JSON? {
        guard case .object(let fields) = result.metadata else { return nil }
        return fields[structuredOutputKey]
    }

    static func structuredOutputError(of result: ToolResult) -> String? {
        guard case .object(let fields) = result.metadata, case .string(let message)? = fields[structuredOutputErrorKey] else {
            return nil
        }
        return message
    }

    /// The result with `structuredOutput` set (or removed when nil), every other field unchanged.
    static func replacingStructuredOutput(_ value: JSON?, error: String? = nil, in result: ToolResult) -> ToolResult {
        var fields: [String: JSON] = [:]
        if case .object(let existing) = result.metadata { fields = existing }
        fields[structuredOutputKey] = value
        fields[structuredOutputErrorKey] = error.map(JSON.string)
        let metadata = JSON.object(fields)
        if result.parts.isEmpty {
            return ToolResult(success: result.success, content: result.content, metadata: metadata, toolCallId: result.toolCallId, error: result.error)
        }
        return ToolResult(success: result.success, parts: result.parts, metadata: metadata, toolCallId: result.toolCallId, error: result.error)
    }

    /// A successful result carrying both channels: `content` for the model, `structuredOutput` for callers.
    static func result(content: String, structuredOutput: JSON, toolCallId: String?) -> ToolResult {
        ToolResult(success: true, content: content, metadata: .object([structuredOutputKey: structuredOutput]), toolCallId: toolCallId)
    }

    /// Fields that keep their own caps, so trimming a result's other metadata leaves them alone.
    static let separatelyCappedKeys = [structuredOutputKey, ToolResultDetails.metadataKey]

    // MARK: - Enforcement

    /// Checks a result against the tool's `outputSchema`. Undeclared tools pass through; a declared tool's
    /// structured output is kept only when present and valid. Error results may omit it.
    static func validating(_ result: ToolResult, toolName: String, outputSchema: JSON?) -> ToolResult {
        guard let outputSchema, result.success else { return result }
        guard let output = structuredOutput(of: result) else {
            return replacingStructuredOutput(nil, error: "\(toolName) returned no structured output, but declares an output schema.", in: result)
        }
        if let size = try? JSONEncoder().encode(output).count, size > maxStructuredOutputBytes {
            return replacingStructuredOutput(nil, error: "\(toolName) returned \(size) bytes of structured output, more than the \(maxStructuredOutputBytes)-byte limit.", in: result)
        }
        if let problem = JSONSchemaValidator.firstViolation(of: output, against: outputSchema) {
            return replacingStructuredOutput(nil, error: "\(toolName) returned structured output that doesn't match its output schema: \(problem)", in: result)
        }
        return result
    }

    /// Applies a result hook so it can't leave the two channels disagreeing. A hook that rewrites `content` (a
    /// redaction, say) but leaves `structuredOutput` as it was would let a program read what the model was not
    /// allowed to, so the structured channel is dropped unless the hook changed it too.
    static func applyingContentHook(
        _ hook: (ToolResult) async -> ToolResult,
        to result: ToolResult,
        toolName: String
    ) async -> ToolResult {
        let before = structuredOutput(of: result)
        var after = await hook(result)
        guard after.content != result.content || after.parts != result.parts else { return after }
        // The details describe what the hook just took out.
        if case .object(var fields) = after.metadata, fields.removeValue(forKey: ToolResultDetails.metadataKey) != nil {
            after = after.replacingMetadata(.object(fields))
        }
        guard let before,
              let unchanged = structuredOutput(of: after),
              JSONSchemaValidator.equal(unchanged, before)
        else { return after }
        return replacingStructuredOutput(
            nil,
            error: "A result hook changed \(toolName)'s output without updating its structured output, so only the text is available.",
            in: after
        )
    }

    /// What a program or calling tool receives: the validated structured output when the tool declares a schema,
    /// otherwise the result's text. A declared tool whose structured output failed validation yields an error.
    static func programValue(of result: ToolResult, declaresOutputSchema: Bool) -> Result<JSON, ProgramValueError> {
        if declaresOutputSchema, result.success {
            if let output = structuredOutput(of: result) { return .success(output) }
            return .failure(ProgramValueError(message: structuredOutputError(of: result) ?? "Missing structured output."))
        }
        return .success(.string(result.success ? result.content : (result.error ?? result.content)))
    }

    struct ProgramValueError: Error, Sendable, Equatable {
        let message: String
    }
}
