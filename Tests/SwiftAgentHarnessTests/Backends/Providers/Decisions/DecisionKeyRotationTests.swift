import Foundation
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Decision provider key rotation")
struct DecisionKeyRotationTests {
    private static let answer = "{\"model\": \"decider-2026-09\", \"answers\": {\"safe\": {\"type\": \"noul\", \"noul\": 0.9}}}"

    /// Answers with the status scripted for the request's key, or `200` when there is none.
    private func transport(_ statuses: [String: Int]) -> MockDecisionTransport {
        MockDecisionTransport(handler: { request in
            let key = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
            return statuses[key].map { .status($0) } ?? .ok(Self.answer)
        })
    }

    private func provider(
        _ transport: MockDecisionTransport,
        keys: [String] = ["a", "b"],
        executor: DecisionRetryExecutor = instantRetryExecutor(.none)
    ) -> (HTTPDecisionProvider, DecisionDispatchTarget) {
        let profile = DecisionProfiles.systemOne()
        let entry = DecisionFixtures.decider("decider-2026-09", profile: profile)
        let provider = HTTPDecisionProvider(
            manifest: DecisionFixtures.manifest("decider"), entries: [entry], transport: transport, retryExecutor: executor,
            keyPool: { _ in
                .rotating(keys.map { AuthProfile(id: $0, providerID: "decider", authType: .apiKey, apiKey: $0) })
            }
        )
        return (provider, DecisionDispatchTarget(entry: entry, binding: entry.providers[0], profile: profile))
    }

    private func keysUsed(_ transport: MockDecisionTransport) async -> [String] {
        await transport.requests.compactMap {
            $0.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")
        }
    }

    @Test("A refused, rate-limited or out-of-credit key gives way to the next", arguments: [401, 403, 402, 429])
    func rotates(status: Int) async throws {
        let transport = transport(["a": status])
        let (provider, target) = provider(transport)
        let result = try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        #expect(result.answers["safe"] == .yesNo(pYes: 0.9))
        #expect(await keysUsed(transport) == ["a", "b"])
    }

    @Test("A rate-limited key is left alone on the next call")
    func coolsDown() async throws {
        let transport = transport(["a": 429])
        let (provider, target) = provider(transport)
        for _ in 0..<2 { _ = try await provider.decide(DecisionFixtures.yesNoRequest(), target: target) }
        #expect(await keysUsed(transport) == ["a", "b", "b"])
    }

    @Test("Other errors don't use up another key", arguments: [400, 404, 422, 500])
    func doesNotRotate(status: Int) async {
        let transport = transport(["a": status])
        let (provider, target) = provider(transport)
        await #expect(throws: DecisionProviderError.self) {
            try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        }
        #expect(await keysUsed(transport) == ["a"])
    }

    @Test("When every key is refused, the error is an auth error, which never falls back to another model")
    func allRefused() async {
        let transport = transport(["a": 401, "b": 401])
        let (provider, target) = provider(transport)
        let error = await #expect(throws: DecisionProviderError.self) {
            try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        }
        #expect(error.map(provider.failoverError) == .authError)
        #expect(await keysUsed(transport) == ["a", "b"])
    }

    @Test("While every key cools down, calls fail as rate-limited without a request")
    func allCoolingDown() async {
        let transport = transport(["a": 429, "b": 429])
        let (provider, target) = provider(transport)
        for _ in 0..<2 {
            let error = await #expect(throws: DecisionProviderError.self) {
                try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
            }
            #expect(error.map(provider.failoverError) == .rateLimited)
        }
        #expect(await keysUsed(transport) == ["a", "b"])
    }

    @Test("Rotation stops once the call's time budget is spent")
    func sharesTheTimeBudget() async {
        let transport = transport(["a": 429, "b": 429, "c": 429])
        let clock = SteppingClock(step: .seconds(6))
        let executor = DecisionRetryExecutor(
            policy: DecisionRetryPolicy(maxAttempts: 1, totalBudget: .seconds(10)), sleep: { _ in }, now: { clock.next() }
        )
        let (provider, target) = provider(transport, keys: ["a", "b", "c"], executor: executor)
        await #expect(throws: DecisionProviderError.self) {
            try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        }
        #expect(await keysUsed(transport) == ["a"])
    }

    @Test("A binding's only key is tried on every call, even after a rate limit")
    func singleKeyNeverCoolsDown() async throws {
        let transport = MockDecisionTransport([.status(429), .ok(Self.answer)])
        let entry = DecisionFixtures.decider("decider-2026-09")
        let provider = HTTPDecisionProvider(
            manifest: DecisionFixtures.manifest("decider"), entries: [entry], transport: transport,
            retryExecutor: instantRetryExecutor(.none), credential: { _ in "only" }
        )
        let target = DecisionDispatchTarget(entry: entry, binding: entry.providers[0], profile: DecisionProfiles.systemOne())
        await #expect(throws: DecisionProviderError.self) {
            try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        }
        _ = try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        #expect(await keysUsed(transport) == ["only", "only"])
    }

    @Test("Keys come from the binding's pool in the auth store")
    func usesTheAuthStore() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let transport = transport(["first": 401])
        var entry = DecisionFixtures.decider("decider-2026-09")
        entry.providers[0].providerId = "openai"
        let provider = HTTPDecisionProvider(
            manifest: DecisionFixtures.manifest("openai"), entries: [entry], transport: transport,
            retryExecutor: instantRetryExecutor(.none),
            authStore: AuthProfileStore(environment: ["OPENAI_API_KEY_1": "first", "OPENAI_API_KEY_2": "second"])
        )
        let target = DecisionDispatchTarget(entry: entry, binding: entry.providers[0], profile: DecisionProfiles.systemOne())
        _ = try await provider.decide(DecisionFixtures.yesNoRequest(), target: target)
        #expect(await keysUsed(transport) == ["first", "second"])
    }
}

/// Moves on by `step` every time it is read.
private final class SteppingClock: Sendable {
    private let reading: Mutex<ContinuousClock.Instant>
    private let step: Duration

    init(step: Duration) {
        self.step = step
        reading = Mutex(ContinuousClock.now)
    }

    func next() -> ContinuousClock.Instant {
        reading.withLock { now in
            defer { now += step }
            return now
        }
    }
}
