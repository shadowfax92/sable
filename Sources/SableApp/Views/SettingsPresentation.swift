import Foundation
import SableCore

// Pure view-state derivations for the Settings and Modes tabs. They hold the
// rules that are easy to get subtly wrong (connection precedence, provider/model
// namespaces, legacy-field preservation), so they're kept out of SwiftUI bodies
// and tested headlessly.

// MARK: - ChatGPT connection

/// What the ChatGPT section shows, derived from the state the coordinator pushes
/// into `MainWindowModel`. Never invents states the connection didn't report: a
/// failed sign-in leaves `phase` wherever `connectionStatus` says it is (signed
/// out, or still connected with the previous account) and only adds a notice.
struct ChatGPTConnectionPresentation: Equatable {
    enum Phase: Equatable {
        /// No account. Shows "Continue with ChatGPT".
        case signedOut
        /// A sign-in is waiting on the browser. A previous account, if any,
        /// stays active until the new identity is verified.
        case signingIn
        case disconnecting
        /// Signed in with plan scopes. Shows "Using ChatGPT plan · Manage usage".
        case connected
        /// Identity-only consent: signed in, but generation can't use the plan.
        case usageSharingOff
        /// The refresh grant was invalidated; the user has to sign in again.
        case reconnectRequired
    }

    enum Notice: Equatable {
        case signInFailed(String)
        case remoteSignOutUnconfirmed
        case disconnectFailed(String)
    }

    let phase: Phase
    let account: ConnectionAccount?
    let notice: Notice?

    init(status: ConnectionStatus, activity: ConnectionActivity, issue: ConnectionIssue?) {
        account = status.activeAccount
        // In-flight work wins: the UI sets `activity` before the coordinator has
        // re-read status, and `isSigningIn` covers a sign-in started elsewhere.
        if activity == .disconnecting {
            phase = .disconnecting
        } else if activity == .signingIn || status.isSigningIn {
            phase = .signingIn
        } else if status.needsReconnect {
            // Checked before the account: terminal invalidation clears the
            // active account but keeps the registration to reconnect.
            phase = .reconnectRequired
        } else if status.activeAccount == nil {
            phase = .signedOut
        } else if !status.planUsageEnabled {
            phase = .usageSharingOff
        } else {
            phase = .connected
        }

        switch issue {
        case .signInFailed(let message): notice = .signInFailed(message)
        case .remoteSignOutUnconfirmed: notice = .remoteSignOutUnconfirmed
        case .disconnectFailed(let message): notice = .disconnectFailed(message)
        case nil: notice = nil
        }
    }

    /// Only a plan-enabled connection can actually generate with ChatGPT, so
    /// the model menu is enabled only then.
    var canChooseModel: Bool { phase == .connected }
}

// MARK: - Providers and models

extension GenerationProvider {
    /// Settings menu order. Direct providers first; CLI harnesses are advanced.
    static let settingsOrder: [GenerationProvider] = [.chatGPT, .openRouter, .openCode, .legacyCLI]

    var settingsTitle: String {
        self == .legacyCLI ? "Claude Code or Codex CLI" : displayName
    }

    /// Compact label for history metadata.
    var shortTitle: String { displayName }

    /// Providers that authenticate with a pasted API key kept in Sable's
    /// protected store, in menu order.
    static let keyBased: [GenerationProvider] = [.openRouter, .openCode]

    /// The shape of the provider's keys, as a hint in the empty key field.
    var keyPlaceholder: String {
        self == .openCode ? "oc_sk_…" : "sk-or-…"
    }
}

extension SableSettings {
    /// Key-based providers that only a mode's override uses. Settings shows the
    /// app-wide provider's key beside its model; without these extra rows a
    /// mode could select a provider whose key has nowhere to be entered.
    var keyProvidersUsedOnlyByModes: [GenerationProvider] {
        GenerationProvider.keyBased.filter { $0 != generation.provider && uses($0) }
    }
}

/// What the user is told before OpenCode is first written to settings.
///
/// Settings and history store the provider by name, and releases from before
/// OpenCode support cannot decode a file that names it. For settings they
/// start on defaults and overwrite the file, and every custom mode in it, on
/// the next edit. For history they show nothing and record nothing, leaving
/// the file alone unless the user clears it. This build cannot change that, so
/// the choice is confirmed once, with the risk and the backup stated. After
/// that the file already names OpenCode and choosing it again adds no risk, so
/// the question is not repeated.
enum OpenCodeDisclosure {
    static let title = "Use OpenCode for rewrites?"
    static let confirm = "Use OpenCode"

