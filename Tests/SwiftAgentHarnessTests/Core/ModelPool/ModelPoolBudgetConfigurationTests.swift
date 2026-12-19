import Foundation
import Testing
@testable import SwiftAgentHarness

@Suite("ModelPoolBudgetConfiguration")
struct ModelPoolBudgetConfigurationTests {
    @Test("safe defaults resolve to enabled policy with ceilings")
    func safeDefaultsPolicy() {
        let policy = ModelPoolBudgetConfiguration.safeDefaults.resolvedPolicy()
        guard case .enabled(let perCall, let perConversation, let global, let perAccount, let fallback) = policy else {
            Issue.record("expected enabled policy")
            return
        }
        #expect(perCall == 1.0)
        #expect(perConversation == 10.0)
        #expect(global == 100.0)
        #expect(perAccount == nil)
        #expect(fallback == .denyWhenUnknown)
    }

    @Test("JSON settings merge into configuration")
    func jsonSettings() {
        let settings: [String: Any] = [
            "modelPoolBudget": [
                "enabled": true,
                "maxUSDPerCall": 2.0,
                "maxUSDPerConversation": 20.0,
                "maxUSDGlobal": 200.0,
                "denyWhenUnknownProjectedCost": false,
            ],
        ]
        let config = ModelPoolBudgetConfiguration.configuration(fromSettingsJSON: settings)
        #expect(config.maxUSDPerCall == 2.0)
        #expect(config.maxUSDPerConversation == 20.0)
        #expect(config.maxUSDGlobal == 200.0)
        #expect(config.denyWhenUnknownProjectedCost == false)
        let policy = config.resolvedPolicy()
        guard case .enabled(_, _, _, _, let fallback) = policy else {
            Issue.record("expected enabled policy")
            return
        }
        #expect(fallback == .allowWhenUnknown)
    }

    @Test("An assumed price takes the place of the deny flag; a price that isn't positive is ignored")
    func assumedPrice() {
        func fallback(_ value: Any) -> BudgetPolicy.ProjectedCostFallback {
            ModelPoolBudgetConfiguration.configuration(
                fromSettingsJSON: ["modelPoolBudget": ["assumedUSDWhenUnknownProjectedCost": value]]
            ).resolvedPolicy().projectedCostFallback
        }
        #expect(fallback(0.02) == .assumeWhenUnknown(usd: 0.02))
        #expect(fallback(0) == .denyWhenUnknown)
        #expect(BudgetPolicy.disabled.projectedCostFallback == .allowWhenUnknown)
    }

    @Test("strict tenancy defaults per-account cap to per-conversation when unset")
    func strictTenancyDefaultsPerAccountCap() {
        let strict = TenancyPolicySettings(requireAuthenticatedOwnerOnMutations: true)
        let policy = ModelPoolBudgetConfiguration.safeDefaults.resolvedPolicy(tenancyPolicy: strict)
        guard case .enabled(_, let perConversation, _, let perAccount, _) = policy else {
            Issue.record("expected enabled policy")
            return
        }
        #expect(perAccount == perConversation)
    }

    @Test("explicit per-account cap wins under strict tenancy")
    func explicitPerAccountCapWins() {
        let strict = TenancyPolicySettings(requireAuthenticatedOwnerOnMutations: true)
        var config = ModelPoolBudgetConfiguration.safeDefaults
        config.maxUSDPerAccount = 25.0
        let policy = config.resolvedPolicy(tenancyPolicy: strict)
        guard case .enabled(_, _, _, let perAccount, _) = policy else {
            Issue.record("expected enabled policy")
            return
        }
        #expect(perAccount == 25.0)
    }

    @Test("ServerConfig overrides apply on top of bundle config")
    func serverConfigOverrides() {
        let base = ModelPoolBudgetConfiguration.safeDefaults
        let config = ServerConfig(modelPoolMaxUSDPerCallOverride: 0.5)
        let resolved = base.applyingOverrides(serverConfig: config)
        #expect(resolved.maxUSDPerCall == 0.5)
    }
}
