import Foundation
import Logging

/// A `decide` provider that speaks SystemOne or OpenAI Decisions over HTTP. The surface on each binding's
/// `decide` profile selects the codec, and per-server quirks come from that profile's features and limits.
///
/// Keys come from the auth store unless `credential` names one. When a binding has several, a key that is refused,
/// rate-limited or out of credit gives way to the next one within the call's time budget.
public struct HTTPDecisionProvider: DecisionProviding {
    public typealias CredentialResolver = @Sendable (ProviderBinding) throws -> String?

    public let manifest: ProviderManifest
    private let entries: [ModelRegistryEntry]
    private let transport: any DecisionHTTPTransport
    private let retryExecutor: DecisionRetryExecutor
    private let keyPool: KeyPoolResolver
    private let cooldowns: AuthProfileCooldownRegistry

    typealias KeyPoolResolver = @Sendable (ProviderBinding) throws -> KeyPool

    enum KeyPool: Sendable {
        case single(String?)
        /// At least two usable keys, in the order to try them.
        case rotating([AuthProfile])

        var first: String? {
            switch self {
            case .single(let bearer): bearer
            case .rotating(let keys): keys.first?.bearer
            }
        }
    }

    public init(
        manifest: ProviderManifest,
        entries: [ModelRegistryEntry],
        transport: any DecisionHTTPTransport = URLSessionDecisionTransport(),
        retryExecutor: DecisionRetryExecutor = DecisionRetryExecutor(),
        credential: CredentialResolver? = nil,
        authStore: AuthProfileStore = .production()
    ) {
        self.init(
            manifest: manifest, entries: entries, transport: transport, retryExecutor: retryExecutor,
            keyPool: { binding in
                if let credential { return .single(try credential(binding)) }
                let ready = try authStore.resolveCredentialPool(
                    providerID: binding.providerId, authProfileLabel: binding.authProfile
                ).filter(\.isDispatchReady)
                if ready.count > 1 { return .rotating(ready) }
                return .single(try authStore.resolveCredential(
                    providerID: binding.providerId, authProfileLabel: binding.authProfile
                ).profile.bearer)
            }
        )
    }

    init(
        manifest: ProviderManifest,
        entries: [ModelRegistryEntry],
        transport: any DecisionHTTPTransport,
        retryExecutor: DecisionRetryExecutor,
        cooldowns: AuthProfileCooldownRegistry = AuthProfileCooldownRegistry(),
        keyPool: @escaping KeyPoolResolver
    ) {
        self.manifest = manifest
        self.entries = entries
        self.transport = transport
        self.retryExecutor = retryExecutor
        self.cooldowns = cooldowns
        self.keyPool = keyPool
    }

    public func discoverEntries(logger: Logger?) async -> [ModelRegistryEntry] {
        entries
    }

    public func decide(_ request: DecisionRequest, target: DecisionDispatchTarget) async throws -> DecisionResult {
        try request.validate()
        let codec = try Self.codec(for: target.profile.surface)
        let options = DecisionSurfaceOptions(profile: target.profile)
        if let kind = request.questionKinds.subtracting(options.questionKinds).sorted(by: { $0.rawValue < $1.rawValue }).first {
            throw DecisionProviderError.unsupportedQuestionKind(kind, surface: target.profile.surface)
        }
        let keys = try keyPool(target.binding)
        let prepared = try Self.normalizingImages(request, options: options)
        let chunks = Self.split(prepared, maxQuestions: options.maxQuestionsPerCall)

        let responses = try await withKeys(keys, target: target) { target, bearer in
            try await send(chunks, codec: codec, options: options, target: target, bearer: bearer)
        }

        let versions = Set(responses.compactMap(\.decoded.modelVersion))
        guard versions.count <= 1 else {
            throw DecisionProviderError.inconsistentModelVersions(versions.sorted())
        }
        var raw: [String: DecisionAnswer] = [:]
        var usage = DecisionUsage()
        for response in responses {
            raw.merge(response.decoded.answers) { first, _ in first }
            usage = usage + response.decoded.usage
        }
        return DecisionResult(
            modelVersion: versions.first ?? target.binding.endpointModelId,
            calibrated: true,
            guarantee: .calibratedDistribution,
            answers: DecisionAnswerValidator.reconcile(request: request, raw: raw),
            usage: usage,
            requestIDs: responses.compactMap(\.requestID)
        )
    }

