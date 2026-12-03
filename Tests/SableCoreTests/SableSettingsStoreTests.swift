import XCTest
@testable import SableCore

final class SableSettingsStoreTests: XCTestCase {
    func testLoadSeedsStandardSettingsAndPersists() throws {
        let url = try temporaryFile()
        let store = SableSettingsStore(url: url)

        let loaded = try store.load()

        XCTAssertEqual(loaded.modes.count, SableSettings.defaultModes.count)
        XCTAssertNotNil(loaded.defaultMode)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "seed should be written so mode ids stay stable")
    }

    func testSeededModeIDsStayStableAcrossLoads() throws {
        let url = try temporaryFile()
        let store = SableSettingsStore(url: url)

        let first = try store.load()
        let second = try store.load()

        XCTAssertEqual(first.modes.map(\.id), second.modes.map(\.id))
    }

    func testRoundTripsCustomSettings() throws {
        let url = try temporaryFile()
        let store = SableSettingsStore(url: url)
        let mode = SableMode(
            name: "Translate",
            symbol: "globe",
            instruction: "Translate to French.",
            runtimeID: .codex,
            model: "gpt-5.5",
            requiresInput: true
        )
        let settings = SableSettings(
            modes: [mode],
            runtimePaths: RuntimeSettings(claudePath: "/bin/claude", codexPath: "/bin/codex"),
            cwd: "~/work",
            timeoutSeconds: 90,
            defaultModeID: mode.id
        )

        try store.save(settings)

        XCTAssertEqual(try store.load(), settings)
    }

    func testDefaultModeFallsBackToFirstWhenIDMissing() {
        let settings = SableSettings(modes: SableSettings.defaultModes, defaultModeID: UUID())
        XCTAssertEqual(settings.defaultMode, settings.modes.first)
    }

    func testRoundTripsMoreThanSixModes() throws {
        let url = try temporaryFile()
        let store = SableSettingsStore(url: url)
        let modes = (0..<12).map {
            SableMode(name: "Mode \($0)", symbol: "sparkles", instruction: "Rewrite \($0).")
        }
        let settings = SableSettings(modes: modes, defaultModeID: modes[7].id)

        try store.save(settings)

        XCTAssertEqual(try store.load(), settings)
    }

    // MARK: Settings shared across app versions

    /// The settings file of a release from before OpenCode support: an app-wide
    /// ChatGPT choice, one mode with its own model, one mode that inherits.
    private let preOpenCodeFile = """
    {"generation":{"provider":"chatGPT","model":"gpt-6-luna"},"resultHandling":"review","timeoutSeconds":120,
     "modes":[{"id":"00000000-0000-0000-0000-000000000001","name":"Fix Grammar","instruction":"Fix spelling and grammar.",
               "runtimeID":"claude","model":"sonnet","requiresInput":false,
               "generation":{"provider":"chatGPT","model":"gpt-5.6-terra"}},
              {"id":"00000000-0000-0000-0000-000000000002","name":"Email","instruction":"Write an email.",
               "runtimeID":"codex","model":"gpt-5.5","requiresInput":true}]}
    """

    func testOpenCodeSelectionsRoundTripAndLeaveEveryOtherChoiceUntouched() throws {
        let url = try temporaryFile()
        try Data(preOpenCodeFile.utf8).write(to: url)
        let store = SableSettingsStore(url: url)
        let before = try store.load()

        // Only the Email mode is switched. Nothing else may change with it.
        var after = before
        after.modes[1].generation = GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5")
        try store.save(after)
        let reloaded = try store.load()

        XCTAssertEqual(reloaded, after)
        XCTAssertEqual(reloaded.generation, GenerationSelection(provider: .chatGPT, model: "gpt-6-luna"))
        XCTAssertEqual(reloaded.modes[0], before.modes[0])
        XCTAssertEqual(reloaded.modes[1].runtimeID, .codex, "The CLI harness and alias stay for a later return to the CLI")
        XCTAssertEqual(reloaded.modes[1].model, "gpt-5.5")
        XCTAssertEqual(reloaded.generationSelection(for: reloaded.modes[1]), GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5"))
        XCTAssertTrue(reloaded.uses(.openCode))
        XCTAssertFalse(before.uses(.openCode))

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let modes = try XCTUnwrap(json["modes"] as? [[String: Any]])
        XCTAssertEqual((modes[1]["generation"] as? [String: Any])?["provider"] as? String, "openCode")
    }

    /// Releases before OpenCode support cannot read a file that names it, and
    /// overwrite it with defaults. The first save that writes OpenCode keeps the
    /// file those releases can still read.
    func testFirstSaveThatNamesOpenCodeKeepsTheLastFileOlderBuildsCanRead() throws {
        let url = try temporaryFile()
        let original = Data(preOpenCodeFile.utf8)
        try original.write(to: url)
        let store = SableSettingsStore(url: url)
        var settings = try store.load()

        // An ordinary save keeps no copy.
        settings.timeoutSeconds = 90
        try store.save(settings)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.preOpenCodeCopyURL.path))
        let beforeOpenCode = try Data(contentsOf: url)

        settings.generation = GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5")
        try store.save(settings)
        XCTAssertEqual(try Data(contentsOf: store.preOpenCodeCopyURL), beforeOpenCode)
        let kept = try JSONDecoder().decode(SableSettings.self, from: Data(contentsOf: store.preOpenCodeCopyURL))
        XCTAssertFalse(kept.uses(.openCode))
        XCTAssertEqual(kept.modes.map(\.name), ["Fix Grammar", "Email"])

        // Later saves that still name OpenCode must not replace the copy with
        // a file older builds cannot read.
        settings.timeoutSeconds = 60
        try store.save(settings)
        XCTAssertEqual(try Data(contentsOf: store.preOpenCodeCopyURL), beforeOpenCode)

        // Leaving OpenCode and returning refreshes the copy to the newest
        // readable state.
        settings.generation = GenerationSelection(provider: .chatGPT)
        try store.save(settings)
        let newest = try Data(contentsOf: url)
        settings.modes[0].generation = GenerationSelection(provider: .openCode, model: "glm-5.3")
        try store.save(settings)
        XCTAssertEqual(try Data(contentsOf: store.preOpenCodeCopyURL), newest)
    }

    /// A file this build cannot decode, here one that names a provider from a
    /// newer build, must survive the app starting on defaults and saving them.
    func testUnreadableSettingsAreCopiedAsideBeforeDefaultsCanReplaceThem() throws {
        let url = try temporaryFile()
        let newer = Data(preOpenCodeFile.replacingOccurrences(of: "\"provider\":\"chatGPT\",\"model\":\"gpt-6-luna\"",
                                                             with: "\"provider\":\"providerFromANewerBuild\"").utf8)
        try newer.write(to: url)
        let store = SableSettingsStore(url: url)
        XCTAssertThrowsError(try store.load())

        let loaded = store.loadPreservingUnreadableFile()
        XCTAssertTrue(loaded.isFallback)
        XCTAssertEqual(loaded.settings, .standard)
        let copy = try XCTUnwrap(loaded.preservedCopy)
        XCTAssertEqual(copy.deletingLastPathComponent(), url.deletingLastPathComponent())
        XCTAssertTrue(copy.lastPathComponent.hasPrefix("settings.unreadable-"), copy.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: copy), newer)
        XCTAssertEqual(try Data(contentsOf: url), newer, "Loading alone changes nothing")

        // Starting again on the same file reuses the copy instead of adding one.
        XCTAssertEqual(store.loadPreservingUnreadableFile().preservedCopy, copy)

        // What the app's autosave does next can no longer destroy the modes.
        try store.save(loaded.settings)
        XCTAssertEqual(try Data(contentsOf: copy), newer)

        let readable = store.loadPreservingUnreadableFile()
        XCTAssertFalse(readable.isFallback)
        XCTAssertNil(readable.preservedCopy)
    }

    func testReadableAndMissingSettingsLoadWithoutAFallback() throws {
        let url = try temporaryFile()
        let store = SableSettingsStore(url: url)
        let seeded = store.loadPreservingUnreadableFile()
        XCTAssertFalse(seeded.isFallback)
        XCTAssertNil(seeded.preservedCopy)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["settings.json"])
    }

    func testModeSearchBlankQueryPreservesOrder() {
        let modes = [
            SableMode(name: "Tweet Dax", symbol: "quote.bubble", instruction: "", model: "sonnet"),
            SableMode(name: "Translate", symbol: "globe", instruction: "", runtimeID: .codex, model: "gpt-5.3-codex"),
        ]

        XCTAssertEqual(ModeSearch.filter(modes, query: ""), modes)
        XCTAssertEqual(ModeSearch.filter(modes, query: "   "), modes)
    }

    func testModeSearchMatchesNameSymbolRuntimeAndModel() {
        let tweet = SableMode(name: "Tweet Dax", symbol: "quote.bubble", instruction: "", model: "sonnet")
        let translate = SableMode(
            name: "Translate",
            symbol: "globe",
            instruction: "",
            runtimeID: .codex,
            model: "gpt-5.3-codex"
        )
        let modes = [tweet, translate]

        XCTAssertEqual(ModeSearch.filter(modes, query: "tweet"), [tweet])
        XCTAssertEqual(ModeSearch.filter(modes, query: "globe"), [translate])
        XCTAssertEqual(ModeSearch.filter(modes, query: "codex"), [translate])
        XCTAssertEqual(ModeSearch.filter(modes, query: "SONNET"), [tweet])
    }

    func testModeSearchRequiresEveryQueryToken() {
        let tweet = SableMode(name: "Tweet Dax", symbol: "quote.bubble", instruction: "", model: "sonnet")
        let newsletter = SableMode(name: "Tweet Newsletter", symbol: "envelope", instruction: "", model: "opus")

        XCTAssertEqual(ModeSearch.filter([tweet, newsletter], query: "tweet sonnet"), [tweet])
        XCTAssertEqual(ModeSearch.filter([tweet, newsletter], query: "tweet haiku"), [])
    }

    private func temporaryFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }
}
