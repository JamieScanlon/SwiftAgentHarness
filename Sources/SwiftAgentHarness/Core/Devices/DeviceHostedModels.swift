import CryptoKit
import EasyJSON
import Foundation
import Logging
import SwiftAgentKit

/// A model that runs on the device.
public struct DeviceModelOffering: Codable, Sendable, Equatable {
    /// The device's own name for the model.
    public var id: String
    public var displayName: String?
    public var family: String?
    public var capabilities: [LLMCapability]
    public var responseFormats: [ResponseFormatKind]
    public var contextTokens: Int?
    public var maxOutputTokens: Int?
    public var useClasses: [String]

    public init(
        id: String,
        displayName: String? = nil,
        family: String? = nil,
        capabilities: [LLMCapability] = [.completion],
        responseFormats: [ResponseFormatKind] = [.text],
        contextTokens: Int? = nil,
        maxOutputTokens: Int? = nil,
        useClasses: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.family = family
        self.capabilities = capabilities
        self.responseFormats = responseFormats
        self.contextTokens = contextTokens
        self.maxOutputTokens = maxOutputTokens
        self.useClasses = useClasses
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            displayName: try c.decodeIfPresent(String.self, forKey: .displayName),
            family: try c.decodeIfPresent(String.self, forKey: .family),
            capabilities: try c.decodeIfPresent([LLMCapability].self, forKey: .capabilities) ?? [.completion],
            responseFormats: try c.decodeIfPresent([ResponseFormatKind].self, forKey: .responseFormats) ?? [.text],
            contextTokens: try c.decodeIfPresent(Int.self, forKey: .contextTokens),
            maxOutputTokens: try c.decodeIfPresent(Int.self, forKey: .maxOutputTokens),
            useClasses: try c.decodeIfPresent([String].self, forKey: .useClasses) ?? []
        )
    }
}

/// What the Gateway asks a device's model. The device answers with a ``DeviceModelReply``.
public struct DeviceModelRequest: Codable, Sendable {
    public struct ResponseFormat: Codable, Sendable {
        public var kind: ResponseFormatKind
        public var name: String?
        public var schema: JSON?
    }

    public var messages: [Message]
    public var tools: [ToolDefinition]
    /// The full schema of each tool's input, by the tool's name.
    public var toolSchemas: [String: JSON]
    public var toolChoice: ToolInvocationPolicy
    public var responseFormat: ResponseFormat?
    public var maxTokens: Int?
    public var temperature: Double?
    public var topP: Double?
    public var reasoningEffort: ReasoningEffort?

    init(messages: [Message], config: LLMRequestConfig) {
        self.messages = messages
        tools = config.availableTools
        toolSchemas = config.toolParameterSchemasByName
        toolChoice = config.toolInvocationPolicy
        responseFormat = switch config.responseFormat {
        case nil: nil
        case .text: ResponseFormat(kind: .text)
        case .jsonObject: ResponseFormat(kind: .jsonObject)
        case .jsonSchema(let name, let schema): ResponseFormat(kind: .jsonSchema, name: name, schema: schema)
        }
        maxTokens = config.maxTokens
        temperature = config.temperature
        topP = config.topP
        reasoningEffort = config.reasoningEffort
    }

    /// `nil` when the call isn't one for a model.
    public init?(_ call: DeviceInvoke) {
        guard call.kind == .model, let request = try? call.arguments.decoded(as: Self.self) else { return nil }
        self = request
    }

    public var config: LLMRequestConfig {
        let format: ResponseFormatRequest? = switch responseFormat?.kind {
        case nil: nil
        case .text: .text
        case .jsonObject: .jsonObject
        case .jsonSchema: .jsonSchema(name: responseFormat?.name ?? "answer", schema: responseFormat?.schema ?? .object([:]))
        }
        return LLMRequestConfig(
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            availableTools: tools,
            toolParameterSchemasByName: toolSchemas,
            toolInvocationPolicy: toolChoice,
            responseFormat: format,
            reasoningEffort: reasoningEffort
        )
    }

    /// Asks a model on the device and returns the answer to the call.
    public func answer(from llm: any LLMProtocol) async throws -> DeviceCallResult {
        DeviceCallResult(value: try JSON(encoding: DeviceModelReply(await llm.send(messages, config: config))))
    }
}

