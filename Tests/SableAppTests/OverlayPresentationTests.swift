import AppKit
@testable import SableApp
@testable import SableCore
import XCTest

final class OverlayKeyRouterTests: XCTestCase {
    private func key(_ code: UInt16, _ character: String? = nil, control: Bool = false, command: Bool = false)
        -> OverlayKeyRouter.Key {
        OverlayKeyRouter.Key(keyCode: code, character: character, control: control, command: command)
    }

    func testPickerMovesWithArrowsAndControlKeysAndPicksOnReturn() {
        let phase = OverlayModel.Phase.picking
        XCTAssertEqual(OverlayKeyRouter.action(for: key(125), in: phase), .moveNext)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(126), in: phase), .movePrevious)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(38, "j", control: true), in: phase), .moveNext)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(45, "n", control: true), in: phase), .moveNext)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(40, "k", control: true), in: phase), .movePrevious)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(35, "p", control: true), in: phase), .movePrevious)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(36), in: phase), .pick)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(76), in: phase), .pick)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(53), in: phase), .cancel)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(38, "j"), in: phase), .passThrough, "plain j types")
    }

    func testOtherPhases() {
        XCTAssertEqual(OverlayKeyRouter.action(for: key(53), in: .input), .back)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(36), in: .input), .passThrough)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(53), in: .thinking), .cancel)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(0, "a"), in: .thinking), .swallow)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(12, "q", command: true), in: .thinking), .passThrough)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(53), in: .done("x")), .closeLocally)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(36), in: .done("x")), .closeLocally)
        let failure = OverlayModel.Phase.failure(OverlayFailure(title: "t", message: "m", primaryAction: .retry))
        XCTAssertEqual(OverlayKeyRouter.action(for: key(36), in: failure), .primaryAction)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(53), in: failure), .cancel)
        XCTAssertEqual(OverlayKeyRouter.action(for: key(36), in: .error("legacy")), .primaryAction)
        for code: UInt16 in [53, 36, 125, 38] {
            XCTAssertEqual(OverlayKeyRouter.action(for: key(code), in: .review), .passThrough)
        }
    }
}

final class OverlayGeometryTests: XCTestCase {
    private let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)

    func testResizeKeepsTopEdgeAndCenter() {
        let current = NSRect(x: 386, y: 400, width: 648, height: 300)
        let origin = OverlayPanelController.anchoredOrigin(
            currentFrame: current, newSize: NSSize(width: 648, height: 480), in: visible
        )
        XCTAssertEqual(origin.x, 386)
        XCTAssertEqual(origin.y + 480, current.maxY)
    }

    func testGrowthPastBottomMovesUpButKeepsTopOnScreen() {
        let current = NSRect(x: 100, y: 50, width: 648, height: 200)
        let grown = OverlayPanelController.anchoredOrigin(
            currentFrame: current, newSize: NSSize(width: 648, height: 400), in: visible
        )
        XCTAssertEqual(grown.y, 8)

        let huge = OverlayPanelController.anchoredOrigin(
            currentFrame: current, newSize: NSSize(width: 648, height: 2000), in: visible
        )
        XCTAssertEqual(huge.y + 2000, visible.maxY - 8)
    }

    func testPillSitsTopCenter() {
        let origin = NoticePillController.pillOrigin(size: NSSize(width: 300, height: 68), in: visible)
        XCTAssertEqual(origin, NSPoint(x: 570, y: 832))
    }
}

final class OverlayFailureTests: XCTestCase {
    private func failure(_ provider: GenerationProvider, status: Int?, code: String?, requestID: String? = nil)
        -> GenerationError {
        var error: [String: Any] = [:]
        if let code { error["code"] = code }
        return .providerFailure(GenerationFailure(
            provider: provider, status: status, payload: ["error": error], requestID: requestID
        ))
    }

    func testUsageLimitUsesManageUsageWithChatGPTIdentityAndRequestID() throws {
        let result = try XCTUnwrap(OverlayFailure.classify(
            failure(.chatGPT, status: 429, code: "subscription_sharing_usage_limit_exceeded", requestID: "req_42")
        ))
        XCTAssertEqual(result.title, "ChatGPT usage limit reached")
        XCTAssertEqual(result.message, "Review your usage settings in ChatGPT.")
        XCTAssertEqual(result.primaryAction, .manageUsage)
        XCTAssertTrue(result.showsChatGPTIdentity)
        XCTAssertEqual(result.requestID, "req_42")
    }

