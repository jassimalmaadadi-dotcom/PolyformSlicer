import XCTest
@testable import Studio

/// Desktop's Calibration menu through the engine: each test is a new project.
final class StudioCalibrationTestsTests: XCTestCase {
    @MainActor
    func testATemperatureTowerReplacesTheProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCalibration-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        XCTAssertEqual(model.objects.count, 1)
        let started = await model.startCalibration(.temperature, start: 230, end: 200, step: 5)
        XCTAssertTrue(started, model.error ?? "")
        XCTAssertEqual(model.objects.count, 1, "The tower alone")
        XCTAssertEqual(model.title, "Nozzle temperature test")
        XCTAssertFalse(model.canUndo, "A test is a new project")
        let tower = try XCTUnwrap(model.objects.first?.instances.first)
        let height = (tower.boundsMax?[2] ?? 0) - (tower.boundsMin?[2] ?? 0)
        XCTAssertEqual(height, 70, accuracy: 3, "Seven 10 mm blocks from 230 to 200 °C")
        XCTAssertTrue(model.effectiveSettings["nozzle_temperature"]?.contains("230") ?? false)

        let line = await model.startCalibration(.pressureAdvance, mode: "pa_line", start: 0, end: 0.1, step: 0.002)
        XCTAssertTrue(line, model.error ?? "")
        let pattern = await model.startCalibration(.pressureAdvance, mode: "pa_pattern", start: 0, end: 0.08, step: 0.005)
        XCTAssertTrue(pattern, model.error ?? "")
        XCTAssertEqual(model.objects.count, 1, "The pattern's handle")
        let flow = await model.startCalibration(.flowRate, pass: 2)
        XCTAssertTrue(flow, model.error ?? "")
        XCTAssertGreaterThan(model.objects.count, 3, "Pass 2's row of blocks")
        let refused = await model.startCalibration(.retraction, start: 2, end: 0, step: 0.1)
        XCTAssertFalse(refused, "A retraction range that runs backwards is refused")

        // Max flowrate: desktop's 32 mm of the speed test wall for 5 to 20 mm³/s, in vase mode.
        model.notice = nil
        let speed = await model.startCalibration(.maxVolumetricSpeed, start: 5, end: 20, step: 0.5)
        XCTAssertTrue(speed, model.error ?? "")
        XCTAssertEqual(model.title, "Max volumetric speed test")
        let wall = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertEqual((wall.boundsMax?[2] ?? 0) - (wall.boundsMin?[2] ?? 0), 32, accuracy: 0.1)
        XCTAssertEqual(model.effectiveSettings["spiral_mode"], "1")
        XCTAssertNil(model.notice)
        let whole = await model.startCalibration(.maxVolumetricSpeed, start: 1, end: 200, step: 0.5)
        XCTAssertTrue(whole, model.error ?? "")
        XCTAssertTrue(model.notice?.contains("too large") ?? false, "Desktop's warning when the range outgrows the wall")
    }

    func testTheMenuFollowsDesktop() {
        XCTAssertEqual(StudioCalibrationTest.allCases.map(\.title), ["Temperature", "Flow rate", "Pressure advance", "Retraction test", "Max flowrate", "VFA"])
        XCTAssertEqual(StudioCalibrationTest.maxVolumetricSpeed.mode, "vol_speed")
        XCTAssertEqual(StudioCalibrationTemperatures.presets.first?.name, "PLA")
        XCTAssertEqual(StudioCalibrationTest.vfa.mode, "vfa")
    }
}
