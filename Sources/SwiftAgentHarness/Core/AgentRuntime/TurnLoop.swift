import EasyJSON
import Foundation
import Logging
import SwiftAgentKit
import SwiftAgentKitOrchestrator

struct TurnLoop {
    let ports: AgentLoopPorts
    let publishDelta: @Sendable (ChatStreamingPartial, UUID, UUID?) async -> Void

    init(
        ports: AgentLoopPorts,
        publishDelta: @escaping @Sendable (ChatStreamingPartial, UUID, UUID?) async -> Void = { _, _, _ in }
    ) {
        self.ports = ports
        self.publishDelta = publishDelta
    }

    func run(
        conversationID: UUID,
        runID: UUID?,
        anchorUserMessageID: UUID?,
        configuration: AgentRuntimeTurnConfiguration,
        orchestrator: SwiftAgentKitOrchestrator,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async throws -> ConversationRunTerminalReason {
        do {
            let terminal = try await runIterations(
                conversationID: conversationID,
                runID: runID,
                anchorUserMessageID: anchorUserMessageID,
                configuration: configuration,
                orchestrator: orchestrator,
                lifecycleEmitter: lifecycleEmitter
            )
            await closeSteering(conversationID: conversationID, runID: runID)
            return terminal
        } catch {
            await closeSteering(conversationID: conversationID, runID: runID)
            throw error
        }
    }

    /// However the run stops, steer admission closes; anything still pending goes to the end-of-run disposition.
    private func closeSteering(conversationID: UUID, runID: UUID?) async {
        guard let runID, let steering = ports.steering else { return }
        await steering.closeSteering(conversationID: conversationID, runID: runID)
    }

    /// Model-facing result for a tool call skipped because the user sent a steer mid-batch.
    static let skippedForSteerText =
        "Not run: the user sent a new message while this batch was running, so this call was skipped. "
        + "Read the new message before deciding whether to make it again."

    private func runIterations(
        conversationID: UUID,
        runID: UUID?,
        anchorUserMessageID: UUID?,
        configuration: AgentRuntimeTurnConfiguration,
        orchestrator: SwiftAgentKitOrchestrator,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async throws -> ConversationRunTerminalReason {
        await ports.context.bootstrap(conversationID: conversationID, runID: runID)

        let agentHarness = await resolveHarness()
        let maxIterations: Int
        if let requested = configuration.turnMaxIterations {
            maxIterations = max(1, requested)
        } else {
            maxIterations = await resolveMaxIterations(conversationID: conversationID)
        }
        var iterState = RuntimeTerminationIterationState.neutral
        var toolChoice = RuntimeToolChoicePosture.auto
        var temperatureOverride: Double? = nil
        var ephemeralTail: [Message] = []
        var retriedCompactionThisIteration = false
        var continuationsUsed = 0
        var hasTranscriptDeltaAcrossRun = false
        var isFirstModelCall = true
        var codeModeNotice: String?
        if let prepareCodeMode = ports.prepareCodeMode, let conv = await ports.conversation.conversation(id: conversationID) {
            switch await prepareCodeMode(conv, runID, !configuration.resumedParkToolCallIDs.isEmpty) {
            case .ready:
                break
            case .failed(let detail):
                return ConversationRunTerminalReason(category: .failure, detail: detail)
            case .direct(let notice):
                codeModeNotice = notice
            }
        }
        let messageOutputPolicy = MessageOutputPolicyResolver.policy(
            originSurface: configuration.originSurface,
            legacyStreamedTextSurfaces: agentHarness.legacyStreamedTextSurfaces
        )
        if !configuration.resumedParkToolCallIDs.isEmpty,
           let terminal = try await settleParkedBatch(
               conversationID: conversationID,
               runID: runID,
               configuration: configuration,
               orchestrator: orchestrator,
               lifecycleEmitter: lifecycleEmitter
           ) {
            return terminal
        }
        for iteration in 1...maxIterations {
            try Task.checkCancellation()
            // A requested pause parks the run at the top of the iteration, before anything below reads the
            // conversation, tools or policy, so a run resumed hours later works from what is current then.
            if let runID, let steering = ports.steering,
               case .failed(let detail) = try await steering.parkIfPauseRequested(conversationID: conversationID, runID: runID) {
                return ConversationRunTerminalReason(category: .failure, detail: detail)
            }
            guard let conv = await ports.conversation.conversation(id: conversationID) else {
                return ConversationRunTerminalReason(category: .naturalStop, detail: "conversation_not_found")
            }
            await ports.tools.consumeApprovalTimeouts(
                conversationID: conversationID,
                runID: runID,
                iteration: iteration,
                modelID: conv.model.id,
                lifecycleEmitter: lifecycleEmitter
            )
            await lifecycleEmitter.emit(
                .loopIterationStarted(iteration: iteration, modelID: conv.model.id),
                conversationID: conversationID,
                runID: runID
            )

            var snapshot = await ports.tools.effectiveTools(
                conversationID: conversationID,
                runID: runID,
                configuration: configuration,
                orchestrator: orchestrator
            )
            if let allowlist = configuration.turnToolAllowlist {
                snapshot = snapshot.restricted(to: allowlist)
            }
            let runtimePolicy = await resolveRuntimePolicy(for: conv)
            if toolChoice == .required, runtimePolicy.termination?.policy != .terminalTool {
                toolChoice = .auto
            }
            let phase: ContextTransformInvocationPhase = isFirstModelCall
                ? .initial
                : .continuation(round: continuationsUsed)
            let compaction: CompactionHint = retriedCompactionThisIteration ? .forceCompaction : .normal

            var activeMemoryDiagnostics: ActiveMemoryTurnDiagnostics?
            let sessionActiveMemoryEnabled = ActiveMemorySessionFlags.isSessionEnabled(metadata: conv.metadata)
            let sessionVerbose = ActiveMemorySessionFlags.isVerbose(metadata: conv.metadata)
            let sessionTrace = ActiveMemorySessionFlags.isTrace(metadata: conv.metadata)

            // Fire situational prefetch before assembly so recall overlaps context assembly.
            if isFirstModelCall, let memoryPort = ports.memory {
                if ConversationActiveMemoryPolicy.shouldRunBlockingPreReplyRecall(for: conv) {
                    await memoryPort.prefetchRecall(
                        conversationID: conversationID,
                        messages: conv.messages,
                        anchorUserMessageID: anchorUserMessageID,
                        sessionEnabled: sessionActiveMemoryEnabled
                    )
                }
            }

            // Run start, and after each tool batch: pending steers enter the run before the model is called again.
            if let runID, let steering = ports.steering {
                let delivered = try await steering.deliverPendingSteers(conversationID: conversationID, runID: runID, closeIfEmpty: false)
                if delivered > 0 {
                    hasTranscriptDeltaAcrossRun = true
                    // New input is progress, not a stall, and replaces any recovery posture.
                    iterState = .neutral
                    toolChoice = .auto
                    temperatureOverride = nil
                    ephemeralTail = []
                }
            }

            var messages: [Message]
            do {
                messages = try await ports.context.assembleForIteration(
                    conversationID: conversationID,
                    runID: runID,
                    phase: phase,
                    ephemeralTail: ephemeralTail,
                    compaction: compaction,
                    configuration: configuration
                )
            } catch {
                ports.logger?.error("[TurnLoop] context assembly failed: \(error)")
                throw error
            }
            var turnNotes: [String] = []
            if isFirstModelCall, let reminder = configuration.ephemeralSystemReminder {
                turnNotes.append("\(HarnessInjectedMessagePrefixes.triggerProvenance)\n\(reminder)")
            }
            if isFirstModelCall, let memoryPort = ports.memory {
                if ConversationActiveMemoryPolicy.shouldRunBlockingPreReplyRecall(for: conv) {
                    let excludedKeys = await ports.context.projectedMemorySelectionKeys(conversationID: conversationID)
                    // Use persisted conversation messages (same as prefetch) so cache fingerprints match.
                    let outcome = await memoryPort.blockingRecallSummary(
                        conversationID: conversationID,
                        messages: conv.messages,
                        anchorUserMessageID: anchorUserMessageID,
                        sessionEnabled: sessionActiveMemoryEnabled,
                        excludedSelectionKeys: excludedKeys
                    )
                    activeMemoryDiagnostics = outcome.diagnostics
                    if let recall = outcome.note {
                        turnNotes.append("\(HarnessInjectedMessagePrefixes.activeMemoryRecall)\n\(recall)")
                    }
                } else {
                    activeMemoryDiagnostics = .skipped(
                        reason: "lineage",
                        queryMode: MemoryConfiguration.default.activeMemoryQueryMode
                    )
                }
            }
            if isFirstModelCall, let skillShortlist = ports.skillShortlist,
               let note = await skillShortlist(conv, runID) {
                turnNotes.append("\(HarnessInjectedMessagePrefixes.skillShortlist)\n\(note)")
            }
            if isFirstModelCall, let note = await ports.deviceNote?(conv) {
                turnNotes.append("\(HarnessInjectedMessagePrefixes.devices)\n\(note)")
            }
            if isFirstModelCall, let codeModeNotice {
                turnNotes.append("\(HarnessInjectedMessagePrefixes.harnessNotice)\n\(codeModeNotice)")
            }
            // The run's own notes ride with its turn carrier, so every later request in the run, and every later turn,
            // replays them where they first appeared. It is stored as rendered once the request goes out.
            let notesCarrier = TurnContextCarrier.message(notes: turnNotes)
            if let notesCarrier { messages.append(notesCarrier) }
            let handle = try await ports.model.resolve(for: conv, orchestrator: orchestrator)

            if toolChoice == .required {
                if let terminal = requiredToolChoiceTerminalIfUnsatisfiable(
                    snapshot: snapshot,
                    conversationID: conversationID,
                    runID: runID,
                    iteration: iteration
                ) {
                    return terminal
                }
            }

            var acc = AssistantMessageAccumulator()
            var publishedStreamDeltaThisAttempt = false
            var modelCallStartedEmitted = false
            var sawStreamComplete = false
            let linkPolicy = untrustedLinkPolicy(
                harness: agentHarness,
                context: messages + conv.messages
            )
            var linkSanitizer = linkPolicy.map { UntrustedLinkSanitizer(trustedHosts: $0.trustedHosts) }
            // A pin is bookkeeping in the history, whichever path assembled the request.
            messages.removeAll(where: PromptSeriesPinMessage.isPin)
            // Final provider-agnostic guard: never dispatch an unrenderable array (orphaned leading
            // tool result / missing system prompt) regardless of how `messages` was assembled.
            messages = RenderableMessageInvariant.sanitizeForDispatch(messages, logger: ports.logger, conversationID: conversationID)
            let providerBinding = ProviderBinding(
                providerId: conv.model.modelProtocol.rawValue,
                modelProtocol: conv.model.modelProtocol,
                endpointModelId: conv.model.modelName,
                serverURL: conv.model.serverURL
            )
            let compat = ProviderRuntimeHooks.compatForBinding(providerBinding)
            let targetCapabilities = Set(conv.model.capabilities)
            _ = ProviderRuntimeHooks.validateReplayTurns(
                messages,
                binding: providerBinding,
                compat: compat,
                targetCapabilities: targetCapabilities,
                logger: ports.logger
            )
            messages = ProviderRuntimeHooks.transformMessages(
                messages,
                binding: providerBinding,
                compat: compat,
                targetCapabilities: targetCapabilities
            )
            let turnBatch = ProviderRuntimeHooks.normalizeToolSchemaBatch(
                entries: snapshot.effectiveEntries,
                binding: providerBinding,
                compat: compat
            )
            let cacheCapabilities = ProviderRuntimeHooks.cacheCapabilities(binding: providerBinding, compat: compat)
            let normalizedBatch = await ports.context.commitSeries(
                conversationID: conversationID,
                runID: runID,
                tools: turnBatch,
                pinsTools: cacheCapabilities.ttlEligibility != .none && cacheCapabilities.inHistoryUpdates.tools == .pin
            )
            if let notesCarrier {
                do {
                    try await ports.conversation.append(notesCarrier, conversationID: conversationID, runID: runID)
                } catch {
                    ports.logger?.warning("[TurnLoop] could not store the run's turn notes: \(error)")
                }
            }
            ProviderRuntimeHooks.logToolSchemaDiagnostics(
                normalizedBatch.diagnostics,
                logger: ports.logger
            )
            let normalizedTools = normalizedBatch.tools
            do {
                let stream = await ports.model.stream(
                    messages,
                    orchestrator: orchestrator,
                    handle: handle,
                    tools: normalizedTools,
                    toolParameterSchemasByName: normalizedBatch.parameterSchemasByName,
                    toolSchemaStrictByName: normalizedBatch.strictByName,
                    toolChoice: toolChoice,
                    temperatureOverride: temperatureOverride
                )
                for try await event in stream {
                    if !modelCallStartedEmitted {
                        modelCallStartedEmitted = true
                        await lifecycleEmitter.emit(
                            .modelCallStarted(iteration: iteration, modelID: handle.modelID),
                            conversationID: conversationID,
                            runID: runID
                        )
                    }
                    if await publishStreamDelta(
                        event,
                        linkSanitizer: &linkSanitizer,
                        conversationID: conversationID,
                        runID: runID
                    ) {
                        publishedStreamDeltaThisAttempt = true
                    }
                    if case .complete = event {
                        sawStreamComplete = true
                    }
                    acc.consume(event)
                }
                if let tail = linkSanitizer?.flush(), !tail.isEmpty {
                    await publishDelta(.text(tail), conversationID, runID)
                }
                if !sawStreamComplete {
                    let userStopRequested = await ports.conversation.stopRequested(conversationID: conversationID)
                    if Task.isCancelled || userStopRequested {
                        await persistInterruptedPartialAssistantIfNeeded(
                            acc: acc,
                            messageOutputPolicy: messageOutputPolicy,
                            linkPolicy: linkPolicy,
                            conversationID: conversationID,
                            runID: runID
                        )
                        await ports.conversation.appendRunCancelledMarker(
                            conversationID: conversationID,
                            runID: runID,
                            iteration: iteration
                        )
                        return ConversationRunTerminalReason(
                            category: .externalCancellation,
                            detail: Task.isCancelled ? "task_cancelled" : "user_stop_requested"
                        )
                    }
                    await persistInterruptedPartialAssistantIfNeeded(
                        acc: acc,
                        messageOutputPolicy: messageOutputPolicy,
                        linkPolicy: linkPolicy,
                        conversationID: conversationID,
                        runID: runID
                    )
                    throw LLMError.timeout
                }
            } catch is CancellationError {
                await persistInterruptedPartialAssistantIfNeeded(
                    acc: acc,
                    messageOutputPolicy: messageOutputPolicy,
                    linkPolicy: linkPolicy,
                    conversationID: conversationID,
                    runID: runID
                )
                await ports.conversation.appendRunCancelledMarker(
                    conversationID: conversationID,
                    runID: runID,
                    iteration: iteration
                )
                return ConversationRunTerminalReason(category: .externalCancellation, detail: "task_cancelled")
            } catch let err where shouldRetryCompaction(err)
                && !retriedCompactionThisIteration
                && !publishedStreamDeltaThisAttempt {
                retriedCompactionThisIteration = true
                continue
            }

            if isFirstModelCall {
                isFirstModelCall = false
            }

            let assistantEnvelope = MessageOutputPostProcessor.apply(
                envelope: acc.finalize(),
                policy: messageOutputPolicy,
                untrustedLinks: linkPolicy
            )
            HarnessMessageEnvelopeStore.store(assistantEnvelope)
            let assistant = assistantEnvelope.message
            let rejectedBareRequiredTurn = toolChoice == .required
                && runtimePolicy.termination?.policy == .terminalTool
                && !snapshot.effectiveTools.isEmpty
                && assistant.toolCalls.isEmpty
                && assistant.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && assistant.images.isEmpty

            if !rejectedBareRequiredTurn {
                try await ports.conversation.append(assistant, conversationID: conversationID, runID: runID)
                hasTranscriptDeltaAcrossRun = true
                if let diagnostics = activeMemoryDiagnostics,
                   let followUp = diagnostics.followUpContent(verbose: sessionVerbose, trace: sessionTrace) {
                    let followUpMessage = HarnessInjectedMessageMetadata.assistantMessage(
                        id: UUID(),
                        content: followUp
                    )
                    try await ports.conversation.append(
                        followUpMessage,
                        conversationID: conversationID,
                        runID: runID
                    )
                }
            }

            // Provider-reported tokens for this completion, priced with the same catalog rates the
            // budget ledger bills against. Without this the main loop recorded no usage at all, so
            // any conversation that never spawned a sub-agent reported a cost of `$0` — which is
            // what made the trigger surface's spend ceilings unable to bind.
            //
            // `nil` when the provider reported nothing, and that distinction is load-bearing: the
            // audit path admits this event *only* when usage is present, so a payload that is
            // always non-nil would persist an empty, never-pruned derived row for every model call
            // — `toolAuditLifecycleEvent` is `retentionEligible: false`, so those rows are re-read
            // on every projection for the life of the conversation.
            //
            // Tokens are clamped here rather than only downstream, because the wire frame is
            // published straight from this payload and `PublishingContractValidator` rejects a
            // negative count.
            // Consumed, not peeked: a completion that settles nothing must not inherit the price
            // of the one before it.
            // `flatMap`, not `?.` — optional chaining yields `Double??`, and `??` would then only
            // reach the fallback when no sink exists at all. With a sink wired and nothing settled
            // the outer optional is `.some(nil)`, so catalog pricing was skipped and every
            // unsettled completion reported no cost.
            let settledCostUSD = ports.settlementSink.flatMap { $0.consume(conversationID: conversationID) }
            let completionMetadata = acc.completionMetadata
            let promptTokens = completionMetadata?.promptTokens.map { max(0, $0) }
            let completionTokens = completionMetadata?.completionTokens.map { max(0, $0) }
            let totalTokens = completionMetadata?.totalTokens.map { max(0, $0) }
            let completionUsage: DelegateCompletionUsagePayload?
            if (promptTokens ?? 0) > 0 || (completionTokens ?? 0) > 0 || (totalTokens ?? 0) > 0 {
                completionUsage = DelegateCompletionUsagePayload(
                    promptTokens: promptTokens,
                    completionTokens: completionTokens,
                    totalTokens: totalTokens,
                    // What the budget gate actually settled, so the run rollup and
                    // `ModelPoolCostLedger` bill the same call at the same price. The gate is
                    // constructed per *dispatched* model, which mode-profile routing and ranked
                    // fallback can substitute away from the conversation's — pricing here from
                    // `conv.model.cost` charged a routed call at the wrong model's rates, and read
                    // `$0` whenever the conversation's row carried none.
                    //
                    // The fallback is for hosts that never wired a sink, and for the paths that
                    // legitimately settle nothing.
                    costUSD: settledCostUSD ?? ModelCompletionCostMath.usd(
                        promptTokens: promptTokens,
                        completionTokens: completionTokens,
                        cost: conv.model.cost
                    )
                )
            } else {
                completionUsage = nil
            }
            await lifecycleEmitter.emit(
                .modelCallCompleted(iteration: iteration, modelID: handle.modelID, usage: completionUsage),
                conversationID: conversationID,
                runID: runID
            )

            var sawHaltSignal = false
            if rejectedBareRequiredTurn {
                // Bare required turn was not appended; pre-call `conv` matches post-call transcript state.
                let userStopRequested = await ports.conversation.stopRequested(conversationID: conversationID)
                let stopRequested = Task.isCancelled || userStopRequested
                let hasToolCallsInLatestAssistant = false
                let decision = TurnLoopPolicyEvaluator.evaluateContinuation(
                    conversation: conv,
                    anchorUserMessageID: anchorUserMessageID,
                    hasToolCallsInLatestAssistant: hasToolCallsInLatestAssistant,
                    hasHaltingToolCall: false,
                    terminationIterationState: iterState,
                    stopRequested: stopRequested,
                    continuationsUsed: continuationsUsed,
                    agentHarness: agentHarness,
                    runtimePolicy: await resolveRuntimePolicy(for: conv),
                    supportsForcedToolChoice: supportsForcedToolChoice(for: conv)
                )
                let previousStalls = iterState.consecutiveStalls
                iterState = decision.nextTerminationIterationState
                logStallCounterResetIfNeeded(
                    previousStalls: previousStalls,
                    currentStalls: iterState.consecutiveStalls,
                    conversationID: conversationID,
                    runID: runID,
                    reason: stallCounterResetReason(for: decision, hasToolCalls: false)
                )
                await lifecycleEmitter.emit(
                    .loopIterationCompleted(iteration: iteration, modelID: handle.modelID),
                    conversationID: conversationID,
                    runID: runID
                )
                if let terminal = decision.terminalReason {
                    return terminal
                }
                if decision.shouldRecover {
                    let runtimePolicy = await resolveRuntimePolicy(for: conv)
                    logTerminationRecovery(
                        conversationID: conversationID,
                        runID: runID,
                        attempt: iterState.consecutiveStalls,
                        runtimePolicy: runtimePolicy,
                        rollback: decision.rollbackStalledTurn,
                        decision: decision
                    )
                    toolChoice = Self.toolChoiceAfterRecoveryDecision(decision, runtimePolicy: runtimePolicy)
                    temperatureOverride = Self.behavioralRecoveryTemperature(decision, runtimePolicy: runtimePolicy)
                    if let reminder = decision.reminder {
                        ephemeralTail = await recoveryReminderMessages(
                            reminder: reminder,
                            attempt: iterState.consecutiveStalls
                        )
                    } else {
                        ephemeralTail = []
                    }
                } else {
                    toolChoice = .auto
                    temperatureOverride = nil
                    ephemeralTail = []
                }
                retriedCompactionThisIteration = false
                continuationsUsed += 1
                continue
            }
            var sawDispatchApprovalRequired = false
            let dispatchRuntimePolicy = await resolveRuntimePolicy(for: conv)
            let toolRequests = assistant.toolCalls.map {
                ToolCallRequest(id: $0.id, name: $0.name, arguments: $0.arguments)
            }
            let preferBatch = toolRequests.count > 1
            let requiresSerial: Bool
            if preferBatch {
                requiresSerial = await AgentLoopToolDispatch.batchRequiresSerialFallback(
                    calls: toolRequests,
                    snapshot: snapshot,
                    configuration: configuration
                )
            } else {
                requiresSerial = false
            }
            let contract = snapshot.dispatchContract
            let useParallelDispatch =
                preferBatch
                && !requiresSerial
                && contract.parallelDispatchEnabled

            let orderedOutcomes: [(call: ToolCallRequest, outcome: ToolDispatchOutcome, timedOut: Bool, elapsedMs: Int)]
            var skippedForSteer: (inputID: UUID?, calls: [ToolCallRequest])?
            var runFailure: String?
            if useParallelDispatch {
                orderedOutcomes = await dispatchToolsInParallel(
                    toolRequests: toolRequests,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    iteration: iteration,
                    modelID: handle.modelID,
                    runtimePolicy: dispatchRuntimePolicy,
                    lifecycleEmitter: lifecycleEmitter,
                    contract: contract
                )
            } else {
                var serial: [(call: ToolCallRequest, outcome: ToolDispatchOutcome, timedOut: Bool, elapsedMs: Int)] = []
                serial.reserveCapacity(toolRequests.count)
                for (callIndex, call) in toolRequests.enumerated() {
                    let result = await settlingParks(
                        await dispatchOneToolWithWatchdog(
                            call: call,
                            conversationID: conversationID,
                            runID: runID,
                            orchestrator: orchestrator,
                            snapshot: snapshot,
                            configuration: configuration,
                            iteration: iteration,
                            modelID: handle.modelID,
                            runtimePolicy: dispatchRuntimePolicy,
                            lifecycleEmitter: lifecycleEmitter,
                            contract: contract
                        ),
                        call: call,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        snapshot: snapshot,
                        configuration: configuration,
                        iteration: iteration,
                        modelID: handle.modelID,
                        runtimePolicy: dispatchRuntimePolicy,
                        lifecycleEmitter: lifecycleEmitter,
                        contract: contract
                    )
                    serial.append((call, result.outcome, result.timedOut, result.elapsedMs))
                    if let failure = await ports.tools.takeRunFailure(conversationID: conversationID, runID: runID) {
                        runFailure = failure
                        for skipped in toolRequests.dropFirst(callIndex + 1) {
                            let notRun = AgentLoopToolDispatch.toolResultMessage(
                                toolCallId: skipped.id,
                                content: AgentRuntimeSessionService.notRunAfterRunFailureText
                            )
                            serial.append((skipped, .abandoned(notRun, .cancelled(reason: failure)), false, 0))
                        }
                        break
                    }
                    if case .approvalRequired = result.outcome {
                        break
                    }
                    if result.timedOut, contract.onToolTimeout == .failRun {
                        break
                    }
                    if let id = call.id, await ports.tools.batchHalted(afterToolCallID: id) {
                        // Every later block still needs a result; none of them runs.
                        for skipped in toolRequests.dropFirst(callIndex + 1) {
                            let halted = AgentLoopToolDispatch.toolResultMessage(
                                toolCallId: skipped.id,
                                content: ComputerUseNativeToolset.haltText
                            )
                            serial.append((skipped, .denied(halted), false, 0))
                        }
                        break
                    }
                    // Each serial call is its own group: the first always runs, the one in flight finishes, and a
                    // pending steer skips the rest.
                    if callIndex < toolRequests.count - 1, let runID, let steering = ports.steering,
                       await steering.hasPendingSteer(conversationID: conversationID, runID: runID) {
                        skippedForSteer = (
                            inputID: await steering.pinPendingSteers(conversationID: conversationID, runID: runID),
                            calls: Array(toolRequests.dropFirst(callIndex + 1))
                        )
                        break
                    }
                }
                orderedOutcomes = serial
            }

            var failRunAfterTimeout = false
            // A parallel group whose calls parked writes its other results first, so they are durable while the
            // parked calls wait (and never run again after a restart). The parked calls then wait together.
            let parkedIndexes = orderedOutcomes.indices.filter {
                if case .parked = orderedOutcomes[$0].outcome { return true }
                return false
            }
            let parkedSet = Set(parkedIndexes)
            let appendOrder = orderedOutcomes.indices.filter { !parkedSet.contains($0) } + parkedIndexes
            var settledParks: [Int: ToolDispatchWatchResult] = [:]
            var answeredCallIDs = Set<String>()
            toolDispatchLoop: for callIndex in appendOrder {
                var entry = orderedOutcomes[callIndex]
                if parkedSet.contains(callIndex) {
                    if settledParks.isEmpty {
                        settledParks = await settlingParkedGroup(
                            parkedIndexes.map { ($0, orderedOutcomes[$0].call, orderedOutcomes[$0].outcome, orderedOutcomes[$0].elapsedMs) },
                            conversationID: conversationID,
                            runID: runID,
                            orchestrator: orchestrator,
                            snapshot: snapshot,
                            configuration: configuration,
                            iteration: iteration,
                            modelID: handle.modelID,
                            runtimePolicy: dispatchRuntimePolicy,
                            lifecycleEmitter: lifecycleEmitter,
                            contract: contract
                        )
                    }
                    if let settled = settledParks[callIndex] {
                        entry = (entry.call, settled.outcome, settled.timedOut, settled.elapsedMs)
                    }
                }
                let call = entry.call
                let outcome = entry.outcome
                switch outcome {
                case .approvalRequired:
                    sawDispatchApprovalRequired = true
                    await ports.tools.handleDispatchApprovalRequired(
                        call: call,
                        snapshot: snapshot,
                        conversationID: conversationID,
                        runID: runID,
                        iteration: iteration,
                        modelID: handle.modelID,
                        lifecycleEmitter: lifecycleEmitter
                    )
                    try await appendApprovalPendingToolResults(
                        for: assistant.toolCalls.filter { $0.id.map { !answeredCallIDs.contains($0) } ?? true },
                        startingAt: 0,
                        conversationID: conversationID,
                        runID: runID
                    )
                    break toolDispatchLoop
                case .parked:
                    try await ports.conversation.append(
                        AgentLoopToolDispatch.toolResultMessage(toolCallId: call.id, content: AgentLoopToolDispatch.parkUnsupportedText),
                        conversationID: conversationID,
                        runID: runID
                    )
                    if let id = call.id { answeredCallIDs.insert(id) }
                case .completed, .completedWithDetails, .pendingHandle, .denied, .abandoned:
                    guard let (message, metadata) = outcome.result else { continue }
                    try await ports.conversation.append(message, conversationID: conversationID, runID: runID, metadata: metadata)
                    if let id = call.id { answeredCallIDs.insert(id) }
                    await emitToolTerminalLifecycle(
                        call: call,
                        message: message,
                        outcome: outcome,
                        timedOut: entry.timedOut,
                        elapsedMs: entry.elapsedMs,
                        iteration: iteration,
                        modelID: handle.modelID,
                        conversationID: conversationID,
                        runID: runID,
                        lifecycleEmitter: lifecycleEmitter
                    )
                    if ports.tools.isHaltSignal(call.name, in: snapshot) {
                        sawHaltSignal = true
                    }
                    if entry.timedOut, contract.onToolTimeout == .failRun {
                        failRunAfterTimeout = true
                        break toolDispatchLoop
                    }
                }
            }

            if runFailure == nil {
                runFailure = await ports.tools.takeRunFailure(conversationID: conversationID, runID: runID)
            }
            if let skippedForSteer, !failRunAfterTimeout, !sawDispatchApprovalRequired, runFailure == nil {
                // In call order, after the results of the calls that ran. Never started, so no `tool.callStarted`.
                for call in skippedForSteer.calls {
                    let message = AgentLoopToolDispatch.toolResultMessage(
                        toolCallId: call.id,
                        content: Self.skippedForSteerText
                    )
                    try await ports.conversation.append(
                        message,
                        conversationID: conversationID,
                        runID: runID,
                        metadata: .skippedForSteer(inputId: skippedForSteer.inputID)
                    )
                    await lifecycleEmitter.emit(
                        .toolCallCompleted(
                            iteration: iteration,
                            modelID: handle.modelID,
                            toolName: call.name,
                            toolCallID: call.id,
                            outcome: TranscriptToolResultOutcome.skipped.rawValue,
                            inputID: skippedForSteer.inputID
                        ),
                        conversationID: conversationID,
                        runID: runID
                    )
                }
            }

            if failRunAfterTimeout || runFailure != nil {
                let terminal = ConversationRunTerminalReason(
                    category: .failure,
                    detail: runFailure ?? "tool_call_timeout"
                )
                await lifecycleEmitter.emit(
                    .loopIterationCompleted(iteration: iteration, modelID: handle.modelID),
                    conversationID: conversationID,
                    runID: runID
                )
                await stampTerminalAssistantFinishReasonIfNeeded(
                    assistant: assistant,
                    terminal: terminal,
                    conversationID: conversationID
                )
                return terminal
            }

            if sawDispatchApprovalRequired {
                let postDispatchPolicy = await resolveRuntimePolicy(for: conv)
                if let terminal = ModeRuntimePolicyEvaluator.stopOnApprovalTerminalReason(
                    runtime: postDispatchPolicy,
                    hasApprovalRequiredTools: true
                ) {
                    await lifecycleEmitter.emit(
                        .loopIterationCompleted(iteration: iteration, modelID: handle.modelID),
                        conversationID: conversationID,
                        runID: runID
                    )
                    await stampTerminalAssistantFinishReasonIfNeeded(
                        assistant: assistant,
                        terminal: terminal,
                        conversationID: conversationID
                    )
                    return terminal
                }
            }

            guard let convAfter = await ports.conversation.conversation(id: conversationID) else {
                return ConversationRunTerminalReason(category: .naturalStop, detail: "conversation_not_found_after_iteration")
            }
            let postDispatchRuntimePolicy = await resolveRuntimePolicy(for: convAfter)
            let userStopRequested = await ports.conversation.stopRequested(conversationID: conversationID)
            let stopRequested = Task.isCancelled || userStopRequested
            let decision = TurnLoopPolicyEvaluator.evaluateContinuation(
                conversation: convAfter,
                anchorUserMessageID: anchorUserMessageID,
                hasToolCallsInLatestAssistant: !rejectedBareRequiredTurn && !assistant.toolCalls.isEmpty,
                hasHaltingToolCall: sawHaltSignal,
                terminationIterationState: iterState,
                stopRequested: stopRequested,
                continuationsUsed: continuationsUsed,
                agentHarness: agentHarness,
                runtimePolicy: postDispatchRuntimePolicy,
                supportsForcedToolChoice: supportsForcedToolChoice(for: convAfter)
            )
            let previousStalls = iterState.consecutiveStalls
            iterState = decision.nextTerminationIterationState
            logStallCounterResetIfNeeded(
                previousStalls: previousStalls,
                currentStalls: iterState.consecutiveStalls,
                conversationID: conversationID,
                runID: runID,
                reason: stallCounterResetReason(
                    for: decision,
                    hasToolCalls: !rejectedBareRequiredTurn && !assistant.toolCalls.isEmpty,
                    hasHaltingToolCall: sawHaltSignal
                )
            )

            await lifecycleEmitter.emit(
                .loopIterationCompleted(iteration: iteration, modelID: handle.modelID),
                conversationID: conversationID,
                runID: runID
            )

            // Before the natural stop: a pending steer overrides it, but only while the loop can still call the
            // model. Otherwise admission closes atomically so no steer is accepted into a run that is ending.
            if let terminal = decision.terminalReason,
               terminal.category == ConversationRunTerminalCategory.naturalStop,
               assistant.toolCalls.isEmpty,
               iteration < maxIterations,
               let runID, let steering = ports.steering,
               try await steering.deliverPendingSteers(conversationID: conversationID, runID: runID, closeIfEmpty: true) > 0 {
                hasTranscriptDeltaAcrossRun = true
                iterState = .neutral
                toolChoice = .auto
                temperatureOverride = nil
                ephemeralTail = []
                retriedCompactionThisIteration = false
                continuationsUsed += 1
                continue
            }

            if let terminal = decision.terminalReason {
                if terminal.category == ConversationRunTerminalCategory.externalCancellation {
                    await ports.conversation.appendRunCancelledMarker(
                        conversationID: conversationID,
                        runID: runID,
                        iteration: iteration
                    )
                }
                if terminal.category == ConversationRunTerminalCategory.naturalStop, !hasTranscriptDeltaAcrossRun {
                    return ConversationRunTerminalReason(
                        category: ConversationRunTerminalCategory.naturalStop,
                        detail: (terminal.detail.map { "\($0); zero_transcript_delta" }) ?? "zero_transcript_delta"
                    )
                }
                await stampTerminalAssistantFinishReasonIfNeeded(
                    assistant: assistant,
                    terminal: terminal,
                    conversationID: conversationID
                )
                return terminal
            }

            if decision.shouldRecover {
                if decision.rollbackStalledTurn {
                    await ports.conversation.rollbackAssistantTurn(
                        messageID: assistant.id,
                        conversationID: conversationID
                    )
                }
                logTerminationRecovery(
                    conversationID: conversationID,
                    runID: runID,
                    attempt: iterState.consecutiveStalls,
                    runtimePolicy: postDispatchRuntimePolicy,
                    rollback: decision.rollbackStalledTurn,
                    decision: decision
                )
                toolChoice = Self.toolChoiceAfterRecoveryDecision(decision, runtimePolicy: postDispatchRuntimePolicy)
                temperatureOverride = Self.behavioralRecoveryTemperature(decision, runtimePolicy: postDispatchRuntimePolicy)
                if let reminder = decision.reminder {
                    ephemeralTail = await recoveryReminderMessages(
                        reminder: reminder,
                        attempt: iterState.consecutiveStalls
                    )
                } else {
                    ephemeralTail = []
                }
                if decision.injectThinkRecovery {
                    _ = await injectThinkRecoveryTurn(
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        snapshot: snapshot,
                        configuration: configuration,
                        iteration: iteration,
                        modelID: handle.modelID,
                        runtimePolicy: postDispatchRuntimePolicy,
                        lifecycleEmitter: lifecycleEmitter
                    )
                }
            } else {
                toolChoice = .auto
                temperatureOverride = nil
                ephemeralTail = []
            }
            retriedCompactionThisIteration = false
            continuationsUsed += 1
        }

        return ConversationRunTerminalReason(
            category: .boundedStop,
            boundedReason: .maxAgentIterations
        )
    }

    private static let interruptedFinishReason = "interrupted"

    private func hasPersistablePartial(_ envelope: HarnessMessageEnvelope) -> Bool {
        let assistant = envelope.message
        if !assistant.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if !assistant.toolCalls.isEmpty || !assistant.images.isEmpty {
            return true
        }
        return !envelope.contentBlocks.isEmpty
    }

    private func persistInterruptedPartialAssistantIfNeeded(
        acc: AssistantMessageAccumulator,
        messageOutputPolicy: MessageOutputPolicy,
        linkPolicy: UntrustedLinkPolicy?,
        conversationID: UUID,
        runID: UUID?
    ) async {
        let assistantEnvelope = MessageOutputPostProcessor.apply(
            envelope: acc.finalize(),
            policy: messageOutputPolicy,
            untrustedLinks: linkPolicy
        )
        guard hasPersistablePartial(assistantEnvelope) else { return }
        HarnessMessageEnvelopeStore.store(assistantEnvelope)
        let assistant = assistantEnvelope.message
        do {
            try await ports.conversation.append(assistant, conversationID: conversationID, runID: runID)
            await ports.conversation.stampAssistantFinishReason(
                messageID: assistant.id,
                conversationID: conversationID,
                finishReason: Self.interruptedFinishReason
            )
        } catch {
            ports.logger?.warning("[TurnLoop] interrupted partial assistant persist failed: \(error)")
        }
    }

    private func stampTerminalAssistantFinishReasonIfNeeded(
        assistant: Message,
        terminal: ConversationRunTerminalReason,
        conversationID: UUID
    ) async {
        guard assistant.toolCalls.isEmpty else { return }
        switch terminal.category {
        case .naturalStop, .boundedStop:
            await ports.conversation.stampAssistantFinishReason(
                messageID: assistant.id,
                conversationID: conversationID,
                finishReason: "stop"
            )
        default:
            break
        }
    }

    /// The link policy for one model call: set only when enabled and the call's context holds external content.
    private func untrustedLinkPolicy(harness: AgentHarnessConfiguration, context: [Message]) -> UntrustedLinkPolicy? {
        let policy = harness.untrustedLinkPolicy
        guard policy.enabled, UntrustedLinkSanitizer.containsExternalContent(context) else { return nil }
        return policy
    }

    private func publishStreamDelta(
        _ event: ModelStreamEvent,
        linkSanitizer: inout UntrustedLinkSanitizer?,
        conversationID: UUID,
        runID: UUID?
    ) async -> Bool {
        var published = false
        switch event {
        case .stream(let chunk):
            if !chunk.content.isEmpty {
                let text = linkSanitizer?.feed(chunk.content) ?? chunk.content
                if !text.isEmpty {
                    await publishDelta(.text(text), conversationID, runID)
                    published = true
                }
            }
            if let fragment = chunk.streamingFragment {
                switch fragment {
                case .text(let raw):
                    let text = linkSanitizer?.feed(raw) ?? raw
                    if !text.isEmpty {
                        await publishDelta(.text(text), conversationID, runID)
                        published = true
                    }
                case .reasoning(let text):
                    await publishDelta(.reasoning(text, blockIndex: nil), conversationID, runID)
                    published = true
                case .toolCall(let id, let name, let args):
                    await publishDelta(
                        .toolCall(toolName: name, toolCallId: id, argumentsFragment: args, blockIndex: nil),
                        conversationID,
                        runID
                    )
                    published = true
                case .toolCallStarted(let id, let name, let contentIndex):
                    await publishDelta(
                        .toolCallStarted(toolName: name, toolCallId: id, contentIndex: contentIndex),
                        conversationID,
                        runID
                    )
                    published = true
                case .toolCallCompleted(let id, let name, let arguments):
                    await publishDelta(
                        .toolCallCompleted(
                            toolName: name,
                            toolCallId: id,
                            arguments: arguments,
                            blockIndex: nil
                        ),
                        conversationID,
                        runID
                    )
                    published = true
                }
            }
        case .complete:
            break
        }
        return published
    }

    /// A run woken from a park first settles the batch it parked in. Calls before the parked one ran in an earlier
    /// process whose results were lost with it, so they get `interrupted` results and never run again. The parked
    /// call runs again (and finds its wake), then the calls after it, in order, with the usual steering check before
    /// each. Batches with a parked call are dispatched serially, so each later call is its own group.
    private func settleParkedBatch(
        conversationID: UUID,
        runID: UUID?,
        configuration: AgentRuntimeTurnConfiguration,
        orchestrator: SwiftAgentKitOrchestrator,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async throws -> ConversationRunTerminalReason? {
        guard let conv = await ports.conversation.conversation(id: conversationID),
              let index = conv.messages.lastIndex(where: { $0.role == .assistant })
        else { return nil }
        let assistant = conv.messages[index]
        let answered = Set(conv.messages[(index + 1)...].filter { $0.role == .tool }.compactMap(\.toolCallId))
        let unsettled = assistant.toolCalls.filter { call in call.id.map { !answered.contains($0) } ?? false }
        guard !unsettled.isEmpty else { return nil }

        var snapshot = await ports.tools.effectiveTools(
            conversationID: conversationID,
            runID: runID,
            configuration: configuration,
            orchestrator: orchestrator
        )
        if let allowlist = configuration.turnToolAllowlist {
            snapshot = snapshot.restricted(to: allowlist)
        }
        let runtimePolicy = await resolveRuntimePolicy(for: conv)
        let contract = snapshot.dispatchContract
        let modelID = conv.model.id
        let parkedIDs = Set(configuration.resumedParkToolCallIDs)
        let firstParked = unsettled.firstIndex { $0.id.map(parkedIDs.contains) ?? false } ?? 0
        for lost in unsettled.prefix(firstParked) {
            try await ports.conversation.append(
                AgentLoopToolDispatch.toolResultMessage(
                    toolCallId: lost.id,
                    content: AgentRuntimeSessionService.interruptedToolResultText
                ),
                conversationID: conversationID,
                runID: runID,
                metadata: .interrupted
            )
        }
        // Calls of the parked call's group that parked too: they wait on their stored parks rather than run again,
        // and a steer never skips them.
        let storedParks = await ports.tools.storedParkToolCallIDs(conversationID: conversationID, runID: runID)
        var skippingForSteer: UUID?? = nil
        for offset in firstParked..<unsettled.count {
            let toolCall = unsettled[offset]
            let call = ToolCallRequest(id: toolCall.id, name: toolCall.name, arguments: toolCall.arguments)
            let hasStoredPark = toolCall.id.map(storedParks.contains) ?? false
            if offset > firstParked, !hasStoredPark {
                if skippingForSteer == nil, let runID, let steering = ports.steering,
                   await steering.hasPendingSteer(conversationID: conversationID, runID: runID) {
                    skippingForSteer = .some(await steering.pinPendingSteers(conversationID: conversationID, runID: runID))
                }
                if case .some(let inputID) = skippingForSteer {
                    try await ports.conversation.append(
                        AgentLoopToolDispatch.toolResultMessage(toolCallId: call.id, content: Self.skippedForSteerText),
                        conversationID: conversationID,
                        runID: runID,
                        metadata: .skippedForSteer(inputId: inputID)
                    )
                    await lifecycleEmitter.emit(
                        .toolCallCompleted(
                            iteration: 0,
                            modelID: modelID,
                            toolName: call.name,
                            toolCallID: call.id,
                            outcome: TranscriptToolResultOutcome.skipped.rawValue,
                            inputID: inputID
                        ),
                        conversationID: conversationID,
                        runID: runID
                    )
                    continue
                }
            }
            let dispatch = {
                await self.dispatchOneToolWithWatchdog(
                    call: call,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    iteration: 0,
                    modelID: modelID,
                    runtimePolicy: runtimePolicy,
                    lifecycleEmitter: lifecycleEmitter,
                    contract: contract
                )
            }
            var waited = await ports.tools.takeResumedWake(conversationID: conversationID, runID: runID, toolCallID: call.id)
            if waited == nil, hasStoredPark {
                waited = await ports.tools.waitForStoredPark(call: call, conversationID: conversationID, runID: runID)
            }
            let first: ToolDispatchWatchResult
            switch waited {
            case .settled(let message)?:
                first = ToolDispatchWatchResult(outcome: .denied(message), timedOut: false, elapsedMs: 0)
            case .abandoned(let message, let metadata)?:
                first = ToolDispatchWatchResult(outcome: .abandoned(message, metadata), timedOut: false, elapsedMs: 0)
            case .rerun(let wake)?:
                first = await ToolParkWake.$current.withValue(wake) { await dispatch() }
            case nil:
                first = await dispatch()
            }
            let result = await settlingParks(
                first,
                call: call,
                conversationID: conversationID,
                runID: runID,
                orchestrator: orchestrator,
                snapshot: snapshot,
                configuration: configuration,
                iteration: 0,
                modelID: modelID,
                runtimePolicy: runtimePolicy,
                lifecycleEmitter: lifecycleEmitter,
                contract: contract
            )
            switch result.outcome {
            case .parked:
                try await ports.conversation.append(
                    AgentLoopToolDispatch.toolResultMessage(toolCallId: call.id, content: AgentLoopToolDispatch.parkUnsupportedText),
                    conversationID: conversationID,
                    runID: runID
                )
            case .approvalRequired:
                await ports.tools.handleDispatchApprovalRequired(
                    call: call,
                    snapshot: snapshot,
                    conversationID: conversationID,
                    runID: runID,
                    iteration: 0,
                    modelID: modelID,
                    lifecycleEmitter: lifecycleEmitter
                )
                try await appendApprovalPendingToolResults(
                    for: Array(unsettled),
                    startingAt: offset,
                    conversationID: conversationID,
                    runID: runID
                )
                return ModeRuntimePolicyEvaluator.stopOnApprovalTerminalReason(
                    runtime: await resolveRuntimePolicy(for: conv),
                    hasApprovalRequiredTools: true
                )
            case .completed, .completedWithDetails, .pendingHandle, .denied, .abandoned:
                guard let (message, metadata) = result.outcome.result else { continue }
                try await ports.conversation.append(message, conversationID: conversationID, runID: runID, metadata: metadata)
                await emitToolTerminalLifecycle(
                    call: call,
                    message: message,
                    outcome: result.outcome,
                    timedOut: result.timedOut,
                    elapsedMs: result.elapsedMs,
                    iteration: 0,
                    modelID: modelID,
                    conversationID: conversationID,
                    runID: runID,
                    lifecycleEmitter: lifecycleEmitter
                )
            }
            if let failure = await ports.tools.takeRunFailure(conversationID: conversationID, runID: runID) {
                for skipped in unsettled.dropFirst(offset + 1) {
                    try await ports.conversation.append(
                        AgentLoopToolDispatch.toolResultMessage(
                            toolCallId: skipped.id,
                            content: AgentRuntimeSessionService.notRunAfterRunFailureText
                        ),
                        conversationID: conversationID,
                        runID: runID,
                        metadata: .cancelled(reason: failure)
                    )
                }
                return ConversationRunTerminalReason(category: .failure, detail: failure)
            }
            if result.timedOut, contract.onToolTimeout == .failRun {
                for skipped in unsettled.dropFirst(offset + 1) {
                    try await ports.conversation.append(
                        AgentLoopToolDispatch.toolResultMessage(
                            toolCallId: skipped.id,
                            content: AgentRuntimeSessionService.notRunAfterRunFailureText
                        ),
                        conversationID: conversationID,
                        runID: runID,
                        metadata: .cancelled(reason: "tool_call_timeout")
                    )
                }
                return ConversationRunTerminalReason(category: .failure, detail: "tool_call_timeout")
            }
            if let id = call.id, await ports.tools.batchHalted(afterToolCallID: id) {
                for skipped in unsettled.dropFirst(offset + 1) {
                    try await ports.conversation.append(
                        AgentLoopToolDispatch.toolResultMessage(toolCallId: skipped.id, content: ComputerUseNativeToolset.haltText),
                        conversationID: conversationID,
                        runID: runID
                    )
                }
                return nil
            }
        }
        return nil
    }

    private func appendApprovalPendingToolResults(
        for toolCalls: [ToolCall],
        startingAt startIndex: Int,
        conversationID: UUID,
        runID: UUID?
    ) async throws {
        guard startIndex < toolCalls.count else { return }
        for call in toolCalls[startIndex...] {
            let message = AgentLoopToolDispatch.approvalPendingToolResultMessage(toolCallId: call.id)
            try await ports.conversation.append(message, conversationID: conversationID, runID: runID)
        }
    }

    private func shouldRetryCompaction(_ error: Error) -> Bool {
        ContextWindowRecoveryCoordinator.shouldRetry(
            error: error,
            config: ports.contextCompaction,
            alreadyRetriedThisTurn: false
        )
    }

    private func resolveHarness() async -> AgentHarnessConfiguration {
        ports.agentHarness
    }

    private func resolveMaxIterations(conversationID: UUID) async -> Int {
        guard let conv = await ports.conversation.conversation(id: conversationID) else {
            return Self.defaultTurnLoopMaxIterations
        }
        let profile = await ContextEngineProjectionPolicyBuilder.resolvedModeProfile(
            for: conv,
            modeRegistry: ports.modeRegistry,
            logger: ports.logger
        )
        if conv.modeProfileID == "memory-pre-compaction-flush",
           let metadata = conv.metadata,
           case .object(let object) = metadata,
           let raw = object["preCompactionFlushMaxIterations"],
           case .double(let value) = raw {
            return max(1, Int(value))
        }
        guard let configured = profile.runtime.maxIterations else {
            return Self.defaultTurnLoopMaxIterations
        }
        return max(1, configured)
    }

    private static let defaultTurnLoopMaxIterations = Int.max

    private func resolveRuntimePolicy(for conversation: ModelConversation) async -> ModeProfileRuntimeSlice {
        let profile = await ContextEngineProjectionPolicyBuilder.resolvedModeProfile(
            for: conversation,
            modeRegistry: ports.modeRegistry,
            logger: ports.logger
        )
        return profile.runtime
    }

    /// Whether the conversation's model advertises provider-enforced forced tool choice.
    /// Drives capability-aware recovery: unsupported models degrade to behavioral fallback.
    private func supportsForcedToolChoice(for conversation: ModelConversation) -> Bool {
        conversation.model.requestFeatures.toolChoiceModes.contains(.required)
    }

    private static func toolChoiceAfterRecoveryDecision(
        _ decision: TurnLoopPolicyEvaluator.ContinuationDecision,
        runtimePolicy: ModeProfileRuntimeSlice
    ) -> RuntimeToolChoicePosture {
        guard decision.shouldRecover else { return .auto }
        guard runtimePolicy.termination?.policy == .terminalTool else { return .auto }
        return decision.toolChoiceNext == .required ? .required : .auto
    }

    /// Temperature nudge applied to the next model call during *behavioral* recovery (auto posture).
    /// Forced recovery enforces `tool_choice` at the provider, so it keeps the configured temperature.
    private static func behavioralRecoveryTemperature(
        _ decision: TurnLoopPolicyEvaluator.ContinuationDecision,
        runtimePolicy: ModeProfileRuntimeSlice
    ) -> Double? {
        guard decision.shouldRecover, decision.toolChoiceNext != .required else { return nil }
        return runtimePolicy.termination?.recovery?.behavioralRecoveryTemperature
    }

    private func requiredToolChoiceTerminalIfUnsatisfiable(
        snapshot: RuntimeToolTurnPolicySnapshot,
        conversationID: UUID,
        runID: UUID?,
        iteration: Int
    ) -> ConversationRunTerminalReason? {
        guard snapshot.effectiveTools.isEmpty else { return nil }
        ports.logger?.error(
            "[TurnLoop] required tool choice with no callable tools conversationID=\(conversationID.uuidString) runID=\(runID?.uuidString ?? "nil") iteration=\(iteration)"
        )
        return ConversationRunTerminalReason(
            category: .boundedStop,
            boundedReason: .maxAgentIterations,
            detail: "required_tool_choice_unsatisfiable"
        )
    }

    private func logTerminationRecovery(
        conversationID: UUID,
        runID: UUID?,
        attempt: Int,
        runtimePolicy: ModeProfileRuntimeSlice,
        rollback: Bool,
        decision: TurnLoopPolicyEvaluator.ContinuationDecision
    ) {
        let maxAttempts = max(1, runtimePolicy.termination?.recovery?.maxAttempts ?? 2)
        let strategy = decision.toolChoiceNext == .required ? "forced" : "behavioral"
        ports.logger?.info(
            "[TurnLoop] termination recovery conversationID=\(conversationID.uuidString) runID=\(runID?.uuidString ?? "nil") attempt=\(attempt)/\(maxAttempts) strategy=\(strategy) injectThink=\(decision.injectThinkRecovery) rollbackStalledTurn=\(rollback)"
        )
    }

    private func stallCounterResetReason(
        for decision: TurnLoopPolicyEvaluator.ContinuationDecision,
        hasToolCalls: Bool,
        hasHaltingToolCall: Bool = false
    ) -> String {
        if hasHaltingToolCall { return "halt_signal" }
        if hasToolCalls { return "tool_calls" }
        return "progress"
    }

    private func logStallCounterResetIfNeeded(
        previousStalls: Int,
        currentStalls: Int,
        conversationID: UUID,
        runID: UUID?,
        reason: String
    ) {
        guard previousStalls > 0, currentStalls == 0 else { return }
        ports.logger?.info(
            "[TurnLoop] termination recovery stall counter reset conversationID=\(conversationID.uuidString) runID=\(runID?.uuidString ?? "nil") previousStalls=\(previousStalls) reason=\(reason)"
        )
    }

    /// Behavioral recovery for models that cannot be API-forced: fabricate and dispatch a
    /// deterministic `think` tool call so the loop makes progress and the text-only stall is broken.
    /// The stall counter is intentionally left climbing so repeated stalls still exhaust `maxAttempts`.
    /// Returns true when a `think` turn was injected.
    private func injectThinkRecoveryTurn(
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async -> Bool {
        let thinkName = TerminationToolProvider.thinkToolName
        guard snapshot.effectiveTools.contains(where: { $0.name == thinkName }) else {
            ports.logger?.warning(
                "[TurnLoop] behavioral recovery wanted think injection but think tool unavailable conversationID=\(conversationID.uuidString)"
            )
            return false
        }
        let toolCallID = UUID().uuidString
        let arguments = JSON.object(["conversation_id": .string(conversationID.uuidString)])
        let assistant = Message(
            id: UUID(),
            role: .assistant,
            content: "",
            timestamp: Date(),
            toolCalls: [ToolCall(name: thinkName, arguments: arguments, id: toolCallID)]
        )
        do {
            try await ports.conversation.append(assistant, conversationID: conversationID, runID: runID)
        } catch {
            ports.logger?.error("[TurnLoop] failed to append injected think assistant turn: \(error)")
            return false
        }
        let outcome = await ports.tools.dispatch(
            ToolCallRequest(id: toolCallID, name: thinkName, arguments: arguments),
            conversationID: conversationID,
            runID: runID,
            orchestrator: orchestrator,
            snapshot: snapshot,
            configuration: configuration,
            iteration: iteration,
            modelID: modelID,
            runtimePolicy: runtimePolicy,
            lifecycleEmitter: lifecycleEmitter
        )
        switch outcome {
        case .completed, .completedWithDetails, .pendingHandle, .denied, .abandoned:
            guard let (message, metadata) = outcome.result else { break }
            try? await ports.conversation.append(message, conversationID: conversationID, runID: runID, metadata: metadata)
        case .parked:
            try? await ports.conversation.append(
                AgentLoopToolDispatch.toolResultMessage(toolCallId: toolCallID, content: AgentLoopToolDispatch.parkUnsupportedText),
                conversationID: conversationID,
                runID: runID
            )
        case .approvalRequired:
            await ports.tools.handleDispatchApprovalRequired(
                call: ToolCallRequest(id: toolCallID, name: thinkName, arguments: arguments),
                snapshot: snapshot,
                conversationID: conversationID,
                runID: runID,
                iteration: iteration,
                modelID: modelID,
                lifecycleEmitter: lifecycleEmitter
            )
            let pendingResult = AgentLoopToolDispatch.approvalPendingToolResultMessage(
                toolCallId: toolCallID
            )
            try? await ports.conversation.append(pendingResult, conversationID: conversationID, runID: runID)
        }
        ports.logger?.info(
            "[TurnLoop] behavioral recovery injected think tool call conversationID=\(conversationID.uuidString) runID=\(runID?.uuidString ?? "nil") iteration=\(iteration)"
        )
        return true
    }

    private func recoveryReminderMessages(
        reminder: ModeProfileTerminationRecoveryReminder,
        attempt: Int
    ) async -> [Message] {
        guard reminder != .off else { return [] }
        let message = Message(
            id: UUID(),
            role: .system,
            content: """
            [Ephemeral runtime notice] A tool call is required for this turn.
            Attempt \(attempt). Call an allowed tool now. Use a terminal tool call when work is complete.
            """,
            timestamp: Date(),
            toolCalls: []
        )
        return [message]
    }

    /// Waits out a call's park and runs it again, as often as it parks, until it settles. Runs between groups, so
    /// later calls wait, and outside the watchdog, since waiting is not hanging.
    private func settlingParks(
        _ dispatched: ToolDispatchWatchResult,
        call: ToolCallRequest,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter,
        contract: AgentRuntimeToolDispatchContract
    ) async -> ToolDispatchWatchResult {
        var result = dispatched
        while case .parked(let park) = result.outcome {
            switch await ports.tools.parkAndWait(call: call, park: park, conversationID: conversationID, runID: runID) {
            case .settled(let message):
                return ToolDispatchWatchResult(outcome: .denied(message), timedOut: false, elapsedMs: result.elapsedMs)
            case .abandoned(let message, let metadata):
                return ToolDispatchWatchResult(outcome: .abandoned(message, metadata), timedOut: false, elapsedMs: result.elapsedMs)
            case .rerun(let wake):
                result = await ToolParkWake.$current.withValue(wake) {
                    await dispatchOneToolWithWatchdog(
                        call: call,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        snapshot: snapshot,
                        configuration: configuration,
                        iteration: iteration,
                        modelID: modelID,
                        runtimePolicy: runtimePolicy,
                        lifecycleEmitter: lifecycleEmitter,
                        contract: contract
                    )
                }
            }
        }
        return result
    }

    /// Settles a parallel group's parked calls together: every park is stored before any of them waits.
    private func settlingParkedGroup(
        _ parked: [(index: Int, call: ToolCallRequest, outcome: ToolDispatchOutcome, elapsedMs: Int)],
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter,
        contract: AgentRuntimeToolDispatchContract
    ) async -> [Int: ToolDispatchWatchResult] {
        await withTaskGroup(of: (Int, ToolDispatchWatchResult).self) { group in
            for entry in parked {
                group.addTask {
                    let settled = await self.settlingParks(
                        ToolDispatchWatchResult(outcome: entry.outcome, timedOut: false, elapsedMs: entry.elapsedMs),
                        call: entry.call,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        snapshot: snapshot,
                        configuration: configuration,
                        iteration: iteration,
                        modelID: modelID,
                        runtimePolicy: runtimePolicy,
                        lifecycleEmitter: lifecycleEmitter,
                        contract: contract
                    )
                    return (entry.index, settled)
                }
            }
            var settled: [Int: ToolDispatchWatchResult] = [:]
            for await (index, result) in group {
                settled[index] = result
            }
            return settled
        }
    }

    private struct ToolDispatchWatchResult: Sendable {
        let outcome: ToolDispatchOutcome
        let timedOut: Bool
        let elapsedMs: Int
    }

    private func dispatchOneToolWithWatchdog(
        call: ToolCallRequest,
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter,
        contract: AgentRuntimeToolDispatchContract
    ) async -> ToolDispatchWatchResult {
        let mcpServerName = ToolDispatchWatchdog.mcpServerName(fromToolName: call.name)
        await lifecycleEmitter.emit(
            .toolCallStarted(
                iteration: iteration,
                modelID: modelID,
                toolName: call.name,
                toolCallID: call.id
            ),
            conversationID: conversationID,
            runID: runID
        )
        let startedAt = ContinuousClock.now
        let watchdogContext = ToolDispatchWatchdog.Context(
            toolName: call.name,
            toolCallID: call.id,
            runID: runID,
            conversationID: conversationID,
            mcpServerName: mcpServerName,
            timeoutSeconds: ToolDispatchWatchdog.timeoutSeconds(
                forToolNamed: call.name,
                entries: snapshot.effectiveEntries,
                contract: contract
            ),
            watchdogIntervalSeconds: contract.toolCallWatchdogIntervalSeconds
        )
        do {
            let outcome = try await ToolDispatchWatchdog.withTimeoutAndWatchdog(
                context: watchdogContext,
                logger: ports.logger
            ) {
                let outcome = await self.ports.tools.dispatch(
                    call,
                    conversationID: conversationID,
                    runID: runID,
                    orchestrator: orchestrator,
                    snapshot: snapshot,
                    configuration: configuration,
                    iteration: iteration,
                    modelID: modelID,
                    runtimePolicy: runtimePolicy,
                    lifecycleEmitter: lifecycleEmitter
                )
                try Task.checkCancellation()
                return outcome
            }
            return ToolDispatchWatchResult(
                outcome: outcome,
                timedOut: false,
                elapsedMs: ToolDispatchWatchdog.elapsedMilliseconds(since: startedAt)
            )
        } catch let timeout as ToolCallTimeoutError {
            await maybeReconnectMCPClient(
                named: mcpServerName,
                enabled: contract.mcpReconnectOnToolTimeout,
                orchestrator: orchestrator
            )
            let message = AgentLoopToolDispatch.toolResultMessage(
                toolCallId: call.id,
                content: timeout.message
            )
            return ToolDispatchWatchResult(
                outcome: .completed(message),
                timedOut: true,
                elapsedMs: ToolDispatchWatchdog.elapsedMilliseconds(since: startedAt)
            )
        } catch is CancellationError {
            let message = AgentLoopToolDispatch.toolResultMessage(
                toolCallId: call.id,
                content: "Tool call cancelled (tool: \(call.name))."
            )
            return ToolDispatchWatchResult(
                outcome: .completed(message),
                timedOut: false,
                elapsedMs: ToolDispatchWatchdog.elapsedMilliseconds(since: startedAt)
            )
        } catch {
            let message = AgentLoopToolDispatch.toolResultMessage(
                toolCallId: call.id,
                content: "Tool execution failed: \(error)"
            )
            return ToolDispatchWatchResult(
                outcome: .completed(message),
                timedOut: false,
                elapsedMs: ToolDispatchWatchdog.elapsedMilliseconds(since: startedAt)
            )
        }
    }

    private func dispatchToolsInParallel(
        toolRequests: [ToolCallRequest],
        conversationID: UUID,
        runID: UUID?,
        orchestrator: SwiftAgentKitOrchestrator,
        snapshot: RuntimeToolTurnPolicySnapshot,
        configuration: AgentRuntimeTurnConfiguration,
        iteration: Int,
        modelID: UUID,
        runtimePolicy: ModeProfileRuntimeSlice,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter,
        contract: AgentRuntimeToolDispatchContract
    ) async -> [(call: ToolCallRequest, outcome: ToolDispatchOutcome, timedOut: Bool, elapsedMs: Int)] {
        var resultsByIndex: [Int: ToolDispatchWatchResult] = [:]
        await withTaskGroup(of: (Int, ToolDispatchWatchResult).self) { group in
            for (index, call) in toolRequests.enumerated() {
                group.addTask {
                    let result = await self.dispatchOneToolWithWatchdog(
                        call: call,
                        conversationID: conversationID,
                        runID: runID,
                        orchestrator: orchestrator,
                        snapshot: snapshot,
                        configuration: configuration,
                        iteration: iteration,
                        modelID: modelID,
                        runtimePolicy: runtimePolicy,
                        lifecycleEmitter: lifecycleEmitter,
                        contract: contract
                    )
                    return (index, result)
                }
            }
            for await (index, result) in group {
                resultsByIndex[index] = result
            }
        }
        return toolRequests.enumerated().compactMap { index, call in
            guard let result = resultsByIndex[index] else { return nil }
            return (call, result.outcome, result.timedOut, result.elapsedMs)
        }
    }

    private func emitToolTerminalLifecycle(
        call: ToolCallRequest,
        message: Message,
        outcome: ToolDispatchOutcome,
        timedOut: Bool,
        elapsedMs: Int,
        iteration: Int,
        modelID: UUID,
        conversationID: UUID,
        runID: UUID?,
        lifecycleEmitter: AgentRuntimeLifecycleEmitter
    ) async {
        let mcpServerName = ToolDispatchWatchdog.mcpServerName(fromToolName: call.name)
        let failureClass: String?
        if timedOut {
            failureClass = "timeout"
        } else if case .completed = outcome {
            let classified = ToolDispatchWatchdog.classifyToolFailure(message: message.content)
            if classified == "timeout"
                || message.content.hasPrefix("Tool execution failed")
                || message.content.hasPrefix("Tool call timed out")
            {
                failureClass = classified == "timeout" || message.content.hasPrefix("Tool call timed out")
                    ? "timeout"
                    : classified
            } else {
                failureClass = nil
            }
        } else {
            failureClass = nil
        }

        if let failureClass {
            await lifecycleEmitter.emit(
                .toolCallFailed(
                    iteration: iteration,
                    modelID: modelID,
                    toolName: call.name,
                    toolCallID: call.id,
                    errorClass: failureClass,
                    message: message.content,
                    elapsedMs: elapsedMs,
                    mcpServerName: mcpServerName
                ),
                conversationID: conversationID,
                runID: runID
            )
            return
        }

        let resultTruncated = ToolResultSpillEnvelope.isSpillEnvelope(message.content)
        await lifecycleEmitter.emit(
            .toolCallCompleted(
                iteration: iteration,
                modelID: modelID,
                toolName: call.name,
                toolCallID: call.id,
                resultTruncated: resultTruncated ? true : nil,
                outcome: outcome.result?.metadata?.outcome?.rawValue
            ),
            conversationID: conversationID,
            runID: runID
        )
    }

    private func maybeReconnectMCPClient(
        named serverName: String?,
        enabled: Bool,
        orchestrator: SwiftAgentKitOrchestrator
    ) async {
        guard enabled else { return }
        guard let serverName, !serverName.isEmpty else {
            ports.logger?.warning(
                "[TurnLoop] mcpReconnectOnToolTimeout=true but mcpServerName is unknown; skipping reconnect"
            )
            return
        }
        let ok: Bool
        if let reconnect = ports.reconnectMCPClient {
            ok = await reconnect(serverName)
        } else if let mcpManager = await orchestrator.mcpManager {
            var servers: [String] = []
            for client in await mcpManager.clients { servers.append(await client.name) }
            ok = await mcpManager.reconnectClient(
                named: MCPToolNaming.server(namedInTools: serverName, among: servers) ?? serverName
            )
        } else {
            ports.logger?.warning(
                "[TurnLoop] mcpReconnectOnToolTimeout=true but no MCPManager is bound; server=\(serverName)"
            )
            return
        }
        if ok {
            ports.logger?.info(
                "[TurnLoop] reconnected MCP client after tool timeout server=\(serverName)"
            )
        } else {
            ports.logger?.warning(
                "[TurnLoop] MCP reconnect after tool timeout failed or was unavailable server=\(serverName)"
            )
        }
    }

}
