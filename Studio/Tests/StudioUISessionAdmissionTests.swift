import Foundation
import XCTest
@testable import Studio

final class StudioUISessionAdmissionTests: XCTestCase {
    func testAbsentSessionIsOrdinaryOnlyWithoutRecoveryOptIn() {
        XCTAssertEqual(StudioUISessionAdmission.decide(session: nil, recoveryOptIn: false), .ordinary)
        XCTAssertEqual(StudioUISessionAdmission.decide(session: nil, recoveryOptIn: true), .rejected)
    }

    func testPresentInvalidSessionsNeverAdmitAnyFactory() {
        for raw in ["", " ", "invalid", "00000000-0000-0000-0000-00000000000Z"] {
            for recovery in [false, true] {
                var factories = 0
                let decision = StudioUISessionAdmission.decide(session: raw, recoveryOptIn: recovery)
                if decision != .rejected { factories += 1 }
                XCTAssertEqual(decision, .rejected)
                XCTAssertEqual(factories, 0)
            }
        }
    }

    func testValidUUIDIsFixtureWithOrWithoutRecoveryOptIn() {
        let uuid = UUID(uuidString: "12345678-1234-4234-8234-123456789ABC")!
        for recovery in [false, true] {
            XCTAssertEqual(StudioUISessionAdmission.decide(session: uuid.uuidString, recoveryOptIn: recovery), .fixture(uuid))
        }
    }

