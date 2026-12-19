import Foundation
import Logging

/// Something that happened on a device that the agent should hear about, such as a changed file, an arrival at a place,
/// or a focus mode turning on. It may start work, and is never read as the owner's own words.
public struct DeviceEvent: Codable, Sendable, Equatable {
    /// The device's name for this event. Sending the event again under the same id has no effect.
    public var eventId: String
    /// What sort of event it is, such as `file`, `location` or `focus`. Events of one sort share a conversation.
    public var kind: String
    public var text: String
    public var occurredAt: Date?
    /// The folder the event is about.
    public var workspace: String?
    /// The conversation to tell. Unset, the device's events of this kind have one of their own.
    public var conversationId: UUID?
    /// The text comes from somewhere the owner didn't vouch for, such as a download.
    public var fromStranger: Bool

    public init(
        eventId: String = UUID().uuidString.lowercased(),
        kind: String,
        text: String,
        occurredAt: Date? = nil,
        workspace: String? = nil,
        conversationId: UUID? = nil,
        fromStranger: Bool = false
    ) {
        self.eventId = eventId
        self.kind = kind
        self.text = text
        self.occurredAt = occurredAt
        self.workspace = workspace
        self.conversationId = conversationId
        self.fromStranger = fromStranger
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try c.decode(String.self, forKey: .eventId)
        kind = try c.decode(String.self, forKey: .kind)
        text = try c.decode(String.self, forKey: .text)
        occurredAt = try c.decodeIfPresent(Date.self, forKey: .occurredAt)
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace)
        conversationId = try c.decodeIfPresent(UUID.self, forKey: .conversationId)
        fromStranger = try c.decodeIfPresent(Bool.self, forKey: .fromStranger) ?? false
    }

    private static let maxTextBytes = 64 * 1024

    var isWellFormed: Bool {
        let isName = { (text: String) in
            (1...64).contains(text.utf8.count) && text.unicodeScalars.allSatisfy {
                "a"..."z" ~= $0 || "A"..."Z" ~= $0 || "0"..."9" ~= $0 || $0 == "-" || $0 == "_" || $0 == "."
            }
        }
        return isName(eventId) && isName(kind) && text.utf8.count <= Self.maxTextBytes
    }
}

/// What became of a device's event.
public enum DeviceEventOutcome: String, Codable, Sendable {
    case accepted
    /// It was accepted before.
    case duplicate
    /// It won't be acted on: too many events, over budget, or not allowed. Sending it again won't help.
    case refused
    /// Nothing here takes events now. The device may send it again later.
    case unavailable
}

/// Turns device events into triggers, which then pass the same gates as any other.
struct DeviceEventIngressAdapter: Sendable {
    let dispatch: TriggerDispatchService
    let logger: Logger

    static func trigger(for event: DeviceEvent, from identity: DeviceSessionIdentity, receivedAt: Date = Date()) -> HarnessTrigger {
        var metadata = ["deviceId": identity.deviceId, "eventKind": event.kind]
        if let workspace = event.workspace { metadata["workspace"] = workspace }
        if let occurredAt = event.occurredAt { metadata["occurredAt"] = occurredAt.ISO8601Format() }
        if let conversationID = event.conversationId { metadata["conversationID"] = conversationID.uuidString }
        if let accountID = identity.accountID { metadata["ownerAccountID"] = accountID.uuidString }
        let id = "device:\(identity.deviceId):\(event.eventId)"
        return HarnessTrigger(
            id: id,
            source: .device,
            sourceMetadata: metadata,
            receivedAt: Int64(receivedAt.timeIntervalSince1970 * 1000),
            payload: event.text,
            payloadFormat: .structured,
            initiator: TriggerInitiator(kind: .external, id: identity.deviceId),
            trust: event.fromStranger ? .unknownParty : .knownParty,
            routingMode: event.conversationId == nil ? .isolated : .threaded,
            correlation: TriggerCorrelation.fromPayload(
                rootId: nil, parentTriggerId: nil, correlationId: nil, fallbackTriggerID: id
            )
        )
    }

    func ingest(_ event: DeviceEvent, from identity: DeviceSessionIdentity) async -> DeviceEventOutcome {
        do {
            return switch try await dispatch.ingest(Self.trigger(for: event, from: identity)).decision {
            case .admitted: .accepted
            case .dedupHit: .duplicate
            case .rateLimited, .unauthorized, .overBudget: .refused
            }
        } catch {
            logger.warning("[Devices] an event could not be handed on: \(error)")
            return .refused
        }
    }
}
