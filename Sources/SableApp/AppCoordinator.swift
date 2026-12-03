import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import SableCore

/// Binds the UI to one interaction owner and shared provider services. Views emit
/// intent; generation IDs, credential operations and final delivery stay here or
/// behind injected core seams. Nothing starts OAuth until the user asks.
@MainActor
final class AppCoordinator {
    /// The only path to the settings file. See `settings` and `saveSettings`.
    private let persistence = SettingsPersistence()
    private let historyStore = RunHistoryStore()
    private let hotkeys = HotkeyService()
    private let mainWindow = MainWindowController()
    private let overlay = OverlayPanelController()
    private let selectionCapture = SelectionCapture()
    private let connection: any ChatGPTConnecting
    /// One protected key store per key-based provider. Each store owns its own
    /// file, so a provider is only ever handed its own key.
    private let keyStores: [GenerationProvider: any APIKeyStore]
    private let catalog: DirectGenerationModelCatalog
    private let generation: any TextGenerating
    /// The settings in effect: the last ones read from or written to disk.
    /// Rewrites, hotkeys and startup checks read these, never the window's
    /// editable copy, which can hold a change that has not been saved yet or
    /// that failed to save. What runs is always what the file holds.
    private var settings: SableSettings { persistence.saved }
    private var records: [RunRecord] = []
    /// The current interaction's mode, as resolved from the saved settings by
    /// `begin`, `switchMode` or `runActive`. It is presentation state for the
    /// overlay. A request never trusts it: `runActive` resolves its id again.
    private var activeMode: SableMode?
    private var entry: RewriteEntry = .picker
    private var selectedText = ""
    private var usesPill = false
    private var retryInput: String?
    private var lastInput = ""
    /// Routing of the run in flight or just failed. A failure names its model
    /// and opens the tab that stores it from this, so it is kept until the next
    /// interaction begins rather than cleared when the run ends.
    private var runRoute: RunRoute?
    private var allowsStartupWindow = true
    private var connectionTask: Task<Void, Never>?
    /// Key writes are serialized per provider; see `saveAPIKey`.
    private var keyTasks: [GenerationProvider: Task<Void, Never>] = [:]
    private var startupTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var catalogTasks: [GenerationProvider: Task<Void, Never>] = [:]
    private var catalogRevisions: [GenerationProvider: UUID] = [:]
    private var connectionRevision = UUID()
    private var keyRevisions: [GenerationProvider: UUID] = [:]
    private var providerChoiceRevision = UUID()
    private var settingsSubscription: AnyCancellable?

    init(connection: any ChatGPTConnecting = ChatGPTConnection(),
         openRouterKeyStore: any APIKeyStore = FileAPIKeyStore(file: \.openRouterKey),
         openCodeKeyStore: any APIKeyStore = FileAPIKeyStore(file: \.openCodeKey)) {
        self.connection = connection
        keyStores = [.openRouter: openRouterKeyStore, .openCode: openCodeKeyStore]
        // Settings and every adapter share one catalog, so a list loaded for a
        // picker is the same one a rewrite resolves or explains a failure from.
        let sharedCatalog = DirectGenerationModelCatalog(connection: connection, keyStore: openRouterKeyStore,
                                                         openCodeKeyStore: openCodeKeyStore)
        catalog = sharedCatalog
        generation = GenerationService(
            chatGPT: ChatGPTGenerationAdapter(connection: connection, catalog: sharedCatalog),
            openRouter: OpenRouterGenerationAdapter(keyStore: openRouterKeyStore, catalog: sharedCatalog),
            openCode: OpenCodeGenerationAdapter(keyStore: openCodeKeyStore, catalog: sharedCatalog)
        )
    }

