import Foundation
import SableCore

/// Where a run's provider and model were stored when it started.
///
/// A mode either carries its own selection or inherits the app-wide one, and
/// the two are edited in different tabs. A failure uses this to name the model
/// the run carried and to lead to the one place that model can be changed.
/// Without it a failure could only point at Settings, which does nothing for a
/// mode that pins its own model.
struct RunRoute: Equatable {
    let provider: GenerationProvider
    /// The explicitly stored model. Nil asks the provider for its default.
    let model: String?
    let modeName: String
    /// Set when the mode stores its own selection. Nil means the run inherited
    /// the app-wide selection, which lives in Settings.
    let overridingModeID: UUID?

    init(provider: GenerationProvider, model: String? = nil, modeName: String = "", overridingModeID: UUID? = nil) {
        self.provider = provider
        self.model = model
        self.modeName = modeName
        self.overridingModeID = overridingModeID
    }

    init(mode: SableMode, settings: SableSettings) {
        let selection = settings.generationSelection(for: mode)
        // CLI models live in `mode.model` and fail as process errors, never as
        // a provider's model rejection, so they are not part of a route.
        self.init(provider: selection.provider,
                  model: selection.provider == .legacyCLI ? nil : selection.model,
                  modeName: mode.name,
                  overridingModeID: mode.generation == nil ? nil : mode.id)
    }
}

/// A user-facing failure with one recovery action. The overlay only renders it
/// and reports the chosen action; recovery itself (retry, opening Settings or
/// ChatGPT usage) belongs to the interaction owner via `onFailureAction`.
///
/// Copy follows the OpenAI Sign in with ChatGPT guidelines and devkit wording for
/// plan-usage states. Messages come from the typed errors' `errorDescription`,
/// which their modules guarantee to be nonsecret.
struct OverlayFailure: Equatable {
    enum Action: Equatable {
        case retry
        case openSettings
        /// Opens the place the failed run's model is stored: the mode's own
        /// override in Modes, or the app-wide default in Settings. The
        /// interaction owner resolves which from the run's `RunRoute`.
        case chooseModel
        case manageUsage
        /// Closing goes through `onCancel`, like Escape.
        case close

        var title: String {
            switch self {
            case .retry: return "Try again"
            case .openSettings: return "Open Settings"
            case .chooseModel: return "Choose model"
            case .manageUsage: return "Manage usage"
            case .close: return "Close"
            }
        }
    }

    var title: String
    var message: String
    var primaryAction: Action
    /// Shows a "ChatGPT" header so plan-usage failures keep the ChatGPT identity
    /// visible, as the guidelines require for compact messages.
    var showsChatGPTIdentity: Bool
    var requestID: String?

    init(
        title: String,
        message: String,
        primaryAction: Action,
        showsChatGPTIdentity: Bool = false,
        requestID: String? = nil
    ) {
        self.title = title
        self.message = message
        self.primaryAction = primaryAction
        self.showsChatGPTIdentity = showsChatGPTIdentity
        self.requestID = requestID
    }

    /// Maps the real typed errors to a presentation. Returns nil for
    /// cancellation, which should show nothing. `route` is the failed run's
    /// routing; without it a model failure can still be described, but not
    /// attributed to the mode or default that stores the model.
    static func classify(_ error: Error, route: RunRoute? = nil) -> OverlayFailure? {
        if error is CancellationError { return nil }
        // Distinct helper names: overloading `classify` on the concrete types let the
        // call resolve back to this `Error` overload and recurse forever.
        if let error = error as? GenerationError { return generation(error, route: route) }
        if let failure = error as? GenerationFailure { return providerFailure(failure, route: route) }
        if let error = error as? ConnectionError { return connection(error) }
        if let error = error as? SableError {
            if error == .noSelectedText {
                return OverlayFailure(
                    title: "No text selected",
                    message: "Select text in any app, then try again.",
                    primaryAction: .close
                )
            }
            return OverlayFailure(title: "Rewrite failed", message: describe(error), primaryAction: .retry)
        }
        return OverlayFailure(title: "Rewrite failed", message: describe(error), primaryAction: .retry)
    }