    func testRecoveryActionsForTypedErrors() {
        XCTAssertEqual(OverlayFailure.classify(failure(.chatGPT, status: 401, code: nil))?.primaryAction, .openSettings)
        XCTAssertEqual(OverlayFailure.classify(failure(.chatGPT, status: 503, code: nil))?.primaryAction, .retry)
        XCTAssertEqual(OverlayFailure.classify(failure(.openRouter, status: 402, code: nil))?.title, "OpenRouter credits ran out")
        XCTAssertFalse(OverlayFailure.classify(failure(.openRouter, status: 429, code: nil))?.showsChatGPTIdentity ?? true)
        XCTAssertEqual(OverlayFailure.classify(GenerationError.missingOpenRouterKey)?.primaryAction, .openSettings)
        XCTAssertEqual(OverlayFailure.classify(GenerationError.emptyOutput)?.primaryAction, .retry)
        XCTAssertEqual(OverlayFailure.classify(GenerationError.networkUnavailable, route: RunRoute(provider: .chatGPT))?.showsChatGPTIdentity, true)
        XCTAssertEqual(OverlayFailure.classify(ConnectionError.planPermissionRequired)?.title, "You're signed in with ChatGPT")
        XCTAssertEqual(OverlayFailure.classify(ConnectionError.reauthenticationRequired)?.primaryAction, .openSettings)
        XCTAssertEqual(OverlayFailure.classify(ConnectionError.notConnected)?.title, "Connect your ChatGPT plan")
        XCTAssertEqual(OverlayFailure.classify(SableError.noSelectedText)?.primaryAction, .close)
        XCTAssertNil(OverlayFailure.classify(CancellationError()))
    }

    /// A model the local list lacks, an account with no listed models, and the
    /// provider rejecting an unrelated request option are three different
    /// problems with three different recoveries.
    func testUnrelatedModelAndRequestFailuresDoNotShareOneTitle() throws {
        let causes: [Error] = [
            GenerationError.modelUnavailable,
            GenerationError.noModels,
            GenerationError.providerFailure(GenerationFailure(
                provider: .chatGPT, status: 400,
                payload: ["error": ["code": "subscription_sharing_unsupported_capability", "param": "instructions"]],
                requestID: "req_fixture")),
        ]
        let titles = try causes.map { try XCTUnwrap(OverlayFailure.classify($0, route: RunRoute(provider: .chatGPT))).title }
        XCTAssertEqual(Set(titles).count, 3, "Each cause needs its own title: \(titles)")
    }

    // MARK: Model failures

