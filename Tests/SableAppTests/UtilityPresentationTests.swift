import SableCore
@testable import SableApp
import XCTest

/// Headless checks for the utility window's state rules: connection
/// precedence, provider/model namespaces, legacy-field preservation, and the
/// routing of connection and key actions through `MainWindowModel`.
@MainActor
final class UtilityPresentationTests: XCTestCase {
    private let account = ConnectionAccount(id: "reg-1", displayName: "Ada", email: "ada@example.com")

    // MARK: Connection

    func testConnectionPhasesFollowReportedStatus() {
        XCTAssertEqual(phase(ConnectionStatus()), .signedOut)
        XCTAssertEqual(phase(ConnectionStatus(activeAccount: account, planUsageEnabled: true)), .connected)
        XCTAssertEqual(phase(ConnectionStatus(activeAccount: account, planUsageEnabled: false)), .usageSharingOff)
        // Terminal invalidation clears the active account but must not read as
        // a plain signed-out state.
        XCTAssertEqual(phase(ConnectionStatus(activeAccount: nil, needsReconnect: true)), .reconnectRequired)
        XCTAssertEqual(phase(ConnectionStatus(isSigningIn: true)), .signingIn)
    }

    func testOnlyPlanEnabledConnectionCanChooseModel() {
        let connected = presentation(ConnectionStatus(activeAccount: account, planUsageEnabled: true))
        let identityOnly = presentation(ConnectionStatus(activeAccount: account, planUsageEnabled: false))
        XCTAssertTrue(connected.canChooseModel)
        XCTAssertFalse(identityOnly.canChooseModel)
        XCTAssertFalse(presentation(ConnectionStatus()).canChooseModel)
    }

    func testReplacementSignInKeepsActiveAccountVisible() {
        let state = presentation(
            ConnectionStatus(activeAccount: account, planUsageEnabled: true),
            activity: .signingIn
        )
        XCTAssertEqual(state.phase, .signingIn)
        XCTAssertEqual(state.account, account)
        XCTAssertFalse(state.canChooseModel)
    }

    func testDisconnectingTakesPrecedenceOverSignIn() {
        let state = presentation(ConnectionStatus(activeAccount: account, isSigningIn: true), activity: .disconnecting)
        XCTAssertEqual(state.phase, .disconnecting)
    }

    func testFailedSignInPreservesWhateverStatusReports() {
        let failure = ConnectionIssue.signInFailed("ChatGPT sign-in was declined.")

        let withPrevious = presentation(
            ConnectionStatus(activeAccount: account, planUsageEnabled: true),
            issue: failure
        )
        XCTAssertEqual(withPrevious.phase, .connected)
        XCTAssertEqual(withPrevious.account, account)
        XCTAssertEqual(withPrevious.notice, .signInFailed("ChatGPT sign-in was declined."))

        let firstAttempt = presentation(ConnectionStatus(), issue: failure)
        XCTAssertEqual(firstAttempt.phase, .signedOut)
        XCTAssertEqual(firstAttempt.notice, .signInFailed("ChatGPT sign-in was declined."))
    }

    func testUnconfirmedRemoteSignOutIsSignedOutWithNotice() {
        let state = presentation(ConnectionStatus(), issue: .remoteSignOutUnconfirmed)
        XCTAssertEqual(state.phase, .signedOut)
        XCTAssertEqual(state.notice, .remoteSignOutUnconfirmed)
    }

    // MARK: Providers and models

    func testChangingProviderResetsModelNamespace() {
        let chatGPT = GenerationSelection(provider: .chatGPT, model: "gpt-account-slug")
        XCTAssertEqual(chatGPT.selectingProvider(.openRouter), GenerationSelection(provider: .openRouter))
        XCTAssertEqual(chatGPT.selectingProvider(.legacyCLI), GenerationSelection(provider: .legacyCLI))
        XCTAssertEqual(chatGPT.selectingProvider(.chatGPT), chatGPT)
    }

