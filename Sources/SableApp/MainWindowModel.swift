import Combine
import Foundation
import SableCore

/// The utility window's three tabs, in segmented-control order. The order also
/// defines the ⌘1/⌘2/⌘3 menu shortcuts.
enum NavSection: String, CaseIterable, Identifiable {
    case modes
    case history
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .modes: return "Modes"
        case .history: return "History"
        case .settings: return "Settings"
        }
    }
}

extension Notification.Name {
    /// Main-menu request to show the utility window on a tab ("Settings… ⌘,",
    /// View ⌘1–⌘3). `object` is the `NavSection.rawValue`. `AppDelegate` posts
    /// it, then asks the coordinator to show the window; `MainWindowController`
    /// applies it to its model. A notification keeps the menu independent of the
    /// coordinator, which owns the window privately.
    ///
    /// Delivery is synchronous and unbuffered, so the tab switch relies on the
    /// controller's observer already existing. It does: `AppCoordinator` creates
    /// `MainWindowController` eagerly and keeps it for the app's lifetime. If the
    /// controller were ever created lazily, the first menu request would lose
    /// its tab.
    static let sableShowSection = Notification.Name("sable.showSection")
}

enum PermissionKind {
    case accessibility
    case screenRecording
}

/// Connection work the user started from Settings and that is still running.
/// The UI sets it optimistically when the button is pressed, for instant feedback.
/// The interaction owner resets it to `.idle` when the operation ends.
/// `connectionStatus` stays authoritative for who is signed in.
enum ConnectionActivity: Equatable {
    case idle
    case signingIn
    case disconnecting
}

/// The latest connection problem worth showing in Settings. Messages are
/// user-facing and nonsecret: never tokens, authorization URLs or raw response
/// bodies. Cleared when the next connection operation starts.
enum ConnectionIssue: Equatable {
    /// Sign-in ended without a verified account. The previous account, if any,
    /// is still active.
    case signInFailed(String)
    /// Local credentials were cleared, but ChatGPT didn't confirm revocation.
    /// The user can disconnect Sable in ChatGPT settings.
    case remoteSignOutUnconfirmed
    case disconnectFailed(String)
}

/// Loading state of one provider's model catalog, in server order. Only direct
/// providers have catalogs; legacy CLI models keep using `modelOptions(for:)`.
enum ModelCatalogState: Equatable {
    case idle
    case loading
    case loaded([GenerationModel])
    case failed(String)
}

/// Nonsecret state of one key-based provider's protected API key (OpenRouter,
/// OpenCode). The key itself is never loaded into the UI.
struct APIKeyState: Equatable {
    /// Whether the provider's protected key file exists.
    var isSaved = false
    /// Nonsecret message from the last failed save or removal.
    var issue: String?
}

/// Observable backing store for the SwiftUI window. `settings` is the live,
/// editable source of truth — edits anywhere in the UI mutate it and are
/// auto-saved (debounced) through `onSaveSettings`. `AppCoordinator` owns the
/// action callbacks and pushes records / permission state in.
///
/// Connection, catalog and API-key state follow the same push model. Views
/// call the action helpers at the bottom of this type, which fire the
/// synchronous `on…` callbacks. The coordinator runs the async work and
/// publishes nonsecret results back on the main actor. Secrets never live here:
/// a new API key exists only in the entry view's local state until
/// `submitAPIKey` hands it to `onSaveAPIKey`.
@MainActor
final class MainWindowModel: ObservableObject {
    @Published var section: NavSection = .modes
    @Published var settings: SableSettings
    @Published var records: [RunRecord] = []
    @Published var selectedRecordID: RunRecord.ID?
    @Published var accessibilityOK = false
    @Published var screenRecordingOK = false
    @Published var currentRun = "Idle"
    @Published var settingsURL: URL?
    /// Live Codex models from `codex debug models`; nil until detected (or if the
    /// CLI is unavailable), in which case the static fallback is used.
    @Published var detectedCodexModels: [RuntimeModelOption]?

