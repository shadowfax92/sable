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
        XCTAssertNil(persistence.unreadableFile, "A file that loads normally has nothing to guard")
        XCTAssertNil(persistence.unreadableFileNotice)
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
        XCTAssertEqual(persistence.unreadableFile, .unprotected)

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
            // The copy still fails, so the protection and its notice stay.
            XCTAssertEqual(persistence.unreadableFile, .unprotected)
            let notice = try XCTUnwrap(persistence.unreadableFileNotice)
            XCTAssertTrue(notice.contains("won't save changes over it"), notice)
            XCTAssertTrue(notice.contains(url.path), notice)
        }

        // Once the copy can be made, the next save keeps it first and proceeds.
        try FileManager.default.removeItem(at: blockedCopy)
        try persistence.save(edited)
        XCTAssertEqual(try Data(contentsOf: blockedCopy), unreadable)
        XCTAssertEqual(persistence.saved, edited)
        XCTAssertEqual(try SableSettingsStore(url: url).load(), edited)
        // The notice now says where the original went, and no longer claims
        // that nothing is saved over it.
        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: blockedCopy))
        let notice = try XCTUnwrap(persistence.unreadableFileNotice)
        XCTAssertTrue(notice.contains("was kept at \(blockedCopy.path)"), notice)
        XCTAssertFalse(notice.contains("won't save"), notice)
    }

    /// The user repairs the file while Sable is still running on defaults. A
    /// copy of it would now succeed, but saving would put those defaults in
    /// its place. The repair must stay byte for byte, through every kind of
    /// save, until a restart loads it.
    func testAFileRepairedWhileSableRunsIsLeftUnchangedUntilRestart() throws {
        let (url, _, _) = try unreadableFileWithBlockedCopy()
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load()
        var edited = loaded.settings
        edited.timeoutSeconds = 45
        XCTAssertThrowsError(try persistence.save(edited), "Guarded while unreadable")

        let repaired = Data(preOpenCodeFile.replacingOccurrences(of: "Fix Grammar", with: "Owner Custom Mode").utf8)
        try repaired.write(to: url)
        // A new modification date gives the copy a name nothing occupies.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_577_836_800)], ofItemAtPath: url.path)

        var signedIn = loaded.settings
        signedIn.generation = GenerationSelection(provider: .chatGPT)
        for attempt in [edited, signedIn] {
            XCTAssertThrowsError(try persistence.save(attempt)) { error in
                guard case .repairedFileAwaitsRestart(let file) = error as? SettingsPersistence.SaveFailure else {
                    return XCTFail("Expected repairedFileAwaitsRestart, got \(error)")
                }
                XCTAssertEqual(file, url)
                let text = error.localizedDescription
                XCTAssertTrue(text.contains("Restart Sable"), text)
                XCTAssertTrue(text.contains("unchanged"), text)
            }
            XCTAssertEqual(try Data(contentsOf: url), repaired, "The repaired file is byte-identical")
            XCTAssertEqual(persistence.saved, loaded.settings, "The session's defaults stay in effect")
            XCTAssertEqual(persistence.unreadableFile, .repaired)
        }
        let notice = try XCTUnwrap(persistence.unreadableFileNotice)
        XCTAssertTrue(notice.contains("can be read again"), notice)
        XCTAssertTrue(notice.contains("Restart Sable to load it"), notice)
        XCTAssertFalse(notice.contains("Move"), notice)
        // The repair was not turned into an "unreadable" copy either.
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertFalse(names.contains("settings.unreadable-20200101-000000.json"), "\(names)")

        // The restart: a new session reads the repaired file as an ordinary one.
        let restarted = SettingsPersistence(store: SableSettingsStore(url: url))
        let reloaded = restarted.load()
        XCTAssertFalse(reloaded.isFallback)
        XCTAssertNil(restarted.unreadableFile)
        XCTAssertNil(restarted.unreadableFileNotice)
        XCTAssertEqual(reloaded.settings.modes.map(\.name), ["Owner Custom Mode"])
        XCTAssertEqual(reloaded.settings.modes[0].generation, GenerationSelection(provider: .chatGPT, model: "gpt-5.6-terra"))
    }

    /// The copy at launch succeeds, so nothing holds saves back, and the user
    /// repairs the file before Sable first saves. That copy holds the earlier
    /// unreadable bytes, not the repair, so the repair must still be left byte
    /// for byte until a restart loads it.
    func testAFileRepairedAfterASuccessfulStartupBackupIsLeftUnchanged() throws {
        let url = try temporaryFile()
        let unreadable = Data(preOpenCodeFile.replacingOccurrences(of: "chatGPT", with: "providerFromANewerBuild").utf8)
        try unreadable.write(to: url)
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load()
        let copy = try XCTUnwrap(loaded.preservedCopy)
        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: copy))

        let repaired = Data(preOpenCodeFile.replacingOccurrences(of: "Fix Grammar", with: "Owner Custom Mode").utf8)
        try repaired.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_577_836_800)], ofItemAtPath: url.path)

        // The user's edit, then the provider adopted after a ChatGPT sign-in.
        var edited = loaded.settings
        edited.timeoutSeconds = 45
        var signedIn = loaded.settings
        signedIn.generation = GenerationSelection(provider: .chatGPT)
        for attempt in [edited, signedIn] {
            XCTAssertThrowsError(try persistence.save(attempt)) { error in
                guard case .repairedFileAwaitsRestart(let file) = error as? SettingsPersistence.SaveFailure else {
                    return XCTFail("Expected repairedFileAwaitsRestart, got \(error)")
                }
                XCTAssertEqual(file, url)
            }
            XCTAssertEqual(try Data(contentsOf: url), repaired, "The repaired file is byte-identical")
            XCTAssertEqual(persistence.saved, loaded.settings)
            XCTAssertEqual(persistence.unreadableFile, .repaired)
        }
        let notice = try XCTUnwrap(persistence.unreadableFileNotice)
        XCTAssertTrue(notice.contains("can be read again"), notice)
        XCTAssertTrue(notice.contains("Restart Sable to load it"), notice)
        // The launch copy is still the earlier unreadable file, and the repair
        // was not copied aside under an "unreadable" name.
        XCTAssertEqual(try Data(contentsOf: copy), unreadable)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted(),
                       [copy.lastPathComponent, "settings.json"].sorted())

        let restarted = SettingsPersistence(store: SableSettingsStore(url: url))
        let reloaded = restarted.load()
        XCTAssertFalse(reloaded.isFallback)
        XCTAssertNil(restarted.unreadableFileNotice)
        XCTAssertEqual(reloaded.settings.modes.map(\.name), ["Owner Custom Mode"])
    }

    /// The copy succeeded but the settings write itself failed, so the file
    /// is still not this session's. A repair made after that failed write is
    /// protected like any other.
    func testAFileRepairedAfterAFailedFirstWriteIsLeftUnchanged() throws {
        let url = try temporaryFile()
        let unreadable = Data(preOpenCodeFile.replacingOccurrences(of: "chatGPT", with: "providerFromANewerBuild").utf8)
        try unreadable.write(to: url)
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load()
        let copy = try XCTUnwrap(loaded.preservedCopy)
        var edited = loaded.settings
        edited.timeoutSeconds = 45

        // An immutable file can be read and copied but not replaced, so the
        // copy is in place and only the settings write fails.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path) }
        XCTAssertThrowsError(try persistence.save(edited)) { error in
            guard case .notWritten = error as? SettingsPersistence.SaveFailure else {
                return XCTFail("Expected notWritten, got \(error)")
            }
        }
        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: copy))
        XCTAssertEqual(try Data(contentsOf: url), unreadable)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
        let repaired = Data(preOpenCodeFile.utf8)
        try repaired.write(to: url)
        XCTAssertThrowsError(try persistence.save(edited)) { error in
            guard case .repairedFileAwaitsRestart = error as? SettingsPersistence.SaveFailure else {
                return XCTFail("Expected repairedFileAwaitsRestart, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), repaired)
        XCTAssertEqual(persistence.saved, loaded.settings)
    }

    /// The likely way into the guard: a file Sable has no permission to read,
    /// so neither the load nor the copy can open it. Restoring the permission
    /// is a repair like any other.
    func testAFileWithoutReadPermissionIsGuardedAndSurvivesItsRepair() throws {
        let url = try temporaryFile()
        let original = Data(preOpenCodeFile.utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))

        let loaded = persistence.load()
        XCTAssertTrue(loaded.isFallback)
        XCTAssertNil(loaded.preservedCopy)
        var edited = loaded.settings
        edited.timeoutSeconds = 45
        XCTAssertThrowsError(try persistence.save(edited)) { error in
            guard case .unreadableFileUnprotected = error as? SettingsPersistence.SaveFailure else {
                return XCTFail("Expected unreadableFileUnprotected, got \(error)")
            }
        }
        XCTAssertEqual(persistence.unreadableFile, .unprotected)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original, "The guarded save wrote nothing")
        XCTAssertThrowsError(try persistence.save(edited)) { error in
            guard case .repairedFileAwaitsRestart = error as? SettingsPersistence.SaveFailure else {
                return XCTFail("Expected repairedFileAwaitsRestart, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(persistence.unreadableFile, .repaired)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["settings.json"])
    }

    /// A repaired file is not a dead end: moving it away afterwards is still
    /// the user's way to let this session save.
    func testARepairedFileThatIsThenMovedAwayLetsSavesResume() throws {
        let (url, _, _) = try unreadableFileWithBlockedCopy()
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        var edited = persistence.load().settings
        edited.timeoutSeconds = 45
        let repaired = Data(preOpenCodeFile.utf8)
        try repaired.write(to: url)
        XCTAssertThrowsError(try persistence.save(edited))
        XCTAssertEqual(persistence.unreadableFile, .repaired)

        let movedAside = url.deletingLastPathComponent().appendingPathComponent("kept-by-the-user.json")
        try FileManager.default.moveItem(at: url, to: movedAside)
        try persistence.save(edited)
        XCTAssertEqual(persistence.unreadableFile, .movedAway)
        XCTAssertEqual(persistence.saved, edited)
        XCTAssertEqual(try Data(contentsOf: movedAside), repaired)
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
        XCTAssertEqual(persistence.unreadableFile, .movedAway)
        let notice = try XCTUnwrap(persistence.unreadableFileNotice)
        XCTAssertTrue(notice.contains("moved away"), notice)
        XCTAssertFalse(notice.contains("won't save"), notice)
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

        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: copy))
        try persistence.save(loaded.settings)
        XCTAssertEqual(try Data(contentsOf: copy), unreadable)
        XCTAssertEqual(persistence.saved, loaded.settings)
        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: copy))
        XCTAssertEqual(persistence.unreadableFileNotice,
                       "Sable couldn't read its settings file and started with defaults. Your previous file was kept at \(copy.path).")

        // From its first write on, the file is this session's own. Later saves
        // are ordinary: they are not mistaken for a repair to protect, and
        // they add no further copy.
        var edited = loaded.settings
        edited.timeoutSeconds = 45
        try persistence.save(edited)
        XCTAssertEqual(persistence.saved, edited)
        XCTAssertEqual(try SableSettingsStore(url: url).load(), edited)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted(),
                       [copy.lastPathComponent, "settings.json"].sorted())
    }

    /// The copy made at launch is found, not written a second time, when the
    /// first save looks at the file again. Here it could not be: the copy is
    /// immutable. The ordinary fallback save must not come to depend on a
    /// second copy succeeding.
    func testACopyMadeAtLaunchIsNotWrittenAgainByTheFirstSave() throws {
        let url = try temporaryFile()
        let unreadable = Data(preOpenCodeFile.replacingOccurrences(of: "chatGPT", with: "providerFromANewerBuild").utf8)
        try unreadable.write(to: url)
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load()
        let copy = try XCTUnwrap(loaded.preservedCopy)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: copy.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: copy.path) }

        try persistence.save(loaded.settings)
        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: copy))
        XCTAssertEqual(try Data(contentsOf: copy), unreadable)
        XCTAssertEqual(try SableSettingsStore(url: url).load(), loaded.settings)
    }

    /// After a copy at launch, moving the unreadable original away before the
    /// first save changes nothing about the copy, and saving goes ahead.
    func testMovingAFileThatWasCopiedAtLaunchKeepsTheCopyInTheNotice() throws {
        let url = try temporaryFile()
        let unreadable = Data(preOpenCodeFile.replacingOccurrences(of: "chatGPT", with: "providerFromANewerBuild").utf8)
        try unreadable.write(to: url)
        let persistence = SettingsPersistence(store: SableSettingsStore(url: url))
        let loaded = persistence.load()
        let copy = try XCTUnwrap(loaded.preservedCopy)
        try FileManager.default.removeItem(at: url)

        try persistence.save(loaded.settings)
        XCTAssertEqual(persistence.unreadableFile, .preserved(copy: copy))
        XCTAssertEqual(try Data(contentsOf: copy), unreadable)
        XCTAssertEqual(try SableSettingsStore(url: url).load(), loaded.settings)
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
