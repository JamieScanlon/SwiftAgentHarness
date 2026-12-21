import Testing
@testable import SwiftAgentHarness

struct CommEnvelopeTrustTagTests {
    @Test("A tag's class follows from its trust level, whichever name the level was stored under")
    func storedMapping() {
        let expected: [(String?, CommEnvelopeTrustClass, TrustLevel)] = [
            (nil, .restricted, .unknownParty),
            ("direct_user_entry", .trusted, .userDirect),
            ("user-direct", .trusted, .userDirect),
            ("scripted", .restricted, .userDeferred),
            ("user-deferred", .restricted, .userDeferred),
            ("known-party", .trusted, .knownParty),
            ("unknown-party", .restricted, .unknownParty),
            ("custom_sender", .restricted, .unknownParty),
            ("system", .trusted, .system),
        ]
        for (raw, trustClass, originTrust) in expected {
            #expect(CommEnvelopeTrustTag(stored: raw) == CommEnvelopeTrustTag(trustClass: trustClass, originTrust: originTrust))
        }
    }

    @Test func floorChoosesMostRestrictiveClassAndOrigin() {
        let tags = [TrustLevel.system, .knownParty, .userDeferred].map(CommEnvelopeTrustTag.init(originTrust:))
        #expect(CommEnvelopeTrustTag.mostRestrictive(tags) == CommEnvelopeTrustTag(originTrust: .userDeferred))
    }
}
