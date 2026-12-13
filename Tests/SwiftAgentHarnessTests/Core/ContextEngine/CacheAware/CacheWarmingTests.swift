import EasyJSON
import Foundation
import SwiftAgentKit
import Synchronization
import Testing
@testable import SwiftAgentHarness

@Suite("Cache warming")
struct CacheWarmingTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    /// Five-minute Anthropic-shaped pricing.
    private let prices = CacheWarmPrices(cacheReadPer1M: 0.3, cacheWritePer1M: 3.75, outputPer1M: 15)
    private let sliding = ProviderCacheCapabilities.resolve(eligibility: .short, compat: nil)

    @Test("In-run warming pays on five-minute pricing; idle warming only for large prompts")
    func economics() {
        let settings = CacheWarmingSettings(mode: .idle)
        #expect(CacheWarmingEconomics.worthWarming(window: .inRun, promptTokens: 50_000, prices: prices, settings: settings))
        #expect(!CacheWarmingEconomics.worthWarming(window: .idle, promptTokens: 50_000, prices: prices, settings: settings))
        #expect(CacheWarmingEconomics.worthWarming(window: .idle, promptTokens: 200_000, prices: prices, settings: settings))
        #expect(abs(CacheWarmingEconomics.idleBudgetUSD(promptTokens: 100_000, prices: prices) - 0.1875) < 1e-9)
        #expect(CacheWarmPrices(cost: ModelCostBudget(inputPer1MUSD: 3, outputPer1MUSD: 15)) == nil)
        #expect(CacheWarmPrices(cost: ModelCostBudget(inputPer1MUSD: 3, outputPer1MUSD: 15, cachedInputPer1MUSD: 0.3))?.cacheWritePer1M == 3)
    }

    @Test("Refreshes land at 90% of the lifetime with at least ten seconds left, and a late timer stops")
    func timing() throws {
        let fiveMinutes = CacheTouch(startedAt: t0, ttlSeconds: 300)
        #expect(CacheWarmingSchedule.fireDate(for: fiveMinutes, settings: CacheWarmingSettings()) == t0.addingTimeInterval(270))
        let oneMinute = CacheTouch(startedAt: t0, ttlSeconds: 60)
        #expect(CacheWarmingSchedule.fireDate(for: oneMinute, settings: CacheWarmingSettings()) == t0.addingTimeInterval(50))
        #expect(CacheWarmingSchedule.fireDate(for: CacheTouch(startedAt: t0), settings: CacheWarmingSettings()) == nil)
        let scheduled = t0.addingTimeInterval(270)
        #expect(!CacheWarmingSchedule.isLate(firedAt: scheduled.addingTimeInterval(14), scheduled: scheduled, touch: fiveMinutes))
        #expect(CacheWarmingSchedule.isLate(firedAt: scheduled.addingTimeInterval(16), scheduled: scheduled, touch: fiveMinutes))
    }

    private func candidate(
        window: CacheWarmWindow = .inRun,
        capabilities: ProviderCacheCapabilities? = nil,
        ttl: Double = 300,
        promptTokens: Int = 50_000,
        compaction: Int? = nil,
        replay: ProviderWarmRequestFacts = ProviderWarmRequestFacts(),
        interactive: Bool = true,
        prices: CacheWarmPrices?? = .some(nil)
    ) -> CacheWarmCandidate {
        CacheWarmCandidate(
            conversationID: UUID(), window: window, touch: CacheTouch(startedAt: t0, ttlSeconds: ttl),
            capabilities: capabilities ?? sliding, replay: replay, promptTokens: promptTokens,
            compactionThresholdTokens: compaction, prices: prices ?? self.prices, interactive: interactive
        )
    }

    @Test("Every eligibility condition is checked")
    func eligibility() {
        let on = CacheWarmingSettings(mode: .idle)
        #expect(CacheWarmEligibility.evaluate(candidate(prices: .some(prices)), settings: on) == nil)
        #expect(CacheWarmEligibility.evaluate(candidate(prices: .some(prices)), settings: .off) == .disabled)
        #expect(CacheWarmEligibility.evaluate(candidate(window: .idle, prices: .some(prices)), settings: CacheWarmingSettings(mode: .inRun)) == .disabled)
        let unknown = CacheWarmEligibility.evaluate(candidate(capabilities: ProviderCacheCapabilities.none, prices: .some(prices)), settings: on)
        #expect(unknown == .lifetimeUnknown, "\(String(describing: unknown))")
        let fixed = ProviderCacheCapabilities(ttlEligibility: .long, lifetimes: ProviderCacheLifetimes(long: 3600, slidingOnRead: false))
        #expect(CacheWarmEligibility.evaluate(candidate(capabilities: fixed, ttl: 3600, prices: .some(prices)), settings: on) == .lifetimeNotSliding)
        #expect(CacheWarmEligibility.evaluate(candidate(ttl: 7200, prices: .some(prices)), settings: on) == .lifetimeTooLong)
        #expect(CacheWarmEligibility.evaluate(candidate(promptTokens: 5000, prices: .some(prices)), settings: on) == .promptTooSmall)
        #expect(CacheWarmEligibility.evaluate(candidate(compaction: 40_000, prices: .some(prices)), settings: on) == .nearCompaction)
        #expect(CacheWarmEligibility.evaluate(candidate(replay: ProviderWarmRequestFacts(forcedToolChoice: true), prices: .some(prices)), settings: on) == .notReplayable)
        #expect(CacheWarmEligibility.evaluate(candidate(interactive: false, prices: .some(prices)), settings: on) == .notInteractive)
        #expect(CacheWarmEligibility.evaluate(candidate(prices: .some(nil)), settings: on) == .noPrices)
        #expect(CacheWarmEligibility.evaluate(candidate(window: .idle, prices: .some(prices)), settings: on) == .notWorthIt)
    }

    @Test("A refresh missed when it read under half the prompt or wrote more than it read")
    func missed() {
        #expect(!CacheWarmOutcome.missed(promptTokens: 1000, readTokens: 1000, writeTokens: 0))
        #expect(CacheWarmOutcome.missed(promptTokens: 1000, readTokens: 400, writeTokens: 0))
        #expect(CacheWarmOutcome.missed(promptTokens: 1000, readTokens: 600, writeTokens: 700))
        #expect(CacheWarmOutcome.missed(promptTokens: 1000, readTokens: nil, writeTokens: nil))
    }

    @Test("A request that can't be capped without changing its key isn't replayable")
    func replayFacts() {
        #expect(CacheWarmer.replayFacts(config: LLMRequestConfig(toolInvocationPolicy: .required), writeTier: nil).forcedToolChoice)
        #expect(CacheWarmer.replayFacts(config: LLMRequestConfig(additionalParameters: .object(["thinkingConfig": .string("high")])), writeTier: nil).thinkingBudgetDerivedFromOutputLimit)
        #expect(!CacheWarmer.replayFacts(config: LLMRequestConfig(additionalParameters: .object(["thinkingConfig": .string("disabled")])), writeTier: nil).thinkingBudgetDerivedFromOutputLimit)
        #expect(CacheWarmer.replayFacts(config: LLMRequestConfig(additionalParameters: .object(["service_tier": .string("auto")])), writeTier: nil).autoServiceTier)
        let capped = CacheWarmer.capped(LLMRequestConfig(maxTokens: 4096, temperature: 0.3, additionalParameters: .object(["k": .string("v")])))
        #expect(capped.maxTokens == 1)
        #expect(capped.temperature == 0.3)
        #expect(capped.stream == false)
    }

    // MARK: - Series

    private func model() -> Model {
        Model(protocol: .anthropic, modelName: "claude-test", serverURL: URL(string: "https://api.anthropic.com")!,
              capabilities: [.completion], modelProtocol: .anthropic,
              cost: ModelCostBudget(inputPer1MUSD: 3, outputPer1MUSD: 15, cachedInputPer1MUSD: 0.3, cacheWritePer1MUSD: 3.75))
    }

    private func run(
        settings: CacheWarmingSettings = CacheWarmingSettings(mode: .idle),
        runActive: Bool = true,
        promptTokens: Int = 50_000,
        llm: WarmStubLLM,
        clock: VirtualClock,
        recorder: WarmRecorder,
        stillCurrent: @escaping @Sendable () -> Bool = { true },
        override: (@Sendable (CacheWarmDecisionContext) async -> Bool?)? = nil
    ) async -> (CacheWarmer, UUID) {
        let environment = CacheWarmerEnvironment(
            isStillCurrent: { _, _ in stillCurrent() },
            recordTouch: { _, touch in recorder.touch(touch) },
            recordUsage: { recorder.usage($0) },
            now: { clock.now },
            sleep: { seconds in clock.advance(seconds); await Task.yield() }
        )
        let warmer = CacheWarmer(settings: settings, environment: environment, decisionOverride: override)
        let id = UUID()
        await warmer.noteRealRequestCompleted(
            conversationID: id,
            request: CacheWarmCapturedRequest(messages: [Message(id: UUID(), role: .user, content: "hi", timestamp: t0, toolCalls: [])], config: LLMRequestConfig(maxTokens: 4096), llm: llm, model: model()),
            touch: CacheTouch(startedAt: clock.now, ttlSeconds: 300),
            capabilities: sliding,
            promptTokens: promptTokens,
            compactionThresholdTokens: nil,
            interactive: true,
            window: runActive ? .inRun : .idle
        )
        return (warmer, id)
    }

    private func settle(_ warmer: CacheWarmer, _ id: UUID) async {
        for _ in 0..<2000 {
            if !(await warmer.isWarming(conversationID: id)) { return }
            await Task.yield()
        }
    }

    @Test("An in-run series refreshes at one token, records warm touches and usage, and ends at its maximum age")
    func inRunSeries() async {
        let clock = VirtualClock(t0)
        let llm = WarmStubLLM(read: 50_000)
        let recorder = WarmRecorder()
        let (warmer, id) = await run(llm: llm, clock: clock, recorder: recorder)
        await settle(warmer, id)
        #expect(await warmer.lastStopReason(conversationID: id) == .maximumAge)
        #expect(llm.calls.count == 13)
        #expect(llm.calls.allSatisfy { $0.maxTokens == 1 && $0.wasWarm })
        #expect(recorder.touches.count == 13)
        #expect(recorder.touches.allSatisfy { $0.kind == .warm && $0.ttlSeconds == 300 })
        #expect(recorder.touches.first?.startedAt == t0.addingTimeInterval(270))
        #expect(recorder.usages.count == 13)
        #expect(recorder.usages.allSatisfy { $0.window == .inRun && ($0.costUSD ?? 0) > 0 })
    }

    @Test("A real request starting ends the series")
    func realRequestStops() async {
        let clock = VirtualClock(t0)
        let gate = WarmStubLLM(read: 50_000)
        let recorder = WarmRecorder()
        let environment = CacheWarmerEnvironment(
            isStillCurrent: { _, _ in true },
            recordTouch: { _, t in recorder.touch(t) }, recordUsage: { recorder.usage($0) },
            now: { clock.now }, sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        let warmer = CacheWarmer(settings: CacheWarmingSettings(mode: .inRun), environment: environment)
        let id = UUID()
        await warmer.noteRealRequestCompleted(
            conversationID: id,
            request: CacheWarmCapturedRequest(messages: [], config: LLMRequestConfig(), llm: gate, model: model()),
            touch: CacheTouch(startedAt: t0, ttlSeconds: 300), capabilities: sliding, promptTokens: 50_000,
            compactionThresholdTokens: nil, interactive: true, window: .inRun
        )
        #expect(await warmer.isWarming(conversationID: id))
        await warmer.noteRealRequestStarted(conversationID: id)
        #expect(!(await warmer.isWarming(conversationID: id)))
        #expect(await warmer.lastStopReason(conversationID: id) == .realRequest)
        #expect(gate.calls.isEmpty)
    }

    @Test("A changed projection, a miss, an error or an extension's veto ends the series")
    func stopConditions() async {
        let changed = WarmRecorder()
        let clock1 = VirtualClock(t0)
        let (w1, id1) = await run(llm: WarmStubLLM(read: 50_000), clock: clock1, recorder: changed, stillCurrent: { false })
        await settle(w1, id1)
        #expect(await w1.lastStopReason(conversationID: id1) == .projectionChanged)
        #expect(changed.touches.isEmpty)

        let missLLM = WarmStubLLM(read: 1000, write: 49_000)
        let (w2, id2) = await run(llm: missLLM, clock: VirtualClock(t0), recorder: WarmRecorder())
        await settle(w2, id2)
        #expect(await w2.lastStopReason(conversationID: id2) == .missed)
        #expect(missLLM.calls.count == 1)

        let failing = WarmStubLLM(read: 50_000, fails: true)
        let clock3 = VirtualClock(t0)
        let (w3, id3) = await run(llm: failing, clock: clock3, recorder: WarmRecorder())
        await settle(w3, id3)
        #expect(await w3.lastStopReason(conversationID: id3) == .error)
        await w3.noteRealRequestCompleted(
            conversationID: id3,
            request: CacheWarmCapturedRequest(messages: [], config: LLMRequestConfig(), llm: failing, model: model()),
            touch: CacheTouch(startedAt: clock3.now, ttlSeconds: 300), capabilities: sliding, promptTokens: 50_000,
            compactionThresholdTokens: nil, interactive: true, window: .inRun
        )
        #expect(!(await w3.isWarming(conversationID: id3)))

        let vetoLLM = WarmStubLLM(read: 50_000)
        let (w4, id4) = await run(llm: vetoLLM, clock: VirtualClock(t0), recorder: WarmRecorder(), override: { context in context.warmsInSeries < 2 ? nil : false })
        await settle(w4, id4)
        #expect(await w4.lastStopReason(conversationID: id4) == .declinedByExtension)
        #expect(vetoLLM.calls.count == 2)
    }

    @Test("An idle series stops before its spend passes half of one rewrite; in-run mode doesn't warm idle")
    func idleBudget() async {
        let llm = WarmStubLLM(read: 200_000)
        let (warmer, id) = await run(settings: CacheWarmingSettings(mode: .idle, idleMaximumAgeSeconds: 7200), runActive: false, promptTokens: 200_000, llm: llm, clock: VirtualClock(t0), recorder: WarmRecorder())
        await settle(warmer, id)
        // Half a 200k rewrite is $0.375; each refresh reads for about $0.06.
        let reason = await warmer.lastStopReason(conversationID: id)
        #expect(reason == .budgetSpent, "stopped: \(String(describing: reason)) after \(llm.calls.count)")
        #expect(llm.calls.count == 6)

        let inRunOnly = WarmStubLLM(read: 200_000)
        let (w2, id2) = await run(settings: CacheWarmingSettings(mode: .inRun), runActive: false, promptTokens: 200_000, llm: inRunOnly, clock: VirtualClock(t0), recorder: WarmRecorder())
        #expect(!(await w2.isWarming(conversationID: id2)))
        #expect(inRunOnly.calls.isEmpty)
    }

    @Test("A timer that wakes too late stops instead of paying a full write")
    func late() async {
        let clock = VirtualClock(t0)
        let llm = WarmStubLLM(read: 50_000)
        let environment = CacheWarmerEnvironment(
            isStillCurrent: { _, _ in true },
            recordTouch: { _, _ in }, recordUsage: { _ in },
            now: { clock.now }, sleep: { seconds in clock.advance(seconds + 20) }
        )
        let warmer = CacheWarmer(settings: CacheWarmingSettings(mode: .inRun), environment: environment)
        let id = UUID()
        await warmer.noteRealRequestCompleted(
            conversationID: id,
            request: CacheWarmCapturedRequest(messages: [], config: LLMRequestConfig(), llm: llm, model: model()),
            touch: CacheTouch(startedAt: t0, ttlSeconds: 300), capabilities: sliding, promptTokens: 50_000,
            compactionThresholdTokens: nil, interactive: true, window: .inRun
        )
        await settle(warmer, id)
        #expect(await warmer.lastStopReason(conversationID: id) == .late)
        #expect(llm.calls.isEmpty)
    }

    @Test("The context-tracking layer reports real requests; a refresh goes below it and never reports itself")
    func observerWiring() async throws {
        let clock = VirtualClock(t0)
        let base = WarmStubLLM(read: 50_000)
        let recorder = WarmRecorder()
        let warmer = CacheWarmer(settings: CacheWarmingSettings(mode: .inRun, inRunMaximumAgeSeconds: 600), environment: CacheWarmerEnvironment(
            isStillCurrent: { _, _ in true },
            recordTouch: { _, t in recorder.touch(t) }, recordUsage: { recorder.usage($0) },
            now: { clock.now }, sleep: { seconds in clock.advance(seconds); await Task.yield() }
        ))
        let id = UUID()
        let starts = Mutex(0)
        let observer = CacheWarmRequestObserver(
            started: { starts.withLock { $0 += 1 }; await warmer.noteRealRequestStarted(conversationID: id) },
            completed: { llm, messages, config, response, startedAt in
                await warmer.noteRealRequestCompleted(
                    conversationID: id,
                    request: CacheWarmCapturedRequest(messages: messages, config: config, llm: llm, model: self.model()),
                    touch: CacheTouch(startedAt: clock.now, ttlSeconds: 300),
                    capabilities: self.sliding,
                    promptTokens: CacheWarmer.promptTokens(from: response.metadata),
                    compactionThresholdTokens: nil, interactive: true, window: .inRun
                )
            }
        )
        let tracked = ContextTrackingLLM(baseLLM: base, cacheWarmObserver: observer) { _, _, _ in }
        _ = try await tracked.send([Message(id: UUID(), role: .user, content: "go", timestamp: t0, toolCalls: [])], config: LLMRequestConfig(maxTokens: 2048))
        await settle(warmer, id)
        #expect(starts.withLock { $0 } == 1)
        #expect(base.calls.first?.maxTokens == 2048)
        #expect(base.calls.dropFirst().allSatisfy { $0.maxTokens == 1 && $0.wasWarm })
        #expect(base.calls.count > 1)
        #expect(await warmer.lastStopReason(conversationID: id) == .maximumAge)
    }

    @Test("The window, prompt size and projection token come from stored facts")
    func storedFacts() {
        #expect(CacheWarmer.window(after: LLMResponse(content: "done", toolCalls: [])) == .idle)
        #expect(CacheWarmer.window(after: LLMResponse(content: "", toolCalls: [ToolCall(name: "read", arguments: .object([:]))])) == .inRun)
        let anthropicStyle = LLMTokenMetadataBuilder.build(inputTokens: 12, outputTokens: 1, remainingContextTokens: nil, totalTokens: nil, cacheReadTokens: 40_000, cacheWriteTokens: 2_000, usageIsProviderReported: true)
        #expect(CacheWarmer.promptTokens(from: anthropicStyle) == 42_000)
        let openAIStyle = LLMTokenMetadataBuilder.build(inputTokens: 50_000, outputTokens: 1, remainingContextTokens: nil, totalTokens: nil, cacheReadTokens: 40_000, cacheWriteTokens: nil, usageIsProviderReported: true)
        #expect(CacheWarmer.promptTokens(from: openAIStyle) == 50_000)

        var conversation = ModelConversation(id: UUID(), model: model(), messages: [Message(id: UUID(), role: .user, content: "a", timestamp: t0, toolCalls: [])], systemPrompt: "s")
        let token = CacheWarmProjectionToken.make(conversation)
        conversation.extraInstructions = "be brief"
        #expect(CacheWarmProjectionToken.make(conversation) != token)
        let withInstructions = CacheWarmProjectionToken.make(conversation)
        conversation.messages.append(Message(id: UUID(), role: .assistant, content: "b", timestamp: t0, toolCalls: []))
        #expect(CacheWarmProjectionToken.make(conversation) != withInstructions)
    }

    @Test("A refresh's attempt record carries the cache_warm usage kind")
    func usageKindRecorded() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let observations = Mutex<[ModelCallAttemptObservation]>([])
        let planning = PromptCachePlanningLLM(
            base: WarmStubLLM(read: 50_000),
            modelID: UUID(),
            binding: OrchestratorRuntimeService.cacheBinding(for: model()),
            modelCapabilities: [.completion, .promptCacheEphemeral],
            modelCost: nil,
            policy: .enabled(strategy: .automatic),
            planner: CapabilityDrivenPromptCachePlanner(),
            attemptObserver: { observation in observations.withLock { $0.append(observation) } },
            stabilityMonitor: CacheStabilityMonitor()
        )
        let messages = [Message(id: UUID(), role: .user, content: "hi", timestamp: t0, toolCalls: [])]
        _ = try await planning.send(messages, config: LLMRequestConfig())
        _ = try await ModelInvocationTaskContext.$isCacheWarm.withValue(true) {
            try await planning.send(messages, config: LLMRequestConfig(maxTokens: 1))
        }
        let kinds = observations.withLock { $0.map(\.usageKind) }
        #expect(kinds == [nil, CacheWarmUsage.usageKind])
    }

    @Test("The operator setting reaches the session's warmer, whose hooks persist warm touches and follow the projection")
    func sessionConfiguration() async throws {
        ProviderTestManifestSupport.prepareRegistry()
        let fixture = try HarnessConversationTestFixtures.makeLocalPersistenceStack(label: "cache-warming-session")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let session = HarnessRuntimeSession(container: fixture.stack.modelContainer, harnessSessionPersistenceOverride: fixture.local)
        try await session.createConversation(with: model(), userSystemPrompt: "sys")
        let id = try #require(await session.currentConversationID)
        let warmer = await session.testing_cacheWarmer
        #expect(await warmer.settings.mode == .off)
        await session.configureCacheWarming(CacheWarmingSettings(mode: .inRun))
        #expect(await warmer.settings.mode == .inRun)
        let environment = await session.cacheWarmerEnvironment()
        let conversation = try #require(await session.testing_modelConversation(conversationID: id))
        let captured = CacheWarmCapturedRequest(messages: [], config: LLMRequestConfig(), llm: WarmStubLLM(read: 0), model: model(), projectionToken: CacheWarmProjectionToken.make(conversation))
        #expect(await environment.isStillCurrent(id, captured))
        await session.testing_applyOrchestratorMessages([Message(id: UUID(), role: .user, content: "new", timestamp: Date(), toolCalls: [])])
        #expect(!(await environment.isStillCurrent(id, captured)))

        let warm = CacheTouch(startedAt: Date(), ttlSeconds: 300, kind: .warm)
        await environment.recordTouch(id, warm)
        #expect(await session.testing_modelConversation(conversationID: id)?.lastCacheTouch == warm)
    }

    @Test("Retries are skipped for a warm")
    func noRetries() async {
        let failing = WarmStubLLM(read: 0, fails: true)
        let retrying = RetryingLLM(base: failing, policy: FailoverPolicy(maxRetries: 3, baseDelay: 0, maxDelay: 0), logger: nil)
        _ = try? await ModelInvocationTaskContext.$isCacheWarm.withValue(true) {
            try await retrying.send([], config: LLMRequestConfig())
        }
        #expect(failing.calls.count == 1)
    }
}

