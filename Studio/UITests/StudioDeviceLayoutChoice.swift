import Foundation

/// Which Device layout a screen test launches with.
///
/// Tests written for the page layout keep it ("0") until they are moved over
/// to the stage layout. To run any class against the stage layout without
/// editing it, pass the choice to the test runner:
///
///     TEST_RUNNER_STUDIO_UITEST_DEVICE_STAGE=1 xcodebuild … test-without-building
enum StudioDeviceLayoutChoice {
    static var value: String { ProcessInfo.processInfo.environment["STUDIO_UITEST_DEVICE_STAGE"] ?? "0" }
}
