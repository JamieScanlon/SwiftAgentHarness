import CryptoKit
import Foundation
import SwiftAgentKit

/// A call to a device, remembered for as long as the device may still have something to say about it.
struct DeviceCallRecord: Codable, Sendable, Equatable {
    var callId: String
    var deviceId: String
    var conversationID: UUID
    /// Absent for work that answers with a message of its own, such as an agent's.
    var toolCallID: String?
    /// What was called, in the device's own words.
    var name: String
    var sentAt: Date
    /// The Gateway process that sent it.
    var process: UUID
    /// The conversation was told that nobody knows what came of it.
    var wasReportedUnknown = false
}

/// Where sent calls are remembered across restarts of the Gateway.
protocol DeviceCallRecording: Sendable {
    func deviceCallRecords() async throws -> [DeviceCallRecord]
    func saveDeviceCallRecord(_ record: DeviceCallRecord) async throws
    func deleteDeviceCallRecord(_ callId: String) async throws
}

/// What a device says about a call after the conversation was told that its outcome is unknown.
enum DeviceLateOutcome: Sendable {
    case completed(DeviceCallResult)
    /// The device has no trace of the call.
    case neverArrived
    /// The device took it and can't say either, so there is nothing to tell.
    case stillUnknown
}

/// The entry a conversation gets when a device reports late.
enum DeviceLateOutcomeNote {
    static let prefix = "[Late device report]"
    /// Enough for the model to see what happened. It can ask the device for the rest.
    private static let maxLength = 8000

    /// `nil` when there is nothing to tell.
    static func text(_ outcome: DeviceLateOutcome, for record: DeviceCallRecord, deviceName: String) -> String? {
        let name = record.name.isEmpty ? "a call" : "\"\(record.name)\""
        let call = record.toolCallID.map { " (call \($0))" } ?? ""
        let lead = "\(prefix) \(deviceName) is back. Earlier, the outcome of \(name)\(call) was reported as unknown."
        switch outcome {
        case .stillUnknown: return nil
        case .neverArrived:
            return "\(lead) It never arrived on the device, so nothing ran. Calling it again is safe."
        case .completed(let answer):
            let result = DeviceCallRunner.toolResult(answer, toolCallID: record.toolCallID)
            var content = result.success ? result.content : result.error ?? result.content
            if content.count > maxLength { content = content.prefix(maxLength) + "\n[cut here]" }
            let verdict = result.success ? "It did complete, so don't repeat it." : "It ran and ended with an error."
            guard !content.isEmpty else { return "\(lead) \(verdict)" }
            return "\(lead) \(verdict) The device's answer:\n" + ExternalContentEnvelope.wrap(content, options: .init(
                source: .api, from: deviceName, subject: nil, includeSecurityPreamble: false
            ))
        }
    }

    /// The same for every report about one call, so it is written once however often the device repeats it.
    static func messageID(callId: String) -> UUID {
        UUID(digesting: "late-device-report:\(callId)")
    }
}

extension UUID {
    /// The same for the same text, in every process.
    init(digesting text: String) {
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50
        bytes[8] = bytes[8] & 0x3F | 0x80
        self = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

extension AgentRuntimeSessionService {
    /// Adds what a device said late to the conversation. The tool result that said "unknown" stays as it is.
    /// - Returns: Whether the matter is closed. `false` while a run is in flight that isn't between two model calls.
    func recordLateDeviceOutcome(_ outcome: DeviceLateOutcome, of record: DeviceCallRecord, betweenCallsOf runID: UUID?) async -> Bool {
        guard let conversation = await modelConversation(id: record.conversationID) else { return true }
        if runID == nil, await inFlightRunID(conversationID: record.conversationID) != nil { return false }
        let id = DeviceLateOutcomeNote.messageID(callId: record.callId)
        guard !conversation.messages.contains(where: { $0.id == id }) else { return true }
        // Left by a process that ended in the middle. The answer may have made it into the transcript all the same.
        if !record.wasReportedUnknown, !Self.saysUnknown(conversation.messages, about: record.toolCallID) { return true }
        let device = (try? await deps.devices.device(record.deviceId))?.name ?? "The device"
        guard let text = DeviceLateOutcomeNote.text(outcome, for: record, deviceName: device) else { return true }
        do {
            try await appendAgentLoopMessage(
                HarnessInjectedMessageMetadata.systemMessage(id: id, content: text),
                conversationID: record.conversationID,
                runID: runID,
                metadata: nil
            )
            return true
        } catch {
            deps.logger?.warning("[Devices] a late report could not be written conversationID=\(record.conversationID.uuidString): \(error)")
            return false
        }
    }

    /// Whether the transcript's result for a call is the one written for calls that an ending process cut off.
    private static func saysUnknown(_ messages: [Message], about toolCallID: String?) -> Bool {
        guard let toolCallID else { return false }
        let result = messages.last { message in
            // A call made from inside a program is answered by the program's own result.
            message.role == .tool && message.toolCallId.map { toolCallID == $0 || toolCallID.hasPrefix($0 + ".") } == true
        }
        return result?.content.contains(interruptedToolResultText) == true
    }
}
