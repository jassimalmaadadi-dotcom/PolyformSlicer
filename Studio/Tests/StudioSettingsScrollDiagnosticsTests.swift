import XCTest
@testable import Studio

final class StudioSettingsScrollDiagnosticsTests: XCTestCase {
    func testRefreshRatesAndMissedFrames() {
        var frames = StudioSettingsFrameAccumulator()
        frames.observe(timestamp: 1, expectedInterval: 1.0 / 60)
        frames.observe(timestamp: 1 + 1.0 / 60, expectedInterval: 1.0 / 60)
        frames.observe(timestamp: 1 + 3.0 / 60, expectedInterval: 1.0 / 60)
        frames.observe(timestamp: 1 + 3.0 / 60 + 1.0 / 120, expectedInterval: 1.0 / 120)
        XCTAssertEqual(frames.intervals, 3)
        XCTAssertEqual(frames.missedFrames, 1)
        XCTAssertEqual(frames.maximumInterval, 2.0 / 60, accuracy: 0.000001)
    }

    func testLongStallAndInvalidIntervalsAreBounded() {
        var frames = StudioSettingsFrameAccumulator()
        frames.observe(timestamp: 0, expectedInterval: 1.0 / 60)
        frames.observe(timestamp: 1, expectedInterval: 1.0 / 60)
        XCTAssertEqual(frames.missedFrames, 59)
        frames.observe(timestamp: .nan, expectedInterval: 1.0 / 60)
        frames.observe(timestamp: 2, expectedInterval: 0)
        frames.observe(timestamp: 3, expectedInterval: 1.0 / 60)
        frames.observe(timestamp: 3, expectedInterval: 1.0 / 60)
        XCTAssertEqual(frames.invalidIntervals, 3)
        XCTAssertEqual(frames.intervals, 1)
    }

    func testFinishAndResumeDoNotCountIdleGap() {
        var frames = StudioSettingsFrameAccumulator()
        frames.observe(timestamp: 0, expectedInterval: 0.01)
        frames.observe(timestamp: 0.01, expectedInterval: 0.01)
        frames.finish()
        frames.observe(timestamp: 3, expectedInterval: 0.01)
        frames.resume()
        frames.observe(timestamp: 4, expectedInterval: 0.01)
        frames.observe(timestamp: 4.01, expectedInterval: 0.01)
        XCTAssertEqual(frames.intervals, 2)
        XCTAssertEqual(frames.missedFrames, 0)
    }
}
