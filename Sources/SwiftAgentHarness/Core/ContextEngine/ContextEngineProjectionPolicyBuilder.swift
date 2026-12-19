import Foundation
import Logging
import SwiftAgentKit

enum ContextEngineProjectionPolicyBuilder {
    static func shouldEnableContextTransform(
        interactionMode: InteractionMode,
        contextCompactionLevel: String?,
        transformConfiguration: ConversationTransformConfiguration
    ) -> Bool {
        let defaultEnabled = transformConfiguration.toggles(for: interactionMode).enableContextTransform
        guard let level = contextCompactionLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !level.isEmpty
        else {
            return defaultEnabled
        }
        switch level {
        case "off":
            return false
        case "shallow", "full":
            return true
        default:
            return defaultEnabled
        }
    }

    static func resolvedModeProfile(
        for conversation: ModelConversation,
        modeRegistry: any ModeRegistryAccessing,
        logger: Logger?
    ) async -> ResolvedModeProfile {
        (await modeRegistry.resolveReportingFallback(
            modeId: conversation.modeProfileID ?? conversation.interactionMode.rawValue,
            logger: logger,
            fallbackModeId: InteractionMode.chat.rawValue
        )).profile
    }

    static func trustAdjustedInputTrustRaw(
        configuration: HarnessRuntimeSession.Configuration?,
        trustPolicy: TrustPolicyConfiguration
    ) -> String? {
        guard var configuration else { return nil }
        configuration.inputTrustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(configuration.inputTrustRaw)
        return configuration.inputTrustRaw
    }

    static func buildProjectionPolicy(
        deps: ConversationRuntimeDependencies,
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration?
    ) async -> ContextEngineProjectionPolicyInput {
        let trustRaw = trustAdjustedInputTrustRaw(
            configuration: configuration,
            trustPolicy: deps.trustPolicyConfiguration
        )
        let hygiene = ContextCompactionPolicy
            .resolvedDeterministicHygienePolicy(config: deps.conversationTransformConfiguration.contextCompaction)
            .attachmentDocumentHygiene
        let resolvedProfile = await resolvedModeProfile(
            for: conversation,
            modeRegistry: deps.modeRegistry,
            logger: deps.logger
        )
        let routingNames = ConversationRoutingPolicyNames.names(for: conversation)
        var providerContribution: SystemPromptContribution?
        var providerEligibility: ProviderCacheTTLEligibility = .none
        var registrySupportsVision: Bool?
        var computerUseSupport: ComputerUseModelSupport?
        var cacheBinding = OrchestratorRuntimeService.cacheBinding(for: conversation.model)
        var codeModeSuitability: CodeModeSuitability?
        if let entry = await deps.registryEntryProvider?(conversation.model.id) {
            codeModeSuitability = entry.codeMode
            if let binding = entry.primaryBinding { cacheBinding = binding }
            registrySupportsVision = entry.capabilities.contains(.vision)
            computerUseSupport = entry.profile(for: .generate).flatMap { ComputerUseModelSupport(profile: $0) }
            if let binding = entry.primaryBinding {
                providerEligibility = ProviderRuntimeHooks.cacheTtlEligibility(binding: binding)
                if let wire = ProviderRuntimeHooks.systemPromptContribution(binding: binding) {
                    providerContribution = ProviderPromptContribution.systemPromptContribution(from: wire)
                }
            }
        }
        let usesDirectCatalog = await deps.inputAdmission.inFlightRecord(conversationID: conversation.id)?.usesDirectCatalog == true
        let promptPolicy = ContextEngineSystemPromptAssemblyPolicyInput(
            resolvedModeProfile: resolvedProfile,
            strictAgentHarnessPrompts: deps.agentHarness.strictAgentHarnessPrompts,
            includeAgentSkills: resolvedProfile.context.includeSkills ?? deps.configurationSet.promptAssembly.includeAgentSkills,
            includeDateTime: deps.configurationSet.promptAssembly.systemPromptIncludesDate,
            toolPolicySignature: deps.toolPolicy.stableAllowlistSignature(),
            routingPolicyTools: routingNames.tools,
            routingPolicySkills: routingNames.skills,
            providerContribution: providerContribution,
            promptSeries: promptSeriesPolicy(
                conversation: conversation,
                binding: cacheBinding,
                codeModeActive: !usesDirectCatalog && CodeModeActivation.isActive(deps.agentHarness.codeMode, modelName: conversation.model.modelName, suitability: codeModeSuitability),
                configuration: deps.configurationSet.promptAssembly,
                effort: EffortMarkers.label(for: ThinkingConfigResolver.resolve(
                    settingsDefault: deps.thinkingPolicyConfiguration.defaultThinkingConfig,
                    modeThinkingConfig: resolvedProfile.model.thinkingConfig,
                    conversationThinkingConfig: conversation.routingPrefs?.modelOptions?.thinkingConfig,
                    thinkingBudgets: deps.thinkingPolicyConfiguration.thinkingBudgets,
                    callContext: .foreground
                ))
            )
        )
        let compactionCfg = deps.conversationTransformConfiguration.contextCompaction
        let contextPruningPolicy = ContextPruningPolicyResolver.resolve(
            config: compactionCfg,
            providerEligibility: providerEligibility
        )
        var transcriptEntries: [SessionTranscriptEntry]?
        if compactionCfg.useSessionTreeProjection,
           let entries = try? await deps.persistenceDomain.sessionTreeTranscriptEntries(conversationID: conversation.id),
           !entries.isEmpty {
            transcriptEntries = entries
        }
        let harness = await deps.persistenceDomain.harnessSessionPersistence
        let blobReader = AttachmentBlobReading.harness(harness, conversationID: conversation.id)
        return ContextEngineProjectionPolicyInput(
            requestInputTrustRaw: trustRaw,
            safeDefaultTrustClass: deps.trustPolicyConfiguration.safeDefaultClass,
            downgradeLowTrustContext: deps.trustPolicyConfiguration.shouldDowngradeContext(for: .lowTrust),
            deterministicAttachmentHygiene: hygiene,
            attachmentCatalog: conversation.attachmentsCatalog,
            modelSupportsVision: registrySupportsVision
                ?? conversation.model.capabilities.contains(.vision),
            systemPromptAssemblyPolicy: promptPolicy,
            attachmentProjectionPolicy: ContextEngineAttachmentProjectionPolicyInput(),
            attachmentBlobReader: blobReader,
            useSessionTreeProjection: compactionCfg.useSessionTreeProjection,
            sessionTranscriptEntries: transcriptEntries,
            contextPruningPolicy: contextPruningPolicy,
            screenshotRetentionPolicy: ScreenshotRetentionPolicy.default.adjusted(for: computerUseSupport)
        )
    }

