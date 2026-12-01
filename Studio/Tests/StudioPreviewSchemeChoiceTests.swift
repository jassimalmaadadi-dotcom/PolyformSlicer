import XCTest
@testable import Studio

final class StudioPreviewSchemeChoiceTests: XCTestCase {
    private let project = StudioPreviewSchemeChoice.Source.project(UUID())

    func testFirstPreviewDefaultsToItsMaterialCategory() {
        var single = StudioPreviewSchemeChoice(), multiple = StudioPreviewSchemeChoice()
        XCTAssertEqual(single.selection(source: project, usedTools: [-1, 0, 0], current: .speed), .lineType)
        XCTAssertEqual(multiple.selection(source: project, usedTools: [0, 2], current: .speed), .filament)
    }

    func testResliceAndTemporaryInvalidationPreserveChoice() {
        var choice = StudioPreviewSchemeChoice()
        _ = choice.selection(source: project, usedTools: [0], current: .lineType)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0], current: .speed), .speed)
        XCTAssertEqual(choice.selection(source: project, usedTools: nil, current: .auxFanSpeed,
                                        available: [.lineType]), .auxFanSpeed)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0], current: .auxFanSpeed), .auxFanSpeed)
    }

    func testCategoryChangesResetButAdditionalMaterialsDoNot() {
        var choice = StudioPreviewSchemeChoice()
        _ = choice.selection(source: project, usedTools: [0], current: .lineType)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0, 1], current: .speed), .filament)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0, 1, 2], current: .flow), .flow)
        XCTAssertEqual(choice.selection(source: project, usedTools: [2], current: .flow), .lineType)
    }

    func testNewProjectDefaultsAndReturningProjectRestoresChoice() {
        var choice = StudioPreviewSchemeChoice()
        let other = StudioPreviewSchemeChoice.Source.project(UUID())
        _ = choice.selection(source: project, usedTools: [0], current: .lineType)
        XCTAssertEqual(choice.selection(source: other, usedTools: [0], current: .speed), .lineType)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0], current: .flow), .speed)
    }

    func testImportedGcodeHasSeparateChoiceFromProject() {
        var choice = StudioPreviewSchemeChoice()
        let gcode = StudioPreviewSchemeChoice.Source.gcode(UUID())
        _ = choice.selection(source: project, usedTools: [0], current: .lineType)
        XCTAssertEqual(choice.selection(source: gcode, usedTools: [0, 1], current: .speed), .filament)
        XCTAssertEqual(choice.selection(source: gcode, usedTools: [0, 1], current: .temperature), .temperature)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0], current: .temperature), .speed)
    }

    func testUnavailableChoiceFallsBackOnlyForRealPreview() {
        var choice = StudioPreviewSchemeChoice()
        _ = choice.selection(source: project, usedTools: [0], current: .lineType)
        XCTAssertEqual(choice.selection(source: project, usedTools: nil, current: .auxFanSpeed,
                                        available: [.lineType]), .auxFanSpeed)
        XCTAssertEqual(choice.selection(source: project, usedTools: [0], current: .auxFanSpeed,
                                        available: [.lineType, .speed]), .lineType)
    }
}
