import Foundation

enum MessageOutputTurnConfiguration {
    /// Builds a turn configuration for an interactive surface, merging output-verb guidance when policy requires it.
    static func forInteractiveSend(
        base: AgentRuntimeTurnConfiguration,
        originSurface: String,
        originSenderID: String? = nil,
        originSenderIsOwner: Bool? = nil,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        var configuration = base
        configuration.originSurface = originSurface
        if let originSenderID {
            configuration.originSenderID = originSenderID
        }
        // Only overwrite on an explicit verdict: an absent argument means "this caller has nothing
        // to say about ownership", which must not clobber a verdict the base already carries.
        if let originSenderIsOwner {
            configuration.originSenderIsOwner = originSenderIsOwner
        }
        let policy = MessageOutputPolicyResolver.policy(
            originSurface: originSurface,
            legacyStreamedTextSurfaces: harness.legacyStreamedTextSurfaces
        )
        configuration.ephemeralSystemReminder = MessageOutputSystemPromptGuidance.mergedReminder(
            existing: configuration.ephemeralSystemReminder,
            policy: policy
        )
        return configuration
    }

    /// Stamps first-party interactive surfaces as the user typing, when nothing has decided the input's trust yet.
    /// A policy class without a trust level is a decision: the API's, about a caller that only claims a surface.
    static func applyingDirectUserEntryTrustWhenEligible(
        to configuration: AgentRuntimeTurnConfiguration
    ) -> AgentRuntimeTurnConfiguration {
        var out = configuration
        guard MessageInputTrustCodec.sanitizedInputTrustRaw(out.inputTrustRaw) == nil,
              out.resolvedInputTrustClass == nil else {
            return out
        }
        guard let surface = out.originSurface,
              surface == InteractiveSurfaceID.tui || surface == InteractiveSurfaceID.cli else {
            return out
        }
        out.inputTrustRaw = TrustLevel.userDirect.rawValue
        out.resolvedInputTrustClass = .trusted
        return out
    }

    /// The configuration the API runtime boundary hands the session service for one append: interactive
    /// surfaces get output-verb guidance and first-party trust stamping, surface-less callers get CLI defaults.
    static func forAPISend(
        enableTools: Bool,
        enableAgents: Bool,
        expectedPreviousTailHarnessMessageID: UUID?,
        inputTrustRaw: String?,
        resolvedInputTrustClass: TrustPolicyClass?,
        systemReminder: String?,
        originSurface: String?,
        originSenderID: String?,
        originSenderIsOwner: Bool?,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        let base = AgentRuntimeTurnConfiguration(
            enableTools: enableTools,
            enableAgents: enableAgents,
            expectedPreviousTailHarnessMessageID: expectedPreviousTailHarnessMessageID,
            inputTrustRaw: inputTrustRaw,
            resolvedInputTrustClass: resolvedInputTrustClass,
            ephemeralSystemReminder: systemReminder,
            originSurface: originSurface,
            originSenderID: originSenderID,
            originSenderIsOwner: originSenderIsOwner,
            runLaneOrigin: RunLaneResolver.runLaneOrigin(originSurface: originSurface)
        )
        if let originSurface, !originSurface.isEmpty {
            return applyingDirectUserEntryTrustWhenEligible(
                to: forInteractiveSend(
                    base: base,
                    originSurface: originSurface,
                    originSenderID: originSenderID ?? "*",
                    harness: harness
                )
            )
        }
        return forCLISend(base: base, originSenderID: originSenderID, harness: harness)
    }

    /// REST append-message defaults.
    static func forRESTSend(
        enableTools: Bool,
        enableAgents: Bool,
        expectedPreviousTailHarnessMessageID: UUID?,
        inputTrustRaw: String?,
        resolvedInputTrustClass: TrustPolicyClass?,
        originSurface: String? = nil,
        originSenderID: String? = nil,
        originSenderIsOwner: Bool? = nil,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        let surface = originSurface?.isEmpty == false ? originSurface! : InteractiveSurfaceID.rest
        return forInteractiveSend(
            base: AgentRuntimeTurnConfiguration(
                enableTools: enableTools,
                enableAgents: enableAgents,
                expectedPreviousTailHarnessMessageID: expectedPreviousTailHarnessMessageID,
                inputTrustRaw: inputTrustRaw,
                resolvedInputTrustClass: resolvedInputTrustClass
            ),
            originSurface: surface,
            originSenderID: originSenderID,
            originSenderIsOwner: originSenderIsOwner,
            harness: harness
        )
    }

