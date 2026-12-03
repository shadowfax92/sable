import Foundation

/// Account-aware discovery shared by settings and adapters. This actor caches
/// only public model metadata, never credentials. Switching registrations clears
/// the ChatGPT cache; a bounded TTL also picks up server-side entitlement changes.
///
/// What it returns is advisory (see `GenerationModelCatalog`): the lists fill
/// pickers, resolve an automatic selection and explain a rejection afterwards.
public actor DirectGenerationModelCatalog: GenerationModelCatalog {
    public static let defaultOpenRouterModel = "openai/gpt-4.1-mini"
    private let connection: any ChatGPTConnecting
    private let keyStore: any APIKeyStore
    private let openCodeKeyStore: any APIKeyStore
    private let httpClient: any GenerationHTTPClient
    private let cacheLifetime: TimeInterval
    private let timeoutSeconds: TimeInterval
    private var accountID: String?
    /// One cache and one epoch per provider. Loads suspend on HTTP while other
    /// calls run on this actor, so a load records its provider's epoch before
    /// the request and publishes only if no invalidation moved it meanwhile.
    /// Keying by provider keeps one provider's key or account change from
    /// touching another provider's cache or in-flight load.
    private var caches: [GenerationProvider: (models: [GenerationModel], date: Date)] = [:]
    private var epochs: [GenerationProvider: UInt64] = [:]
    private var nonReasoningModels: Set<String> = []

    public init(
        connection: any ChatGPTConnecting = UnimplementedChatGPTConnection(),
        keyStore: any APIKeyStore = UnimplementedAPIKeyStore(),
        openCodeKeyStore: any APIKeyStore = UnimplementedAPIKeyStore(),
        httpClient: any GenerationHTTPClient = URLSessionGenerationHTTPClient.shared,
        cacheLifetime: TimeInterval = 300,
        timeoutSeconds: TimeInterval = 20
    ) {
        self.connection = connection
        self.keyStore = keyStore
        self.openCodeKeyStore = openCodeKeyStore
        self.httpClient = httpClient
        self.cacheLifetime = cacheLifetime
        self.timeoutSeconds = timeoutSeconds
    }

    public func models(for provider: GenerationProvider) async throws -> [GenerationModel] {
        try await withGenerationDeadline(seconds: timeoutSeconds) { try await self.load(provider) }
    }

    /// Metadata refresh does not revoke a verified identity or fail an in-flight
    /// same-account request. Epochs prevent older responses from repopulating a
    /// refreshed cache; the live-token checks below still reject account changes.
    public func invalidate(provider: GenerationProvider? = nil) {
        // "All" is every provider with a catalog. A new direct provider must be
        // added here, or a full invalidation leaves its list stale.
        for target in provider.map({ [$0] }) ?? [.chatGPT, .openRouter, .openCode] {
            drop(target)
            if target == .openRouter { nonReasoningModels = [] }
        }
    }

    func canDisableReasoning(model: String) -> Bool { nonReasoningModels.contains(model) }

    private func drop(_ provider: GenerationProvider) {
        epochs[provider, default: 0] &+= 1
        caches[provider] = nil
    }

    private func freshCache(_ provider: GenerationProvider) -> [GenerationModel]? {
        guard let cache = caches[provider], Date().timeIntervalSince(cache.date) < cacheLifetime else { return nil }
        return cache.models
    }

    /// Returns whether the result was published. A load that an invalidation
    /// overtook still returns its models to its own caller, but must not become
    /// the cache or overwrite newer provider-wide state.
    @discardableResult
    private func publish(_ models: [GenerationModel], for provider: GenerationProvider, since epoch: UInt64) -> Bool {
        guard epoch == epochs[provider, default: 0] else { return false }
        caches[provider] = (models, Date())
        return true
    }

    private func load(_ provider: GenerationProvider) async throws -> [GenerationModel] {
        try Task.checkCancellation()
        switch provider {
        case .legacyCLI: return []
        case .chatGPT:
            let token = try await connection.accessToken()
            if accountID != token.accountID {
                accountID = token.accountID
                drop(provider)
            }
            if let models = freshCache(provider) { return models }
            let epoch = epochs[provider, default: 0]
            let request = try generationHTTPRequest(url: "https://api.openai.com/v1/models", secret: token.secret)
            let payload = try await generationJSON(client: httpClient, request: request, provider: provider)
            guard let entries = payload["models"] as? [[String: Any]] else { throw GenerationError.invalidResponse }
            var models: [GenerationModel] = []
            // "list" marks what ChatGPT wants shown in a picker. It is not the
            // set of models the account can call, which is why no adapter uses
            // this result to refuse an explicitly chosen model.
            for entry in entries where entry["visibility"] as? String == "list" {
                guard let slug = entry["slug"] as? String, !slug.isEmpty,
                      let name = entry["display_name"] as? String, !name.isEmpty else { throw GenerationError.invalidResponse }
                models.append(GenerationModel(id: slug, displayName: name))
            }
            // Discovery may overlap sign-out/replacement. Never publish a stale
            // account's catalog, or allow its completion to populate the new cache.
            let current = try await connection.accessToken()
            guard current.accountID == token.accountID, accountID == token.accountID else { throw GenerationError.accountChanged }
            guard !models.isEmpty else { throw GenerationError.noModels }
            publish(models, for: provider, since: epoch)
            return models
        case .openRouter:
            guard let key = try await keyStore.loadKey(), !key.rawValue.isEmpty else { throw GenerationError.missingOpenRouterKey }
            if let models = freshCache(provider) { return models }
            let epoch = epochs[provider, default: 0]
            let request = try generationHTTPRequest(url: "https://openrouter.ai/api/v1/models", secret: key)
            let payload = try await generationJSON(client: httpClient, request: request, provider: provider)
            guard let entries = payload["data"] as? [[String: Any]] else { throw GenerationError.invalidResponse }
            var models: [GenerationModel] = []
            var canDisable: Set<String> = []
            for entry in entries {
                guard let id = entry["id"] as? String, !id.isEmpty,
                      let name = entry["name"] as? String, !name.isEmpty else { throw GenerationError.invalidResponse }
                let architecture = entry["architecture"] as? [String: Any]
                // The public catalog also contains image/audio-only models.
                guard let input = architecture?["input_modalities"] as? [String], input.contains("text"),
                      let output = architecture?["output_modalities"] as? [String], output.contains("text") else { continue }
                models.append(GenerationModel(id: id, displayName: name))
                let parameters = entry["supported_parameters"] as? [String] ?? []
                let reasoning = entry["reasoning"] as? [String: Any]
                // Explicit null means every gateway effort is supported;
                // an absent field means effort selection is not exposed.
                let efforts = reasoning?["supported_efforts"]
                let supportsNone = (efforts as? [String])?.contains("none") == true || efforts is NSNull
                if parameters.contains("reasoning"),
                   reasoning?["mandatory"] as? Bool == false, supportsNone {
                    canDisable.insert(id)
                }
            }
            guard !models.isEmpty else { throw GenerationError.noModels }
            if publish(models, for: provider, since: epoch) { nonReasoningModels = canDisable }
            return models
        case .openCode:
            // The list is public, but a key narrows it to the models its
            // workspace can use, which is the set worth offering in a picker.
            guard let key = try await openCodeKeyStore.loadKey(), !key.rawValue.isEmpty else { throw GenerationError.missingOpenCodeKey }
            if let models = freshCache(provider) { return models }
            let epoch = epochs[provider, default: 0]
            let request = try generationHTTPRequest(url: "https://opencode.ai/inference/v1/models", secret: key)
            let payload = try await generationJSON(client: httpClient, request: request, provider: provider)
            let models = try Self.openCodeModels(in: payload)
            publish(models, for: provider, since: epoch)
            return models
        }
    }

    /// Parses OpenCode's inference model list (OpenAI list shape plus
    /// models.dev fields) into the models a text rewrite can use, in server order.
    ///
    /// The list feeds a picker and nothing else, so parsing keeps what it can
    /// rather than rejecting the whole list over one entry:
    /// - an entry is dropped only on positive evidence that it cannot serve a
    ///   rewrite: a non-chat `type`, output modalities without text, or a price
    ///   of zero for both input and output. Free models answer only inside
    ///   OpenCode itself and return HTTP 403 to other clients.
    /// - an entry with missing metadata is kept. OpenCode documents that during
    ///   a models.dev outage items carry only `id`, and hiding them would empty
    ///   the picker while every model still works.
    static func openCodeModels(in payload: [String: Any]) throws -> [GenerationModel] {
        guard let entries = payload["data"] as? [Any] else { throw GenerationError.invalidResponse }
        var models: [GenerationModel] = []
        for case let entry as [String: Any] in entries {
            guard let id = entry["id"] as? String, !id.isEmpty else { continue }
            if let type = entry["type"] as? String, type != "chat" { continue }
            if let output = (entry["modalities"] as? [String: Any])?["output"] as? [String], !output.contains("text") { continue }
            let text = (entry["cost"] as? [String: Any])?["text"] as? [String: Any]
            let inputPrice = ((text?["input"] as? [String: Any])?["price"] as? NSNumber)?.doubleValue
            let outputPrice = ((text?["output"] as? [String: Any])?["price"] as? NSNumber)?.doubleValue
            if inputPrice == 0, outputPrice == 0 { continue }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            models.append(GenerationModel(id: id, displayName: name))
        }
        guard !models.isEmpty else { throw GenerationError.noModels }
        return models
    }
}
