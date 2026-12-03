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
/// defaults for that session, and the first save would replace the file. So a
/// save goes through only once the file has been copied aside or moved away.
/// If the user repairs it instead, it is left exactly as repaired until a
/// restart loads it (`UnreadableFile`).
public final class SettingsPersistence {
    /// What became of a settings file this build could not read at launch. It
    /// decides whether a save may write, and it is what the Settings notice
    /// describes (`unreadableFileNotice`).
    public enum UnreadableFile: Equatable, Sendable {
        /// Copied to `copy`. Saves may replace the original.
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
    /// Nil when launch read a normal settings file. Otherwise the current
    /// state of the file that could not be read, re-examined by every save
    /// that is still held back.
    public private(set) var unreadableFile: UnreadableFile?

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
        if unreadableFile == .unprotected || unreadableFile == .repaired {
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
    }

    /// Decides whether a held-back save may go ahead, from what is on disk
    /// now. Every such save, automatic or not, would otherwise replace the only
    /// place the user's modes may still exist. Returns when writing is safe and
    /// throws when it is not, leaving the file untouched.
    private func releaseUnreadableFileGuard() throws {
        switch store.fileState() {
        case .missing:
            // Moving the file away is the user saying it can be replaced.
            unreadableFile = .movedAway
        case .readable:
            // The user repaired it. A copy would succeed now, but writing
            // this session's defaults over the repair is what must not
            // happen: the file stays byte for byte as repaired.
            unreadableFile = .repaired
            throw SaveFailure.repairedFileAwaitsRestart(file: store.settingsURL)
        case .unreadable:
            // Try again to keep it; the cause may have been temporary.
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
