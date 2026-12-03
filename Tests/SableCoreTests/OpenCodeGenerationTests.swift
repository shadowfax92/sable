import XCTest
@testable import SableCore

/// OpenCode Console hosted inference, exercised with synthetic exchanges only.
///
/// No test here holds a real key or reaches the network. Request and response
/// shapes are authored from OpenCode's public inference docs; the two error
/// bodies marked "captured" are what the public endpoint answers without a key.
/// What a paid key actually streams is not covered and is reported separately.
final class OpenCodeGenerationTests: XCTestCase {
    private let chatPath = "/inference/openai/v1/chat/completions"
    private let modelsPath = "/inference/v1/models"
    private let model = "claude-sonnet-5-5"

    /// Trimmed from the public model list: a paid chat model per upstream API,
    /// a free model, an embedding model, and an entry with only an id, which is
    /// how the list degrades when models.dev metadata is unavailable.
    private let modelList = """
    {"object":"list","data":[
      {"id":"glm-5.3","name":"GLM-5.3","type":"chat","modalities":{"output":["text"]},
       "cost":{"text":{"input":{"price":0.56},"output":{"price":1.76}}}},
      {"id":"claude-sonnet-5-5","name":"Claude Sonnet 5.5","type":"chat","modalities":{"output":["text"]},
       "cost":{"text":{"input":{"price":2},"output":{"price":10}}}},
      {"id":"big-pickle","name":"Big Pickle","type":"chat","modalities":{"output":["text"]},
       "cost":{"text":{"input":{"price":0},"output":{"price":0}}}},
      {"id":"text-embedding-3-small","name":"text-embedding-3-small","type":"embedding","modalities":{"output":["embedding"]},
       "cost":{"text":{"input":{"price":0.02},"output":{"price":0}}}},
      {"id":"bare-model","object":"model"}
    ]}
    """

    // MARK: Request

    func testRequestCarriesOnlyTheKeyTheChosenModelAndTheText() async throws {
        let http = RoutedGenerationHTTP([chatPath: .sse(stream(["Corrected ", "sentence."], end: .done))])
        let adapter = adapter(http)
        let output = try await adapter.rewrite(request())
        XCTAssertEqual(output, "Corrected sentence.")
        _ = try await adapter.rewrite(request())

        // The chosen model is sent as stored; the model list is never consulted.
        XCTAssertEqual(http.paths, [chatPath, chatPath])
        let sent = http.requests[0]
        XCTAssertEqual(sent.url?.absoluteString, "https://opencode.ai/inference/openai/v1/chat/completions")
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer oc_sk_fixture")

        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(sent.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["model", "stream", "messages"], "No tools, sampling or reasoning options")
        XCTAssertEqual(body["model"] as? String, model)
        XCTAssertEqual(body["stream"] as? Bool, true)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(messages[1]["content"], "Synthetic sentense.")
        XCTAssertTrue(try XCTUnwrap(messages[0]["content"]).contains("Fix spelling and grammar."))

        // Every rewrite carries a session ID, and no two rewrites share one.
        let sessions = http.requests.compactMap { $0.value(forHTTPHeaderField: "x-opencode-session") }
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(Set(sessions).count, 2)
        for session in sessions {
            XCTAssertNotNil(session.range(of: "^ses_[0-9a-f]{32}$", options: .regularExpression), session)
        }
    }

    func testMissingKeyOrModelSendsNothing() async {
        let noKey = RoutedGenerationHTTP([:])
        await expect(.missingOpenCodeKey) { try await self.adapter(noKey, key: nil).rewrite(self.request()) }
        XCTAssertTrue(noKey.requests.isEmpty)

        // No automatic model: neither a built-in default nor the list's first entry.
        for unset in [nil, ""] as [String?] {
            let http = RoutedGenerationHTTP([modelsPath: .json(modelList), chatPath: .sse(stream(["x"], end: .done))])
            await expect(.missingOpenCodeModel) { try await self.adapter(http).rewrite(self.request(model: unset)) }
            XCTAssertTrue(http.requests.isEmpty)
        }
    }