    /// Nonsecret ChatGPT connection snapshot, re-read by the coordinator after
    /// every connection operation (the connection contract has no observation).
    @Published var connectionStatus = ConnectionStatus()
    @Published var connectionActivity: ConnectionActivity = .idle
    @Published var connectionIssue: ConnectionIssue?
    /// Per-provider model catalogs. Read through `modelCatalog(for:)`.
    @Published var modelCatalogs: [GenerationProvider: ModelCatalogState] = [:]
    /// Per-provider API key state. Read through `apiKey(for:)`.
    @Published var apiKeys: [GenerationProvider: APIKeyState] = [:]
    /// Set when the app started on defaults because the settings file could
    /// not be read. Shown at the top of Settings so that state is never
    /// mistaken for the user's own configuration. It says what has become of
    /// that file, so the coordinator refreshes it after every save attempt.
    @Published var settingsNotice: String?
    /// True for the whole session after such a launch. The OpenCode
    /// confirmation reads it: the copy it would otherwise promise is of a
    /// readable settings file, and this session may not have one.
    @Published var startedOnUnreadableSettings = false
    /// Why the last settings save failed, or nil once a save has succeeded.
    /// The failed change is already undone on screen (`settingsSaveFailed`), so
    /// this is the only trace of it: a banner on every tab and the full text in
    /// Settings.
    @Published var settingsSaveIssue: String?
    /// Raised by the coordinator after the first sign-in that enables ChatGPT plan
    /// usage. The window shows the "You're using your ChatGPT plan" sheet while
    /// it's true, and its "Got it" button clears it. The coordinator owns the
    /// persisted once-ever flag; the view keeps no record of its own.
    @Published var showsChatGPTWelcome = false
    /// A one-shot request to show one mode's own provider and model, raised by
    /// a failure's "Choose model" when that mode overrides the app-wide choice.
    /// `ModesPane` selects the mode and clears the request. The mode's editor
    /// then shows the override because it opens "Provider & model" expanded for
    /// any mode that has one.
    @Published var modeModelReveal: UUID?

    /// Model options to show for a harness: live Codex list when present, else the
    /// static catalog. Always includes the mode's current model so the picker
    /// never renders blank for a value the catalog doesn't list.
    func modelOptions(for runtime: RuntimeID, current: String) -> [RuntimeModelOption] {
        var options = (runtime == .codex ? detectedCodexModels : nil) ?? RuntimeDefinitions.models(for: runtime)
        if current != "default", !options.contains(where: { $0.id == current }) {
            options.append(RuntimeModelOption(id: current, label: current))
        }
        return options
    }

    var onSaveSettings: ((SableSettings) -> Void)?
    var onRunMode: ((UUID) -> Void)?
    var onClearHistory: (() -> Void)?
    var onCopyOutput: ((RunRecord) -> Void)?
    var onRefreshPermissions: (() -> Void)?
    var onOpenSystemSettings: ((PermissionKind) -> Void)?

    /// "Continue with ChatGPT". The coordinator opens the system browser through
    /// the connection's injected opener. Signing in never replaces the active
    /// account until the new identity is verified.
    var onConnectChatGPT: (() -> Void)?
    /// Cancels an in-flight sign-in. The active account is untouched.
    var onCancelChatGPTSignIn: (() -> Void)?
    var onDisconnectChatGPT: (() -> Void)?
    /// Reloads one direct provider's catalog after invalidating its cache.
    var onRefreshModels: ((GenerationProvider) -> Void)?
    /// Hands a newly entered key to that provider's protected storage. The view
    /// clears its local field immediately; success shows up in `apiKeys`.
    var onSaveAPIKey: ((GenerationProvider, ConnectionSecret) -> Void)?
    var onRemoveAPIKey: ((GenerationProvider) -> Void)?

    private var cancellables = Set<AnyCancellable>()

    init(settings: SableSettings = .standard) {
        self.settings = settings
        attachAutoSave()
    }

    /// Auto-saves shortly after the last edit, matching the inline-settings feel
    /// of the reference app rather than a modal Save button. `dropFirst` skips the
    /// current value so merely (re)subscribing never triggers a write.
    private func attachAutoSave() {
        cancellables.removeAll()
        $settings
            .dropFirst()
            .debounce(for: .seconds(0.4), scheduler: RunLoop.main)
            .sink { [weak self] settings in self?.onSaveSettings?(settings) }
            .store(in: &cancellables)
    }

    /// Where the settings file is copied before OpenCode is first written to
    /// it, or nil when this session cannot promise that copy. The store copies
    /// only a file it can read. After a launch on an unreadable file there may
    /// be none, and that file has its own `settings.unreadable-…` copy.
    var preOpenCodeCopyURL: URL? {
        guard !startedOnUnreadableSettings, let settingsURL else { return nil }
        return SableSettingsStore(url: settingsURL).preOpenCodeCopyURL
    }

