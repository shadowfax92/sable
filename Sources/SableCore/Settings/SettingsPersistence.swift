import Foundation

/// The app's one path for loading and saving settings. It owns the rule that
/// settings take effect only once they are on disk.
///
/// The window edits its own copy and autosaves it. `saved` is the copy that
/// rewrites, hotkeys and the next launch all agree on: it changes only when a
/// write succeeds. A failed save therefore cannot leave the app running, or
/// billing, on a provider the file never received. The caller puts the window
/// back to `saved` and shows the failure.
///
/// It also guards a settings file this build could not read. The app runs on
/// defaults for that session, and its first save replaces the file. Until that
/// first write every save looks at the file again: it goes through only if the
/// file is still the unreadable one and has been copied aside, or has been
/// moved away. If the user repaired it instead, it is left exactly as repaired
/// until a restart loads it (`UnreadableFile`).
public final class SettingsPersistence {
    /// What became of a settings file this build could not read at launch. It
    /// decides whether a save may write, and it is what the Settings notice
    /// describes (`unreadableFileNotice`).
    public enum UnreadableFile: Equatable, Sendable {
        /// Copied to `copy`. A save may replace the original, as long as the
        /// file is still that unreadable one when the save looks.
        case preserved(copy: URL)
        /// Still on disk and unreadable, with no copy. Every save is refused.
        case unprotected
        /// Readable again: the user repaired it while Sable was running. Every
        /// save is refused, because it would write this session's defaults
        /// over the repair.
        case repaired
        /// The user moved it away. Saves write a new file.
        case movedAway
    }

    public enum SaveFailure: Error, Equatable, LocalizedError {
        /// The copy promised before OpenCode is first written could not be made.
        /// Nothing was written.
        case backupNotWritten(copy: URL, reason: String)
        /// The settings file could not be written.
        case notWritten(file: URL, reason: String)
        /// The file on disk is unreadable and has no copy. Saving would destroy it.
        case unreadableFileUnprotected(file: URL, reason: String)
        /// The file that was unreadable at launch can be read again. Saving
        /// would replace the user's repair with this session's defaults.
        case repairedFileAwaitsRestart(file: URL)

        public var errorDescription: String? {
            switch self {
            case let .backupNotWritten(copy, reason):
                return "Sable couldn't keep a copy of your settings at \(copy.path), so it did not switch to OpenCode. "
                    + "Your previous provider and settings are still in use. \(reason)"
            case let .notWritten(file, reason):
                return "Sable couldn't save your settings to \(file.path), so the last change was undone. "
                    + "Your previous settings are still in use. \(reason)"
            case let .unreadableFileUnprotected(file, reason):
                return "Sable can't read \(file.path) and couldn't keep a copy of it, so it is not saving changes over it. "
                    + "Move that file aside and make your change again, or repair it and restart Sable. \(reason)"
            case let .repairedFileAwaitsRestart(file):
                return "Sable did not save your change, because \(file.path) can be read again and saving would replace it. "
                    + "That file is unchanged. Restart Sable to load it."
            }
        }
    }

    private let store: SableSettingsStore
    /// The settings in effect: the last ones read from or written to disk.
    public private(set) var saved: SableSettings = .standard
    /// Nil when launch read a normal settings file. Otherwise what the last
    /// look found of the file that could not be read.
    public private(set) var unreadableFile: UnreadableFile?
    /// True from a launch on an unreadable file until this session first
    /// writes the settings file. Until then the file on disk is not this
    /// session's, so every save examines it again, whatever the last look
    /// found. A copy made at launch does not end this: the user can still
    /// repair the file before the first save, and that copy holds the earlier
    /// unreadable bytes, not the repair. After the first write the file is the
    /// session's own and saves are ordinary.
    private var fileAwaitsFirstWrite = false

    public init(store: SableSettingsStore = SableSettingsStore()) {
        self.store = store
    }

    public var settingsURL: URL { store.settingsURL }

    /// The load for app start. An unreadable file yields defaults that stand in
    /// for it; `Loaded` says so and where the file was copied.
    public func load() -> SableSettingsStore.Loaded {
        let loaded = store.loadPreservingUnreadableFile()
        saved = loaded.settings
        unreadableFile = loaded.isFallback ? (loaded.preservedCopy.map { .preserved(copy: $0) } ?? .unprotected) : nil
        fileAwaitsFirstWrite = loaded.isFallback
        return loaded
    }

    /// The standing notice for a session that started on an unreadable file,
    /// or nil for a normal one. It is derived from `unreadableFile`, so after
    /// any save attempt it still says what is true of the file: it never
    /// promises protection once a save has gone through, or the reverse.
    public var unreadableFileNotice: String? {
        guard let unreadableFile else { return nil }
        let file = store.settingsURL.path
        let start = "Sable couldn't read its settings file and started with defaults. "
        switch unreadableFile {
        case .preserved(let copy):
            return start + "Your previous file was kept at \(copy.path)."
        case .unprotected:
            return start + "It couldn't keep a copy of that file, so it won't save changes over it. "
                + "Move \(file) aside to start over, or repair it and restart Sable."
        case .repaired:
            return start + "\(file) can be read again, so Sable is leaving it as it is and saving nothing over it. "
                + "Restart Sable to load it."
        case .movedAway:
            return start + "That file has since been moved away, so changes are now saved to a new \(file)."
        }
    }

    /// Writes `settings` and adopts them as `saved`. Throws `SaveFailure`
    /// without changing `saved` when anything on the way fails.
    public func save(_ settings: SableSettings) throws {
        if fileAwaitsFirstWrite {
            try releaseUnreadableFileGuard()
        }
        do {
            try store.save(settings)
        } catch let SableSettingsStore.SaveError.preOpenCodeCopyFailed(copy, underlying) {
            throw SaveFailure.backupNotWritten(copy: copy, reason: underlying.localizedDescription)
        } catch {
            throw SaveFailure.notWritten(file: store.settingsURL, reason: error.localizedDescription)
        }
        saved = settings
        fileAwaitsFirstWrite = false
    }

    /// Decides whether a save may replace a file this session has not written
    /// yet, from what is on disk now. Every such save, automatic or not, could
    /// otherwise replace the only place the user's modes still exist. Returns
    /// when writing is safe and throws when it is not, leaving the file
    /// untouched.
    private func releaseUnreadableFileGuard() throws {
        switch store.fileState() {
        case .missing:
            // Moving the file away is the user saying it can be replaced. A
            // copy made earlier is still where the notice says it is.
            if case .preserved = unreadableFile { return }
            unreadableFile = .movedAway
        case .readable:
            // The user repaired it. Writing this session's defaults over the
            // repair is what must not happen, and an earlier copy does not
            // make it safe: that copy holds the unreadable bytes. The file
            // stays byte for byte as repaired.
            unreadableFile = .repaired
            throw SaveFailure.repairedFileAwaitsRestart(file: store.settingsURL)
        case .unreadable:
            // Keep what is about to be replaced. After a copy at launch this
            // finds that copy already made; after a failed one it tries again,
            // because the cause may have been temporary.
            do {
                guard let copy = try store.preserveUnreadableFile() else {
                    unreadableFile = .movedAway
                    return
                }
                unreadableFile = .preserved(copy: copy)
            } catch {
                unreadableFile = .unprotected
                throw SaveFailure.unreadableFileUnprotected(file: store.settingsURL, reason: error.localizedDescription)
            }
        }
    }
}
