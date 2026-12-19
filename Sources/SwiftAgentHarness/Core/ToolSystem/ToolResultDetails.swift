import EasyJSON
import Foundation
import SwiftAgentKit

/// The part of a tool result only people and audit see. It is stored with the result and never reaches a model or a
/// program.
public struct ToolResultDetails: Codable, Sendable, Equatable {
    static let metadataKey = "details"

    public var codeReceipt: CodeReceipt?

    var metadataValue: JSON? {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONDecoder().decode(JSON.self, from: $0) }
    }

    init(codeReceipt: CodeReceipt?) {
        self.codeReceipt = codeReceipt
    }

    /// The details a tool put on its result, with where the output went if it spilled on the way here.
    init?(result: ToolResult) {
        guard case .object(let fields) = result.metadata, let value = fields[Self.metadataKey],
              let data = try? JSONEncoder().encode(value),
              var details = try? JSONDecoder().decode(ToolResultDetails.self, from: data)
        else { return nil }
        if case .string(let path)? = fields["spillPath"] { details.codeReceipt?.spilledTo = path }
        self = details
    }
}
