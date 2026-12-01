import Foundation
import XCTest
@testable import Studio

/// Source-only audit draft. Uses isolated test storage and the real bundled core.
/// It does not replace the original Files UI acceptance or numeric Done test.
@MainActor final class StudioPackageSettingsBoundaryTests: XCTestCase {
    func testBundledSampleLayerHeightAcknowledgementDifferenceAndSavedPayload() async throws {
        var acceptedSettings: [[String: String]] = []
        let root = try storage("sample-layer-height")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "settings", response["success"] as? Bool == true,
               let values = request["values"] as? [String: String] { acceptedSettings.append(values) }
            return response
        })
        await model.start(); try success(model)
        await model.openSampleFixture(); try success(model)
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.2")
        XCTAssertEqual(model.selection.process, "0.20mm Standard @BBL X1C")
        let originalProfiles = model.selection
        let originalObjects = model.objects.count
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        draft.setValue("0.18", for: "layer_height")
        XCTAssertEqual(draft.changedValues, ["layer_height": "0.18"])
        let result = await model.updateSettings(draft)
        XCTAssertTrue(result.didCommit); try success(model)
        XCTAssertEqual(acceptedSettings, [["layer_height": "0.18"]], "Exactly one real native edit was accepted")
        XCTAssertFalse(draft.hasChanges, "Native acceptance must acknowledge this exact draft")
        XCTAssertEqual(draft.baseline["layer_height"], "0.18")
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.18")
        XCTAssertTrue(model.presetDifference.process.contains("layer_height"))
        XCTAssertEqual(model.presetDifference.process.entry("layer_height")?.value, "0.18")
        XCTAssertEqual(model.presetDifference.process.entry("layer_height")?.presetValue, "0.2")
        XCTAssertTrue(StudioSettingsPresetMarks.isModified("layer_height", filament: nil, in: model.presetDifference))
        await model.prepareProjectExport(); try success(model)
        let payload = try XCTUnwrap(model.exportItem?.document.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: payload.path))
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("saved-layer-height"))
        await reopened.start(); try success(reopened)
        await reopened.open(url: payload); try success(reopened)
        XCTAssertEqual(reopened.effectiveSettings["layer_height"], "0.18", "Read the actual saved3MF with the real core")
        XCTAssertEqual(reopened.selection.printer, originalProfiles.printer)
        XCTAssertEqual(reopened.selection.process, originalProfiles.process)
        XCTAssertEqual(reopened.selection.filaments, originalProfiles.filaments)
        XCTAssertEqual(reopened.objects.count, originalObjects)
    }

    func testPresetDifferenceRequestUsesNewConfigIDsWhenOpeningRealSample() async throws {
        var latestConfig: [String: String] = [:]
        var comparisons: [(expectedPrinter: String, expectedProcess: String, sentPrinter: String, sentProcess: String)] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("preset-order"), responseInterceptor: { request, response in
            if request["command"] as? String == "config", let config = response["config"] as? [String: String] {
                latestConfig = config
            }
            if request["command"] as? String == "preset_diff", let selection = request["selection"] as? [String: Any] {
                comparisons.append((latestConfig["printer_settings_id"] ?? "", latestConfig["print_settings_id"] ?? "",
                                    selection["printer"] as? String ?? "", selection["process"] as? String ?? ""))
            }
            return response // Capture only: never fabricate native config or diff success.
        })
        await model.start(); try success(model)
        let before = model.selection
        comparisons.removeAll()
        await model.openSampleFixture(); try success(model)
        XCTAssertNotEqual(model.selection.process, before.process, "Exercise an actual preset-ID transition")
        XCTAssertEqual(model.selection.process, "0.20mm Standard @BBL X1C")
        XCTAssertFalse(comparisons.isEmpty, "The real config refresh must issue a preset comparison")
        for comparison in comparisons {
            XCTAssertFalse(comparison.expectedProcess.isEmpty)
            XCTAssertEqual(comparison.sentPrinter, comparison.expectedPrinter)
            XCTAssertEqual(comparison.sentProcess, comparison.expectedProcess)
        }
        XCTAssertEqual(model.presetDifference.process.preset, model.selection.process)
    }

    private func storage(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPackageSettingsBoundary/" + label + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let receipt = XCTAttachment(string: "Retained isolated regression storage: " + root.path)
        receipt.name = label; receipt.lifetime = .keepAlways; add(receipt)
        return root
    }

    private func success(_ model: StudioModel, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(model.busy, file: file, line: line)
        _ = try XCTUnwrap(model.error == nil ? true : nil, model.error ?? "Unknown model error", file: file, line: line)
    }
}