    private let pinnedOnMode = RunRoute(provider: .chatGPT, model: "gpt-5.6-terra", modeName: "Fix Grammar",
                                        overridingModeID: UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    private let appDefault = RunRoute(provider: .chatGPT, model: "gpt-6-luna", modeName: "Email")

    private func chatGPTFailure(status: Int, error: [String: Any], sent model: String, listed: Bool? = nil) -> GenerationError {
        .providerFailure(GenerationFailure(provider: .chatGPT, status: status, payload: ["error": error], requestID: "req_fixture")
            .sending(model: model).noting(modelListed: listed))
    }

    /// The run's route decides both what the failure says and where its button
    /// leads: a mode's own model is not the one in Settings.
    func testModelRejectionNamesTheModelAndThePlaceThatStoresIt() throws {
        let onMode = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 400, error: ["code": "subscription_sharing_unsupported_capability", "param": "model"], sent: "gpt-5.6-terra"),
            route: pinnedOnMode))
        XCTAssertEqual(onMode.title, "ChatGPT didn't accept gpt-5.6-terra")
        XCTAssertEqual(onMode.message, "It's set on the Fix Grammar mode. Choose another model.")
        XCTAssertEqual(onMode.primaryAction, .chooseModel)
        XCTAssertEqual(onMode.requestID, "req_fixture")
        XCTAssertTrue(onMode.showsChatGPTIdentity)

        let inherited = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 404, error: ["code": "model_not_found"], sent: "gpt-6-luna"), route: appDefault))
        XCTAssertEqual(inherited.title, "ChatGPT didn't accept gpt-6-luna")
        XCTAssertEqual(inherited.message, "It's the default model in Settings. Choose another model.")
        XCTAssertEqual(inherited.primaryAction, .chooseModel)
    }

    func testRejectionOfAnAutomaticallyPickedModelNamesWhatWasSent() throws {
        let automatic = RunRoute(provider: .chatGPT, model: nil, modeName: "Email")
        let result = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 404, error: ["code": "model_not_found"], sent: "gpt-6-luna"), route: automatic))
        XCTAssertEqual(result.title, "ChatGPT didn't accept gpt-6-luna")
        XCTAssertEqual(result.message, "Sable picked it automatically. No model is set in Settings. Choose another model.")
    }

    /// A 400 or 404 that names no field is not a confirmed model rejection. It
    /// keeps the provider's own error and request ID. Only when the provider's
    /// list is known not to show the slug does the model become the suggestion.
    func testUnattributedRejectionIsNotPresentedAsAModelRejection() throws {
        let unlisted = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 400, error: ["message": "synthetic"], sent: "gpt-5.6-terra", listed: false), route: pinnedOnMode))
        XCTAssertEqual(unlisted.title, "ChatGPT rejected this request")
        XCTAssertEqual(unlisted.message, "ChatGPT rejected this request (HTTP 400). gpt-5.6-terra is not in ChatGPT's current model list, "
            + "which may be the cause. It's set on the Fix Grammar mode.")
        XCTAssertEqual(unlisted.primaryAction, .chooseModel)
        XCTAssertEqual(unlisted.requestID, "req_fixture")

        for listed in [true, nil] as [Bool?] {
            let plain = try XCTUnwrap(OverlayFailure.classify(
                chatGPTFailure(status: 400, error: ["message": "synthetic"], sent: "gpt-5.6-terra", listed: listed), route: pinnedOnMode))
            XCTAssertEqual(plain.title, "ChatGPT couldn't finish")
            XCTAssertEqual(plain.message, "ChatGPT rejected this request (HTTP 400).")
            XCTAssertEqual(plain.primaryAction, .retry)
            XCTAssertEqual(plain.requestID, "req_fixture")
        }
    }

    /// A ChatGPT code that states its own cause keeps its own title and action,
    /// even for a pinned model the list omits. `listed: false` is passed to
    /// show that list visibility cannot override it; the generation layer does
    /// not even look the list up for these codes.
    func testKnownChatGPTCodesKeepTheirOwnTitleAndActionWhateverTheListSays() throws {
        let cases: [(code: String, title: String, action: OverlayFailure.Action)] = [
            ("subscription_sharing_route_not_supported", "ChatGPT rejected this request", .close),
            ("subscription_sharing_invalid_user", "Reconnect to ChatGPT", .openSettings),
            ("subscription_sharing_user_not_eligible", "ChatGPT plan use isn't available", .openSettings),
            ("subscription_sharing_usage_limit_exceeded", "ChatGPT usage limit reached", .manageUsage),
            ("subscription_sharing_usage_unavailable", "Couldn't connect to ChatGPT", .retry),
            ("subscription_sharing_user_unavailable", "Couldn't connect to ChatGPT", .retry),
            ("chatpass_v2_scope_not_authorized", "ChatGPT plan permission wasn't accepted", .openSettings),
            ("chatpass_v2_invalid_authorization_context", "ChatGPT plan permission wasn't accepted", .openSettings),
        ]
        for item in cases {
            for listed in [false, nil] as [Bool?] {
                let result = try XCTUnwrap(OverlayFailure.classify(
                    chatGPTFailure(status: 400, error: ["code": item.code], sent: "gpt-5.6-terra", listed: listed), route: pinnedOnMode))
                XCTAssertEqual(result.title, item.title, item.code)
                XCTAssertEqual(result.primaryAction, item.action, item.code)
                XCTAssertNotEqual(result.primaryAction, .chooseModel, item.code)
                XCTAssertFalse(result.message.contains("model list"), result.message)
                XCTAssertEqual(result.requestID, "req_fixture")
            }
        }
        let route = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 400, error: ["code": "subscription_sharing_route_not_supported"], sent: "gpt-5.6-terra", listed: false),
            route: pinnedOnMode))
        XCTAssertEqual(route.message, "ChatGPT rejected this API route. Check the integration's Responses endpoint.")
    }

    /// `unsupported_capability` that names no field leaves the model a
    /// candidate. When the list omits the pinned model, the text and the button
    /// must agree: no advice to update Sable next to "Choose model".
    func testUnsupportedCapabilityWithoutAFieldSuggestsTheModelOnlyWhenUnlisted() throws {
        let error = ["code": "subscription_sharing_unsupported_capability"]
        let unlisted = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 400, error: error, sent: "gpt-5.6-terra", listed: false), route: pinnedOnMode))
        XCTAssertEqual(unlisted.title, "ChatGPT rejected this request")
        XCTAssertEqual(unlisted.message, "ChatGPT rejected an unsupported request option. gpt-5.6-terra is not in ChatGPT's current "
            + "model list, which may be the cause. It's set on the Fix Grammar mode.")
        XCTAssertEqual(unlisted.primaryAction, .chooseModel)
        XCTAssertFalse(unlisted.message.contains("Sable update"))

        for listed in [true, nil] as [Bool?] {
            let plain = try XCTUnwrap(OverlayFailure.classify(
                chatGPTFailure(status: 400, error: error, sent: "gpt-5.6-terra", listed: listed), route: pinnedOnMode))
            XCTAssertEqual(plain.title, "ChatGPT rejected this request")
            XCTAssertEqual(plain.message, "ChatGPT rejected an unsupported request option. Check for a Sable update.")
            XCTAssertEqual(plain.primaryAction, .close)
        }
    }

    func testRejectedRequestOptionIsNotBlamedOnTheModel() throws {
        let result = try XCTUnwrap(OverlayFailure.classify(
            chatGPTFailure(status: 400, error: ["code": "subscription_sharing_unsupported_capability", "param": "instructions"], sent: "gpt-5.6-terra"),
            route: pinnedOnMode))
        XCTAssertEqual(result.title, "ChatGPT rejected this request")
        XCTAssertTrue(result.message.contains("\"instructions\""), result.message)
        XCTAssertEqual(result.primaryAction, .close, "Neither a retry nor a model change can fix a rejected request field")
    }

    func testOpenRouterCatalogMissNamesTheSlugAndLeadsToIt() throws {
        let route = RunRoute(provider: .openRouter, model: "vendor/retired", modeName: "Email")
        let result = try XCTUnwrap(OverlayFailure.classify(GenerationError.modelUnavailable, route: route))
        XCTAssertEqual(result.title, "OpenRouter doesn't list vendor/retired")
        XCTAssertEqual(result.message, "It's the default model in Settings. Choose a model OpenRouter lists.")
        XCTAssertEqual(result.primaryAction, .chooseModel)
    }

    // MARK: OpenCode

    private func openCodeFailure(status: Int, type: String, listed: Bool? = nil) -> GenerationError {
        .providerFailure(GenerationFailure(provider: .openCode, status: status, payload: ["error": ["type": type, "message": "synthetic"]],
                                           requestID: "req_fixture").sending(model: "claude-sonnet-5-5").noting(modelListed: listed))
    }

    func testOpenCodeSetupFailuresLeadToTheKeyOrTheModel() throws {
        let key = try XCTUnwrap(OverlayFailure.classify(GenerationError.missingOpenCodeKey, route: RunRoute(provider: .openCode)))
        XCTAssertEqual(key.title, "Add your OpenCode key")
        XCTAssertEqual(key.primaryAction, .openSettings)
        XCTAssertFalse(key.showsChatGPTIdentity)

        let appWide = try XCTUnwrap(OverlayFailure.classify(GenerationError.missingOpenCodeModel,
                                                            route: RunRoute(provider: .openCode, modeName: "Email")))
        XCTAssertEqual(appWide.title, "Choose an OpenCode model")
        XCTAssertEqual(appWide.message, "Sable does not pick an OpenCode model for you. Choose one in Settings.")
        XCTAssertEqual(appWide.primaryAction, .chooseModel)

        let onMode = try XCTUnwrap(OverlayFailure.classify(
            GenerationError.missingOpenCodeModel,
            route: RunRoute(provider: .openCode, modeName: "Email", overridingModeID: UUID())))
        XCTAssertEqual(onMode.message, "Sable does not pick an OpenCode model for you. Choose one on the Email mode.")
    }

    func testOpenCodeProviderFailuresKeepTheirOwnTitlesAndRequestID() throws {
        let route = RunRoute(provider: .openCode, model: "claude-sonnet-5-5", modeName: "Email")
        let cases: [(status: Int, type: String, title: String, action: OverlayFailure.Action)] = [
            (401, "AuthError", "OpenCode rejected the key", .openSettings),
            (402, "CreditsError", "OpenCode balance ran out", .openSettings),
            (403, "AuthError", "OpenCode denied this request", .openSettings),
            (429, "RateLimitError", "OpenCode is rate limited", .retry),
            (500, "server_error", "OpenCode couldn't finish", .retry),
        ]
        for item in cases {
            let result = try XCTUnwrap(OverlayFailure.classify(openCodeFailure(status: item.status, type: item.type), route: route))
            XCTAssertEqual(result.title, item.title)
            XCTAssertEqual(result.primaryAction, item.action, item.title)
            XCTAssertEqual(result.requestID, "req_fixture")
            XCTAssertFalse(result.showsChatGPTIdentity)
            XCTAssertFalse(result.message.contains("synthetic"))
        }
    }

    /// OpenCode's answer for a slug it does not serve names no field. It is
    /// shown as a rejected request, and the model becomes the suggestion only
    /// because the list is known not to show it.
    func testOpenCodeUnattributedRejectionSuggestsTheModelOnlyWhenUnlisted() throws {
        let route = RunRoute(provider: .openCode, model: "claude-sonnet-5-5", modeName: "Email", overridingModeID: UUID())
        let unlisted = try XCTUnwrap(OverlayFailure.classify(openCodeFailure(status: 400, type: "server_error", listed: false), route: route))
        XCTAssertEqual(unlisted.title, "OpenCode rejected this request")
        XCTAssertEqual(unlisted.message, "OpenCode rejected this request (HTTP 400). claude-sonnet-5-5 is not in OpenCode's current model list, "
            + "which may be the cause. It's set on the Email mode.")
        XCTAssertEqual(unlisted.primaryAction, .chooseModel)

        let listed = try XCTUnwrap(OverlayFailure.classify(openCodeFailure(status: 400, type: "server_error", listed: true), route: route))
        XCTAssertEqual(listed.title, "OpenCode couldn't finish")
        XCTAssertEqual(listed.primaryAction, .retry)
    }

    /// The app-wide choice and one mode's override name different models. The
    /// route must carry each run's own model and say which tab stores it.
    func testRouteFollowsTheModeOverrideAndOtherwiseTheAppWideChoice() {
        var pinned = SableMode(name: "Fix Grammar", instruction: "")
        pinned.generation = GenerationSelection(provider: .chatGPT, model: "gpt-5.6-terra")
        let inheriting = SableMode(name: "Email", instruction: "")
        let settings = SableSettings(modes: [pinned, inheriting],
                                     generation: GenerationSelection(provider: .chatGPT, model: "gpt-6-luna"))

        XCTAssertEqual(RunRoute(mode: pinned, settings: settings),
                       RunRoute(provider: .chatGPT, model: "gpt-5.6-terra", modeName: "Fix Grammar", overridingModeID: pinned.id))
        XCTAssertEqual(RunRoute(mode: inheriting, settings: settings),
                       RunRoute(provider: .chatGPT, model: "gpt-6-luna", modeName: "Email", overridingModeID: nil))
    }
}