    /// Lazy construction wires effects without creating another framework around
    /// the coordinator. Core tests replace every native closure with a fake.
    private lazy var interaction: RewriteInteraction = {
        let capture = selectionCapture
        let owner = RewriteInteraction(
            generation: generation,
            capture: { source in
                // Ordering out a reused key panel needs one actor turn before AX
                // reads the source. The source is checked again before fallback.
                await Task.yield()
                do { return try await capture.capture(isSourceCurrent: source.isFrontmost).text }
                catch SableError.noSelectedText { return "" }
            },
            screenshot: {
                let directory = try RunTempDirectory()
                do {
                    try ScreenshotCapture().capture(to: directory.screenshotURL)
                    return InteractionAttachment(path: directory.screenshotURL.path) { try? directory.delete() }
                } catch {
                    try? directory.delete()
                    throw error
                }
            },
            writeClipboard: { ClipboardWriter().write($0) },
            clipboardRevision: { NSPasteboard.general.changeCount }
        )
        owner.onEvent = { [weak self] in self?.handle($0) }
        owner.onRecord = { [weak self] in self?.persistAndDisplay($0) }
        owner.onClose = { [weak self] id in
            guard let self else { return }
            overlay.close(interactionID: id)
            overlay.closeNotice(interactionID: id)
        }
        return owner
    }()

    func start() {
        try? RunTempDirectory.deleteStaleRuns()
        let hasSettings = FileManager.default.fileExists(atPath: persistence.settingsURL.path)
        // A file this build cannot read is copied aside before the defaults that
        // stand in for it can be autosaved over it.
        let loaded = persistence.load()
        records = (try? historyStore.load()) ?? []
        let model = mainWindow.model
        model.applyLoadedSettings(settings)
        model.settingsURL = persistence.settingsURL
        model.startedOnUnreadableSettings = loaded.isFallback
        model.settingsNotice = persistence.unreadableFileNotice
        // Only genuinely new installs default to the now-concrete direct path.
        // Existing files retain their provider, custom modes, IDs and CLI values.
        if !hasSettings {
            var firstRun = settings
            firstRun.generation = GenerationSelection(provider: .chatGPT)
            // load() seeds stable mode IDs on disk using the compatibility
            // default. Persist this deliberate first-install provider choice too.
            if saveSettings(firstRun) { model.applyLoadedSettings(firstRun) }
        }
        model.setRecords(records)
        model.onSaveSettings = { [weak self] in self?.saveSettings($0) }
        model.onClearHistory = { [weak self] in self?.clearHistory() }
        model.onCopyOutput = { [weak self] in self?.copyOutput(from: $0) }
        model.onRefreshPermissions = { [weak self] in self?.refreshPermissions() }
        model.onOpenSystemSettings = { [weak self] in self?.openSystemSettings($0) }
        model.onRunMode = { [weak self] in self?.triggerMode(id: $0) }
        model.onConnectChatGPT = { [weak self] in self?.connectChatGPT() }
        model.onCancelChatGPTSignIn = { [weak self] in self?.cancelChatGPTSignIn() }
        model.onDisconnectChatGPT = { [weak self] in self?.disconnectChatGPT() }
        model.onRefreshModels = { [weak self] in self?.refreshModels($0) }
        model.onSaveAPIKey = { [weak self] provider, key in self?.saveAPIKey(key, for: provider) }
        model.onRemoveAPIKey = { [weak self] provider in self?.saveAPIKey(nil, for: provider) }
        // Observe provider intent immediately, before the UI's debounced disk
        // save. A sign-in completion must not overwrite a newer provider choice.
        settingsSubscription = model.$settings.map(\.generation).removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.providerChoiceRevision = UUID() }