    func modelCatalog(for provider: GenerationProvider) -> ModelCatalogState {
        modelCatalogs[provider] ?? .idle
    }

    func apiKey(for provider: GenerationProvider) -> APIKeyState {
        apiKeys[provider] ?? APIKeyState()
    }

    var selectedRecord: RunRecord? {
        guard let selectedRecordID, let match = records.first(where: { $0.id == selectedRecordID }) else {
            return records.first
        }
        return match
    }

    /// Replaces history while preserving the user's selection when that run still
    /// exists, otherwise falling back to the newest run.
    func setRecords(_ records: [RunRecord]) {
        self.records = records
        if selectedRecordID == nil || !records.contains(where: { $0.id == selectedRecordID }) {
            selectedRecordID = records.first?.id
        }
    }

    /// Applies externally-loaded settings without retriggering a save: detaching
    /// first, then reattaching after assignment (the new subscription's
    /// `dropFirst` swallows the just-set value).
    func applyLoadedSettings(_ settings: SableSettings) {
        cancellables.removeAll()
        self.settings = settings
        attachAutoSave()
    }

    /// A save failed. Puts the editable settings back to `saved`, the last ones
    /// the file holds, so the window never shows a provider, model or mode edit
    /// that is not in effect. Applying them does not trigger another save.
    func settingsSaveFailed(revertingTo saved: SableSettings, issue: String) {
        applyLoadedSettings(saved)
        settingsSaveIssue = issue
    }

    /// Resolve the row's ID against the current list. Modes can move or disappear
    /// between rendering Settings and pressing the button.
    func useAppDefault(forMode id: UUID) {
        guard let index = settings.modes.firstIndex(where: { $0.id == id }) else { return }
        ModeProviderChoice.inherit.apply(to: &settings.modes[index])
    }

    func revealModel(ofMode id: UUID) {
        section = .modes
        modeModelReveal = id
    }

    func copySelectedOutput() {
        guard let record = selectedRecord else { return }
        onCopyOutput?(record)
    }

    // MARK: - Connection actions
    //
    // Views call these instead of the raw callbacks. Each one does the optimistic
    // bookkeeping the contract assigns to the UI, then hands off. The coordinator
    // resets `connectionActivity` to `.idle`, re-reads `connectionStatus` and sets
    // `connectionIssue` when the async work ends.

    /// Continue with ChatGPT, and also Enable usage sharing, Reconnect and Try
    /// again: each is a fresh sign-in that requests plan scopes. It never touches
    /// `settings.generation`, so a failed sign-in can't switch the provider.
    ///
    /// Adopting ChatGPT app-wide (D3) is the coordinator's call, made from the
    /// connection state *before* this sign-in. It applies only when the user
    /// started from a genuinely signed-out state (Continue, the invite, or Try
    /// again while still signed out). Reconnect and Enable usage sharing renew an
    /// existing registration and must keep the user's explicit provider and model.
    /// The view doesn't pass intent; that pre-sign-in state is enough.
    func connectChatGPT() {
        connectionIssue = nil
        connectionActivity = .signingIn
        onConnectChatGPT?()
    }

    func cancelChatGPTSignIn() {
        onCancelChatGPTSignIn?()
    }

    func disconnectChatGPT() {
        connectionIssue = nil
        connectionActivity = .disconnecting
        onDisconnectChatGPT?()
    }

    /// Hands a newly typed API key to `provider`'s protected storage. Returns
    /// false, and does nothing, when the trimmed draft is empty. The caller owns
    /// the draft and must clear it after a true return; the key is never stored
    /// here.
    @discardableResult
    func submitAPIKey(_ draft: String, for provider: GenerationProvider) -> Bool {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        apiKeys[provider, default: APIKeyState()].issue = nil
        onSaveAPIKey?(provider, ConnectionSecret(key))
        return true
    }

    func removeAPIKey(for provider: GenerationProvider) {
        apiKeys[provider, default: APIKeyState()].issue = nil
        onRemoveAPIKey?(provider)
    }

    /// Asks for a catalog the window hasn't loaded yet. Explicit refreshes call
    /// `onRefreshModels` directly, because that also invalidates the cache.
    func requestModelCatalogIfNeeded(_ provider: GenerationProvider) {
        guard modelCatalog(for: provider) == .idle else { return }
        onRefreshModels?(provider)
    }
}