@MainActor
final class OverlayModelFlowTests: XCTestCase {
    func testInstructionFromPickerGoesBackButDirectHotkeyCancels() {
        let model = OverlayModel()
        var showedPicker = 0
        var cancelled = 0
        model.onShowPicker = { showedPicker += 1 }
        model.onCancel = { cancelled += 1 }
        let modes = SableSettings.defaultModes

        model.configurePicker(selectedText: "text", modes: modes, initialModeID: nil)
        model.configure(mode: modes[2], selectedText: "text", modes: modes)
        XCTAssertTrue(model.instructionReturnsToPicker)
        model.backFromInstruction()
        XCTAssertEqual(showedPicker, 1)

        model.invalidateSession()
        model.configure(mode: modes[2], selectedText: "text", modes: modes)
        XCTAssertFalse(model.instructionReturnsToPicker)
        model.backFromInstruction()
        XCTAssertEqual(cancelled, 1)
    }

    func testInstantModesNeedSelection() {
        let model = OverlayModel()
        var picked: [UUID] = []
        model.onPickMode = { picked.append($0) }
        let modes = SableSettings.defaultModes
        model.configurePicker(selectedText: "", modes: modes, initialModeID: modes[0].id)

        XCTAssertFalse(model.isModePickable(modes[0]))
        model.pickHighlightedMode()
        model.pickMode(modes[2].id)
        XCTAssertEqual(picked, [modes[2].id], "Ask still works without a selection")
    }