    // MARK: Stream

    func testACompleteStreamDeliversWithOrWithoutTheDoneSentinel() async throws {
        let usage = fixtureSSE(["choices": [], "usage": ["total_tokens": 12]])
        let bodies = [
            stream(["Corrected ", "sentence."], end: .done),
            // A translated stream may end right after its stop chunk.
            stream(["Corrected ", "sentence."], end: .cleanEnd),
            stream(["Corrected ", "sentence."], end: .cleanEnd) + usage,
            // Chunks that carry no output: a role-only delta, a reasoning delta,
            // null-filled delta fields, and an object with no choices at all.
            fixtureSSE(["choices": [["index": 0, "delta": ["role": "assistant"]]]])
                + fixtureSSE(["choices": [["index": 0, "delta": ["reasoning_content": "thinking"]]]])
                + fixtureSSE(["choices": [["index": 0, "delta": ["content": "Corrected sentence.", "tool_calls": NSNull(), "function_call": NSNull()],
                                           "finish_reason": NSNull()]]])
                + fixtureSSE(["type": "ping"])
                + fixtureSSE(["choices": [["delta": [:], "finish_reason": "stop"]]]),
        ]
        for body in bodies {
            let output = try await adapter(RoutedGenerationHTTP([chatPath: .sse(body)])).rewrite(request())
            XCTAssertEqual(output, "Corrected sentence.", body)
        }
    }

    func testAMissingContentTypeIsAcceptedAndAWrongOneIsRejected() async throws {
        let body = Data(stream(["Corrected sentence."], end: .done).utf8)
        let missing = RoutedGenerationHTTP([chatPath: .init(contentType: nil, body: body)])
        let output = try await adapter(missing).rewrite(request())
        XCTAssertEqual(output, "Corrected sentence.")

        let wrong = RoutedGenerationHTTP([chatPath: .init(contentType: "application/json", body: body)])
        await expect(.invalidResponse) { try await self.adapter(wrong).rewrite(self.request()) }
    }

    /// Nothing short of a stop chunk completes a rewrite, and no failure
    /// delivers the text that had arrived before it.
    func testAnUnfinishedStreamDeliversNoText() async {
        let partial = fixtureSSE(["choices": [["index": 0, "delta": ["content": "partial"]]]])
        func finish(_ reason: String) -> String { fixtureSSE(["choices": [["index": 0, "delta": [:], "finish_reason": reason]]]) }
        let cases: [(String, GenerationError)] = [
            (partial, .interrupted),
            (partial + "data: [DONE]\n\n", .interrupted),
            (partial + finish("length"), .incomplete),
            (partial + finish("content_filter"), .refused),
            (partial + finish("tool_calls"), .incomplete),
            (partial + fixtureSSE(["choices": [["index": 0, "delta": ["tool_calls": [["index": 0, "function": ["name": "f"]]]]]]]), .incomplete),
            (partial + fixtureSSE(["choices": [["index": 1, "delta": ["content": "other"]]]]), .invalidResponse),
            (finish("stop") + "data: [DONE]\n\n", .emptyOutput),
            ("data: not json\n\n", .invalidResponse),
        ]
        for (body, expected) in cases {
            await expect(expected, body) { try await self.adapter(RoutedGenerationHTTP([self.chatPath: .sse(body)])).rewrite(self.request()) }
        }
    }

    func testAnErrorInsideTheStreamKeepsItsAdmissionStatusAndDeliversNoText() async throws {
        let late = fixtureSSE(["choices": [["index": 0, "delta": ["content": "partial"]]]])
            + fixtureSSE(["type": "error", "error": ["type": "server_error", "message": "synthetic private text"]])
        let failure = try await failure(from: RoutedGenerationHTTP([chatPath: .sse(late)]))
        XCTAssertEqual(failure.status, 200)
        XCTAssertEqual(failure.code, "server_error")
        XCTAssertEqual(failure.model, model)
        XCTAssertFalse(String(reflecting: failure).contains("synthetic private text"))
    }

