import Foundation
import SwiftAgentKit

extension AgentRuntimeSessionService {
    func continueRun(_ command: AppendInputCommand, conversation: ModelConversation) async throws -> AppendInputOutcome {
        throw InputAdmissionError.nothingToContinue
    }
}
