import Foundation
import SwiftAgentKit

/// Per-turn content that would otherwise change the system prompt every turn (today's date), rendered once when a
/// run opens and stored right after the run's opening entry. Later requests in the run, and every later turn, replay
/// it byte for byte; the next run adds its own and never edits an earlier one.
enum TurnContextCarrier {
    static let openingTag = "<turn-context>"
    static let closingTag = "</turn-context>"

    /// The carrier's text, or nil when there is nothing per-turn to carry.
    static func render(at date: Date, configuration: PromptAssemblyConfiguration) -> String? {
        guard configuration.turnContextCarrier else { return nil }
        var lines: [String] = []
        if configuration.includeCurrentDateTime {
            lines.append("Today is \(SystemPrompt.dateString(from: date)).")
        }
        guard !lines.isEmpty else { return nil }
        return ([openingTag] + lines + [closingTag]).joined(separator: "\n")
    }

    static func message(at date: Date, configuration: PromptAssemblyConfiguration, id: UUID = UUID()) -> Message? {
        guard let content = render(at: date, configuration: configuration) else { return nil }
        return HarnessInjectedMessageMetadata.systemMessage(id: id, content: content, timestamp: date)
    }

    /// A carrier for notes a run renders at its first model call (trigger reminder, recall, skill shortlist).
    static func message(notes: [String], at date: Date = Date(), id: UUID = UUID()) -> Message? {
        guard !notes.isEmpty else { return nil }
        let content = ([openingTag, notes.joined(separator: "\n\n"), closingTag]).joined(separator: "\n")
        return HarnessInjectedMessageMetadata.systemMessage(id: id, content: content, timestamp: date)
    }

    static func isCarrier(_ message: Message) -> Bool {
        message.role == .system && message.content.hasPrefix(openingTag)
    }
}

/// How a binding receives harness notes that sit inside the history (turn carriers and context updates).
enum InHistoryNoteEncoding {
    static func isInHistoryNote(_ message: Message) -> Bool {
        TurnContextCarrier.isCarrier(message) || ContextUpdateMessage.isUpdate(message) || EffortMarkers.isMarker(message)
    }

    /// Native bindings keep the note as a later system message. Otherwise a carrier becomes a user-role note at the
    /// same point; a context update does too under `note`, and under `collapse` it stays out of the request, because
    /// collapsed changes reach the model through the leading prompt at the next rebuild point.
    static func encode(_ messages: [Message], prompt: ProviderPromptUpdateEncoding) -> [Message] {
        guard prompt != .native, messages.contains(where: isInHistoryNote) else { return messages }
        return messages.compactMap { message in
            guard isInHistoryNote(message) else { return message }
            if prompt == .collapse, ContextUpdateMessage.isUpdate(message) { return nil }
            return Message(id: message.id, role: .user, content: message.content, timestamp: message.timestamp, toolCalls: [])
        }
    }
}

/// Applies the binding's in-history note encoding right above its adapter.
struct InHistoryNoteEncodingLLM: LLMProtocol, AdapterAuthProbing {
    let base: any LLMProtocol
    let encoding: ProviderPromptUpdateEncoding

    var currentState: LLMRuntimeState { base.currentState }
    var stateUpdates: AsyncStream<LLMRuntimeState> { base.stateUpdates }
    func getModelName() -> String { base.getModelName() }
    func getCapabilities() -> [LLMCapability] { base.getCapabilities() }
    func getRequestFeatures() -> ModelRequestFeatures { base.getRequestFeatures() }

    func validateAuth() async -> Bool {
        guard let probe = base as? any AdapterAuthProbing else { return true }
        return await probe.validateAuth()
    }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        try await base.send(InHistoryNoteEncoding.encode(messages, prompt: encoding), config: config)
    }

    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        base.stream(InHistoryNoteEncoding.encode(messages, prompt: encoding), config: config)
    }

    func generateImage(_ config: ImageGenerationRequestConfig) async throws -> ImageGenerationResponse {
        try await base.generateImage(config)
    }
}