    // MARK: Provider errors

    func testProviderErrorsAreClassifiedFromStatusAndErrorType() async throws {
        // "captured": the public endpoint's answer to a request with no key.
        let captured = #"{"type":"error","error":{"type":"AuthError","message":"Missing API key."}}"#
        let cases: [(body: String, status: Int, code: String?, text: String)] = [
            (captured, 401, "AuthError", "OpenCode rejected the API key. It may be expired or revoked. Save a new key in Settings."),
            (#"{"error":{"type":"CreditsError","message":"synthetic"}}"#, 402, "CreditsError",
             "OpenCode has insufficient credit. Check your balance; no other billing path was used."),
            (#"{"error":{"type":"AuthError","message":"synthetic"}}"#, 403, "AuthError",
             "OpenCode denied this request. The key may lack permission to call models, or the model is free-tier and works only inside OpenCode."),
            (#"{"error":{"type":"RateLimitError","message":"synthetic"}}"#, 429, "RateLimitError",
             "OpenCode is rate limited. Pause requests and check usage before trying again."),
            ("<html>bad gateway</html>", 502, nil, "OpenCode could not complete this request. Try again later or check the provider settings."),
        ]
        for item in cases {
            let http = RoutedGenerationHTTP([chatPath: .json(item.body, status: item.status)])
            let failure = try await failure(from: http)
            XCTAssertEqual(failure.provider, .openCode)
            XCTAssertEqual(failure.status, item.status)
            XCTAssertEqual(failure.code, item.code, item.body)
            XCTAssertEqual(failure.requestID, "req_fixture")
            XCTAssertEqual(failure.model, model)
            XCTAssertFalse(failure.rejectsModel)
            XCTAssertEqual(failure.errorDescription, item.text)
            // One attempt, and no explanatory list lookup: none of these is a
            // refusal the model could explain.
            XCTAssertEqual(http.paths, [chatPath])
        }
    }

    /// "captured": what the public endpoint answers for a slug it does not
    /// serve. It names no field, so it is not a confirmed model rejection. The
    /// provider's error is kept and the list adds context afterwards.
    func testAnUnservedModelIsInconclusiveAndGainsListContext() async throws {
        let captured = #"{"error":{"type":"server_error","message":"Upstream request failed: Model is unavailable."}}"#
        let http = RoutedGenerationHTTP([chatPath: .json(captured, status: 400), modelsPath: .json(modelList)])
        let unlisted = try await failure(from: http, model: "retired-model")
        XCTAssertFalse(unlisted.rejectsModel)
        XCTAssertEqual(unlisted.status, 400)
        XCTAssertEqual(unlisted.code, "server_error")
        XCTAssertEqual(unlisted.modelListed, false)
        XCTAssertEqual(unlisted.errorDescription,
                       "OpenCode rejected this request (HTTP 400). retired-model is not in OpenCode's current model list, which may be the cause.")
        XCTAssertEqual(http.paths, [chatPath, modelsPath], "The list explains the failure. It never causes a retry.")

        let listedHTTP = RoutedGenerationHTTP([chatPath: .json(captured, status: 400), modelsPath: .json(modelList)])
        let listed = try await failure(from: listedHTTP)
        XCTAssertEqual(listed.modelListed, true)
        XCTAssertEqual(listed.errorDescription, "OpenCode rejected this request (HTTP 400).")
    }

