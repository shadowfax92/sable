import Foundation
import XCTest
@testable import SableCore

// Shared doubles for tests that drive a direct provider end to end. Every
// credential is a fixed test string and every HTTP exchange is injected, so no
// test here can reach an account, a key file or the network.

/// A signed-in ChatGPT connection with plan usage and one fixed account.
actor FixtureChatGPTConnection: ChatGPTConnecting {
    func status() -> ConnectionStatus {
        ConnectionStatus(activeAccount: ConnectionAccount(id: "fixture-account", displayName: "Fixture"), planUsageEnabled: true)
    }
    func accessToken() -> ConnectionAccessToken {
        ConnectionAccessToken(secret: ConnectionSecret("fixture-token"), expiresAt: .distantFuture, accountID: "fixture-account")
    }
    func signIn(openBrowser: @escaping ConnectionBrowserOpener) throws -> ConnectionAccount { throw ConnectionError.notImplemented }
    func cancelSignIn() {}
    func disconnect() throws { throw ConnectionError.notImplemented }
}

/// An in-memory API key store holding one fixed test string, or no key.
actor FixtureAPIKeys: APIKeyStore {
    private var key: ConnectionSecret?
    init(key: String? = "oc_sk_fixture") { self.key = key.map(ConnectionSecret.init) }
    func hasKey() -> Bool { key != nil }
    func loadKey() -> ConnectionSecret? { key }
    func saveKey(_ key: ConnectionSecret) { self.key = key }
    func removeKey() { key = nil }
}

/// Answers by URL path instead of call order, so a test holds whether or not an
/// adapter consults the model list before, after, or instead of the rewrite
/// request. An unplanned path fails the exchange like a broken transport.
final class RoutedGenerationHTTP: GenerationHTTPClient, @unchecked Sendable {
    struct Plan: Sendable {
        var status = 200
        var contentType: String? = "text/event-stream"
        var body = Data()

        static func json(_ value: String, status: Int = 200) -> Plan {
            Plan(status: status, contentType: "application/json", body: Data(value.utf8))
        }
        static func sse(_ value: String) -> Plan { Plan(body: Data(value.utf8)) }
    }

    private let lock = NSLock()
    private let plans: [String: Plan]
    private var recorded: [URLRequest] = []

    init(_ plans: [String: Plan]) { self.plans = plans }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    var paths: [String] { requests.compactMap { $0.url?.path } }

    func count(of path: String) -> Int { paths.filter { $0 == path }.count }

    /// The decoded JSON body of the only request sent to `path`.
    func body(of path: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let matches = requests.filter { $0.url?.path == path }
        XCTAssertEqual(matches.count, 1, "Expected exactly one request to \(path)", file: file, line: line)
        let data = try XCTUnwrap(matches.first?.httpBody, file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
    }

    func events(for request: URLRequest) -> AsyncThrowingStream<GenerationHTTPEvent, Error> {
        lock.lock(); recorded.append(request); lock.unlock()
        let plan = request.url.flatMap { plans[$0.path] }
        return AsyncThrowingStream { continuation in
            guard let plan else { continuation.finish(throwing: GenerationError.invalidResponse); return }
            continuation.yield(.response(status: plan.status, contentType: plan.contentType, requestID: "req_fixture"))
            if !plan.body.isEmpty { continuation.yield(.data(plan.body)) }
            continuation.finish()
        }
    }
}

/// One `data:` frame holding `payload` as JSON.
func fixtureSSE(_ payload: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return "data: " + String(data: data, encoding: .utf8)! + "\n\n"
}

/// A complete Responses stream that delivers `text`.
func fixtureResponsesSuccess(_ text: String) -> String {
    fixtureSSE(["type": "response.output_text.delta", "delta": text])
        + fixtureSSE(["type": "response.completed", "response": [
            "status": "completed",
            "output": [["type": "message", "status": "completed", "content": [["type": "output_text", "text": text]]]]
        ]])
}

/// Drives the real interaction owner with native effects replaced, and returns
/// the final history record it published for one run of `mode`.
@MainActor
func fixtureRun(mode: SableMode, settings: SableSettings, generation: any TextGenerating,
                testCase: XCTestCase) async throws -> RunRecord {
    let owner = RewriteInteraction(
        generation: generation,
        capture: { _ in "Synthetic sentense." },
        screenshot: { throw SableError.noSelectedText },
        writeClipboard: { _ in 1 },
        clipboardRevision: { 1 }
    )
    var records: [RunRecord] = []
    let finished = testCase.expectation(description: "run finished")
    owner.onRecord = { records.append($0) }
    owner.onEvent = { event in
        switch event {
        case let .captured(id, _, _): owner.run(id: id, mode: mode, settings: settings, input: "")
        case .failed, .review, .copied: finished.fulfill()
        case .running: break
        }
    }
    owner.begin(source: InteractionSource())
    await testCase.fulfillment(of: [finished], timeout: 5)
    return try XCTUnwrap(records.last)
}