    /// TUI hosts pass composer provenance through this helper.
    static func forTUISend(
        base: AgentRuntimeTurnConfiguration = AgentRuntimeTurnConfiguration(),
        originSenderID: String? = nil,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        applyingDirectUserEntryTrustWhenEligible(to: forInteractiveSend(
            base: base,
            originSurface: InteractiveSurfaceID.tui,
            originSenderID: originSenderID,
            harness: harness
        ))
    }

    /// CLI / internal harness sends without explicit surface provenance.
    static func forCLISend(
        base: AgentRuntimeTurnConfiguration = AgentRuntimeTurnConfiguration(),
        originSenderID: String? = nil,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        applyingDirectUserEntryTrustWhenEligible(to: forInteractiveSend(
            base: base,
            originSurface: InteractiveSurfaceID.cli,
            originSenderID: originSenderID ?? "*",
            harness: harness
        ))
    }

    /// Applies interactive surface provenance and output-verb guidance when `originSurface` is unset.
    static func applyingInteractiveDefaultsWhenMissing(
        to configuration: AgentRuntimeTurnConfiguration,
        defaultSurface: String = InteractiveSurfaceID.cli,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        guard configuration.originSurface == nil || configuration.originSurface?.isEmpty == true else {
            return configuration
        }
        return applyingDirectUserEntryTrustWhenEligible(to: forInteractiveSend(
            base: configuration,
            originSurface: defaultSurface,
            originSenderID: configuration.originSenderID ?? "*",
            harness: harness
        ))
    }

    /// Applies interactive surface defaults and first-party trust stamping for runtime sends.
    static func applyingInteractiveSendDefaults(
        to configuration: AgentRuntimeTurnConfiguration,
        defaultSurface: String = InteractiveSurfaceID.cli,
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        applyingDirectUserEntryTrustWhenEligible(to: applyingInteractiveDefaultsWhenMissing(
            to: configuration,
            defaultSurface: defaultSurface,
            harness: harness
        ))
    }
}

extension ComposerSubmission {
    /// Resolves trust for control-input authorization using the same first-party stamping rules as runtime sends.
    public func resolvedInputTrustClassForControlInput() -> TrustPolicyClass {
        var configuration = AgentRuntimeTurnConfiguration(
            inputTrustRaw: MessageInputTrustCodec.sanitizedInputTrustRaw(provenance.inputTrustRaw),
            originSurface: provenance.originSurface
        )
        configuration = MessageOutputTurnConfiguration.applyingDirectUserEntryTrustWhenEligible(to: configuration)
        return configuration.resolvedInputTrustClass
            ?? MessageInputTrustCodec.safePolicyClass(raw: configuration.inputTrustRaw)
    }

    /// Builds a runtime turn configuration with TUI provenance and optional message-tool output guidance.
    public func runtimeTurnConfiguration(
        base: AgentRuntimeTurnConfiguration = AgentRuntimeTurnConfiguration(),
        harness: AgentHarnessConfiguration = AgentHarnessConfiguration.default
    ) -> AgentRuntimeTurnConfiguration {
        var baseWithProvenance = base
        baseWithProvenance.inputTrustRaw = MessageInputTrustCodec.sanitizedInputTrustRaw(provenance.inputTrustRaw)
        var configuration = MessageOutputTurnConfiguration.applyingDirectUserEntryTrustWhenEligible(
            to: MessageOutputTurnConfiguration.forInteractiveSend(
                base: baseWithProvenance,
                originSurface: provenance.originSurface,
                harness: harness
            )
        )
        configuration.resolvedInputTrustClass = configuration.resolvedInputTrustClass
            ?? MessageInputTrustCodec.safePolicyClass(raw: configuration.inputTrustRaw)
        return configuration
    }
}