    func testFailuresNeverCarryTheKeyOrTheProvidersMessage() async throws {
        // A hostile or buggy response that echoes the bearer in every field.
        let echo = #"{"error":{"type":"oc_sk_fixture","code":"oc_sk_fixture","param":"oc_sk_fixture","message":"oc_sk_fixture private rewrite text"}}"#
        let failure = try await failure(from: RoutedGenerationHTTP([chatPath: .json(echo, status: 401)]))
        XCTAssertNil(failure.code)
        XCTAssertNil(failure.parameter)
        for text in [String(reflecting: failure), failure.localizedDescription, String(describing: GenerationError.providerFailure(failure))] {
            XCTAssertFalse(text.contains("oc_sk_fixture"), text)
            XCTAssertFalse(text.contains("private rewrite text"), text)
        }
        // Key-shaped values are dropped even when they are not this key.
        let other = #"{"error":{"type":"oc_sk_0123456789abcdefghij"}}"#
        let shaped = try await self.failure(from: RoutedGenerationHTTP([chatPath: .json(other, status: 401)]))
        XCTAssertNil(shaped.code)
    }

    // MARK: Routing

    /// A failed OpenCode rewrite is reported. It is never rerouted to another
    /// provider, billing path or model.
    func testAFailureNeverInvokesAnotherProviderOrModel() async {
        let http = RoutedGenerationHTTP([chatPath: .json(#"{"error":{"type":"AuthError"}}"#, status: 401)])
        let others = CountingGenerator()
        let service = GenerationService(chatGPT: others, openRouter: others, openCode: adapter(http), cli: others)
        do {
            _ = try await service.rewrite(request())
            XCTFail("Expected the provider's failure")
        } catch {
            XCTAssertEqual((error as? GenerationError).flatMap { if case .providerFailure(let failure) = $0 { return failure.status } else { return nil } }, 401)
        }
        let calls = await others.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(http.paths, [chatPath])
    }

    /// A mode's own OpenCode selection runs through OpenCode while the app-wide
    /// choice stays ChatGPT, and history records what the run used.
    @MainActor
    func testAModeOverrideRunsOpenCodeAndHistoryRecordsIt() async throws {
        var mode = SableMode(name: "Email", instruction: "Write an email.")
        mode.generation = GenerationSelection(provider: .openCode, model: model)
        let settings = SableSettings(modes: [mode], generation: GenerationSelection(provider: .chatGPT, model: "gpt-6-luna"))
        let others = CountingGenerator()

        let http = RoutedGenerationHTTP([chatPath: .sse(stream(["Dear team,"], end: .done))])
        let service = GenerationService(chatGPT: others, openRouter: others, openCode: adapter(http), cli: others)
        let record = try await fixtureRun(mode: mode, settings: settings, generation: service, testCase: self)
        XCTAssertEqual(record.status, .review, record.errorMessage ?? "")
        XCTAssertEqual(record.provider, .openCode)
        XCTAssertEqual(record.model, model)
        XCTAssertEqual(try http.body(of: chatPath)["model"] as? String, model)

        let rejecting = RoutedGenerationHTTP([chatPath: .json(#"{"type":"error","error":{"type":"AuthError","message":"synthetic"}}"#, status: 401)])
        let failing = GenerationService(chatGPT: others, openRouter: others, openCode: adapter(rejecting), cli: others)
        let failed = try await fixtureRun(mode: mode, settings: settings, generation: failing, testCase: self)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.failure, RunFailureDiagnostic(kind: "providerFailure", status: 401, code: "AuthError",
                                                            requestID: "req_fixture", model: model))
        let calls = await others.calls
        XCTAssertEqual(calls, 0)
    }

    // MARK: Model list

    func testModelListKeepsPaidTextModelsInServerOrderAndEntriesWithoutMetadata() async throws {
        let http = RoutedGenerationHTTP([modelsPath: .json(modelList)])
        let catalog = DirectGenerationModelCatalog(openCodeKeyStore: FixtureAPIKeys(), httpClient: http)
        let models = try await catalog.models(for: .openCode)
        XCTAssertEqual(models, [
            GenerationModel(id: "glm-5.3", displayName: "GLM-5.3"),
            GenerationModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5"),
            // No metadata: kept, named by its id. Hiding it would empty the
            // picker during a metadata outage while the model still works.
            GenerationModel(id: "bare-model", displayName: "bare-model"),
        ])
        XCTAssertEqual(http.requests.first?.url?.absoluteString, "https://opencode.ai/inference/v1/models")
        XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer oc_sk_fixture")

        // Cached, and independent of the other providers' caches.
        _ = try await catalog.models(for: .openCode)
        await catalog.invalidate(provider: .openRouter)
        await catalog.invalidate(provider: .chatGPT)
        _ = try await catalog.models(for: .openCode)
        XCTAssertEqual(http.count(of: modelsPath), 1)
        await catalog.invalidate(provider: .openCode)
        _ = try await catalog.models(for: .openCode)
        XCTAssertEqual(http.count(of: modelsPath), 2)
    }

    func testModelListFailuresAreReportedAndNeedTheKey() async {
        let cases: [(String, GenerationError)] = [
            (#"{"object":"list","data":[]}"#, .noModels),
            (#"{"object":"list","data":[{"id":"big-pickle","type":"chat","cost":{"text":{"input":{"price":0},"output":{"price":0}}}}]}"#, .noModels),
            (#"{"models":[]}"#, .invalidResponse),
        ]
        for (body, expected) in cases {
            let catalog = DirectGenerationModelCatalog(openCodeKeyStore: FixtureAPIKeys(), httpClient: RoutedGenerationHTTP([modelsPath: .json(body)]))
            await expect(expected, body) { _ = try await catalog.models(for: .openCode); return "" }
        }
        let http = RoutedGenerationHTTP([modelsPath: .json(modelList)])
        let keyless = DirectGenerationModelCatalog(openCodeKeyStore: FixtureAPIKeys(key: nil), httpClient: http)
        await expect(.missingOpenCodeKey) { _ = try await keyless.models(for: .openCode); return "" }
        XCTAssertTrue(http.requests.isEmpty)
    }

    // MARK: Helpers

    private enum StreamEnd { case done, cleanEnd }

    /// A Chat Completions stream that delivers `parts`, then a stop chunk.
    private func stream(_ parts: [String], end: StreamEnd) -> String {
        var body = parts.map { fixtureSSE(["choices": [["index": 0, "delta": ["content": $0]]]]) }.joined()
        body += fixtureSSE(["choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]])
        if end == .done { body += "data: [DONE]\n\n" }
        return body
    }

    private func adapter(_ http: RoutedGenerationHTTP, key: String? = "oc_sk_fixture") -> OpenCodeGenerationAdapter {
        let keys = FixtureAPIKeys(key: key)
        return OpenCodeGenerationAdapter(keyStore: keys,
                                         catalog: DirectGenerationModelCatalog(openCodeKeyStore: keys, httpClient: http),
                                         httpClient: http)
    }

    private func request(model: String? = "claude-sonnet-5-5") -> GenerationRequest {
        GenerationRequest(selection: GenerationSelection(provider: .openCode, model: model),
                          instruction: "Fix spelling and grammar.", selectedText: "Synthetic sentense.")
    }

    private func failure(from http: RoutedGenerationHTTP, model: String = "claude-sonnet-5-5",
                         file: StaticString = #filePath, line: UInt = #line) async throws -> GenerationFailure {
        do {
            _ = try await adapter(http).rewrite(request(model: model))
        } catch GenerationError.providerFailure(let failure) {
            return failure
        }
        XCTFail("Expected a provider failure", file: file, line: line)
        throw GenerationError.invalidResponse
    }

    private func expect(_ expected: GenerationError, _ context: String = "", file: StaticString = #filePath, line: UInt = #line,
                        _ operation: @escaping () async throws -> String) async {
        do {
            let output = try await operation()
            XCTFail("Expected \(expected), got output \(output.debugDescription). \(context)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GenerationError, expected, context, file: file, line: line)
        }
    }
}

/// Stands in for every provider a test's run must not reach.
private actor CountingGenerator: TextGenerating {
    private(set) var calls = 0
    func rewrite(_ request: GenerationRequest) async throws -> String {
        calls += 1
        throw GenerationError.notImplemented(request.selection.provider)
    }
}
