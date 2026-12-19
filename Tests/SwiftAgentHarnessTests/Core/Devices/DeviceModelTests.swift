import EasyJSON
import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentHarness

@Suite("Devices: models")
struct DeviceModelTests {
    private struct Rig {
        let service = DeviceService(store: TestDeviceStore())
        let calls = DeviceCalls()
        let connections: DeviceConnections
        let llm: ScriptedDecisionLLM
        let app: DeviceHost
        let mac: DeviceSessionIdentity
        let factory = StandardModelLLMFactory()
        var models: DeviceModels { DeviceModels(devices: service, calls: calls) }

        init(responses: [LLMResponse] = [], offering: DeviceModelOffering = Self.offering) async throws {
            connections = DeviceConnections(devices: service, calls: calls)
            mac = try await service.enrolled().identity
            let llm = ScriptedDecisionLLM(responses: responses)
            self.llm = llm
            app = DeviceHost(capabilities: DeviceCapabilities(models: [offering]), journal: MemoryJournal()) { call in
                guard let request = DeviceModelRequest(call), call.name == offering.id else { return DeviceCallResult(error: "no such model") }
                return try await request.answer(from: llm)
            }
            factory.deviceModels.install(models)
        }

        static let offering = DeviceModelOffering(
            id: "llama 3/8b", displayName: "Llama", family: "llama", capabilities: [.completion, .tools],
            responseFormats: [.jsonSchema], contextTokens: 8_192
        )

        func connect() async -> DeviceLink {
            let link = DeviceLink(app, as: mac, to: connections)
            await waitUntil { await calls.isReachable(mac.deviceId) }
            return link
        }

        func entries(_ hosts: ModelLocalHosts = .ownHardware, principal: String = InputSubmitter.localPrincipal) async -> [ModelRegistryEntry] {
            await models.entries(principal: principal, localHosts: hosts)
        }

        func adapter(_ model: Model, bindings: [ProviderBinding]? = nil, owner: UUID? = nil) async throws -> any LLMProtocol {
            factory.makeBaseLLM(
                model: model, providerBindings: bindings, conversationID: nil, ownerAccountID: owner,
                systemPrompt: try await SystemPrompt(skillLoader: nil), logger: nil
            )
        }
    }

    @Test("A device's model is offered while the device is there, and only to its owner")
    func presence() async throws {
        let rig = try await Rig()
        #expect(await rig.entries().isEmpty)
        let link = await rig.connect()
        let entry = try #require(await rig.entries().first)
        #expect(entry.slug == "studio_mac/llama 3/8b" && entry.displayName == "Llama on Studio Mac")
        #expect(entry.capabilities == [.completion, .tools] && entry.maxContextLength == 8_192)
        #expect(entry.contractProfiles.first?.guarantee == .schemaStrict)
        #expect(DeviceModelAddress(entry.toModel().serverURL) == DeviceModelAddress(deviceID: rig.mac.deviceId, modelID: "llama 3/8b"))
        #expect(await rig.entries(principal: "account:other").isEmpty)
        await link.cut()
        #expect(await rig.entries().isEmpty)
        let again = await rig.connect()
        #expect(await rig.entries().first?.id == entry.id)
        withExtendedLifetime(again) {}
    }

    @Test("Configuration says which machines count as local")
    func locality() async throws {
        let rig = try await Rig()
        let link = await rig.connect()
        func admitted(_ hosts: ModelLocalHosts) async -> Bool {
            await rig.entries(hosts).allSatisfy { RoleLocality.localOnly.admits($0.locality) }
        }
        #expect(await admitted(.ownHardware))
        #expect(await admitted(.init(gateway: false, devices: .only([rig.mac.deviceId]))))
        #expect(await !admitted(.init(devices: .only([]))))
        #expect(await !RoleLocality.noVendorRetention.admits(rig.entries(.init(devices: .only([]))).first?.locality))

        let served = ModelRegistryEntry(
            id: UUID(), capabilities: [.completion],
            providers: [.init(providerId: "x", modelProtocol: .ollama, endpointModelId: "gateway-model", serverURL: URL(string: "http://localhost")!)],
            locality: .local
        )
        for (hosts, expected) in [(ModelLocalHosts.ownHardware, ModelLocality?.some(.local)), (.init(gateway: false), nil)] {
            let manager = ModelManager(
                authProfileStore: AuthProfileStore(environment: [:]), localHosts: hosts, contractEntryDiscovery: { _, _ in [served] }
            )
            #expect(await manager.allContractEntries().first { $0.id == served.id }?.locality == expected)
        }
        withExtendedLifetime(link) {}
    }