    private static func generation(_ error: GenerationError, route: RunRoute?) -> OverlayFailure {
        let message = describe(error)
        let provider = route?.provider
        switch error {
        case let .providerFailure(failure):
            return providerFailure(failure, route: route)
        case .missingOpenRouterKey:
            return OverlayFailure(title: "Add your OpenRouter key", message: message, primaryAction: .openSettings)
        case .missingOpenCodeKey:
            return OverlayFailure(title: "Add your OpenCode key", message: message, primaryAction: .openSettings)
        case .missingOpenCodeModel:
            // Nothing was sent. The model is chosen where the run's selection
            // lives, which `chooseModel` resolves from the route.
            return OverlayFailure(title: "Choose an OpenCode model",
                                  message: joined("Sable does not pick an OpenCode model for you.", missingModelLocation(route)),
                                  primaryAction: .chooseModel)
        case .modelUnavailable:
            // Thrown only by OpenRouter's local catalog check.
            return OverlayFailure(title: "OpenRouter doesn't list \(route?.model ?? "this model")",
                                  message: joined(modelLocation(route, sent: route?.model), "Choose a model OpenRouter lists."),
                                  primaryAction: .chooseModel)
        case .noModels:
            // There is nothing to pick from, so the account and its model
            // access in Settings are the recovery, not a model menu.
            return OverlayFailure(title: "No \(provider?.settingsTitle ?? "provider") models are listed",
                                  message: message, primaryAction: .openSettings,
                                  showsChatGPTIdentity: provider == .chatGPT)
        case .emptyOutput:
            return OverlayFailure(
                title: "No text came back",
                message: "Try again, or rephrase the instruction.",
                primaryAction: .retry
            )
        case .deadlineExceeded:
            return OverlayFailure(title: "Timed out", message: message, primaryAction: .retry)
        case .networkUnavailable:
            if provider == .chatGPT { return chatGPTConnectionTrouble() }
            return OverlayFailure(title: "Couldn't reach the provider", message: message, primaryAction: .retry)
        case .interrupted, .incomplete, .invalidResponse, .refused, .accountChanged, .responseTooLarge:
            return OverlayFailure(title: "Rewrite didn't finish", message: message, primaryAction: .retry)
        case .notImplemented, .missingCLIContext:
            return OverlayFailure(title: "Provider unavailable", message: message, primaryAction: .openSettings)
        }
    }

    private static func providerFailure(_ failure: GenerationFailure, route: RunRoute?) -> OverlayFailure {
        let message = describe(failure)
        let requestID = failure.requestID
        let status = failure.effectiveStatus
        let name = failure.provider.settingsTitle
        let isChatGPT = failure.provider == .chatGPT

        // The provider named the model. This is the only failure that claims
        // the model was refused, so it alone leads straight to the model.
        if failure.rejectsModel {
            let sent = failure.model ?? route?.model
            return OverlayFailure(title: "\(name) didn't accept \(sent ?? "this model")",
                                  message: joined(modelLocation(route, sent: sent), "Choose another model."),
                                  primaryAction: .chooseModel, showsChatGPTIdentity: isChatGPT, requestID: requestID)
        }
        // An unattributed 400 or 404 for a slug the provider's list does not
        // show. The model is a likely cause, not a confirmed one: keep the
        // provider's own error and request ID, add the hint, and offer the
        // model as the recovery because repeating a refused request cannot work.
        // A failure whose code already states a cause never takes this branch,
        // whatever the list says: its own title and action below apply.
        if failure.isInconclusiveRejection, failure.modelListed == false {
            return OverlayFailure(title: "\(name) rejected this request",
                                  message: joined(message, modelLocation(route, sent: failure.model)),
                                  primaryAction: .chooseModel, showsChatGPTIdentity: isChatGPT, requestID: requestID)
        }

        // Key-based providers: the recovery for a refused key or an empty
        // balance is the key in Settings; anything else may pass on a retry.
        if failure.provider == .openRouter || failure.provider == .openCode {
            let isOpenCode = failure.provider == .openCode
            switch status {
            case 402:
                return OverlayFailure(title: isOpenCode ? "OpenCode balance ran out" : "OpenRouter credits ran out",
                                      message: message, primaryAction: .openSettings, requestID: requestID)
            case 401:
                return OverlayFailure(title: "\(name) rejected the key", message: message,
                                      primaryAction: .openSettings, requestID: requestID)
            case 403 where isOpenCode:
                // The key's permissions or a free-tier model: repeating the
                // same request cannot succeed, so do not offer a retry.
                return OverlayFailure(title: "OpenCode denied this request", message: message,
                                      primaryAction: .openSettings, requestID: requestID)
            case 429:
                return OverlayFailure(title: "\(name) is rate limited", message: message,
                                      primaryAction: .retry, requestID: requestID)
            default:
                return OverlayFailure(title: "\(name) couldn't finish", message: message,
                                      primaryAction: .retry, requestID: requestID)
            }
        }

        func chatGPT(_ title: String, _ body: String, _ action: Action) -> OverlayFailure {
            OverlayFailure(title: title, message: body, primaryAction: action,
                           showsChatGPTIdentity: true, requestID: requestID)
        }
        switch failure.code {
        case "subscription_sharing_usage_limit_exceeded":
            return chatGPT("ChatGPT usage limit reached", "Review your usage settings in ChatGPT.", .manageUsage)
        case "subscription_sharing_user_not_eligible":
            return chatGPT("ChatGPT plan use isn't available", message, .openSettings)
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
            var trouble = chatGPTConnectionTrouble()
            trouble.requestID = requestID
            return trouble
        case "subscription_sharing_invalid_user":
            return chatGPT("Reconnect to ChatGPT", reconnectMessage, .openSettings)
        case "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
            return chatGPT("ChatGPT plan permission wasn't accepted", message, .openSettings)
        case "subscription_sharing_unsupported_capability", "subscription_sharing_route_not_supported":
            // A field or the endpoint of the request Sable builds, not the
            // model (those cases returned above). Neither a retry nor a
            // setting can fix it.
            return chatGPT("ChatGPT rejected this request", message, .close)
        default:
            break
        }
        switch status {
        case 429:
            return chatGPT("ChatGPT usage limit reached", "Review your usage settings in ChatGPT.", .manageUsage)
        case 401:
            return chatGPT("Reconnect to ChatGPT", reconnectMessage, .openSettings)
        case 403:
            return chatGPT("ChatGPT plan permission wasn't accepted", message, .openSettings)
        case 503:
            var trouble = chatGPTConnectionTrouble()
            trouble.requestID = requestID
            return trouble
        default:
            return chatGPT("ChatGPT couldn't finish", message, .retry)
        }
    }