    func testFailureActionRoutesWithInteractionIDAndCloseCancels() {
        let model = OverlayModel()
        var actions: [(OverlayFailure.Action, UUID)] = []
        var cancelled = 0
        model.onFailureAction = { actions.append(($0, $1)) }
        model.onCancel = { cancelled += 1 }
        let id = UUID()
        model.configurePicker(selectedText: "", modes: SableSettings.defaultModes, initialModeID: nil, interactionID: id)

        model.showFailure(OverlayFailure(title: "t", message: "m", primaryAction: .manageUsage))
        model.performFailureAction()
        model.showFailure(OverlayFailure(title: "t", message: "m", primaryAction: .close))
        model.performFailureAction()

        XCTAssertEqual(actions.map(\.0), [.manageUsage])
        XCTAssertEqual(actions.first?.1, id)
        XCTAssertEqual(cancelled, 1)
    }

    func testPhaseChangesRequestLayout() {
        let model = OverlayModel()
        let before = model.layoutRequest
        model.phase = .thinking
        model.phase = .thinking
        XCTAssertEqual(model.layoutRequest, before + 1)
    }
}

@MainActor
final class OverlayPanelControllerContractTests: XCTestCase {
    func testStaleInteractionUpdatesAreIgnored() {
        let overlay = OverlayPanelController()
        let current = UUID()
        overlay.model.configurePicker(
            selectedText: "x", modes: SableSettings.defaultModes, initialModeID: nil, interactionID: current
        )

        XCTAssertFalse(overlay.showRunning(interactionID: UUID()))
        XCTAssertFalse(overlay.showFailure(OverlayFailure(title: "t", message: "m", primaryAction: .retry), interactionID: UUID()))
        XCTAssertEqual(overlay.model.phase, .picking)

        XCTAssertTrue(overlay.showRunning(interactionID: current))
        XCTAssertEqual(overlay.model.phase, .thinking)
        XCTAssertTrue(overlay.close(interactionID: current))
        XCTAssertNil(overlay.currentInteractionID)
        XCTAssertFalse(overlay.showReview(result: "r", target: ReviewTarget(), interactionID: current))
    }
}