    /// `copy` is where the settings file will be copied before OpenCode is
    /// written to it, or nil when no such copy will be made. The sentence
    /// promising it is left out then, so the dialog never promises a file
    /// that will not exist.
    static func message(copy: URL?) -> String {
        var text = "OpenCode bills each rewrite to your OpenCode balance. "
            + "Versions of Sable from before OpenCode support can't read settings that use OpenCode, "
            + "or history that holds an OpenCode run. "
            + "If you go back to one, it starts with default settings and can overwrite your modes. "
            + "It also shows an empty history and records no new runs; "
            + "the history file stays intact unless you clear history there."
        if let copy {
            text += " Sable first keeps a copy of your current settings at \((copy.path as NSString).abbreviatingWithTildeInPath)."
        }
        return text
    }

    static func isNeeded(choosing provider: GenerationProvider, in settings: SableSettings) -> Bool {
        provider == .openCode && !settings.uses(.openCode)
    }
}

extension GenerationSelection {
    /// The selection after the user explicitly picks `provider`. Model slugs
    /// belong to one provider's namespace (a ChatGPT slug is meaningless to
    /// OpenRouter), so a real change resets the model to that provider's default
    /// instead of carrying a slug across. Re-picking the same provider is a no-op.
    func selectingProvider(_ provider: GenerationProvider) -> GenerationSelection {
        provider == self.provider ? self : GenerationSelection(provider: provider)
    }
}

/// One row of a direct provider's model menu. A nil `slug` stores
/// `GenerationSelection.model == nil`, which lets the provider resolve its own
/// default (for ChatGPT, the first visible catalog model).
struct ModelMenuEntry: Equatable, Identifiable {
    let slug: String?
    let title: String

    var id: String { slug ?? "" }

    /// Menu rows for a catalog and the stored slug, in server order. A stored
    /// slug the loaded catalog doesn't list stays selected, marked "(not
    /// listed)", and is never switched. The mark states only what Sable knows:
    /// the provider's list is advisory and the provider may still serve the
    /// model, so generation sends it. While the catalog isn't loaded there is
    /// nothing to compare against, so no suffix.
    static func entries(
        catalog: ModelCatalogState,
        selected: String?,
        defaultTitle: String = "Automatic"
    ) -> [ModelMenuEntry] {
        var entries = [ModelMenuEntry(slug: nil, title: defaultTitle)]
        var listed: [GenerationModel] = []
        if case .loaded(let models) = catalog { listed = models }
        entries += listed.map { ModelMenuEntry(slug: $0.id, title: $0.displayName) }

        if let selected, !listed.contains(where: { $0.id == selected }) {
            let isLoaded: Bool
            if case .loaded = catalog { isLoaded = true } else { isLoaded = false }
            entries.append(ModelMenuEntry(slug: selected, title: isLoaded ? "\(selected) (not listed)" : selected))
        }
        return entries
    }
}

// MARK: - Per-mode provider override

/// One Settings row per mode with an explicit generation override. Settings shows
/// the app default, but a rewrite in this mode uses its own provider and model.
/// A pin that matches today's default still applies when the default changes.
struct ModeOverrideRow: Identifiable {
    let id: UUID
    let name: String
    let providerAndModel: String

    init?(_ mode: SableMode) {
        guard let selection = mode.generation else { return nil }
        id = mode.id
        name = mode.name.isEmpty ? "Untitled mode" : mode.name

        var provider = selection.provider.displayName
        let model: String
        let explicitModel = selection.model.flatMap { $0.isEmpty ? nil : $0 }
        switch selection.provider {
        case .chatGPT:
            model = explicitModel ?? "Automatic"
        case .openCode:
            model = explicitModel ?? "No model selected"
        case .openRouter:
            let slug = selection.model ?? DirectGenerationModelCatalog.defaultOpenRouterModel
            model = slug.isEmpty ? "No model selected" : slug
        case .legacyCLI:
            // The process invocation takes its harness and model from the
            // mode itself. GenerationSelection.model belongs to direct providers.
            provider = RuntimeDefinitions.definition(for: mode.runtimeID).displayName
            let cliModel = mode.model.trimmingCharacters(in: .whitespacesAndNewlines)
            model = cliModel.isEmpty || cliModel.lowercased() == RuntimeDefinitions.defaultModel.id
                ? RuntimeDefinitions.defaultModel.label : cliModel
        }
        providerAndModel = "\(provider) · \(model)"
    }
}

/// Provider edits from Settings and Modes share this rule. Inheritance is
/// stored as `nil` so each rewrite resolves the current app default.
enum ModeProviderChoice: Hashable {
    case inherit
    case provider(GenerationProvider)

    init(_ mode: SableMode) {
        self = mode.generation.map { .provider($0.provider) } ?? .inherit
    }

    /// Applies the choice to `mode.generation` only. The legacy `runtimeID` and
    /// `model` are never read or cleared here: a direct provider must not use a
    /// CLI alias like "sonnet" as its model, and switching back to the CLI has
    /// to find the user's harness and model where they left them.
    func apply(to mode: inout SableMode) {
        switch self {
        case .inherit:
            mode.generation = nil
        case .provider(let provider):
            if mode.generation?.provider != provider {
                mode.generation = GenerationSelection(provider: provider)
            }
        }
    }
}