        overlay.model.onSubmit = { [weak self] input in
            guard let self, overlay.currentInteractionID == interaction.interactionID else { return }
            runActive(input: input)
        }
        overlay.model.onCancel = { [weak self] in
            guard let self, overlay.currentInteractionID == interaction.interactionID else { return }
            cancelActive()
        }
        overlay.model.onPickMode = { [weak self] id in
            guard let self, overlay.currentInteractionID == interaction.interactionID else { return }
            switchMode(to: id)
        }
        overlay.model.onShowPicker = { [weak self] in
            guard let self, overlay.currentInteractionID == interaction.interactionID else { return }
            activeMode = nil
            overlay.showPicker()
        }
        overlay.model.onNoticeCancel = { [weak self] id in
            guard let self, interaction.interactionID == id else { return }
            cancelActive()
        }
        overlay.model.onFailureAction = { [weak self] action, id in self?.handleFailureAction(action, id: id) }
        overlay.model.onReviewDelivery = { [weak self] delivery in
            let action: InteractionAction
            switch delivery.action {
            case .copy: action = .copy
            case .paste: action = .paste
            case .discard: action = .discard
            }
            self?.interaction.deliver(id: delivery.interactionID, action: action, text: delivery.text)
        }
        hotkeys.onOpenPopup = { [weak self] in self?.openPopup() }
        hotkeys.onTriggerMode = { [weak self] in self?.triggerMode(id: $0) }
        hotkeys.syncModeHotkeys(settings.modes)
        hotkeys.seedDefaultsIfNeeded()
        refreshPermissions()
        if settings.generation.provider == .legacyCLI { detectCodexModels() }
        let revision = connectionRevision
        let initialKeyRevisions = keyRevisions
        startupTask = Task { [weak self] in
            guard let self else { return }
            let status = await connection.status()
            guard !Task.isCancelled else { return }
            if connectionRevision == revision { model.connectionStatus = status }
            for (provider, store) in keyStores {
                // Only whether a key exists is read here, never the key.
                let isSaved = (try? await store.hasKey()) ?? false
                guard !Task.isCancelled else { return }
                // A save or removal made meanwhile already published newer state.
                if keyRevisions[provider] == initialKeyRevisions[provider] {
                    model.apiKeys[provider, default: APIKeyState()].isSaved = isSaved
                }
            }
            // Routine startup stays quiet once setup is complete. No browser or
            // permission prompt is part of loading a saved connection.
            let provider = settings.generation.provider
            let connected: Bool
            switch provider {
            case .chatGPT: connected = status.planUsageEnabled && !status.needsReconnect
            case .openRouter, .openCode: connected = model.apiKey(for: provider).isSaved
            case .legacyCLI: connected = true
            }
            // Running on stand-in defaults is never quiet: the notice in
            // Settings is the only thing telling the user their modes are not
            // gone, only unread.
            if allowsStartupWindow, !model.accessibilityOK || !connected || loaded.isFallback {
                showMainWindow()
                model.section = .settings
            }
        }
    }

    func stop() {
        interaction.cancel(restoreFocus: false)
        startupTask?.cancel()
        statusTask?.cancel()
        connectionRevision = UUID()
        connectionTask?.cancel()
        for task in keyTasks.values { task.cancel() }
        for task in catalogTasks.values { task.cancel() }
    }

    func showMainWindow() {
        allowsStartupWindow = false
        refreshPermissions()
        refreshConnectionStatus()
        mainWindow.show()
    }

    private func openPopup() {
        if overlay.isVisible, overlay.model.phase == .picking || overlay.model.phase == .input {
            cancelActive()
            return
        }
        begin(.picker)
    }

    private func triggerMode(id: UUID) {
        begin(.mode(id))
    }

    /// A rewrite reads the saved settings, and the window saves 0.4 s after the
    /// last edit. Saving a pending edit before a rewrite starts means a hotkey
    /// pressed right after a change runs on that change. If the edit cannot be
    /// saved it is undone and the rewrite runs on the previous settings, with
    /// the failure shown. Either way the rewrite uses what the file holds.
    /// `begin` is the only caller: one flush per rewrite start.
    private func savePendingSettingsEdits() {
        let edited = mainWindow.model.settings
        if edited != settings { saveSettings(edited) }
    }

    /// Starts every rewrite: the picker shortcut, a mode's shortcut and Try
    /// again. The entry names a mode by id, and the mode is looked up here,
    /// after pending edits are saved. That order is what makes Try again use a
    /// provider or model the user changed after the run failed, instead of the
    /// mode as it was when that run started.
    private func begin(_ entry: RewriteEntry, retryInput: String? = nil) {
        allowsStartupWindow = false
        savePendingSettingsEdits()
        let target = entry.target(in: settings)
        guard target != .deletedMode else { return stopForDeletedMode() }
        // Capture identity before dismissing the old panel or presenting Sable.
        let source = NativeInteractionDelivery.captureSource()
        interaction.cancel(restoreFocus: false, finalText: overlay.model.reviewSession?.state.text)
        overlay.close()
        self.entry = entry
        self.retryInput = retryInput
        lastInput = retryInput ?? ""
        usesPill = false
        if case let .mode(mode) = target { activeMode = mode }
        else { activeMode = nil }
        selectedText = ""
        runRoute = nil
        guard ensureAccessibility() else {
            showMainWindow(); mainWindow.model.section = .settings
            return
        }
        interaction.begin(source: source)
    }

    private func handle(_ event: InteractionEvent) {
        switch event {
        case let .captured(id, text, _):
            selectedText = text
            let current = settings
            switch entry {
            case .picker:
                overlay.presentPicker(selectedText: text, modes: current.modes,
                                      initialModeID: current.defaultMode?.id, interactionID: id)
            case .mode:
                // Resolved from the saved settings by `begin`, moments ago.
                guard let mode = activeMode else { return }
                usesPill = !mode.requiresInput && current.resultHandling(for: mode) == .quickCopy
                if !mode.requiresInput && text.isEmpty {
                    overlay.showNotice(.message(title: "No text selected", detail: "Select text, then try again."), interactionID: id)
                    return
                }
                if !usesPill {
                    overlay.present(mode: mode, selectedText: text, modes: current.modes, interactionID: id)
                }
                if let retryInput { runActive(input: retryInput); self.retryInput = nil }
                else if !mode.requiresInput { runActive(input: "") }
            }
        case let .running(id):
            if usesPill { overlay.showNotice(.running(modeName: activeMode?.name ?? "Rewrite"), interactionID: id) }
            else { overlay.showRunning(interactionID: id) }
            updateStatus("Rewriting")
        case let .review(id, text, source):
            overlay.showReview(result: text, target: ReviewTarget(sourceAppName: source.name, canPasteBack: source.canPasteBack), interactionID: id)
            updateStatus("Review")
        case let .copied(id, notice):
            if let notice { overlay.showNotice(.message(title: notice == "Pasted" ? "Pasted" : "Copied only", detail: notice == "Pasted" ? nil : notice), interactionID: id) }
            else { overlay.showNotice(.copied, interactionID: id) }
            updateStatus(notice ?? "Copied")
        case let .failed(id, error):
            if runRoute?.provider == .chatGPT { refreshConnectionStatus() }
            guard let failure = OverlayFailure.classify(error, route: runRoute) else { return }
            if usesPill || overlay.currentInteractionID != id { overlay.showNotice(.failure(failure), interactionID: id) }
            else { overlay.showFailure(failure, interactionID: id) }
            updateStatus("Failed")
        }
    }

    private func switchMode(to id: UUID) {
        guard overlay.model.phase == .picking || overlay.model.phase == .input,
              let mode = settings.mode(withID: id) else { return }
        activeMode = mode
        overlay.model.configure(mode: mode, selectedText: selectedText, modes: settings.modes)
        if !mode.requiresInput { runActive(input: "") }
    }

    /// Sends the request. The overlay can wait on an instruction for as long
    /// as the user likes, and the mode can be edited or deleted meanwhile, so
    /// the mode is resolved by id against the saved settings once more here.
    /// This is the one place a request starts, which makes "a rewrite uses the
    /// mode as saved" hold for the hotkey, the picker and Try again alike.
    private func runActive(input: String) {
        guard let id = interaction.interactionID, let active = activeMode else { return }
        guard case let .mode(mode) = RewriteEntry.mode(active.id).target(in: settings) else {
            return stopForDeletedMode()
        }
        activeMode = mode
        guard mode.requiresInput || !selectedText.isEmpty else {
            overlay.showNotice(.message(title: "No text selected", detail: "Select text, then try again."), interactionID: id)
            return
        }
        lastInput = input
        runRoute = RunRoute(mode: mode, settings: settings)
        interaction.run(id: id, mode: mode, settings: settings, input: input)
    }

    private func cancelActive() {
        interaction.cancel(finalText: overlay.model.reviewSession?.state.text)
        activeMode = nil
        updateStatus("Idle")
    }

    /// The mode a rewrite was about to use has been deleted. Ends whatever is
    /// open and says so. No request is sent. The notice is shown after the
    /// cancel and belongs to no interaction, so closing that interaction does
    /// not take the notice down with it.
    private func stopForDeletedMode() {
        cancelActive()
        overlay.showNotice(.message(title: "That mode was deleted", detail: "Nothing was sent."), interactionID: nil)
    }

    private func handleFailureAction(_ action: OverlayFailure.Action, id: UUID) {
        guard interaction.interactionID == id else { return }
        switch action {
        case .retry:
            // By id, with the failed run's input. `begin` looks the mode up
            // again, so the retry runs it as saved now.
            if let activeMode { begin(.mode(activeMode.id), retryInput: lastInput) }
            else { begin(entry) }
        case .openSettings:
            interaction.cancel(restoreFocus: false)
            showMainWindow()
            mainWindow.model.section = .settings
        case .chooseModel:
            // A mode that stores its own model ignores the app-wide one, so
            // Settings would be the wrong tab for it. Read the route before
            // anything can start a new interaction and reset it.
            let overridingMode = runRoute?.overridingModeID
            interaction.cancel(restoreFocus: false)
            showMainWindow()
            if let overridingMode { mainWindow.model.revealModel(ofMode: overridingMode) }
            else { mainWindow.model.section = .settings }
        case .manageUsage:
            interaction.cancel(restoreFocus: false)
            if let url = URL(string: "https://chatgpt.com/settings/usage") { NSWorkspace.shared.open(url) }
        case .close:
            cancelActive()
        }
    }

    // MARK: Connection actions

    /// Token refresh can invalidate a connection during generation. Re-read its
    /// public status when a failure or Settings opening exposes that change;
    /// this never initiates sign-in or loads a secret into the view model.
    private func refreshConnectionStatus() {
        statusTask?.cancel()
        let revision = connectionRevision
        statusTask = Task { [weak self] in
            guard let self else { return }
            let status = await connection.status()
            guard connectionRevision == revision, !Task.isCancelled else { return }
            let previous = mainWindow.model.connectionStatus
            mainWindow.model.connectionStatus = status
            if previous.activeAccount?.id != status.activeAccount?.id || previous.planUsageEnabled != status.planUsageEnabled {
                invalidateCatalog(.chatGPT)
                await catalog.invalidate(provider: .chatGPT)
            }
        }
    }

    private func connectChatGPT() {
        let predecessor = connectionTask
        predecessor?.cancel()
        let revision = UUID()
        connectionRevision = revision
        let choice = providerChoiceRevision
        mainWindow.model.connectionActivity = .signingIn
        mainWindow.model.connectionIssue = nil
        connectionTask = Task { [weak self] in
            // Drain the previous lifecycle operation before beginning another.
            // A late cancel/disconnect must never reach a newer sign-in.
            await predecessor?.value
            guard let self, connectionRevision == revision, !Task.isCancelled else { return }
            do {
                let startingStatus = await connection.status()
                guard connectionRevision == revision, !Task.isCancelled else { return }
                let intent = ChatGPTSignInIntent(startingStatus: startingStatus)
                try await connection.signIn { url in
                    guard NSWorkspace.shared.open(url) else { throw ConnectionError.browserOpenFailed }
                }
                guard connectionRevision == revision, !Task.isCancelled else { return }
                let status = await connection.status()
                guard connectionRevision == revision, !Task.isCancelled else { return }
                mainWindow.model.connectionStatus = status
                if status.planUsageEnabled, !status.needsReconnect {
                    var updated = mainWindow.model.settings
                    let selection = intent.selection(after: status, current: updated.generation,
                                                     providerChoiceUnchanged: providerChoiceRevision == choice)
                    if selection != updated.generation {
                        updated.generation = selection
                        // The window shows ChatGPT only once the file holds
                        // it. A failed save leaves the previous provider in
                        // effect and on screen, with the reason.
                        if saveSettings(updated) { mainWindow.model.applyLoadedSettings(updated) }
                    }
                    if !UserDefaults.standard.bool(forKey: "sable.didShowChatGPTWelcome") {
                        mainWindow.model.showsChatGPTWelcome = true
                        UserDefaults.standard.set(true, forKey: "sable.didShowChatGPTWelcome")
                    }
                }
                mainWindow.model.connectionActivity = .idle
                refreshModels(.chatGPT)
            } catch {
                guard connectionRevision == revision, !Task.isCancelled else { return }
                let status = await connection.status()
                guard connectionRevision == revision, !Task.isCancelled else { return }
                mainWindow.model.connectionStatus = status
                mainWindow.model.connectionActivity = .idle
                if !(error is CancellationError) {
                    mainWindow.model.connectionIssue = .signInFailed(Self.connectionMessage(error))
                }
            }
        }
    }

    private func cancelChatGPTSignIn() {
        let predecessor = connectionTask
        predecessor?.cancel()
        let revision = UUID()
        connectionRevision = revision
        connectionTask = Task { [weak self] in
            await predecessor?.value
            guard let self, connectionRevision == revision, !Task.isCancelled else { return }
            await connection.cancelSignIn()
            guard connectionRevision == revision, !Task.isCancelled else { return }
            let status = await connection.status()
            guard connectionRevision == revision, !Task.isCancelled else { return }
            mainWindow.model.connectionStatus = status
            mainWindow.model.connectionActivity = .idle
        }
    }

    private func disconnectChatGPT() {
        let predecessor = connectionTask
        predecessor?.cancel()
        let revision = UUID()
        connectionRevision = revision
        invalidateCatalog(.chatGPT)
        mainWindow.model.connectionActivity = .disconnecting
        mainWindow.model.connectionIssue = nil
        connectionTask = Task { [weak self] in
            await predecessor?.value
            guard let self, connectionRevision == revision, !Task.isCancelled else { return }
            var issue: ConnectionIssue?
            do { try await connection.disconnect() }
            catch ConnectionError.remoteRevocationUnconfirmed { issue = .remoteSignOutUnconfirmed }
            catch { issue = .disconnectFailed(Self.connectionMessage(error)) }
            guard connectionRevision == revision, !Task.isCancelled else { return }
            let status = await connection.status()
            guard connectionRevision == revision, !Task.isCancelled else { return }
            mainWindow.model.connectionStatus = status
            mainWindow.model.connectionActivity = .idle
            mainWindow.model.connectionIssue = issue
            await catalog.invalidate(provider: .chatGPT)
        }
    }

    /// Saves (or, with nil, removes) one key-based provider's API key. The
    /// secret goes from the entry field straight to that provider's protected
    /// store and is never published back; the window model only learns whether
    /// a key exists.
    private func saveAPIKey(_ secret: ConnectionSecret?, for provider: GenerationProvider) {
        guard let store = keyStores[provider] else { return }
        let predecessor = keyTasks[provider]
        let revision = UUID()
        keyRevisions[provider] = revision
        // A different key can see a different model list.
        invalidateCatalog(provider)
        mainWindow.model.apiKeys[provider, default: APIKeyState()].issue = nil
        // Serialize writes instead of canceling an actor write after it began.
        // The latest action always wins on disk, and only it publishes UI state.
        keyTasks[provider] = Task { [weak self] in
            await predecessor?.value
            guard let self, keyRevisions[provider] == revision, !Task.isCancelled else { return }
            do {
                if let secret { try await store.saveKey(secret) }
                else { try await store.removeKey() }
                guard keyRevisions[provider] == revision, !Task.isCancelled else { return }
                let isSaved = try await store.hasKey()
                guard keyRevisions[provider] == revision, !Task.isCancelled else { return }
                mainWindow.model.apiKeys[provider, default: APIKeyState()].isSaved = isSaved
                await catalog.invalidate(provider: provider)
            } catch {
                guard keyRevisions[provider] == revision, !Task.isCancelled else { return }
                mainWindow.model.apiKeys[provider, default: APIKeyState()].issue =
                    "Could not update the protected \(provider.displayName) key. Check ~/.config/sable permissions and try again."
            }
        }
    }

    private func invalidateCatalog(_ provider: GenerationProvider) {
        catalogTasks[provider]?.cancel()
        catalogRevisions[provider] = UUID()
        mainWindow.model.modelCatalogs[provider] = .idle
    }

    private func refreshModels(_ provider: GenerationProvider) {
        guard provider != .legacyCLI else { return }
        invalidateCatalog(provider)
        let revision = UUID()
        catalogRevisions[provider] = revision
        mainWindow.model.modelCatalogs[provider] = .loading
        catalogTasks[provider] = Task { [weak self] in
            guard let self else { return }
            await catalog.invalidate(provider: provider)
            guard catalogRevisions[provider] == revision, !Task.isCancelled else { return }
            do {
                let models = try await catalog.models(for: provider)
                guard catalogRevisions[provider] == revision, !Task.isCancelled else { return }
                mainWindow.model.modelCatalogs[provider] = .loaded(models)
            } catch {
                guard catalogRevisions[provider] == revision, !Task.isCancelled else { return }
                mainWindow.model.modelCatalogs[provider] = .failed(error.localizedDescription)
            }
        }
    }

    private static func connectionMessage(_ error: Error) -> String {
        (error as? ConnectionError)?.localizedDescription ?? "ChatGPT connection failed. Try again from Settings."
    }

    // MARK: Persistence and permissions

    private func persistAndDisplay(_ record: RunRecord) {
        records = (try? historyStore.upsert(record)) ?? RunHistoryStore.upserting(record, into: records, maxRecords: 50)
        mainWindow.model.setRecords(records)
    }

    private func clearHistory() {
        try? historyStore.clear()
        records = []
        mainWindow.model.setRecords([])
        updateStatus("History cleared")
    }

    private func copyOutput(from record: RunRecord) {
        guard let output = record.outputText, !output.isEmpty else { return }
        if ClipboardWriter().write(output) != nil { updateStatus("Copied") }
        else { updateStatus("Could not write the clipboard. The output is still in History.") }
    }

    /// Every settings write the app makes once it has loaded goes through
    /// here: the window's autosave, the provider adopted after a ChatGPT
    /// sign-in, and the first-install default.
    ///
    /// New settings take effect only after the write succeeds. On failure the
    /// previous settings stay in effect, mode shortcuts stay as they were, the
    /// window is put back to what the file holds, and the reason is shown on
    /// every tab.
    /// Without the last two steps the window would show a provider the file
    /// never received, and lose it without a word at the next launch.
    @discardableResult
    private func saveSettings(_ newSettings: SableSettings) -> Bool {
        let previous = settings
        // A save attempt can change what became of a file that was unreadable
        // at launch (kept, moved away, repaired), so its notice is refreshed
        // whichever way the attempt ends.
        defer { mainWindow.model.settingsNotice = persistence.unreadableFileNotice }
        do {
            try persistence.save(newSettings)
        } catch {
            // A mode added by the change that just failed is taken back with it.
            hotkeys.releaseShortcuts(ofModesIn: newSettings.modes, missingFrom: previous.modes)
            mainWindow.model.settingsSaveFailed(revertingTo: previous, issue: error.localizedDescription)
            return false
        }
        mainWindow.model.settingsSaveIssue = nil
        hotkeys.syncModeHotkeys(newSettings.modes)
        hotkeys.releaseShortcuts(ofModesIn: previous.modes, missingFrom: newSettings.modes)
        if newSettings.runtimePaths.codexPath != previous.runtimePaths.codexPath,
           newSettings.generation.provider == .legacyCLI {
            detectCodexModels()
        }
        return true
    }

    private func detectCodexModels() {
        let command = settings.runtimePaths.command(for: .codex)
        Task { [weak self] in
            let models = await CodexModelCatalog.detect(command: command)
            guard let self, settings.runtimePaths.command(for: .codex) == command else { return }
            mainWindow.model.detectedCodexModels = models
        }
    }

    private func refreshPermissions() {
        mainWindow.model.accessibilityOK = AXIsProcessTrusted()
        mainWindow.model.screenRecordingOK = CGPreflightScreenCaptureAccess()
    }

    private func openSystemSettings(_ kind: PermissionKind) {
        let raw = kind == .accessibility
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        if let url = URL(string: raw) { NSWorkspace.shared.open(url) }
    }

    private func updateStatus(_ status: String) { mainWindow.model.currentRun = status }

    private func ensureAccessibility() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}
