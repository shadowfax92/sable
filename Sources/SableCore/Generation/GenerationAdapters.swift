import Foundation

/// Preserves the existing CLI implementation behind the common rewrite seam.
/// ProcessClient remains injectable so headless tests never start a real agent.
public struct CLIGenerationAdapter: TextGenerating {
    private let processClient: any ProcessClient

    public init(processClient: any ProcessClient = FoundationProcessClient()) {
        self.processClient = processClient
    }

    public func rewrite(_ request: GenerationRequest) async throws -> String {
        try Task.checkCancellation()
        guard let context = request.cli else { throw GenerationError.missingCLIContext }
        return try await RuntimeRunner(processClient: processClient).run(RuntimeRunner.Request(
            runtimeID: context.runtimeID,
            runtimeSettings: context.runtimeSettings,
            cwd: context.cwd,
            timeoutSeconds: request.timeoutSeconds,
            prompt: PromptBuilder.build(
                instruction: request.instruction,
                selectedText: request.selectedText,
                screenshotPath: context.screenshotPath ?? ""
            ),
            model: context.model
        ))
    }
}

/// Calls the public Responses API with a freshly acquired Sable-owned token.
/// The catalog and connection should be the same instances used by Settings;
/// direct requests contain only text and never invoke a CLI, tools or screenshots.
public struct ChatGPTGenerationAdapter: TextGenerating {
    private let connection: any ChatGPTConnecting
    private let catalog: any GenerationModelCatalog
    private let httpClient: any GenerationHTTPClient

    public init(
        connection: any ChatGPTConnecting = UnimplementedChatGPTConnection(),
        catalog: (any GenerationModelCatalog)? = nil,
        httpClient: any GenerationHTTPClient = URLSessionGenerationHTTPClient.shared
    ) {
        self.connection = connection
        self.catalog = catalog ?? DirectGenerationModelCatalog(connection: connection, httpClient: httpClient)
        self.httpClient = httpClient
    }

    public func rewrite(_ request: GenerationRequest) async throws -> String {
        try await directRewrite(catalog: catalog, timeoutSeconds: request.timeoutSeconds) {
            let token = try await connection.accessToken()
            // An explicit selection is sent exactly as stored: only ChatGPT can
            // say whether this account may use it. The account's list marks what
            // a picker should display, and that set changes without the model
            // being withdrawn, so it resolves "Automatic" and never vetoes a
            // stored choice. Gating on it refused a model ChatGPT still served.
            let model: String
            if let selected = request.selection.model, !selected.isEmpty {
                model = selected
            } else {
                guard let first = try await catalog.models(for: .chatGPT).first?.id else { throw GenerationError.noModels }
                model = first
            }
            let current = try await connection.accessToken()
            guard current.accountID == token.accountID else { throw GenerationError.accountChanged }
            let httpRequest = try generationHTTPRequest(
                url: "https://api.openai.com/v1/responses", secret: current.secret,
                body: ["model": model, "store": false, "stream": true,
                       "instructions": directGenerationInstruction(request),
                       "input": [["role": "user", "content": request.selectedText]]]
            )
            let text = try await generationTextStream(client: httpClient, request: httpRequest, provider: .chatGPT, model: model)
            let final = try await connection.accessToken()
            guard final.accountID == token.accountID else { throw GenerationError.accountChanged }
            return text
        }
    }
}

/// OpenRouter is an explicit paid selection. The app injects its protected key
/// store; this adapter never writes a key or changes provider/model after failure.
public struct OpenRouterGenerationAdapter: TextGenerating {
    private let keyStore: any OpenRouterKeyStore
    private let catalog: any GenerationModelCatalog
    private let httpClient: any GenerationHTTPClient

    public init(
        keyStore: any OpenRouterKeyStore = UnimplementedOpenRouterKeyStore(),
        catalog: (any GenerationModelCatalog)? = nil,
        httpClient: any GenerationHTTPClient = URLSessionGenerationHTTPClient.shared
    ) {
        self.keyStore = keyStore
        self.catalog = catalog ?? DirectGenerationModelCatalog(keyStore: keyStore, httpClient: httpClient)
        self.httpClient = httpClient
    }

