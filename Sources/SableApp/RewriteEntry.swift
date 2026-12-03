import Foundation
import SableCore

/// How a rewrite was started: from the mode picker, or straight into one mode
/// by its shortcut or by Try again.
///
/// A mode is carried by id, never as a `SableMode` value. A value is a
/// snapshot, and Try again arrives after the user has had time to change the
/// failed mode's provider or model, or to delete the mode. `AppCoordinator`
/// resolves the id against the saved settings each time a rewrite starts, so
/// a rewrite always uses the mode as it is saved now.
enum RewriteEntry: Equatable {
    case picker
    case mode(UUID)

    /// What an entry means against the saved settings.
    enum Target: Equatable {
        case picker
        case mode(SableMode)
        /// The mode was deleted after the entry was made. Nothing may run.
        case deletedMode
    }

    func target(in saved: SableSettings) -> Target {
        switch self {
        case .picker: return .picker
        case .mode(let id): return saved.mode(withID: id).map(Target.mode) ?? .deletedMode
        }
    }
}
