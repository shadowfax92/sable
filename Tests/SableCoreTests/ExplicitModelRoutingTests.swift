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
        } catch {
            XCTFail("Expected providerFailure, got \(error)")
        }
        // One attempt: no retry with another model and no other provider.
        XCTAssertEqual(http.count(of: "/v1/responses"), 1)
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

    private func adapter(_ http: RoutedGenerationHTTP) -> ChatGPTGenerationAdapter {
        let connection = FixtureChatGPTConnection()
        return ChatGPTGenerationAdapter(
            connection: connection,
            catalog: DirectGenerationModelCatalog(connection: connection, httpClient: http),
            httpClient: http
        )
    }

    private func request(model: String?) -> GenerationRequest {
        GenerationRequest(selection: GenerationSelection(provider: .chatGPT, model: model),
                          instruction: "Fix spelling and grammar.", selectedText: "Synthetic sentense.")
    }
}