    private static func connection(_ error: ConnectionError) -> OverlayFailure {
        switch error {
        case .notConnected:
            return OverlayFailure(
                title: "Connect your ChatGPT plan",
                message: "Continue with ChatGPT in Sable Settings to start rewriting.",
                primaryAction: .openSettings, showsChatGPTIdentity: true
            )
        case .planPermissionRequired:
            return OverlayFailure(
                title: "You're signed in with ChatGPT",
                message: "Usage sharing is off. Enable it to use your ChatGPT plan in Sable.",
                primaryAction: .openSettings, showsChatGPTIdentity: true
            )
        case .reauthenticationRequired:
            return OverlayFailure(title: "Reconnect to ChatGPT", message: reconnectMessage,
                                  primaryAction: .openSettings, showsChatGPTIdentity: true)
        case .networkUnavailable:
            return chatGPTConnectionTrouble()
        default:
            return OverlayFailure(title: "ChatGPT connection problem", message: describe(error),
                                  primaryAction: .openSettings, showsChatGPTIdentity: true)
        }
    }

    private static let reconnectMessage =
        "Your connection needs to be renewed before Sable can use ChatGPT again."

    private static func chatGPTConnectionTrouble() -> OverlayFailure {
        OverlayFailure(
            title: "Couldn't connect to ChatGPT",
            message: "Check your connection and try again. Your existing billing choice stays the same.",
            primaryAction: .retry,
            showsChatGPTIdentity: true
        )
    }

    /// One sentence saying where the run's model is stored, or how it was
    /// picked. Empty without a route. `sent` is the slug the request carried,
    /// which differs from the stored one only for an automatic selection.
    private static func modelLocation(_ route: RunRoute?, sent: String?) -> String {
        guard let route else { return "" }
        let onMode = route.overridingModeID != nil
        let mode = route.modeName.isEmpty ? "this mode" : "the \(route.modeName) mode"
        if route.model == nil {
            guard sent != nil else { return "" }
            return onMode
                ? "Sable picked it automatically for \(mode)."
                : "Sable picked it automatically. No model is set in Settings."
        }
        return onMode ? "It's set on \(mode)." : "It's the default model in Settings."
    }

    /// Where to choose a model for a run that had none stored.
    private static func missingModelLocation(_ route: RunRoute?) -> String {
        guard let route else { return "" }
        if route.overridingModeID == nil { return "Choose one in Settings." }
        return "Choose one on \(route.modeName.isEmpty ? "this mode" : "the \(route.modeName) mode")."
    }

    private static func joined(_ sentences: String...) -> String {
        sentences.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Content for the non-key HUD pill. The pill never takes keyboard focus, so it
/// suits quick-copy runs and outcomes reported after the panel has closed.
enum OverlayNotice: Equatable {
    /// Persists until replaced or closed; its ✕ reports `onNoticeCancel`.
    case running(modeName: String)
    case copied
    case message(title: String, detail: String?)
    /// Its action button reports `onFailureAction` (`.close` just dismisses).
    case failure(OverlayFailure)

    /// Seconds before the pill dismisses itself; nil keeps it up.
    var duration: TimeInterval? {
        switch self {
        case .running: return nil
        case .copied: return 1.2
        case .message: return 2.5
        case .failure: return 10
        }
    }
}
