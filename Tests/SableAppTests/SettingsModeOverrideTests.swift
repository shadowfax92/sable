import SableCore
import XCTest
@testable import SableApp

/// Duplicate names and a sibling pinned to today's default both occur in saved settings.
@MainActor
final class SettingsModeOverrideTests: XCTestCase {
    func testUseAppDefaultClearsOnlyTheChosenMode() async {
        let appDefault = GenerationSelection(provider: .chatGPT, model: "default-model")
        let sibling = SableMode(name: "Demo", instruction: "", generation: appDefault)
        let target = SableMode(name: "Demo", instruction: "", generation: .init(provider: .chatGPT, model: "pinned"))
        let model = MainWindowModel(settings: SableSettings(modes: [sibling, target], generation: appDefault))

        let saved = expectation(description: "Settings autosaves the edited mode")
        model.onSaveSettings = { edited in
            var inheriting = target
            inheriting.generation = nil
            XCTAssertEqual(edited.modes, [sibling, inheriting])
            XCTAssertEqual(edited.generation, appDefault)
            saved.fulfill()
        }
        model.useAppDefault(forMode: target.id)
        await fulfillment(of: [saved], timeout: 3)
    }
}