    public func failoverError(_ error: Error) -> ProviderFailoverClassification {
        DecisionErrorClassifier.classify(error)
    }

    public func warmConnections(target: DecisionDispatchTarget) async {
        var request = URLRequest(url: DecisionEndpoint.url(base: target.binding.serverURL, path: "v1/models"))
        request.httpMethod = "GET"
        if let bearer = try? keyPool(target.binding).first {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        _ = try? await transport.send(request)
    }

    public func probeServedVersion(alias: String, target: DecisionDispatchTarget) async throws -> String? {
        guard DecisionSurfaceOptions(profile: target.profile).sendModel else { return nil }
        var probeTarget = target
        probeTarget.binding.endpointModelId = alias
        let probe = DecisionRequest(
            state: .string("ok"),
            questions: [DecisionQuestionItem("probe", .yesNo(instructions: .string("Does the state say ok?")))]
        )
        return try await decide(probe, target: probeTarget).modelVersion
    }

    // MARK: - Internals

    private struct ChunkResponse: Sendable {
        var decoded: DecodedDecisionResponse
        var requestID: String?
    }

    static func codec(for surface: ContractSurface) throws -> any DecisionWireCodec {
        switch surface {
        case .systemOne: return SystemOneDecisionCodec()
        case .openAIDecisions: return OpenAIDecisionsCodec()
        default: throw DecisionProviderError.unsupportedSurface(surface)
        }
    }

    /// Answers are independent, so questions split across requests and merge back by id.
    static func split(_ request: DecisionRequest, maxQuestions: Int?) -> [DecisionRequest] {
        guard let maxQuestions, maxQuestions > 0, request.questions.count > maxQuestions else { return [request] }
        return stride(from: 0, to: request.questions.count, by: maxQuestions).map { start in
            var chunk = request
            chunk.questions = Array(request.questions[start..<min(start + maxQuestions, request.questions.count)])
            return chunk
        }
    }

    /// One retry, in order of preference (spec: decision-models § Transport):
    /// - token limit with several questions: split them across two requests;
    /// - token limit with one question: trim the longest string in the state;
    /// - 413 with image assets: re-encode the assets smaller.
    static func recovery(
        for error: DecisionProviderError,
        chunk: DecisionRequest,
        options: DecisionSurfaceOptions
    ) -> [DecisionRequest]? {
        guard case .http(let status, _, _) = error else { return nil }
        if DecisionErrorClassifier.classify(error) == .contextOverflow {
            if chunk.questions.count > 1 {
                let half = chunk.questions.count / 2
                var first = chunk
                first.questions = Array(chunk.questions[..<half])
                var second = chunk
                second.questions = Array(chunk.questions[half...])
                return [first, second]
            }
            guard let trimmed = DecisionStateTrimmer.trimmed(chunk.state) else { return nil }
            var retry = chunk
            retry.state = trimmed
            return [retry]
        }
        if status == 413, !chunk.assets.isEmpty {
            var retry = chunk
            var shrankAny = false
            for (key, asset) in chunk.assets {
                if let smaller = try? DecisionImageNormalizer.shrink(asset, window: options.imageWindow) {
                    retry.assets[key] = smaller
                    shrankAny = true
                }
            }
            return shrankAny ? [retry] : nil
        }
        return nil
    }

    static func normalizingImages(_ request: DecisionRequest, options: DecisionSurfaceOptions) throws -> DecisionRequest {
        guard let window = options.imageWindow, !request.assets.isEmpty else { return request }
        var normalized = request
        for (key, asset) in request.assets {
            normalized.assets[key] = try DecisionImageNormalizer.normalize(asset, window: window)
        }
        return normalized
    }

    /// Runs `body` with each of the binding's keys in turn until one is accepted. A binding with one key has nothing to
    /// rotate to, so that key is always tried and never put on cooldown.
    private func withKeys<T: Sendable>(
        _ keys: KeyPool,
        target: DecisionDispatchTarget,
        _ body: (DecisionDispatchTarget, String?) async throws -> T
    ) async throws -> T {
        guard case .rotating(let pool) = keys else { return try await body(target, keys.first) }
        let start = retryExecutor.now()
        let totalBudget = retryExecutor.totalBudget(within: target.timeBudget)
        var tried: Set<String> = []
        var lastError: Error?
        while true {
            let states = await cooldowns.states(for: pool)
            guard let key = AuthProfileSelector.selectNext(
                .init(pool: pool, cooldownStates: states, excludeIDs: tried)
            )?.credential else {
                if let lastError, failoverError(lastError) != .authError { throw lastError }
                if let reason = AuthProfileSelector.coolingDownReason(pool: pool, cooldownStates: states) {
                    throw DecisionProviderError.keysCoolingDown(reason)
                }
                throw lastError ?? DecisionProviderError.missingCredential(target.binding.providerId)
            }
            let remaining = totalBudget - (retryExecutor.now() - start)
            if let lastError, remaining <= .zero { throw lastError }
            var attempt = target
            attempt.timeBudget = remaining
            do {
                return try await body(attempt, key.bearer)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let classification = failoverError(error)
                guard ProviderFailoverRecoveryHints.hints(for: classification).shouldRotateCredential else { throw error }
                await cooldowns.mark(key: key.id, classification: classification)
                tried.insert(key.id)
                lastError = error
            }
        }
    }

    private func send(
        _ chunks: [DecisionRequest],
        codec: any DecisionWireCodec,
        options: DecisionSurfaceOptions,
        target: DecisionDispatchTarget,
        bearer: String?
    ) async throws -> [ChunkResponse] {
        try await withThrowingTaskGroup(of: (Int, [ChunkResponse]).self) { group in
            for (index, chunk) in chunks.enumerated() {
                group.addTask {
                    let response = try await send(
                        chunk, codec: codec, options: options, target: target, bearer: bearer, allowRecovery: true
                    )
                    return (index, response)
                }
            }
            var ordered: [(Int, [ChunkResponse])] = []
            for try await item in group { ordered.append(item) }
            return ordered.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }

    private func send(
        _ chunk: DecisionRequest,
        codec: any DecisionWireCodec,
        options: DecisionSurfaceOptions,
        target: DecisionDispatchTarget,
        bearer: String?,
        allowRecovery: Bool
    ) async throws -> [ChunkResponse] {
        let encoded = try codec.encode(chunk, modelID: target.binding.endpointModelId, options: options)
        var urlRequest = URLRequest(url: DecisionEndpoint.url(base: target.binding.serverURL, path: options.path))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue(encoded.contentType, forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer {
            urlRequest.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        for (name, value) in encoded.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let header = options.longContextOptInHeader, let standard = options.standardContextTokens,
           DecisionCostEstimator.estimateInputTokens(characterCount: encoded.body.count) > standard {
            urlRequest.setValue("true", forHTTPHeaderField: header)
        }
        if options.gzip, encoded.body.count > DecisionBodyCompression.threshold {
            urlRequest.httpBody = try DecisionBodyCompression.gzip(encoded.body)
            urlRequest.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        } else {
            urlRequest.httpBody = encoded.body
        }

        do {
            let (data, response) = try await retryExecutor.execute(urlRequest, transport: transport, budget: target.timeBudget)
            let decoded = try codec.decode(data, request: chunk, options: options)
            return [ChunkResponse(decoded: decoded, requestID: DecisionRetryExecutor.requestID(from: response))]
        } catch let error as DecisionProviderError {
            guard allowRecovery, let retry = Self.recovery(for: error, chunk: chunk, options: options) else { throw error }
            var responses: [ChunkResponse] = []
            for request in retry {
                responses += try await send(
                    request, codec: codec, options: options, target: target, bearer: bearer, allowRecovery: false
                )
            }
            return responses
        }
    }
}

private extension AuthProfile {
    var bearer: String? {
        guard authType != .local, let apiKey, !apiKey.isEmpty else { return nil }
        return apiKey
    }
}