    func testModelMenuKeepsServerOrderAndAStoredSlugTheListOmits() {
        let catalog = ModelCatalogState.loaded([
            GenerationModel(id: "b-model", displayName: "B"),
            GenerationModel(id: "a-model", displayName: "A"),
        ])

        let listed = ModelMenuEntry.entries(catalog: catalog, selected: "a-model")
        XCTAssertEqual(listed.map(\.slug), [nil, "b-model", "a-model"])
        XCTAssertEqual(listed.map(\.title), ["Automatic", "B", "A"])

        let missing = ModelMenuEntry.entries(catalog: catalog, selected: "retired-model")
        // Sable only knows the list omits it; the provider may still serve it.
        XCTAssertEqual(missing.last, ModelMenuEntry(slug: "retired-model", title: "retired-model (not listed)"))
        XCTAssertEqual(missing.count, 4)
    }

    func testModelMenuDoesNotJudgeAvailabilityBeforeCatalogLoads() {
        for catalog in [ModelCatalogState.idle, .loading, .failed("offline")] {
            let entries = ModelMenuEntry.entries(catalog: catalog, selected: "stored", defaultTitle: "Account default")
            XCTAssertEqual(entries, [
                ModelMenuEntry(slug: nil, title: "Account default"),
                ModelMenuEntry(slug: "stored", title: "stored"),
            ])
        }
    }

    // MARK: Per-mode override

    func testDirectOverrideNeverUsesOrClearsLegacyModel() {
        var mode = SableMode(name: "Fix", instruction: "Fix it", runtimeID: .codex, model: "sonnet")

        ModeProviderChoice.provider(.chatGPT).apply(to: &mode)
        XCTAssertEqual(mode.generation, GenerationSelection(provider: .chatGPT))
        XCTAssertEqual(mode.runtimeID, .codex)
        XCTAssertEqual(mode.model, "sonnet")

        mode.generation?.model = "gpt-account-slug"
        ModeProviderChoice.provider(.chatGPT).apply(to: &mode)
        XCTAssertEqual(mode.generation?.model, "gpt-account-slug", "re-picking the same provider keeps its model")

        ModeProviderChoice.provider(.legacyCLI).apply(to: &mode)
        XCTAssertEqual(mode.generation, GenerationSelection(provider: .legacyCLI))
        XCTAssertEqual(mode.model, "sonnet")

        ModeProviderChoice.inherit.apply(to: &mode)
        XCTAssertNil(mode.generation)
        XCTAssertEqual(ModeProviderChoice(mode), .inherit)
        XCTAssertEqual(mode.runtimeID, .codex)
        XCTAssertEqual(mode.model, "sonnet")
    }

    func testSettingsListsExplicitOverridesEvenWhenTheyMatchTheAppDefault() {
        let selection = GenerationSelection(provider: .chatGPT, model: "gpt-6-luna")
        let sameAsDefault = SableMode(name: "Rewrite", instruction: "", generation: selection)
        let otherPin = SableMode(name: "", instruction: "", generation: .init(provider: .openCode, model: "other-slug"))
        let settings = SableSettings(
            modes: [sameAsDefault, SableMode(name: "Inherits", instruction: ""), otherPin],
            generation: selection
        )
        let rows = settings.modes.compactMap(ModeOverrideRow.init)
        XCTAssertEqual(rows.map(\.id), [sameAsDefault.id, otherPin.id])
        XCTAssertEqual(rows.map(\.name), ["Rewrite", "Untitled mode"])
        XCTAssertEqual(rows.map(\.providerAndModel), ["ChatGPT · gpt-6-luna", "OpenCode · other-slug"])
    }

    func testOverrideRowsDescribeEachProvidersModelChoice() {
        func detail(_ provider: GenerationProvider, model: String? = nil) -> String? {
            let mode = SableMode(name: "Rewrite", instruction: "", runtimeID: .codex, model: "cli-slug",
                                 generation: .init(provider: provider, model: model))
            return ModeOverrideRow(mode)?.providerAndModel
        }
        XCTAssertEqual(detail(.chatGPT), "ChatGPT · Automatic")
        XCTAssertEqual(detail(.openCode), "OpenCode · No model selected")
        XCTAssertEqual(detail(.openRouter), "OpenRouter · \(DirectGenerationModelCatalog.defaultOpenRouterModel)")
        XCTAssertEqual(detail(.openRouter, model: "vendor/model"), "OpenRouter · vendor/model")
        XCTAssertEqual(detail(.legacyCLI, model: "ignored-direct-slug"), "Codex CLI · cli-slug")

        let cliDefault = SableMode(name: "Rewrite", instruction: "", generation: .init(provider: .legacyCLI))
        XCTAssertEqual(ModeOverrideRow(cliDefault)?.providerAndModel, "Claude Code · Default (CLI config)")
    }