/// What a device's model answers.
public struct DeviceModelReply: Codable, Sendable {
    public var text: String
    public var toolCalls: [ToolCall]
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var finishReason: String?

    public init(
        text: String,
        toolCalls: [ToolCall] = [],
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        finishReason: String? = nil
    ) {
        self.text = text
        self.toolCalls = toolCalls
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.finishReason = finishReason
    }

    public init(_ response: LLMResponse) {
        self.init(
            text: response.content,
            toolCalls: response.toolCalls,
            promptTokens: response.metadata?.promptTokens,
            completionTokens: response.metadata?.completionTokens,
            finishReason: response.metadata?.finishReason
        )
    }

    var response: LLMResponse {
        LLMResponse(
            content: text,
            toolCalls: toolCalls,
            metadata: LLMMetadata(
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                totalTokens: promptTokens.flatMap { prompt in completionTokens.map { prompt + $0 } },
                finishReason: finishReason
            )
        )
    }
}

/// Where a device's model is, as the server address of its binding: `device:///<device>/<model>`.
struct DeviceModelAddress: Sendable, Equatable {
    static let scheme = "device"
    var deviceID: String
    var modelID: String

    init(deviceID: String, modelID: String) {
        self.deviceID = deviceID
        self.modelID = modelID
    }

    init?(_ url: URL) {
        guard url.scheme == Self.scheme else { return nil }
        let parts = url.path(percentEncoded: true).split(separator: "/").compactMap { String($0).removingPercentEncoding }
        guard parts.count == 2 else { return nil }
        self.init(deviceID: parts[0], modelID: parts[1])
    }

    var url: URL {
        let path = [deviceID, modelID].map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        return URL(string: "\(Self.scheme):///\(path.joined(separator: "/"))")!
    }
}

extension ProviderBinding {
    /// The model runs on one of the owner's devices, reached over the device's own connection.
    var isOnDevice: Bool { serverURL.scheme == DeviceModelAddress.scheme }
}

/// One model the harness offers for a device.
struct DeviceHostedModel: Sendable {
    /// `<device>/<model>`, so the same model on two devices is two choices.
    var slug: String
    var device: DeviceRecord
    var offering: DeviceModelOffering

    var address: DeviceModelAddress { DeviceModelAddress(deviceID: device.deviceId, modelID: offering.id) }

    func registryEntry(isLocal: Bool) -> ModelRegistryEntry {
        ModelRegistryEntry(
            id: Self.stableID(address),
            family: offering.family,
            displayName: "\(offering.displayName ?? offering.id) on \(device.name)",
            capabilities: Set(offering.capabilities),
            requestFeatures: ModelRequestFeatures(
                streaming: false,
                responseFormats: Set(offering.responseFormats).union([.text]),
                parallelToolCalls: offering.capabilities.contains(.tools) ? .uncapped : .unsupported,
                reasoningEfforts: []
            ),
            maxContextLength: offering.contextTokens,
            maxOutputTokens: offering.maxOutputTokens,
            providers: [ProviderBinding(
                providerId: DeviceModelAddress.scheme, modelProtocol: .openAIAPI, endpointModelId: slug, serverURL: address.url
            )],
            useClasses: offering.useClasses,
            // Unset where the machine isn't known to be the owner's: no role that asks for locality takes it then.
            locality: isLocal ? .local : nil
        )
    }

    /// The same in every process, so a conversation finds its model again.
    private static func stableID(_ address: DeviceModelAddress) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(address.url.absoluteString.utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

enum DeviceModelError: Error, LocalizedError, Equatable {
    case notOffered(model: String)
    case unreachable(device: String)
    case interrupted(device: String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notOffered(let model): "None of your devices offers \(model) any more."
        case .unreachable(let device): "\(device) can't be reached, and this model only runs there."
        case .interrupted(let device): "\(device) went away before its model answered."
        case .failed(let reason): reason
        }
    }
}

/// The models on enrolled devices: which can be used now, and how to ask them.
struct DeviceModels: Sendable {
    /// How long an answer may take. A small machine can need minutes for a long prompt.
    static let timeout: TimeInterval = 10 * 60
    static let hostGrace: TimeInterval = 30