    @Test("A request runs on the device and its whole answer comes back")
    func answered() async throws {
        let call = ToolCall(name: "look", arguments: .object(["at": .string("sky")]), id: "c1")
        let rig = try await Rig(responses: [
            LLMResponse(content: "hello", toolCalls: [call], metadata: LLMMetadata(promptTokens: 12, completionTokens: 3, finishReason: "stop")),
        ])
        let link = await rig.connect()
        let entry = try #require(await rig.entries().first)
        // A stored conversation knows its model and no bindings.
        let llm = try await rig.adapter(entry.toModel())
        let message = Message(id: UUID(), role: .user, content: "hi")
        let schema: JSON = .object(["type": .string("object")])
        let answer = try await llm.send([message], config: LLMRequestConfig(
            maxTokens: 64, availableTools: [ToolDefinition(name: "look", description: "Looks", parameters: [], type: .function)],
            toolParameterSchemasByName: ["look": schema], toolInvocationPolicy: .required, responseFormat: .jsonSchema(name: "a", schema: schema)
        ))
        #expect(answer.content == "hello" && answer.toolCalls.first?.name == "look" && answer.toolCalls.first?.id == "c1")
        #expect(answer.metadata?.promptTokens == 12 && answer.metadata?.totalTokens == 15)
        #expect(await rig.llm.prompts.first?.last?.content == "hi")
        let config = try #require(await rig.llm.configs.first)
        #expect(config.maxTokens == 64 && config.availableTools.map(\.name) == ["look"])
        #expect(config.toolInvocationPolicy == .required && config.toolParameterSchemasByName["look"] != nil)
        guard case .jsonSchema(name: "a", _)? = config.responseFormat else {
            Issue.record("the response format was lost")
            return
        }
        withExtendedLifetime(link) {}
    }

    @Test("A request for a device that is away fails, and isn't another owner's to make")
    func refused() async throws {
        let rig = try await Rig()
        let link = await rig.connect()
        let entry = try #require(await rig.entries().first)
        let message = Message(id: UUID(), role: .user, content: "hi")
        let stranger = try await rig.adapter(entry.toModel(), bindings: entry.providers, owner: UUID())
        await #expect(throws: DeviceModelError.notOffered(model: "llama 3/8b")) { try await stranger.send([message], config: .init()) }
        await link.cut()
        let llm = try await rig.adapter(entry.toModel(), bindings: entry.providers)
        await #expect(throws: DeviceModelError.unreachable(device: "Studio Mac")) { try await llm.send([message], config: .init()) }
        await #expect(throws: DeviceModelError.unreachable(device: "Studio Mac")) {
            for try await _ in llm.stream([message], config: .init()) {}
        }
        #expect(await rig.llm.callCount == 0)
    }

    @Test("A device's copy of a model is never joined with a vendor's")
    func notMerged() async throws {
        let rig = try await Rig(offering: .init(id: "claude-sonnet-4-6"))
        let link = await rig.connect()
        let onDevice = try #require(await rig.entries().first)
        let hosted = ModelRegistryEntry(
            id: UUID(), capabilities: [.completion],
            providers: [.init(providerId: "anthropic", modelProtocol: .anthropic, endpointModelId: "claude-sonnet-4-6", serverURL: URL(string: "https://example.com")!)],
            canonicalModelKey: "claude-sonnet-4-6"
        )
        let merged = LogicalModelRegistryMerger.merge(entries: [hosted, onDevice], providerPreference: .specDefaults)
        #expect(merged.count == 2 && merged[onDevice.id]?.providers.count == 1)
        #expect(ProviderRegistry.textInferenceProvider(forBinding: onDevice.providers[0])?.manifest.id == "device")
        #expect(onDevice.providers[0].canonicalProviderID() == "device")
        withExtendedLifetime(link) {}
    }

    @Test("A role that must stay local uses the device's model, and has none while the device is away")
    func localOnlyRole() async throws {
        let rig = try await Rig(responses: [LLMResponse(content: #"{"safe":"yes"}"#)])
        let link = await rig.connect()
        let manager = ModelManager(authProfileStore: AuthProfileStore(environment: [:]), contractEntryDiscovery: { _, _ in [] })
        let models = rig.models
        await manager.installDeviceEntries { await models.entries(principal: InputSubmitter.localPrincipal, localHosts: $0) }
        let slug = try #require(await rig.entries().first?.slug)
        let dispatcher = ModelPoolDecisionDispatcher(
            candidates: manager,
            roles: RoleBindingResolver(settings: [.gatekeeper: RoleBinding(
                role: .gatekeeper, contract: .decide, pin: slug, locality: .localOnly
            )]),
            emulator: ModelLLMFactoryEmulationProvider(factory: rig.factory)
        )
        let request = DecisionFixtures.yesNoRequest()
        #expect(await dispatcher.decide(request, role: .gatekeeper).receipt.resolved?.surface == .llmEmulation)
        #expect(await rig.llm.callCount == 1)
        await link.cut()
        await manager.deviceModelsChanged()
        #expect(await dispatcher.decide(request, role: .gatekeeper).error == .pinRejected(pin: slug, reason: "not in registry"))
    }

    @Test("A session lists its owner's device models in the model manager, and follows the connections")
    func sessionOffers() async throws {
        let store = try RestartRecoveryStore()
        let gateway = try await store.boot()
        let manager = ModelManager(authProfileStore: AuthProfileStore(environment: [:]), contractEntryDiscovery: { _, _ in [] })
        await gateway.host.offerDeviceModels(in: manager)
        let mac = try await gateway.host.devices.enrolled().identity
        let app = DeviceHost(capabilities: DeviceCapabilities(models: [Rig.offering]), journal: MemoryJournal()) { _ in .init(error: "") }
        let link = DeviceLink(app, as: mac, to: gateway.host.deviceConnections)
        await waitUntil { await manager.knownDeviceModelCount == 1 }
        #expect(await manager.knownDeviceModelCount == 1)
        await link.cut()
        #expect(await manager.knownDeviceModelCount == 0)
    }
}
