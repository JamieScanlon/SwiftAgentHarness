import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Stored workspaces and trust")
struct WorkspaceAndTrustCodingTests {
    @Test("Every trust value reads back, and the names used before map to one of them")
    func trustDecoding() {
        for level in TrustLevel.allCases { #expect(TrustLevel.decoding(stored: level.rawValue) == level) }
        let retired: [(String, TrustLevel)] = [
            ("user", .userDirect), ("direct_user_entry", .userDirect), (" User ", .userDirect),
            ("automation", .userDeferred), ("scripted", .userDeferred), ("harness_injected", .system),
            ("made-up", .unknownParty), ("owner", .unknownParty),
        ]
        for (raw, level) in retired { #expect(TrustLevel.decoding(stored: raw) == level, "\(raw)") }
        #expect(TrustLevel.decoding(stored: nil) == nil)
        #expect(TrustLevel.decoding(stored: "  ") == nil)
    }

    @Test("A conversation saved before workspaces existed keeps its path and trust, under the new names only")
    func legacyConversation() throws {
        let model = Model(
            protocol: .openAIAPI, modelName: "m", serverURL: URL(string: "http://localhost:1")!,
            capabilities: [.completion], modelProtocol: .openAIAPI
        )
        let current = ModelConversation(model: model, messages: [], systemPrompt: "sys")
        guard case .object(var fields) = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(current)) else {
            Issue.record("expected an object")
            return
        }
        fields["harnessPersistenceCwd"] = .string("/work/app")
        fields["harnessPersistenceTrustClass"] = .string("automation")
        let decoded = try JSONDecoder().decode(ModelConversation.self, from: JSONEncoder().encode(JSON.object(fields)))
        #expect(decoded.workspace == .gateway(root: "/work/app"))
        #expect(decoded.originTrust == .userDeferred)

        guard case .object(let written) = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(decoded)) else { return }
        #expect(written["harnessPersistenceCwd"] == nil)
        #expect(written["harnessPersistenceTrustClass"] == nil)
        #expect(try JSONDecoder().decode(ModelConversation.self, from: JSONEncoder().encode(decoded)).workspace == decoded.workspace)
    }
}