    static func makeProjectionContext(
        deps: ConversationRuntimeDependencies,
        conversation: ModelConversation,
        configuration: HarnessRuntimeSession.Configuration?,
        tokenSnapshots: (lastPromptTokens: Int?, lastContextLimitTokens: Int?)
    ) async -> ContextEngineProjectionContext {
        let resolvedMode = await resolvedModeProfile(
            for: conversation,
            modeRegistry: deps.modeRegistry,
            logger: deps.logger
        )
        let enableCT = shouldEnableContextTransform(
            interactionMode: conversation.interactionMode,
            contextCompactionLevel: resolvedMode.context.compactionLevel,
            transformConfiguration: deps.conversationTransformConfiguration
        )
        let projectionPolicy = await buildProjectionPolicy(
            deps: deps,
            conversation: conversation,
            configuration: configuration
        )
        return ContextEngineProjectionContext(
            lastPromptTokens: tokenSnapshots.lastPromptTokens,
            lastContextLimitTokens: tokenSnapshots.lastContextLimitTokens,
            resolvedMode: resolvedMode,
            enableContextTransform: enableCT,
            projectionPolicy: projectionPolicy
        )
    }

    /// A binding that caches pins its prompt for a series; one that doesn't gets a fresh render every request.
    static func promptSeriesPolicy(
        conversation: ModelConversation,
        binding: ProviderBinding,
        codeModeActive: Bool,
        configuration: PromptAssemblyConfiguration,
        effort: String? = nil
    ) -> PromptSeriesPolicy? {
        guard configuration.pinnedPromptSeries else { return nil }
        let capabilities = ProviderRuntimeHooks.cacheCapabilities(binding: binding)
        guard capabilities.ttlEligibility != .none else { return nil }
        let toolSurface = codeModeActive ? "code-mode" : (DeferredToolDirectory.text(from: conversation.metadata) == nil ? "direct" : "deferred")
        return PromptSeriesPolicy(
            encoding: capabilities.inHistoryUpdates.prompt,
            modelKey: PromptSeries.modelKey(for: conversation.model),
            toolSurface: toolSurface,
            refreshGeneration: PromptSeriesPolicy.refreshGeneration(from: conversation.metadata),
            effort: effort,
            effortEncoding: capabilities.inHistoryUpdates.effort
        )
    }
}
