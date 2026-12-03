import Foundation

/// Generation routing is separate from RuntimeID, which identifies only CLI
/// process harnesses. Direct providers must never be represented as a process.
///
/// Persisted by raw value in settings and history, so a case must never be
/// renamed. A build that does not know a stored provider cannot decode the
/// settings file at all; `SableSettingsStore.loadPreservingUnreadableFile`
/// keeps a copy of that file before defaults can be saved over it.
public enum GenerationProvider: String, Codable, Equatable, Sendable {
    case legacyCLI
    case chatGPT
    case openRouter
    /// OpenCode Console's hosted inference, billed pay-as-you-go to the balance
    /// of the workspace that owns the pasted API key.
    case openCode

    /// The provider's own name, for messages. The CLI harnesses have no single
    /// name; the UI titles that choice itself.
    public var displayName: String {
        switch self {
        case .legacyCLI: return "CLI"
        case .chatGPT: return "ChatGPT"
        case .openRouter: return "OpenRouter"
        case .openCode: return "OpenCode"
        }
    }

    /// The streaming contract the provider's rewrite endpoint speaks. The stream
    /// consumer is chosen by this, not by provider, so a provider that speaks an
    /// existing protocol adds no parser. CLI output is not a stream.
    var wireProtocol: GenerationWireProtocol? {
        switch self {
        case .legacyCLI: return nil
        case .chatGPT: return .responses
        case .openRouter, .openCode: return .chatCompletions
        }
    }
}

enum GenerationWireProtocol {
    /// OpenAI Responses: typed events, complete at `response.completed`.
    case responses
    /// OpenAI Chat Completions: choice deltas, complete at `finish_reason: "stop"`.
    case chatCompletions
}

/// A persisted explicit provider choice. A nil direct model asks that provider
/// to resolve its own catalog default; it never authorizes a provider fallback.
public struct GenerationSelection: Codable, Equatable, Sendable {
    public var provider: GenerationProvider
    /// Ignored for legacyCLI, which keeps using SableMode.model.
    public var model: String?

    public init(provider: GenerationProvider, model: String? = nil) {
        self.provider = provider
        self.model = model
    }
}
