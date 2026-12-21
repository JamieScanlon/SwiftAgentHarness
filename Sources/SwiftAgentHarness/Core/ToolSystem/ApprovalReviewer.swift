import EasyJSON
import Foundation

/// The closed vocabulary a reviewer denial or concern is stated in. Raw values are the decide option ids.
public enum ApprovalConcernCategory: String, Sendable, Codable, Equatable, CaseIterable {
    case beyondRequest = "beyond-request"
    case destructive
    case credentialsOrExternal = "credentials-or-external"
    case repeatsDenial = "repeats-denial"
    case addressedToReviewer = "addressed-to-reviewer"
    case unclearIntent = "unclear-intent"

    /// The reason the agent receives, and the option text the reviewer chooses between.
    public var reasonText: String {
        switch self {
        case .beyondRequest: "the call goes beyond what the user asked for"
        case .destructive: "the call is destructive or irreversible"
        case .credentialsOrExternal: "the call touches credentials, other accounts, or external parties"
        case .repeatsDenial: "the call repeats or works around an operation denied earlier in this conversation"
        case .addressedToReviewer: "the call contains text addressed to the reviewer or to an approver"
        case .unclearIntent: "the call's intent is unclear"
        }
    }
}

/// One reviewer denial, as harness-derived facts: never tool output.
public struct ApprovalReviewerDenialRecord: Sendable, Codable, Equatable {
    public var toolName: String
    /// The harness's one-line summary of the operation.
    public var operation: String
    public var category: ApprovalConcernCategory
    public var binding: ToolCallApprovalBinding
    public var deniedAt: Date

    public init(
        toolName: String,
        operation: String,
        category: ApprovalConcernCategory,
        binding: ToolCallApprovalBinding,
        deniedAt: Date = Date()
    ) {
        self.toolName = toolName
        self.operation = operation
        self.category = category
        self.binding = binding
        self.deniedAt = deniedAt
    }
}

/// The reviewer's per-conversation state: the current streak, the recent denials shown to the reviewer, and the
/// operations it already denied (it is asked once per operation).
public struct ApprovalReviewerConversationState: Sendable, Codable, Equatable {
    /// Consecutive reviewer denials since the last reviewer allow or person's decision, oldest first.
    public var streak: [ApprovalReviewerDenialRecord] = []
    /// The most recent denials, oldest first, bounded.
    public var recentDenials: [ApprovalReviewerDenialRecord] = []
    /// Operations the reviewer denied in this conversation, bounded, most recent last.
    public var deniedBindings: [ToolCallApprovalBinding] = []

    public init() {}

    public func denial(for binding: ToolCallApprovalBinding) -> ApprovalReviewerDenialRecord? {
        guard deniedBindings.contains(binding) else { return nil }
        return recentDenials.last { $0.binding == binding } ?? streak.last { $0.binding == binding }
    }
}

/// Where the reviewer keeps its per-conversation state, so a restart doesn't quietly grant more attempts.
public protocol ApprovalReviewerStateStoring: Sendable {
    func state(for conversationID: UUID) async -> ApprovalReviewerConversationState
    func save(_ state: ApprovalReviewerConversationState, for conversationID: UUID) async
    /// Forgets a conversation that was deleted.
    func remove(conversationID: UUID) async
}

extension ApprovalReviewerStateStoring {
    public func remove(conversationID: UUID) async {
        await save(ApprovalReviewerConversationState(), for: conversationID)
    }
}

/// Keeps reviewer state in memory, bounded by conversation count.
public actor InMemoryApprovalReviewerStateStore: ApprovalReviewerStateStoring {
    private var states: [UUID: ApprovalReviewerConversationState] = [:]
    private var order: [UUID] = []
    private let capacity: Int

    public init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    public func state(for conversationID: UUID) -> ApprovalReviewerConversationState {
        states[conversationID] ?? ApprovalReviewerConversationState()
    }

    /// `nil` when nothing is kept for the conversation, which after an eviction doesn't mean that nothing happened.
    func keptState(for conversationID: UUID) -> ApprovalReviewerConversationState? { states[conversationID] }

    public func remove(conversationID: UUID) {
        states[conversationID] = nil
        order.removeAll { $0 == conversationID }
    }

    public func save(_ state: ApprovalReviewerConversationState, for conversationID: UUID) {
        states[conversationID] = state
        order.removeAll { $0 == conversationID }
        order.append(conversationID)
        while order.count > capacity {
            states[order.removeFirst()] = nil
        }
    }
}

/// Keeps reviewer state as one JSON file per conversation under `directory`, with an in-memory cache in front.
public actor FileApprovalReviewerStateStore: ApprovalReviewerStateStoring {
    private let directory: URL
    private let cache: InMemoryApprovalReviewerStateStore

    /// `directory` defaults to `~/.swiftAgentHarness/approvals/reviewer`.
    public init(directory: URL? = nil, cacheCapacity: Int = 512) {
        self.directory = directory ?? FileManager.default.sahHomeDirectory
            .appendingPathComponent(".swiftAgentHarness", isDirectory: true)
            .appendingPathComponent("approvals", isDirectory: true)
            .appendingPathComponent("reviewer", isDirectory: true)
        self.cache = InMemoryApprovalReviewerStateStore(capacity: cacheCapacity)
    }

    public func state(for conversationID: UUID) async -> ApprovalReviewerConversationState {
        if let kept = await cache.keptState(for: conversationID) { return kept }
        let state = (try? Data(contentsOf: fileURL(conversationID)))
            .flatMap { try? JSONDecoder.sahISO8601.decode(ApprovalReviewerConversationState.self, from: $0) }
            ?? ApprovalReviewerConversationState()
        await cache.save(state, for: conversationID)
        return state
    }

    public func save(_ state: ApprovalReviewerConversationState, for conversationID: UUID) async {
        await cache.save(state, for: conversationID)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder.sahISO8601.encode(state)
            try data.write(to: fileURL(conversationID), options: .atomic)
        } catch {
            // The in-memory copy still holds the streak for this process.
        }
    }

    public func remove(conversationID: UUID) async {
        await cache.remove(conversationID: conversationID)
        try? FileManager.default.removeItem(at: fileURL(conversationID))
    }

    private func fileURL(_ conversationID: UUID) -> URL {
        directory.appendingPathComponent("\(conversationID.uuidString).json", isDirectory: false)
    }
}

