import Foundation
import SwiftAgentKit
@testable import SwiftAgentHarness

enum AutomationRunTestSupport {
    static func submitter(automation: AutomationReference?) -> InputSubmitter {
        InputSubmitter(
            principal: InputSubmitter.localPrincipal,
            inputTrustRaw: nil,
            senderIsOwner: nil,
            origin: automation == nil ? .interactive : .trigger,
            authSource: automation?.authSource ?? .embeddedHost,
            automation: automation
        )
    }

    /// Records an open run without running it, as admission does: an automation's, or an interactive one.
    @discardableResult
    static func openRun(
        _ session: HarnessRuntimeSession,
        conversationID: UUID,
        runID: UUID = UUID(),
        automation: AutomationReference?
    ) async -> UUID {
        await session.services.toolApprovalRuntimeService.deps.inputAdmission.recordRunOpening(
            conversationID: conversationID,
            inFlight: InFlightRunRecord(
                runId: runID,
                processEpoch: "test",
                requester: RequesterCapture(submitter: submitter(automation: automation)),
                openedBy: .input
            ),
            request: nil,
            response: nil
        )
        return runID
    }

    /// Sends a message the way the trigger dispatcher does when `automation` is given, and as a person otherwise.
    static func send(
        _ session: HarnessRuntimeSession,
        _ text: String,
        conversationID: UUID,
        automation: AutomationReference?
    ) async throws -> ChatStreamResponse? {
        let graph = await HarnessConversationTestFixtures.makeServiceGraph(from: session)
        return try await graph.runtime.apiAppendInput(AppendInputCommand(
            conversationID: conversationID,
            text: text,
            submitter: submitter(automation: automation)
        )).stream
    }
}

struct StaticAutomationLookup: AutomationDefinitionLookup {
    let known: AutomationDefinition

    init(_ known: AutomationDefinition) { self.known = known }

    func definition(for reference: AutomationReference) async -> AutomationDefinition? {
        known.reference == reference ? known : nil
    }
}