    func testChooseModelOnAModeOpensModesAndRequestsThatMode() {
        let model = MainWindowModel()
        model.section = .settings
        let id = UUID()
        model.revealModel(ofMode: id)
        XCTAssertEqual(model.section, .modes)
        XCTAssertEqual(model.modeModelReveal, id)
    }

    func testFailureDiagnosticLineKeepsOnlyIdentifiers() {
        let rejection = RunFailureDiagnostic(kind: "providerFailure", status: 400, code: "subscription_sharing_unsupported_capability",
                                             parameter: "model", requestID: "req_1", model: "gpt-5.6-terra")
        XCTAssertEqual(rejection.summaryLine,
                       "HTTP 400 · subscription_sharing_unsupported_capability · field model · sent gpt-5.6-terra · request req_1")
        let unlisted = RunFailureDiagnostic(kind: "providerFailure", status: 404, model: "retired", modelListed: false)
        XCTAssertEqual(unlisted.summaryLine, "HTTP 404 · sent retired · not in the model list")
        XCTAssertEqual(RunFailureDiagnostic(kind: "interrupted").summaryLine, "interrupted")
    }

    // MARK: Model actions

    func testAPIKeyIsTrimmedHandedToItsOwnProviderAndNotRetained() {
        let model = MainWindowModel()
        model.apiKeys[.openRouter] = APIKeyState(issue: "Previous failure")
        model.apiKeys[.openCode] = APIKeyState(issue: "Other provider's failure")
        var received: [String] = []
        model.onSaveAPIKey = { provider, key in received.append("\(provider.rawValue):\(key.rawValue)") }

        XCTAssertFalse(model.submitAPIKey("  \n", for: .openRouter))
        XCTAssertEqual(received, [])
        XCTAssertEqual(model.apiKey(for: .openRouter).issue, "Previous failure")

        XCTAssertTrue(model.submitAPIKey("  sk-or-test\n", for: .openRouter))
        XCTAssertTrue(model.submitAPIKey("oc_sk_test ", for: .openCode))
        XCTAssertEqual(received, ["openRouter:sk-or-test", "openCode:oc_sk_test"])
        XCTAssertNil(model.apiKey(for: .openRouter).issue)
        XCTAssertFalse(model.apiKey(for: .openRouter).isSaved, "only the coordinator reports a saved key")
        XCTAssertFalse(model.apiKey(for: .openCode).isSaved)
    }

    func testRemovingAKeyNamesItsProviderAndLeavesTheOtherAlone() {
        let model = MainWindowModel()
        model.apiKeys[.openRouter] = APIKeyState(isSaved: true, issue: "Earlier failure")
        model.apiKeys[.openCode] = APIKeyState(isSaved: true, issue: "Kept")
        var removed: [GenerationProvider] = []
        model.onRemoveAPIKey = { removed.append($0) }

        model.removeAPIKey(for: .openRouter)
        XCTAssertEqual(removed, [.openRouter])
        XCTAssertNil(model.apiKey(for: .openRouter).issue)
        XCTAssertEqual(model.apiKey(for: .openCode), APIKeyState(isSaved: true, issue: "Kept"))
    }

    // MARK: OpenCode

    func testOpenCodeIsAnExplicitChoiceThatResetsTheModel() {
        XCTAssertEqual(GenerationProvider.settingsOrder, [.chatGPT, .openRouter, .openCode, .legacyCLI])
        XCTAssertEqual(GenerationProvider.openCode.settingsTitle, "OpenCode")
        XCTAssertEqual(GenerationProvider.openCode.shortTitle, "OpenCode")

        // A ChatGPT slug means nothing to OpenCode, and the reverse.
        let chatGPT = GenerationSelection(provider: .chatGPT, model: "gpt-6-luna")
        XCTAssertEqual(chatGPT.selectingProvider(.openCode), GenerationSelection(provider: .openCode))
        let openCode = GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5")
        XCTAssertEqual(openCode.selectingProvider(.chatGPT), GenerationSelection(provider: .chatGPT))
        XCTAssertEqual(openCode.selectingProvider(.openCode), openCode)

        // A mode's override keeps its CLI harness and alias for a later return.
        var mode = SableMode(name: "Email", instruction: "", runtimeID: .codex, model: "gpt-5.5")
        ModeProviderChoice.provider(.openCode).apply(to: &mode)
        XCTAssertEqual(mode.generation, GenerationSelection(provider: .openCode))
        XCTAssertEqual(mode.runtimeID, .codex)
        XCTAssertEqual(mode.model, "gpt-5.5")
    }

