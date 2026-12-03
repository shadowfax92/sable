import Foundation

/// Reads and writes the app-owned settings JSON. Unlike the old read-only YAML
/// config, this is the source of truth the in-app UI edits. First launch seeds
/// and persists `SableSettings.standard` so mode ids (and therefore their
/// hotkeys) stay stable from the very first run.
///
/// The file is shared across app versions, and a provider is stored by name. A
/// build that does not know a stored provider cannot decode the file at all,
/// and the app's autosave would then replace it with defaults. Two copies kept
/// beside the file guard the user's modes against that in both directions:
/// - `settings.unreadable-<date>.json`: a file this build could not read,
///   kept before the app starts on defaults (`loadPreservingUnreadableFile`).
/// - `settings.before-opencode.json`: the last file every older build can
///   still read, kept when a save first writes OpenCode (`save`).
public final class SableSettingsStore {
    public enum SaveError: Error {
        /// The copy that must exist before OpenCode is first written could not
        /// be made, so nothing was written. Distinct from a failed write of the
        /// settings file because the remedy differs: the previous settings are
        /// intact and only the OpenCode choice was refused.
        case preOpenCodeCopyFailed(copy: URL, underlying: Error)
    }

    /// File name of the copy kept when a save first writes OpenCode.
    public static let preOpenCodeCopyName = "settings.before-opencode.json"

    /// What app start got from the settings file.
    public struct Loaded {
        public let settings: SableSettings
        /// True when the file exists but could not be read, so `settings` are
        /// defaults standing in for it.
        public let isFallback: Bool
        /// Where the unreadable file was copied. Nil if it was readable, or if
        /// the copy itself failed.
        public let preservedCopy: URL?
    }

    private let url: URL

    public init(url: URL = SableSettingsStore.defaultURL()) {
        self.url = url
    }

    public var settingsURL: URL { url }

    /// The copy of the last settings file written before OpenCode was first
    /// selected. Releases before OpenCode support can read it.
    public var preOpenCodeCopyURL: URL {
        url.deletingLastPathComponent().appendingPathComponent(Self.preOpenCodeCopyName, isDirectory: false)
    }

    public static func defaultURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("sable", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }

    public func load() throws -> SableSettings {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let seed = SableSettings.standard
            try? save(seed)
            return seed
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SableSettings.self, from: data)
    }

    /// What is at the settings path right now.
    enum FileState { case missing, readable, unreadable }

    /// Looks at the file without changing anything. `load()` cannot answer
    /// this: it writes a seed when the file is missing.
    func fileState() -> FileState {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url),
              (try? JSONDecoder().decode(SableSettings.self, from: data)) != nil else { return .unreadable }
        return .readable
    }

    /// The load for app start, which must succeed. A file this build cannot
    /// read is usually one a newer build wrote, or a damaged hand edit. The app
    /// then runs on defaults, and its first autosave would replace the file and
    /// every custom mode in it, so the file is copied aside first. The copy is
    /// named after the file's modification date: starting again on the same
    /// file reuses the name instead of piling up copies.
    public func loadPreservingUnreadableFile() -> Loaded {
        do {
            return Loaded(settings: try load(), isFallback: false, preservedCopy: nil)
        } catch {
            return Loaded(settings: .standard, isFallback: true, preservedCopy: try? preserveUnreadableFile())
        }
    }

    public func save(_ settings: SableSettings) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Before the write, and failing the save if it fails: OpenCode must
        // never reach the file without the copy the UI promised.
        try keepPreOpenCodeCopyIfNeeded(for: settings)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try data.write(to: url, options: .atomic)
    }

    /// Releases before OpenCode support cannot decode a file that names it; they
    /// start on defaults and overwrite the file on the next edit. This build
    /// cannot change what those releases do, so when a save is about to write
    /// OpenCode into a file that does not have it yet, the current file is kept
    /// as the one an older release can be pointed back at. Each such transition
    /// replaces the copy, so it is always the newest pre-OpenCode state.
    private func keepPreOpenCodeCopyIfNeeded(for settings: SableSettings) throws {
        guard settings.uses(.openCode),
              let data = try? Data(contentsOf: url),
              let current = try? JSONDecoder().decode(SableSettings.self, from: data),
              !current.uses(.openCode) else { return }
        do {
            try data.write(to: preOpenCodeCopyURL, options: .atomic)
        } catch {
            throw SaveError.preOpenCodeCopyFailed(copy: preOpenCodeCopyURL, underlying: error)
        }
    }

    /// Copies the settings file aside under its `settings.unreadable-<date>`
    /// name and returns the copy, or nil when there is no file to keep. Used at
    /// launch, and again by `SettingsPersistence` while a file whose first copy
    /// failed is still waiting to be protected.
    @discardableResult
    func preserveUnreadableFile() throws -> URL? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let copy = url.deletingLastPathComponent()
            .appendingPathComponent("settings.unreadable-\(formatter.string(from: modified)).json", isDirectory: false)
        // Asked again about a file it already copied, there is nothing to
        // write, and so nothing that can fail.
        if (try? Data(contentsOf: copy)) == data { return copy }
        try data.write(to: copy, options: .atomic)
        return copy
    }
}
