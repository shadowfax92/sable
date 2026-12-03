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
/// It also guards a settings file this build could not read. The first save
/// replaces that file, so when no copy of it could be kept, every save is
/// refused until a copy succeeds or the file is gone.
public final class SettingsPersistence {
    public enum SaveFailure: Error, Equatable, LocalizedError {
        /// The copy promised before OpenCode is first written could not be made.
        /// Nothing was written.
        case backupNotWritten(copy: URL, reason: String)
        /// The settings file could not be written.
        case notWritten(file: URL, reason: String)
        /// The file on disk is unreadable and has no copy. Saving would destroy it.
        case unreadableFileUnprotected(file: URL, reason: String)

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
            }
        }
    }

    private let store: SableSettingsStore
    /// The settings in effect: the last ones read from or written to disk.
    public private(set) var saved: SableSettings = .standard
    /// True while the file on disk is one this build could not read and could
    /// not copy aside. See `save`.
    private var guardsUnreadableFile = false

    public init(store: SableSettingsStore = SableSettingsStore()) {
        self.store = store
    }

    public var settingsURL: URL { store.settingsURL }

    /// The load for app start. An unreadable file yields defaults that stand in
    /// for it; `Loaded` says so and where the file was copied.
    public func load() -> SableSettingsStore.Loaded {
        let loaded = store.loadPreservingUnreadableFile()
        saved = loaded.settings
        guardsUnreadableFile = loaded.isFallback && loaded.preservedCopy == nil
        return loaded
    }

    /// Writes `settings` and adopts them as `saved`. Throws `SaveFailure`
    /// without changing `saved` when anything on the way fails.
    public func save(_ settings: SableSettings) throws {
        if guardsUnreadableFile {
            // Every save, automatic or not, would replace the only copy of a
            // file that may hold the user's modes. Try again to keep it: the
            // cause may have been temporary, or the user may have moved the
            // file away, which is their way of saying it can be replaced.
            do {
                try store.preserveUnreadableFile()
                guardsUnreadableFile = false
            } catch {
                throw SaveFailure.unreadableFileUnprotected(file: store.settingsURL, reason: error.localizedDescription)
            }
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
}
