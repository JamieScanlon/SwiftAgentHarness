import Foundation
import SwiftAgentHarness
import Testing

@Suite("Message input trust codec")
struct MessageInputTrustTests {
    @Test("A stored value reads back in today's vocabulary")
    func sanitizes() {
        #expect(MessageInputTrustCodec.sanitizedInputTrustRaw(nil) == nil)
        #expect(MessageInputTrustCodec.sanitizedInputTrustRaw("  ") == nil)
        #expect(MessageInputTrustCodec.sanitizedInputTrustRaw("  direct_user_entry ") == "user-direct")
        #expect(MessageInputTrustCodec.sanitizedInputTrustRaw("future_value") == "unknown-party")
    }

    @Test("The host's fallback covers a missing value, never an unrecognized one")
    func policyClass() {
        #expect(MessageInputTrustCodec.safePolicyClass(raw: nil) == .lowTrust)
        #expect(MessageInputTrustCodec.safePolicyClass(raw: nil, unknownFallback: .trusted) == .trusted)
        #expect(MessageInputTrustCodec.safePolicyClass(raw: "future_value", unknownFallback: .trusted) == .lowTrust)
        let classes: [(TrustLevel, TrustPolicyClass)] = [
            (.system, .trusted), (.userDirect, .trusted), (.knownParty, .trusted),
            (.userDeferred, .lowTrust), (.unknownParty, .lowTrust),
        ]
        for (level, expected) in classes {
            #expect(level.policyClass == expected)
            #expect(MessageInputTrustCodec.safePolicyClass(raw: level.rawValue, unknownFallback: .trusted) == expected)
        }
    }

    @Test("Attachments already stored as automation stay fenced as outside content")
    func attachments() {
        func descriptor(_ raw: String?) -> ConversationAttachmentDescriptor {
            ConversationAttachmentDescriptor(id: UUID(), kind: "image", name: "a.png", trustRaw: raw)
        }
        #expect(descriptor("  automation ").trust == .unknownParty)
        #expect(descriptor("scripted").trustRaw == "unknown-party")
        #expect(descriptor("user-deferred").trust == .userDeferred)
        #expect(descriptor("direct_user_entry").trust == .userDirect)
        #expect(descriptor(nil).trust == nil)
    }
}
