import Foundation

/// Decide before constructing the workspace, its persistence, or connection stores.
enum StudioUISessionAdmission {
    enum Decision: Equatable {
        case ordinary
        case fixture(UUID)
        case rejected
    }

    // Only these existing Boolean readers treat literal "0" as an opt-out.
    // Enum/string fixture selectors (including unknown future flags) remain
    // requests for every nonempty value, even "0" or whitespace.
    private static let booleanFixtureKeys: Set<String> = [
        "STUDIO_UI_TEST_CONTROL_REPORT_DELAY",
        "STUDIO_UI_TEST_DATA_PROJECTS",
        "STUDIO_UI_TEST_DATA_RECOVERY",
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
        "STUDIO_UI_TEST_LAMP_LOST_REPLY",
        "STUDIO_UI_TEST_PENDING_SPEED",
        "STUDIO_UI_TEST_PREVIEW_MISSING_PRICE",
        "STUDIO_UI_TEST_PREVIEW_SAMPLED",
        "STUDIO_UI_TEST_PRIME_TOWER",
        "STUDIO_UI_TEST_RECENT_FILES",
        "STUDIO_UI_TEST_SLOW_SLICE"
    ]

    static func requestsFixture(environment: [String: String]) -> Bool {
        environment.contains { key, value in
            guard key.hasPrefix("STUDIO_UI_TEST_"), key != "STUDIO_UI_TEST_SESSION",
                  !value.isEmpty else { return false }
            return value != "0" || !booleanFixtureKeys.contains(key)
        }
    }

    static func decide(environment: [String: String]) -> Decision {
        decide(session: environment["STUDIO_UI_TEST_SESSION"],
               recoveryOptIn: requestsFixture(environment: environment))
    }

    // Retain the narrow classifier for existing recovery callers and tests.
    static func decide(session: String?, recoveryOptIn: Bool) -> Decision {
        guard let session else { return recoveryOptIn ? .rejected : .ordinary }
        guard let uuid = UUID(uuidString: session) else { return .rejected }
        return .fixture(uuid)
    }
}