// F2: while the panel isn't key, keystrokes go to another app, so running and
// review must not advertise ⏎/⌘⏎/esc.
@MainActor
final class OverlayKeyStateTests: XCTestCase {
    func testNonKeyReviewAndRunningOfferOnlyTheClickAffordance() {
        let target = ReviewTarget(sourceAppName: "Slack", canPasteBack: true)
        for mode in [EditorMode.normal, .insert, .visual] {
            XCTAssertEqual(OverlayHints.review(mode: mode, target: target, isPanelKey: false),
                           [OverlayHint(text: "click to review")])
        }
        XCTAssertEqual(OverlayHints.running(isPanelKey: false), [OverlayHint(text: "click to focus")])
        XCTAssertEqual(OverlayHints.running(isPanelKey: true), [OverlayHint(text: "cancel", cap: "esc")])
    }

    func testKeyReviewHintsNameThePasteDestinationOnlyWhenSafe() {
        let slack = OverlayHints.review(mode: .normal, target: ReviewTarget(sourceAppName: "Slack", canPasteBack: true),
                                        isPanelKey: true)
        XCTAssertEqual(slack.map(\.cap), ["⏎", "⌘⏎", "i", "esc"])
        XCTAssertEqual(slack[1].text, "paste into Slack")

        let unsafe = OverlayHints.review(mode: .normal, target: ReviewTarget(), isPanelKey: true)
        XCTAssertFalse(unsafe.contains { $0.cap == "⌘⏎" })
    }

    func testGainingKeyRefocusesReviewButCompletionAndOtherPhasesDoNot() {
        let model = OverlayModel()
        model.configurePicker(selectedText: "x", modes: SableSettings.defaultModes, initialModeID: nil)
        model.showRunning()
        let running = model.focusNonce
        model.panelKeyDidChange(true)
        XCTAssertEqual(model.focusNonce, running)
        model.panelKeyDidChange(false)

        model.presentReview(result: "r", engine: ScriptedEngine(initial: "r", updates: []))
        let afterCompletion = model.focusNonce
        XCTAssertFalse(model.isPanelKey, "completion never makes the panel key")

        model.panelKeyDidChange(true) // the user clicked the panel
        XCTAssertTrue(model.isPanelKey)
        XCTAssertEqual(model.focusNonce, afterCompletion + 1)
        model.panelKeyDidChange(true)
        XCTAssertEqual(model.focusNonce, afterCompletion + 1)
    }
}