    /// OpenCode has no automatic model, so the row that stores none asks for a
    /// choice, and a stored slug the list omits stays selected.
    func testOpenCodeModelMenuAsksForAChoiceAndKeepsAnUnlistedSlug() {
        let catalog = ModelCatalogState.loaded([GenerationModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5")])
        XCTAssertEqual(ModelMenuEntry.entries(catalog: catalog, selected: nil, defaultTitle: "Choose a model…"), [
            ModelMenuEntry(slug: nil, title: "Choose a model…"),
            ModelMenuEntry(slug: "claude-sonnet-5-5", title: "Claude Sonnet 5.5"),
        ])
        XCTAssertEqual(ModelMenuEntry.entries(catalog: catalog, selected: "retired", defaultTitle: "Choose a model…").last,
                       ModelMenuEntry(slug: "retired", title: "retired (not listed)"))
    }

    /// The downgrade risk is stated once: before OpenCode is first written to
    /// settings, whether app-wide or on a mode. After that the file already
    /// names it, so choosing it again adds nothing to disclose.
    func testOpenCodeIsDisclosedOnlyBeforeItsFirstUse() {
        func settings(appWide: GenerationProvider, mode: GenerationProvider?) -> SableSettings {
            SableSettings(modes: [SableMode(name: "Email", instruction: "", generation: mode.map { GenerationSelection(provider: $0) })],
                          generation: GenerationSelection(provider: appWide))
        }
        let untouched = settings(appWide: .chatGPT, mode: .openRouter)
        XCTAssertTrue(OpenCodeDisclosure.isNeeded(choosing: .openCode, in: untouched))
        XCTAssertFalse(OpenCodeDisclosure.isNeeded(choosing: .openRouter, in: untouched))
        XCTAssertFalse(OpenCodeDisclosure.isNeeded(choosing: .openCode, in: settings(appWide: .openCode, mode: nil)))
        XCTAssertFalse(OpenCodeDisclosure.isNeeded(choosing: .openCode, in: settings(appWide: .chatGPT, mode: .openCode)))
    }

    /// The dialog states the downgrade risk for both files an older version
    /// reads, and promises the settings copy only when one will be made.
    func testOpenCodeDisclosureNamesHistoryAndPromisesOnlyACopyThatWillExist() {
        let copy = URL(fileURLWithPath: "/tmp/fixture-home/.config/sable/settings.before-opencode.json")
        let promised = OpenCodeDisclosure.message(copy: copy)
        XCTAssertTrue(promised.contains("overwrite your modes"), promised)
        XCTAssertTrue(promised.contains("history that holds an OpenCode run"), promised)
        XCTAssertTrue(promised.contains("shows an empty history and records no new runs"), promised)
        XCTAssertTrue(promised.contains("/tmp/fixture-home/.config/sable/settings.before-opencode.json"), promised)

        let unpromised = OpenCodeDisclosure.message(copy: nil)
        XCTAssertTrue(unpromised.contains("overwrite your modes"), unpromised)
        XCTAssertTrue(unpromised.contains("history that holds an OpenCode run"), unpromised)
        XCTAssertFalse(unpromised.contains("copy"), unpromised)
        XCTAssertFalse(unpromised.contains("before-opencode"), unpromised)

        // A session that started on an unreadable settings file has no readable
        // file to copy, so the window does not offer the promise.
        let model = MainWindowModel()
        model.settingsURL = URL(fileURLWithPath: "/tmp/fixture-home/.config/sable/settings.json")
        XCTAssertEqual(model.preOpenCodeCopyURL, copy)
        model.startedOnUnreadableSettings = true
        XCTAssertNil(model.preOpenCodeCopyURL)
    }

    /// A failed save puts the window back to the settings still in effect and
    /// says why. The revert itself must not start another save.
    func testAFailedSaveRevertsTheWindowAndExplainsWithoutSavingAgain() async throws {
        let saved = SableSettings(modes: [SableMode(name: "Fix Grammar", instruction: "")],
                                  generation: GenerationSelection(provider: .chatGPT, model: "gpt-6-luna"))
        let model = MainWindowModel()
        model.applyLoadedSettings(saved)
        var saveRequests: [SableSettings] = []
        model.onSaveSettings = { saveRequests.append($0) }

        // The optimistic edits the user sees before the save is attempted.
        model.settings.generation = GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5")
        model.settings.modes[0].name = "Renamed"
        model.settingsSaveFailed(revertingTo: saved, issue: "Sable couldn't keep a copy of your settings.")

        XCTAssertEqual(model.settings, saved)
        XCTAssertEqual(model.settings.generation.provider, .chatGPT)
        XCTAssertEqual(model.settingsSaveIssue, "Sable couldn't keep a copy of your settings.")
        // Longer than the autosave debounce: neither the undone edit nor the
        // revert reaches the save callback.
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(saveRequests.isEmpty, "\(saveRequests.count) unexpected save(s)")
    }

    /// A mode can use a key-based provider the app-wide choice does not. Its
    /// key row must still appear in Settings.
    func testSettingsOffersKeysForProvidersOnlyModesUse() {
        func settings(appWide: GenerationProvider, modes: [GenerationProvider?]) -> SableSettings {
            SableSettings(modes: modes.map { SableMode(name: "Mode", instruction: "", generation: $0.map { GenerationSelection(provider: $0) }) },
                          generation: GenerationSelection(provider: appWide))
        }
        XCTAssertEqual(settings(appWide: .chatGPT, modes: [nil]).keyProvidersUsedOnlyByModes, [])
        XCTAssertEqual(settings(appWide: .chatGPT, modes: [.openCode, .openRouter, .chatGPT]).keyProvidersUsedOnlyByModes, [.openRouter, .openCode])
        // The app-wide provider's key already sits beside its model.
        XCTAssertEqual(settings(appWide: .openCode, modes: [.openCode, nil]).keyProvidersUsedOnlyByModes, [])
    }

    func testConnectStartsSignInWithoutSwitchingProvider() {
        let model = MainWindowModel()
        model.connectionIssue = .signInFailed("Earlier failure")
        var connects = 0
        model.onConnectChatGPT = { connects += 1 }

        model.connectChatGPT()

        XCTAssertEqual(connects, 1)
        XCTAssertEqual(model.connectionActivity, .signingIn)
        XCTAssertNil(model.connectionIssue)
        XCTAssertEqual(model.settings.generation.provider, .legacyCLI)
    }

    func testDisconnectAndCancelRouteToCallbacks() {
        let model = MainWindowModel()
        var calls: [String] = []
        model.onDisconnectChatGPT = { calls.append("disconnect") }
        model.onCancelChatGPTSignIn = { calls.append("cancel") }

        model.cancelChatGPTSignIn()
        model.disconnectChatGPT()

        XCTAssertEqual(calls, ["cancel", "disconnect"])
        XCTAssertEqual(model.connectionActivity, .disconnecting)
    }

    func testCatalogIsRequestedOnlyWhileUnloaded() {
        let model = MainWindowModel()
        var requests: [GenerationProvider] = []
        model.onRefreshModels = { requests.append($0) }

        model.requestModelCatalogIfNeeded(.chatGPT)
        model.modelCatalogs[.chatGPT] = .loading
        model.requestModelCatalogIfNeeded(.chatGPT)
        model.modelCatalogs[.chatGPT] = .failed("offline")
        model.requestModelCatalogIfNeeded(.chatGPT)

        XCTAssertEqual(requests, [.chatGPT], "loading and failed catalogs wait for an explicit refresh")
    }

    // MARK: Helpers

    private func presentation(
        _ status: ConnectionStatus,
        activity: ConnectionActivity = .idle,
        issue: ConnectionIssue? = nil
    ) -> ChatGPTConnectionPresentation {
        ChatGPTConnectionPresentation(status: status, activity: activity, issue: issue)
    }

    private func phase(_ status: ConnectionStatus) -> ChatGPTConnectionPresentation.Phase {
        presentation(status).phase
    }
}