    func testEveryKnownFixtureKeyAndFutureFixtureRequireSession() {
        let keys = [
            "STUDIO_UI_TEST_APPEARANCE",
            "STUDIO_UI_TEST_AWAY_SURFACE",
            "STUDIO_UI_TEST_COMPUTER_DISCOVERY",
            "STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE",
            "STUDIO_UI_TEST_CONTROLLER_WORKFLOW_FAILURE",
            "STUDIO_UI_TEST_CONTROL_REPORT_DELAY",
            "STUDIO_UI_TEST_CUBE_SIZE",
            "STUDIO_UI_TEST_DATA_PROJECTS",
            "STUDIO_UI_TEST_DATA_RECOVERY",
            "STUDIO_UI_TEST_DEVICE_FIXTURE",
            "STUDIO_UI_TEST_DROPDOWN_GROUPS",
            "STUDIO_UI_TEST_DROPDOWN_LONG_STREAM",
            "STUDIO_UI_TEST_DROPDOWN_REPORTS",
            "STUDIO_UI_TEST_DROPDOWN_STORAGE",
            "STUDIO_UI_TEST_FAN_REPORT_DELAY",
            "STUDIO_UI_TEST_FILE_TRANSFER",
            "STUDIO_UI_TEST_FOCUS_TRACE",
            "STUDIO_UI_TEST_FRAMING_FILES",
            "STUDIO_UI_TEST_GROUPING_FIXTURE",
            "STUDIO_UI_TEST_HISTORY_PROJECTS",
            "STUDIO_UI_TEST_HOME",
            "STUDIO_UI_TEST_IMPORT_FIXTURE",
            "STUDIO_UI_TEST_KEYBOARD",
            "STUDIO_UI_TEST_LAMP_LOST_REPLY",
            "STUDIO_UI_TEST_PACKAGE_FIXTURE",
            "STUDIO_UI_TEST_PENDING_SPEED",
            "STUDIO_UI_TEST_PREVIEW_MISSING_PRICE",
            "STUDIO_UI_TEST_PREVIEW_SAMPLED",
            "STUDIO_UI_TEST_PREVIEW_WARNINGS",
            "STUDIO_UI_TEST_PRIME_TOWER",
            "STUDIO_UI_TEST_PRINT_HISTORY_FIXTURE",
            "STUDIO_UI_TEST_PROFILE_COMPATIBILITY_FAILURE",
            "STUDIO_UI_TEST_REAL_SAMPLE",
            "STUDIO_UI_TEST_RECENT_FILES",
            "STUDIO_UI_TEST_SHELL_ERROR",
            "STUDIO_UI_TEST_SLOW_SLICE",
            "STUDIO_UI_TEST_STATUS_LIMITER",
            "STUDIO_UI_TEST_FUTURE_FIXTURE"
        ]
        for key in keys {
            let environment = [key: "1"]
            XCTAssertTrue(StudioUISessionAdmission.requestsFixture(environment: environment), key)
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: environment), .rejected, key)
        }
    }

    func testSelectorsIncludingSavedNoReportCannotReachAnyFactoryWithoutValidSession() {
        let cases: [[String: String]] = [
            ["STUDIO_UI_TEST_DEVICE_FIXTURE": "saved-no-report"],
            ["STUDIO_UI_TEST_RECENT_FILES": "1"],
            ["STUDIO_UI_TEST_HISTORY_PROJECTS": "1"],
            ["STUDIO_UI_TEST_PACKAGE_FIXTURE": "cube"],
            ["STUDIO_UI_TEST_DATA_RECOVERY": "1"],
            ["STUDIO_UI_TEST_DATA_PROJECTS": "1"],
            ["STUDIO_UI_TEST_PRINT_HISTORY_FIXTURE": "retained"],
            ["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE": "native-package-workflow-no-owner"],
            ["STUDIO_UI_TEST_AWAY_SURFACE": "drying-blocked"],
            ["STUDIO_UI_TEST_KEYBOARD": "connected"],
            ["STUDIO_UI_TEST_APPEARANCE": "dark"],
            ["STUDIO_UI_TEST_FUTURE_FIXTURE": "requested"]
        ]
        for fixture in cases {
            let sessions: [String?] = [nil, "", " ", "invalid", "00000000-0000-0000-0000-00000000000Z"]
            for rawSession in sessions {
                var environment = fixture
                environment["STUDIO_UI_TEST_SESSION"] = rawSession
                var tasks = 0, models = 0, storage = 0, providers = 0
                let factories = [{ tasks += 1 }, { models += 1 }, { storage += 1 }, { providers += 1 }]
                let decision = StudioUISessionAdmission.decide(environment: environment)
                // Same boundary as App: none of the downstream factories may
                // execute after rejection, including ordinary-storage fallback.
                if decision != .rejected { factories.forEach { $0() } }
                XCTAssertEqual(decision, .rejected, String(describing: environment.keys))
                XCTAssertEqual([tasks, models, storage, providers], [0, 0, 0, 0])
            }
        }
    }

    func testOnlyKnownBooleanZeroAndEmptyValuesAreOptOuts() {
        for key in ["STUDIO_UI_TEST_DATA_RECOVERY", "STUDIO_UI_TEST_RECENT_FILES",
                    "STUDIO_UI_TEST_HISTORY_PROJECTS", "STUDIO_UI_TEST_HOME", "STUDIO_UI_TEST_FOCUS_TRACE",
                    "STUDIO_UI_TEST_DROPDOWN_REPORTS"] {
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: [key: "0"]), .ordinary, key)
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: [key: ""]), .ordinary, key)
        }
        for key in ["STUDIO_UI_TEST_PACKAGE_FIXTURE", "STUDIO_UI_TEST_DEVICE_FIXTURE",
                    "STUDIO_UI_TEST_KEYBOARD", "STUDIO_UI_TEST_APPEARANCE", "STUDIO_UI_TEST_REAL_SAMPLE",
                    "STUDIO_UI_TEST_FUTURE_FIXTURE"] {
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: [key: "0"]), .rejected, key)
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: [key: " "]), .rejected, key)
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: [key: ""]), .ordinary, key)
        }
    }

    func testValidUUIDFixtureAdmissionDoesNotChangeForAnyFlagValue() {
        let uuid = UUID(uuidString: "12345678-1234-4234-8234-123456789ABC")!
        for key in ["STUDIO_UI_TEST_DEVICE_FIXTURE", "STUDIO_UI_TEST_RECENT_FILES",
                    "STUDIO_UI_TEST_HISTORY_PROJECTS", "STUDIO_UI_TEST_PACKAGE_FIXTURE", "STUDIO_UI_TEST_FUTURE_FIXTURE"] {
            for value in ["", "0", "1", "saved-no-report"] {
                let environment = ["STUDIO_UI_TEST_SESSION": uuid.uuidString, key: value]
                XCTAssertEqual(StudioUISessionAdmission.decide(environment: environment), .fixture(uuid))
            }
        }
    }

    func testOrdinaryEnvironmentIsNotModifiedAndRawInvalidSessionStillRejects() {
        let ordinary = ["PATH": "/usr/bin", "UNRELATED_FIXTURE": "1", "STUDIO_UI_TEST_HOME": "0"]
        let before = ordinary
        XCTAssertEqual(StudioUISessionAdmission.decide(environment: ordinary), .ordinary)
        XCTAssertEqual(ordinary, before)
        for invalid in ["", " ", "invalid"] {
            XCTAssertEqual(StudioUISessionAdmission.decide(environment: ["STUDIO_UI_TEST_SESSION": invalid,
                                                                       "STUDIO_UI_TEST_HOME": "0"]), .rejected)
        }
    }
}