final class VirtualClock: Sendable {
    private let current: Mutex<Date>
    init(_ start: Date) { current = Mutex(start) }
    var now: Date { current.withLock { $0 } }
    func advance(_ seconds: Double) { current.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

final class WarmRecorder: Sendable {
    private let state = Mutex<([CacheTouch], [CacheWarmUsage])>(([], []))
    func touch(_ touch: CacheTouch) { state.withLock { $0.0.append(touch) } }
    func usage(_ usage: CacheWarmUsage) { state.withLock { $0.1.append(usage) } }
    var touches: [CacheTouch] { state.withLock { $0.0 } }
    var usages: [CacheWarmUsage] { state.withLock { $0.1 } }
}

final class WarmStubLLM: LLMProtocol, Sendable {
    struct Call: Sendable { var maxTokens: Int?; var wasWarm: Bool }
    private let recorded = Mutex<[Call]>([])
    let read: Int
    let write: Int
    let fails: Bool
    init(read: Int, write: Int = 0, fails: Bool = false) { self.read = read; self.write = write; self.fails = fails }
    var calls: [Call] { recorded.withLock { $0 } }
    var currentState: LLMRuntimeState { .idle(.ready) }
    var stateUpdates: AsyncStream<LLMRuntimeState> { AsyncStream { $0.finish() } }
    func getModelName() -> String { "warm-stub" }
    func getCapabilities() -> [LLMCapability] { [.completion] }
    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        recorded.withLock { $0.append(Call(maxTokens: config.maxTokens, wasWarm: ModelInvocationTaskContext.isCacheWarm)) }
        if fails { throw LLMError.networkError(URLError(.timedOut)) }
        return LLMResponse(content: "", toolCalls: [], metadata: LLMTokenMetadataBuilder.build(
            inputTokens: read + write, outputTokens: 1, remainingContextTokens: nil, totalTokens: nil,
            cacheReadTokens: read, cacheWriteTokens: write, usageIsProviderReported: true
        ))
    }
    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
