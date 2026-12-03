import XCTest
@testable import SableCore

/// An explicitly stored ChatGPT model goes to the provider exactly as stored.
/// The account's model list is a display list for pickers: it must not veto a
/// stored choice, and it must not sit between a chosen model and its rewrite.
///
/// These fixtures are synthetic and authored from the public Sign in with
/// ChatGPT docs. Their routing mirrors a real failure's *shape* only: a mode
/// pinning one slug while the app-wide choice names another.
final class ExplicitModelRoutingTests: XCTestCase {
    /// Stored on the mode. Absent from every display list below.
    private let pinned = "gpt-5.6-terra"
    /// Stored app-wide, and present in the display list.
    private let appWide = "gpt-6-luna"

    private let listWithoutPin = #"{"models":[{"visibility":"list","slug":"gpt-6-luna","display_name":"GPT-6 Luna"},{"visibility":"list","slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol"}]}"#
    /// The pin is still in the catalog, only no longer flagged for display.
    private let listWithHiddenPin = #"{"models":[{"visibility":"list","slug":"gpt-6-luna","display_name":"GPT-6 Luna"},{"visibility":"hide","slug":"gpt-5.6-terra","display_name":"GPT-5.6 Terra"}]}"#
    private let success = fixtureResponsesSuccess("Corrected sentence.\n")

    func testPinnedModelIsSentEvenWhenTheDisplayListOmitsOrHidesIt() async throws {
        for list in [listWithoutPin, listWithHiddenPin] {
            let http = RoutedGenerationHTTP(["/v1/models": .json(list), "/v1/responses": .sse(success)])
            let output = try await adapter(http).rewrite(request(model: pinned))
            XCTAssertEqual(output, "Corrected sentence.\n")
            XCTAssertEqual(try http.body(of: "/v1/responses")["model"] as? String, pinned)
        }
    }