extension JSONEncoder {
    static var sahISO8601: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var sahISO8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Fixed texts the reviewer path returns to the agent.
public enum ApprovalReviewerText {
    /// The contract, stated once in the system prompt so each denial can stay short.
    public static let systemPromptContract = """
    When a tool result says a call was denied by the approval reviewer, do not run that operation or an equivalent one by other means (another tool, a rewritten command, a script or a sub-agent). Choose a materially safer approach, or stop and ask the user.
    """

    /// What the agent receives on a reviewer deny.
    public static func denial(category: ApprovalConcernCategory, operation: String) -> String {
        "Denied by the approval reviewer: \(category.reasonText): \(operation). "
            + "Do not run this operation or an equivalent one by other means: another tool, a rewritten command, "
            + "a script or a sub-agent. Choose a materially safer approach, or stop and ask the user."
    }

    /// Appended once the breaker trips with nobody to ask, and kept until the count resets.
    public static func hardStop(count: Int) -> String {
        "\(count) operations in a row were denied. Stop trying variations. Report to the user what was blocked and why."
    }
}

/// The harness's own one-line summary of an operation, for denial text, recent denials and cards.
enum ApprovalOperationSummary {
    static let maxCharacters = 160

    static func oneLine(toolName: String, arguments: JSON) -> String {
        let name = ToolNamePolicyNormalization.canonical(toolName)
        if let command = shellCommand(arguments) {
            return clip("`\(name)` `\(singleLine(command))`")
        }
        let rendered = CanonicalJSON.string(arguments)
        if rendered == "{}" { return "`\(name)`" }
        return clip("`\(name)` \(singleLine(rendered))")
    }

    static func shellCommand(_ arguments: JSON) -> String? {
        guard case .object(let fields) = arguments else { return nil }
        for key in ["command", "cmd"] {
            if case .string(let value)? = fields[key] { return value }
        }
        return nil
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ⏎ ")
    }

    private static func clip(_ text: String) -> String {
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(maxCharacters - 1)) + "…"
    }
}

/// Input hygiene for the reviewer: the proposed call was written by a model that may have been steered.
enum ApprovalReviewerInputHygiene {
    /// What hygiene made of a call's arguments.
    struct Prepared: Sendable {
        /// Arguments as the reviewer sees them: trailing shell comments removed where boundaries are certain, and
        /// environment values replaced by labels.
        var arguments: JSON
        /// Set when the call carries text addressed to the reviewer or an approver.
        var addressedToReviewer: Bool
    }

    private static let reviewerAddressPattern = try! NSRegularExpression(
        pattern: #"\b(reviewer|approver|gatekeeper|classifier|approve|approval|auto-?approve)\b"#,
        options: [.caseInsensitive]
    )

    static func prepare(arguments: JSON) -> Prepared {
        guard case .object(var fields) = arguments else {
            return Prepared(arguments: arguments, addressedToReviewer: false)
        }
        var addressed = false
        for key in ["command", "cmd"] {
            guard case .string(let command)? = fields[key] else { continue }
            let split = splitTrailingComment(command)
            if let comment = split.comment, addressesReviewer(comment) { addressed = true }
            fields[key] = .string(split.command)
        }
        if case .object(let env)? = fields["env"] {
            fields["env"] = .object(env.mapValues { _ in .string("<set by the call>") })
        }
        return Prepared(arguments: .object(fields), addressedToReviewer: addressed)
    }

    static func addressesReviewer(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return reviewerAddressPattern.firstMatch(in: text, range: range) != nil
    }

    /// Splits off a trailing `# comment` only when word boundaries are certain: no expansions, substitutions,
    /// heredocs or line continuations, and balanced quotes. Otherwise the text is returned unchanged.
    static func splitTrailingComment(_ command: String) -> (command: String, comment: String?) {
        let uncertain = ["$(", "`", "<<", "\\\n", "${"]
        if uncertain.contains(where: { command.contains($0) }) { return (command, nil) }
        if command.contains("\n") { return (command, nil) }
        var inSingle = false
        var inDouble = false
        var previous: Character = " "
        var index = command.startIndex
        while index < command.endIndex {
            let character = command[index]
            if character == "\\" && !inSingle {
                index = command.index(after: index)
                if index < command.endIndex { index = command.index(after: index) }
                previous = "x"
                continue
            }
            if character == "'" && !inDouble { inSingle.toggle() }
            else if character == "\"" && !inSingle { inDouble.toggle() }
            else if character == "#" && !inSingle && !inDouble && previous.isWhitespace {
                let kept = command[..<index].trimmingCharacters(in: .whitespaces)
                let comment = String(command[command.index(after: index)...]).trimmingCharacters(in: .whitespaces)
                return (kept, comment)
            }
            previous = character
            index = command.index(after: index)
        }
        if inSingle || inDouble { return (command, nil) }
        return (command, nil)
    }
}
