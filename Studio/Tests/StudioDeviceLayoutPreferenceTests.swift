import XCTest
@testable import Studio

final class StudioDeviceLayoutPreferenceTests: XCTestCase {
    func testTheNewScreenIsTheDefaultAndTheSettingIsRemembered() throws {
        let suite = "studio.device.layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "layout"
        XCTAssertTrue(StudioDeviceLayoutPreference.usesNewLayout(environment: [:], defaults: defaults, key: key), "New unless turned off")
        defaults.set(false, forKey: key)
        XCTAssertFalse(StudioDeviceLayoutPreference.usesNewLayout(environment: [:], defaults: defaults, key: key))
        defaults.set(true, forKey: key)
        XCTAssertTrue(StudioDeviceLayoutPreference.usesNewLayout(environment: [:], defaults: defaults, key: key))
    }

    /// Screen tests pin the layout they were written for; the pin wins over the setting.
    func testAScreenTestsChoiceWinsOverTheSetting() throws {
        let suite = "studio.device.layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "layout")
        XCTAssertFalse(StudioDeviceLayoutPreference.usesNewLayout(environment: ["STUDIO_DEVICE_STAGE": "0"], defaults: defaults, key: "layout"))
        defaults.set(false, forKey: "layout")
        XCTAssertTrue(StudioDeviceLayoutPreference.usesNewLayout(environment: ["STUDIO_DEVICE_STAGE": "1"], defaults: defaults, key: "layout"))
        XCTAssertFalse(StudioDeviceLayoutPreference.usesNewLayout(environment: ["STUDIO_DEVICE_STAGE": ""], defaults: defaults, key: "layout"),
                       "Anything else falls back to the setting")
    }

    /// The board (13 Nov 2026) is the new screen wherever it fits; 0 and 1 keep the earlier layouts for
    /// the screen tests written against them, and 2 asks for the board.
    func testTheBoardIsTheNewScreenAndTestsCanPinEitherLayout() throws {
        let suite = "studio.device.layout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        typealias P = StudioDeviceLayoutPreference
        XCTAssertTrue(P.usesBoard(environment: [:], defaults: defaults, key: "layout"), "The default")
        XCTAssertTrue(P.usesBoard(environment: ["STUDIO_DEVICE_STAGE": "2"], defaults: defaults, key: "layout"))
        XCTAssertTrue(P.usesNewLayout(environment: ["STUDIO_DEVICE_STAGE": "2"], defaults: defaults, key: "layout"),
                      "Where the board does not fit, the stage stands in, not the page layout")
        XCTAssertFalse(P.usesBoard(environment: ["STUDIO_DEVICE_STAGE": "1"], defaults: defaults, key: "layout"))
        XCTAssertFalse(P.usesBoard(environment: ["STUDIO_DEVICE_STAGE": "0"], defaults: defaults, key: "layout"))
        defaults.set(false, forKey: "layout")
        XCTAssertFalse(P.usesBoard(environment: [:], defaults: defaults, key: "layout"), "The setting turns the new screen off")
        XCTAssertTrue(P.usesBoard(environment: ["STUDIO_DEVICE_STAGE": "2"], defaults: defaults, key: "layout"), "A test's pin wins")
    }
}
