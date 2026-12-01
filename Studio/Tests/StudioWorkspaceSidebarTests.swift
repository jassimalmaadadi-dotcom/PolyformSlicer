import XCTest
@testable import Studio

final class StudioWorkspaceSidebarTests: XCTestCase {
    func testPreviewStartsHiddenAndPrepareStartsVisible() {
        XCTAssertTrue(StudioWorkspaceSidebar.defaultVisible(.prepare))
        XCTAssertFalse(StudioWorkspaceSidebar.defaultVisible(.preview))
        XCTAssertFalse(StudioWorkspaceSidebar.defaultVisible(.device))
    }

    func testChoicesPersistIndependentlyAndSessionsDoNotLeak() throws {
        let suite = "StudioSidebarTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let environment = ["STUDIO_UI_TEST_SESSION": UUID().uuidString]
        XCTAssertFalse(StudioWorkspaceSidebar.visible(.preview, defaults: defaults, environment: environment))
        defaults.set(true, forKey: StudioWorkspaceSidebar.key(.preview, environment: environment))
        defaults.set(false, forKey: StudioWorkspaceSidebar.key(.prepare, environment: environment))
        let restored = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(StudioWorkspaceSidebar.visible(.preview, defaults: restored, environment: environment))
        XCTAssertFalse(StudioWorkspaceSidebar.visible(.prepare, defaults: restored, environment: environment))
        XCTAssertFalse(StudioWorkspaceSidebar.visible(.preview, defaults: restored, environment: [:]))
        XCTAssertTrue(StudioWorkspaceSidebar.visible(.prepare, defaults: restored, environment: [:]))
    }

    /// The Printer tab's plate row is the project's plate type; a plate with its own says so.
    @MainActor
    func testAPlateWithItsOwnTypeIsNamedUnderTheProjectPlateType() {
        let label: (String) -> String = { $0 == "Cool Plate" ? "Cool Plate (SuperTack)" : $0 }
        var own = StudioPlateSettings(); own.bedType = "Cool Plate"
        XCTAssertEqual(StudioSidebar.plateOwnTypeNote(plate: StudioPlate(index: 1, settings: own), globalType: "Textured PEI Plate", label: label),
                       "Plate 2 uses Cool Plate (SuperTack), set in Plate settings.")
        // The same type as the project, or none of its own: nothing to add.
        XCTAssertNil(StudioSidebar.plateOwnTypeNote(plate: StudioPlate(index: 1, settings: own), globalType: "Cool Plate", label: label))
        XCTAssertNil(StudioSidebar.plateOwnTypeNote(plate: StudioPlate(index: 0), globalType: "Textured PEI Plate", label: label))
        var empty = StudioPlateSettings(); empty.bedType = ""
        XCTAssertNil(StudioSidebar.plateOwnTypeNote(plate: StudioPlate(index: 0, settings: empty), globalType: "Textured PEI Plate", label: label))
    }
}