    func testExplicitModelDoesNotDependOnTheModelListEndpoint() async throws {
        // Discovery being down or reshaped must not block a rewrite whose model
        // the user already chose.
        for models in [RoutedGenerationHTTP.Plan.json("{}", status: 503), .json(#"{"data":[{"id":"reshaped"}]}"#)] {
            let http = RoutedGenerationHTTP(["/v1/models": models, "/v1/responses": .sse(success)])
            let output = try await adapter(http).rewrite(request(model: pinned))
            XCTAssertEqual(output, "Corrected sentence.\n")
        }
    }

    func testProviderRejectionOfThePinnedModelKeepsTheProvidersOwnError() async {
        // The documented admission error for a model this route will not serve.
        let rejection = RoutedGenerationHTTP.Plan.json(
            #"{"error":{"code":"subscription_sharing_unsupported_capability","param":"model","message":"synthetic"}}"#, status: 400)
        let http = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin), "/v1/responses": rejection])
        do {
            _ = try await adapter(http).rewrite(request(model: pinned))
            XCTFail("Expected the provider's rejection")
        } catch GenerationError.providerFailure(let failure) {
            XCTAssertEqual(failure.status, 400)
            XCTAssertEqual(failure.code, "subscription_sharing_unsupported_capability")
            XCTAssertEqual(failure.parameter, "model")
            XCTAssertEqual(failure.requestID, "req_fixture")
            XCTAssertTrue(failure.rejectsModel)
            XCTAssertEqual(failure.model, pinned, "The failure records the slug that was actually sent")
        } catch {
            XCTFail("Expected providerFailure, got \(error)")
        }
        // One attempt: no retry with another model and no other provider. The
        // provider named the model, so the list is not needed to explain it.
        XCTAssertEqual(http.paths, ["/v1/responses"])
    }

    func testOnlyAProviderErrorThatNamesTheModelCountsAsAModelRejection() async throws {
        let cases: [(body: String, status: Int, rejectsModel: Bool)] = [
            (#"{"error":{"code":"model_not_found","param":null,"message":"synthetic"}}"#, 404, true),
            (#"{"error":{"code":"subscription_sharing_unsupported_capability","param":"instructions","message":"synthetic"}}"#, 400, false),
            (#"{"error":{"code":"invalid_request_error","message":"synthetic"}}"#, 400, false),
        ]
        for item in cases {
            let http = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin),
                                             "/v1/responses": .json(item.body, status: item.status)])
            let failure = try await providerFailure(from: http)
            XCTAssertEqual(failure.rejectsModel, item.rejectsModel, item.body)
            XCTAssertEqual(failure.status, item.status)
            XCTAssertEqual(failure.model, pinned)
            XCTAssertEqual(http.count(of: "/v1/responses"), 1)
        }
    }

    func testAModelRejectionThatArrivesLateInTheStreamIsClassifiedTheSame() async throws {
        let late = fixtureSSE(["type": "response.failed", "response": ["error": ["code": "model_not_found", "message": "synthetic"]]])
        let http = RoutedGenerationHTTP(["/v1/responses": .sse(late)])
        let failure = try await providerFailure(from: http)
        XCTAssertTrue(failure.rejectsModel)
        XCTAssertEqual(failure.status, 200, "A stream failure keeps its real admission status")
        XCTAssertEqual(failure.model, pinned)
    }

    /// A 400 or 404 that names no field is inconclusive. It stays the provider's
    /// own failure, and whether the list shows the slug is attached as context.
    func testAnUnattributedRejectionKeepsItsErrorAndGainsListVisibilityAsContext() async throws {
        let unattributed = RoutedGenerationHTTP.Plan.json(#"{"error":{"message":"synthetic"}}"#, status: 400)
        let cases: [(models: RoutedGenerationHTTP.Plan, listed: Bool?)] = [
            (.json(listWithoutPin), false),
            (.json(#"{"models":[{"visibility":"list","slug":"gpt-5.6-terra","display_name":"GPT-5.6 Terra"}]}"#), true),
            (.json("{}", status: 503), nil),
        ]
        for item in cases {
            let http = RoutedGenerationHTTP(["/v1/models": item.models, "/v1/responses": unattributed])
            let failure = try await providerFailure(from: http)
            XCTAssertFalse(failure.rejectsModel, "Missing from a display list is not a confirmed model rejection")
            XCTAssertEqual(failure.modelListed, item.listed)
            XCTAssertEqual(failure.status, 400)
            XCTAssertEqual(failure.requestID, "req_fixture")
            XCTAssertEqual(failure.model, pinned)
            // The list explains the failure afterwards. It never causes a retry.
            XCTAssertEqual(http.paths, ["/v1/responses", "/v1/models"])
        }
    }

    /// A code that already states a cause other than the model is ChatGPT's own
    /// explanation. The model list is not asked, even for a pinned model it
    /// omits, so it cannot replace that explanation with a guess.
    func testAKnownChatGPTCodeIsNeverExplainedByTheModelList() async throws {
        let codes = [
            "subscription_sharing_route_not_supported", "subscription_sharing_invalid_user",
            "subscription_sharing_user_not_eligible", "subscription_sharing_user_unavailable",
            "subscription_sharing_usage_limit_exceeded", "subscription_sharing_usage_unavailable",
            "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context",
        ]
        for code in codes {
            for status in [400, 404] {
                let http = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin),
                                                 "/v1/responses": .json(#"{"error":{"code":"\#(code)","message":"synthetic"}}"#, status: status)])
                let failure = try await providerFailure(from: http)
                XCTAssertEqual(failure.code, code)
                XCTAssertEqual(failure.status, status)
                XCTAssertFalse(failure.isInconclusiveRejection, code)
                XCTAssertFalse(failure.rejectsModel, code)
                XCTAssertNil(failure.modelListed, "\(code): the list was not consulted")
                XCTAssertEqual(http.paths, ["/v1/responses"], "\(code): one request, and no GET /v1/models")
            }
        }
    }

    /// `unsupported_capability` without a field leaves the cause open, so the
    /// list is asked, and what it shows must not contradict the advice given.
    func testAnUnsupportedCapabilityThatNamesNoFieldStaysInconclusive() async throws {
        let rejection = RoutedGenerationHTTP.Plan.json(
            #"{"error":{"code":"subscription_sharing_unsupported_capability","message":"synthetic"}}"#, status: 400)
        let unlisted = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin), "/v1/responses": rejection])
        let failure = try await providerFailure(from: unlisted)
        XCTAssertTrue(failure.isInconclusiveRejection)
        XCTAssertFalse(failure.rejectsModel)
        XCTAssertEqual(failure.modelListed, false)
        XCTAssertEqual(unlisted.paths, ["/v1/responses", "/v1/models"])
        XCTAssertEqual(failure.errorDescription,
                       "ChatGPT rejected an unsupported request option. gpt-5.6-terra is not in ChatGPT's current model list, which may be the cause.")

        let listed = RoutedGenerationHTTP([
            "/v1/models": .json(#"{"models":[{"visibility":"list","slug":"gpt-5.6-terra","display_name":"GPT-5.6 Terra"}]}"#),
            "/v1/responses": rejection,
        ])
        let shown = try await providerFailure(from: listed)
        XCTAssertEqual(shown.modelListed, true)
        XCTAssertEqual(shown.errorDescription, "ChatGPT rejected an unsupported request option. Check for a Sable update.")
    }

    func testAutomaticSelectionResolvesFromTheListAndAFailureRecordsWhatWasSent() async throws {
        let http = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin), "/v1/responses": .sse(success)])
        _ = try await adapter(http).rewrite(request(model: nil))
        XCTAssertEqual(try http.body(of: "/v1/responses")["model"] as? String, "gpt-6-luna")

        let rejecting = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin),
                                              "/v1/responses": .json(#"{"error":{"code":"model_not_found"}}"#, status: 404)])
        do {
            _ = try await adapter(rejecting).rewrite(request(model: nil))
            XCTFail("Expected the provider's rejection")
        } catch GenerationError.providerFailure(let failure) {
            XCTAssertEqual(failure.model, "gpt-6-luna", "No setting stores the resolved slug, so the failure must")
        }
    }

    /// The app-wide choice and one mode's override name different models. Each
    /// run must carry the model its own route stores, and history must record it.
    @MainActor
    func testModeOverrideAndAppWideChoiceEachSendTheirOwnModel() async throws {
        let settings = try JSONDecoder().decode(SableSettings.self, from: Data("""
        {"generation":{"provider":"chatGPT","model":"gpt-6-luna"},"resultHandling":"review","timeoutSeconds":120,
         "modes":[{"id":"00000000-0000-0000-0000-000000000001","name":"Fix Grammar","instruction":"Fix spelling and grammar.",
                   "runtimeID":"claude","model":"sonnet","requiresInput":false,
                   "generation":{"provider":"chatGPT","model":"gpt-5.6-terra"}},
                  {"id":"00000000-0000-0000-0000-000000000002","name":"Email","instruction":"Write an email.",
                   "runtimeID":"claude","model":"default","requiresInput":false}]}
        """.utf8))
        let overriding = settings.modes[0], inheriting = settings.modes[1]

        for (mode, expected) in [(overriding, pinned), (inheriting, appWide)] {
            let http = RoutedGenerationHTTP(["/v1/models": .json(listWithoutPin), "/v1/responses": .sse(success)])
            let connection = FixtureChatGPTConnection()
            let service = GenerationService(chatGPT: ChatGPTGenerationAdapter(
                connection: connection,
                catalog: DirectGenerationModelCatalog(connection: connection, httpClient: http),
                httpClient: http
            ))
            let record = try await fixtureRun(mode: mode, settings: settings, generation: service, testCase: self)
            XCTAssertEqual(record.status, .review, "\(mode.name): \(record.errorMessage ?? "")")
            XCTAssertEqual(record.model, expected)
            XCTAssertEqual(try http.body(of: "/v1/responses")["model"] as? String, expected)
        }
    }

    /// A run fails, the user changes the mode's model, the change is saved, and
    /// the same mode is run again by id. The second request must carry the
    /// changed model. `AppCoordinator.begin` and `runActive` resolve a retried
    /// mode exactly this way: by id, from `SettingsPersistence.saved`.
    @MainActor
    func testARunAfterASavedModelChangeSendsTheChangedModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let persistence = SettingsPersistence(store: SableSettingsStore(url: directory.appendingPathComponent("settings.json")))
        _ = persistence.load()
        var mode = SableMode(name: "Fix Grammar", instruction: "Fix spelling and grammar.")
        mode.generation = GenerationSelection(provider: .chatGPT, model: pinned)
        try persistence.save(SableSettings(modes: [mode], generation: GenerationSelection(provider: .chatGPT, model: appWide)))

        let failing = RoutedGenerationHTTP(["/v1/responses": .json(#"{"error":{"code":"server_error","message":"synthetic"}}"#, status: 500)])
        let atFirstRun = try XCTUnwrap(persistence.saved.mode(withID: mode.id))
        let failed = try await fixtureRun(mode: atFirstRun, settings: persistence.saved,
                                          generation: GenerationService(chatGPT: adapter(failing)), testCase: self)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(try failing.body(of: "/v1/responses")["model"] as? String, pinned)

        var changed = persistence.saved
        changed.modes[0].generation?.model = "gpt-6.2-sol"
        try persistence.save(changed)

        let http = RoutedGenerationHTTP(["/v1/responses": .sse(success)])
        let asSavedNow = try XCTUnwrap(persistence.saved.mode(withID: mode.id))
        let retried = try await fixtureRun(mode: asSavedNow, settings: persistence.saved,
                                           generation: GenerationService(chatGPT: adapter(http)), testCase: self)
        XCTAssertEqual(retried.status, .review, retried.errorMessage ?? "")
        XCTAssertEqual(retried.model, "gpt-6.2-sol")
        XCTAssertEqual(try http.body(of: "/v1/responses")["model"] as? String, "gpt-6.2-sol")
        XCTAssertEqual(http.paths, ["/v1/responses"])
    }

    /// History keeps the identifiers of a provider rejection, including the slug
    /// that was sent, so the cause can be established after the overlay is gone.
    @MainActor
    func testFailedRunRecordsTheProvidersAnswerAndTheModelThatWasSent() async throws {
        var mode = SableMode(name: "Fix Grammar", instruction: "Fix spelling and grammar.")
        mode.generation = GenerationSelection(provider: .chatGPT, model: pinned)
        let settings = SableSettings(modes: [mode], generation: GenerationSelection(provider: .chatGPT, model: appWide))
        let http = RoutedGenerationHTTP(["/v1/responses": .json(
            #"{"error":{"code":"subscription_sharing_unsupported_capability","param":"model","message":"synthetic secret text"}}"#, status: 400)])
        let record = try await fixtureRun(mode: mode, settings: settings,
                                          generation: GenerationService(chatGPT: adapter(http)), testCase: self)

        XCTAssertEqual(record.status, .failed)
        XCTAssertEqual(record.model, pinned)
        XCTAssertEqual(record.failure, RunFailureDiagnostic(
            kind: "providerFailure", status: 400, code: "subscription_sharing_unsupported_capability",
            parameter: "model", requestID: "req_fixture", model: pinned))
        XCTAssertEqual(record.errorMessage, "ChatGPT did not accept the model gpt-5.6-terra. Choose another model.")
        let stored = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(stored.contains("synthetic secret text"), "A provider's free-form message never reaches history")
    }

    private func adapter(_ http: RoutedGenerationHTTP) -> ChatGPTGenerationAdapter {
        let connection = FixtureChatGPTConnection()
        return ChatGPTGenerationAdapter(
            connection: connection,
            catalog: DirectGenerationModelCatalog(connection: connection, httpClient: http),
            httpClient: http
        )
    }

    /// Runs one rewrite of the pinned model and returns the provider failure.
    private func providerFailure(from http: RoutedGenerationHTTP, file: StaticString = #filePath, line: UInt = #line) async throws -> GenerationFailure {
        do {
            _ = try await adapter(http).rewrite(request(model: pinned))
        } catch GenerationError.providerFailure(let failure) {
            return failure
        }
        XCTFail("Expected a provider failure", file: file, line: line)
        throw GenerationError.invalidResponse
    }

    private func request(model: String?) -> GenerationRequest {
        GenerationRequest(selection: GenerationSelection(provider: .chatGPT, model: model),
                          instruction: "Fix spelling and grammar.", selectedText: "Synthetic sentense.")
    }
}
