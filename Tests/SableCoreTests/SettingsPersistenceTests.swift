import XCTest
@testable import SableCore

/// Settings take effect only once they are on disk. These fixtures fail a save
/// in each way the app can meet and check what stays in effect: the previous
/// settings, the previous provider, and the bytes of the file.
final class SettingsPersistenceTests: XCTestCase {
    /// An app-wide choice and a different one on a mode, neither using OpenCode.
    private let preOpenCodeFile = """
    {"generation":{"provider":"chatGPT","model":"gpt-6-luna"},"resultHandling":"review","timeoutSeconds":120,
     "modes":[{"id":"00000000-0000-0000-0000-000000000001","name":"Fix Grammar","instruction":"Fix spelling and grammar.",
               "runtimeID":"claude","model":"sonnet","requiresInput":false,
               "generation":{"provider":"chatGPT","model":"gpt-5.6-terra"}}]}
    """

    /// The copy promised before OpenCode is first written cannot be made. The
    /// OpenCode choice must not take effect, and it must not poison later saves.
    func testAFailedPreOpenCodeCopyLeavesThePreviousProviderInEffect() throws {
        let url = try temporaryFile()
        let original = Data(preOpenCodeFile.utf8)
        try original.write(to: url)
        let store = SableSettingsStore(url: url)
        // Something already occupies the copy's name, so it cannot be written.
        try FileManager.default.createDirectory(at: store.preOpenCodeCopyURL, withIntermediateDirectories: true)
        let persistence = SettingsPersistence(store: store)
        let loaded = persistence.load().settings

        var choosingOpenCode = loaded
        choosingOpenCode.generation = GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5")
        XCTAssertThrowsError(try persistence.save(choosingOpenCode)) { error in
            guard case .backupNotWritten(let copy, _) = error as? SettingsPersistence.SaveFailure else {
                return XCTFail("Expected backupNotWritten, got \(error)")
            }
            XCTAssertEqual(copy, store.preOpenCodeCopyURL)
            let text = error.localizedDescription
            XCTAssertTrue(text.contains(store.preOpenCodeCopyURL.path), text)
            XCTAssertTrue(text.contains("did not switch to OpenCode"), text)
        }
        XCTAssertEqual(persistence.saved, loaded, "What rewrites run on is unchanged")
        XCTAssertEqual(persistence.saved.generation, GenerationSelection(provider: .chatGPT, model: "gpt-6-luna"))
        XCTAssertEqual(try Data(contentsOf: url), original, "The file is unchanged")

        // The app puts the window back to `saved`. An edit made from there has
        // nothing to do with OpenCode and must save.
        var renamed = persistence.saved
        renamed.modes[0].name = "Fix Grammar (edited)"
        renamed.timeoutSeconds = 45
        try persistence.save(renamed)
        XCTAssertEqual(persistence.saved, renamed)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.modes[0].name, "Fix Grammar (edited)")
        XCTAssertEqual(reloaded.generation.provider, .chatGPT)
        XCTAssertEqual(reloaded.modes[0].generation, GenerationSelection(provider: .chatGPT, model: "gpt-5.6-terra"))
    }

    /// The settings file itself cannot be written.
    func testAFailedWriteLeavesThePreviousSettingsInEffect() throws {
        let url = try temporaryFile()
        let original = Data(preOpenCodeFile.utf8)
        try original.write(to: url)
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load().settings
        let directory = url.deletingLastPathComponent()
        // An atomic write creates its file in the directory, so a read-only
        // directory fails it without touching the existing file.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        var edited = loaded
        edited.generation = GenerationSelection(provider: .openRouter, model: "vendor/model")
        edited.modes[0].name = "Renamed"
        XCTAssertThrowsError(try persistence.save(edited)) { error in
            guard case .notWritten(let file, _) = error as? SettingsPersistence.SaveFailure else {
                return XCTFail("Expected notWritten, got \(error)")
            }
            XCTAssertEqual(file, url)
            XCTAssertTrue(error.localizedDescription.contains(url.path), error.localizedDescription)
        }
        XCTAssertEqual(persistence.saved, loaded)
        XCTAssertEqual(try Data(contentsOf: url), original)

        // Once the cause is gone the same edit saves and takes effect.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try persistence.save(edited)
        XCTAssertEqual(persistence.saved, edited)
        XCTAssertEqual(try SableSettingsStore(url: url).load(), edited)
    }

    /// A file this build cannot read, whose copy could not be kept either. The
    /// write itself would succeed here, so only the guard stands between a save
    /// and the one place the user's modes still exist.
    func testAnUnreadableFileWithoutACopyIsNotSavedOver() throws {
        let (url, unreadable, blockedCopy) = try unreadableFileWithBlockedCopy()
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))

        let loaded = persistence.load()
        XCTAssertTrue(loaded.isFallback)
        XCTAssertNil(loaded.preservedCopy)

        // Both kinds of save the app makes: the user's edit, and the provider
        // adopted after a ChatGPT sign-in.
        var edited = loaded.settings
        edited.timeoutSeconds = 45
        var signedIn = loaded.settings
        signedIn.generation = GenerationSelection(provider: .chatGPT)
        for attempt in [edited, signedIn] {
            XCTAssertThrowsError(try persistence.save(attempt)) { error in
                guard case .unreadableFileUnprotected(let file, _) = error as? SettingsPersistence.SaveFailure else {
                    return XCTFail("Expected unreadableFileUnprotected, got \(error)")
                }
                XCTAssertEqual(file, url)
            }
            XCTAssertEqual(persistence.saved, loaded.settings)
            XCTAssertEqual(try Data(contentsOf: url), unreadable, "The unreadable file is untouched")
        }

        // Once the copy can be made, the next save keeps it first and proceeds.
        try FileManager.default.removeItem(at: blockedCopy)
        try persistence.save(edited)
        XCTAssertEqual(try Data(contentsOf: blockedCopy), unreadable)
        XCTAssertEqual(persistence.saved, edited)
        XCTAssertEqual(try SableSettingsStore(url: url).load(), edited)
    }

    /// Moving the unreadable file away is the user's own recovery: there is
    /// nothing left to destroy, so saving resumes.
    func testMovingTheUnreadableFileAwayLetsSavesResume() throws {
        let (url, unreadable, _) = try unreadableFileWithBlockedCopy()
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        var edited = persistence.load().settings
        edited.timeoutSeconds = 45
        XCTAssertThrowsError(try persistence.save(edited))

        let movedAside = url.deletingLastPathComponent().appendingPathComponent("kept-by-the-user.json")
        try FileManager.default.moveItem(at: url, to: movedAside)
        try persistence.save(edited)
        XCTAssertEqual(persistence.saved, edited)
        XCTAssertEqual(try Data(contentsOf: movedAside), unreadable)
    }

    /// An unreadable file whose copy was kept needs no guard: the first save
    /// may replace it.
    func testAnUnreadableFileWithACopyCanBeSavedOver() throws {
        let url = try temporaryFile()
        let unreadable = Data(preOpenCodeFile.replacingOccurrences(of: "chatGPT", with: "providerFromANewerBuild").utf8)
        try unreadable.write(to: url)
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load()
        let copy = try XCTUnwrap(loaded.preservedCopy)

        try persistence.save(loaded.settings)
        XCTAssertEqual(try Data(contentsOf: copy), unreadable)
        XCTAssertEqual(persistence.saved, loaded.settings)
    }

    /// A settings file from a newer build, with a directory sitting where its
    /// `settings.unreadable-<date>` copy would go.
    private func unreadableFileWithBlockedCopy() throws -> (file: URL, bytes: Data, blockedCopy: URL) {
        let url = try temporaryFile()
        let unreadable = Data(preOpenCodeFile.replacingOccurrences(of: "chatGPT", with: "providerFromANewerBuild").utf8)
        try unreadable.write(to: url)
        // The copy is named after the file's modification date. Make it once to
        // learn the name, then put a directory there.
        let copy = try XCTUnwrap(try SableSettingsStore(url: url).preserveUnreadableFile())
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        return (url, unreadable, copy)
    }

    private func temporaryFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("settings.json")
    }
}