    public func rewrite(_ request: GenerationRequest) async throws -> String {
        try await directRewrite(catalog: catalog, timeoutSeconds: request.timeoutSeconds) {
            guard let key = try await keyStore.loadKey(), !key.rawValue.isEmpty else { throw GenerationError.missingOpenRouterKey }
            // Unlike ChatGPT's display list, this is OpenRouter's whole routable
            // catalog, and the request below needs its capability data anyway.
            // OpenRouter is therefore the one provider that still checks the slug
            // locally, and the only source of `modelUnavailable`.
            let models = try await catalog.models(for: .openRouter)
            let model = request.selection.model ?? DirectGenerationModelCatalog.defaultOpenRouterModel
            guard models.contains(where: { $0.id == model }) else { throw GenerationError.modelUnavailable }
            var body: [String: Any] = [
                "model": model, "stream": true,
                "provider": ["sort": "latency", "allow_fallbacks": false],
                "messages": [["role": "system", "content": directGenerationInstruction(request)],
                             ["role": "user", "content": request.selectedText]]
            ]
            // The default compact model has no reasoning knob. Optional
            // reasoning is disabled only when catalog capabilities say none
            // is supported; never invent a per-model parameter or effort.
            if let direct = catalog as? DirectGenerationModelCatalog,
               await direct.canDisableReasoning(model: model) {
                body["reasoning"] = ["effort": "none"]
            }
            let httpRequest = try generationHTTPRequest(
                url: "https://openrouter.ai/api/v1/chat/completions", secret: key, body: body
            )
            return try await generationTextStream(client: httpClient, request: httpRequest, provider: .openRouter, model: model)
        }
    }
}

/// How long the explanatory model-list lookup in `directRewrite` may take. It
/// runs after a rewrite has already failed, so it only delays an error message.
private let modelVisibilityLookupSeconds: TimeInterval = 5

/// The outer shell every direct adapter shares.
///
/// `attempt` runs under the rewrite deadline and sends at most one rewrite
/// request. Its provider failures arrive already stamped with the model they
/// carried. When such a failure is a 400 or 404 that names no field, the model
/// *may* be the reason, so the provider's model list is consulted once to add
/// that as context.
///
/// ```
/// attempt ──▶ text
///    └─ provider failure ─┬─ names the model, or another status ─▶ rethrown as is
///                         └─ 400/404, no field ─▶ list lookup ─▶ same failure + modelListed
/// ```
///
/// The lookup runs after and outside the rewrite deadline on purpose: a slow or
/// broken list must not replace the provider's actual answer with a timeout.
/// It can never prevent, repeat or re-route a request. The list is evidence
/// about a failure, not a gate in front of a rewrite.
func directRewrite(
    catalog: any GenerationModelCatalog, timeoutSeconds: TimeInterval,
    attempt: @escaping @Sendable () async throws -> String
) async throws -> String {
    do {
        return try await withGenerationDeadline(seconds: timeoutSeconds) {
            do { return try await attempt() } catch { throw generationNetworkError(error) }
        }
    } catch GenerationError.providerFailure(let failure) where failure.isInconclusiveRejection {
        guard let model = failure.model else { throw GenerationError.providerFailure(failure) }
        let provider = failure.provider
        let listed = try? await withGenerationDeadline(seconds: modelVisibilityLookupSeconds) {
            try await catalog.models(for: provider).contains { $0.id == model }
        }
        // A run cancelled during the lookup reports cancellation, like one
        // cancelled during the request.
        try Task.checkCancellation()
        throw GenerationError.providerFailure(failure.noting(modelListed: listed))
    }
}

/// Keep caller-authored instructions verbatim and put selected text in its own
/// user message. CLI prompt formatting (paths, screenshot tags) is not reused.
private func directGenerationInstruction(_ request: GenerationRequest) -> String {
    request.instruction.isEmpty ? "Rewrite the selected text. Return only the rewritten text." : request.instruction
}