    let devices: DeviceService
    let calls: DeviceCalls

    /// Models of an owner's devices that can take a request now.
    func entries(principal: String, localHosts: ModelLocalHosts) async -> [ModelRegistryEntry] {
        var entries: [ModelRegistryEntry] = []
        for model in await devices.hostedModels(principal: principal) where await calls.isReachable(model.device.deviceId) {
            entries.append(model.registryEntry(isLocal: localHosts.devices.contains(model.device.deviceId)))
        }
        return entries
    }

    /// - Parameter principal: Whose request it is, when that is known. Another owner's device never sees it.
    func ask(_ address: DeviceModelAddress, _ request: DeviceModelRequest, principal: String?) async throws -> DeviceModelReply {
        guard let device = try? await devices.device(address.deviceID),
              principal == nil || principal == device.principal,
              let model = await devices.hostedModels(principal: device.principal).first(where: { $0.address == address })
        else { throw DeviceModelError.notOffered(model: address.modelID) }
        let call = DeviceInvoke(
            callId: "model/\(UUID().uuidString.lowercased())",
            kind: .model,
            name: model.offering.id,
            arguments: try JSON(encoding: request),
            deadline: Date().addingTimeInterval(Self.timeout)
        )
        let settlement = await calls.complete(call, on: device.deviceId, grace: Self.hostGrace)
        try Task.checkCancellation()
        switch settlement {
        case .notDispatched, .notReceived: throw DeviceModelError.unreachable(device: device.name)
        case .outcomeUnknown: throw DeviceModelError.interrupted(device: device.name)
        case .result(let result):
            if let error = result.error { throw DeviceModelError.failed(error) }
            guard let reply = try? result.value?.decoded(as: DeviceModelReply.self) else {
                throw DeviceModelError.failed("The answer of the model on \(device.name) couldn't be read.")
            }
            return reply
        }
    }
}

/// Talks to a model on a device. The whole answer comes at once: devices don't stream.
struct DeviceModelLLM: LLMProtocol {
    let models: LateBound<DeviceModels>
    let address: DeviceModelAddress
    let model: Model
    let systemPrompt: SystemPrompt
    let principal: String?

    func getModelName() -> String { model.modelName }
    func getCapabilities() -> [LLMCapability] { model.capabilities }
    func getRequestFeatures() -> ModelRequestFeatures { model.requestFeatures }

    func send(_ messages: [Message], config: LLMRequestConfig) async throws -> LLMResponse {
        guard let models = models.value else { throw DeviceModelError.notOffered(model: address.modelID) }
        let plan = try await SystemPromptDispatchCodec.resolve(
            messages: messages,
            systemPrompt: systemPrompt,
            promptMetadata: SystemPromptDispatchCodec.extractPromptMetadata(from: config.additionalParameters),
            providerStablePrefix: SystemPromptDispatchCodec.extractProviderStablePrefix(from: config.additionalParameters)
        )
        return try await models.ask(
            address, DeviceModelRequest(messages: plan.resolvedMessages, config: config), principal: principal
        ).response
    }

    func stream(_ messages: [Message], config: LLMRequestConfig) -> AsyncThrowingStream<StreamResult<LLMResponse, LLMResponse>, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.complete(try await send(messages, config: config)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Stands for devices where the harness asks which provider serves a binding, so none of a vendor's rules apply.
struct DeviceModelProvider: TextInferenceProviding {
    let manifest = ProviderManifest(
        id: DeviceModelAddress.scheme,
        label: "Your devices",
        providerEndpoints: [],
        providerAuthChoices: [],
        modelSupport: ProviderModelSupport(modelPrefixes: [])
    )
    let modelProtocol: ModelProtocol = .openAIAPI

    func staticCatalogEntries() -> [ProviderCatalogEntry] { [] }

    func makeAdapter(context: ProviderAdapterContext) -> any LLMProtocol {
        MissingTextInferenceProviderLLM(
            providerID: manifest.id, modelProtocol: modelProtocol, endpointModelId: context.binding.endpointModelId
        )
    }
}
