import XCTest
import SableCore
@testable import SableApp

/// Try again and a mode's shortcut name the mode by id, and the coordinator
/// resolves that id against the saved settings when the rewrite starts. These
/// fixtures change the saved mode between a failed run and its retry.
final class RewriteEntryTests: XCTestCase {
    private func settings(_ mode: SableMode) -> SableSettings {
        SableSettings(modes: [mode, SableMode(name: "Email", instruction: "")],
                      generation: GenerationSelection(provider: .chatGPT, model: "gpt-6-luna"))
    }

    private func resolved(_ entry: RewriteEntry, in saved: SableSettings,
                          file: StaticString = #filePath, line: UInt = #line) throws -> SableMode {
        guard case .mode(let mode) = entry.target(in: saved) else {
            XCTFail("Expected the entry to resolve to a mode", file: file, line: line)
            throw CancellationError()
        }
        return mode
    }

    func testARetryRunsTheModeAsSavedNowNotAsItWasWhenTheRunFailed() throws {
        var mode = SableMode(name: "Fix Grammar", instruction: "")
        mode.generation = GenerationSelection(provider: .chatGPT, model: "gpt-5.6-terra")
        let atFirstRun = settings(mode)
        let retry = RewriteEntry.mode(mode.id)
        XCTAssertEqual(RunRoute(mode: try resolved(retry, in: atFirstRun), settings: atFirstRun).model, "gpt-5.6-terra")

        // The run failed. Before Try again, the user changed the mode's model.
        var modelChanged = atFirstRun
        modelChanged.modes[0].generation?.model = "gpt-6.2-sol"
        let withNewModel = try resolved(retry, in: modelChanged)
        XCTAssertEqual(modelChanged.generationSelection(for: withNewModel),
                       GenerationSelection(provider: .chatGPT, model: "gpt-6.2-sol"))
        XCTAssertEqual(RunRoute(mode: withNewModel, settings: modelChanged),
                       RunRoute(provider: .chatGPT, model: "gpt-6.2-sol", modeName: "Fix Grammar", overridingModeID: mode.id))

        // Or changed its provider.
        var providerChanged = atFirstRun
        providerChanged.modes[0].generation = GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5")
        XCTAssertEqual(providerChanged.generationSelection(for: try resolved(retry, in: providerChanged)),
                       GenerationSelection(provider: .openCode, model: "claude-sonnet-5-5"))

        // Or cleared the override, so the mode follows Settings again.
        var overrideCleared = atFirstRun
        overrideCleared.modes[0].generation = nil
        XCTAssertEqual(RunRoute(mode: try resolved(retry, in: overrideCleared), settings: overrideCleared),
                       RunRoute(provider: .chatGPT, model: "gpt-6-luna", modeName: "Fix Grammar", overridingModeID: nil))

        // The value captured at the first run still names the old model. It is
        // what a retry must not reuse.
        XCTAssertEqual(mode.generation?.model, "gpt-5.6-terra")
    }

    func testARetryOfADeletedModeHasNothingToRun() {
        let mode = SableMode(name: "Fix Grammar", instruction: "")
        var saved = settings(mode)
        XCTAssertEqual(RewriteEntry.mode(mode.id).target(in: saved), .mode(mode))
        saved.modes.removeFirst()
        XCTAssertEqual(RewriteEntry.mode(mode.id).target(in: saved), .deletedMode)
    }

    func testThePickerEntryDoesNotDependOnAnyMode() {
        XCTAssertEqual(RewriteEntry.picker.target(in: settings(SableMode(name: "Fix Grammar", instruction: ""))), .picker)
        XCTAssertEqual(RewriteEntry.picker.target(in: SableSettings(modes: [])), .picker)
    }
}
