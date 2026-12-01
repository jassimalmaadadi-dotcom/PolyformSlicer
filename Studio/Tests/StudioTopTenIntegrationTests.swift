import CryptoKit
import Foundation
import XCTest
@testable import Studio

/// Real app/native/storage integration, with private fixture roots and no
/// printer or controller connection. These are distinct from host component tests.
@MainActor final class StudioTopTenIntegrationTests: XCTestCase {
    private func model(_ label: String) async throws -> (StudioModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TopTen-" + label + "-" + UUID().uuidString)
        let value = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await value.start(); XCTAssertNil(value.error)
        let attachment = XCTAttachment(string: "Retained isolated fixture: " + root.path)
        attachment.lifetime = .keepAlways; add(attachment)
        return (value, root)
    }
    private func digest(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    func testPickingSecondImportedInstanceTransformsAndDeletesOnlyThatCopy() async throws {
        let (value, _) = try await model("second-instance")
        await value.open(url: Bundle.main.bundleURL.appendingPathComponent("Fixtures/generic-components.3mf"))
        XCTAssertNil(value.error)
        let original = try XCTUnwrap(value.objects.first)
        XCTAssertEqual(original.instances.count, 2)
        let first = original.instances[0], second = original.instances[1]
        value.selectObject(original.id, instanceID: second.id)
        XCTAssertEqual(value.selectedInstance?.id, second.id)
        await value.transform(original, offset: [second.offset[0] + 3, second.offset[1], second.offset[2]],
                              rotation: second.rotation, scale: second.scale)
        XCTAssertNil(value.error)
        let moved = try XCTUnwrap(value.objects.first)
        XCTAssertEqual(moved.instances.first { $0.id == first.id }?.offset, first.offset)
        XCTAssertEqual(try XCTUnwrap(moved.instances.first { $0.id == second.id }).offset[0], second.offset[0] + 3, accuracy: 0.0001)
        XCTAssertEqual(value.selectedInstanceID, second.id)
        await value.delete(moved); XCTAssertNil(value.error)
        XCTAssertEqual(value.objects.first?.instances.map(\.id), [first.id])
        await value.undo(); XCTAssertNil(value.error)
        XCTAssertEqual(Set(value.objects.first?.instances.map(\.id) ?? []), Set([first.id, second.id]))
        XCTAssertEqual(value.objects.first?.instances.first { $0.id == first.id }?.offset, first.offset)
    }

    func testRestoreCopiesPreservesOpenNativeProjectUndoAndRecoveryPointer() async throws {
        let (value, root) = try await model("restore-current")
        await value.addShape(.cube, size: 3); XCTAssertNil(value.error)
        let currentID = value.historyProjectID, revision = value.documentRevision, undo = value.undoHistory.undoTitle
        let pointer = root.appendingPathComponent("last-project.json")
        let pointerBefore = try Data(contentsOf: pointer)
        let source = root.deletingLastPathComponent().appendingPathComponent("TopTen-restore-source-" + UUID().uuidString)
        let destination = root.deletingLastPathComponent().appendingPathComponent("TopTen-backup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let project = UUID(), archive = UUID()
        try Data(contentsOf: StudioModel.sampleFixture).write(to: source.appendingPathComponent("Projects/" + archive.uuidString + ".3mf"))
        let version = StudioProjectVersion(id: archive, projectID: project, title: "Restored real fixture", created: Date(), objectCount: 1, checkpoint: true, triangles: [])
        try StudioProjectHistory.write(version, root: source)
        try StudioProjectLibrary.publish(version, root: source)
        let backup = try StudioProjectBackup.create(root: source, destination: destination)
        let proposed = await value.prepareBackupRestore(from: backup)
        let plan = try XCTUnwrap(proposed)
        let result = await value.restoreBackup(plan)
        XCTAssertEqual(result?.projects, 1); XCTAssertNil(value.error)
        XCTAssertEqual(value.historyProjectID, currentID); XCTAssertEqual(value.documentRevision, revision)
        XCTAssertEqual(value.undoHistory.undoTitle, undo); XCTAssertEqual(value.objects.count, 1)
        XCTAssertEqual(try Data(contentsOf: pointer), pointerBefore)
        let restored = try XCTUnwrap(StudioProjectLibrary.list(root: root).first { $0.title == version.title })
        XCTAssertNotEqual(restored.id, project)
        let (reader, _) = try await model("restore-read")
        try await reader.open(url: StudioProjectLibrary.archive(restored, root: root)); XCTAssertNil(reader.error)
        XCTAssertTrue(reader.hasObjects)
        XCTAssertEqual(try StudioProjectHistory.list(root: root, projectID: restored.id).count, 1)
    }

    func testPlateMetadataKeepsPreviewAndRepackagesExactGcodeAtCurrentRevision() async throws {
        let (value, _) = try await model("retained-package")
        await value.addShape(.cube, size: 3); XCTAssertNil(value.error)
        await value.prepareSlicedPackageExport(); XCTAssertNil(value.error)
        let oldPackage = try XCTUnwrap(value.printPackage)
        let previewID = try XCTUnwrap(value.preview).id
        let oldGcode = try XCTUnwrap(value.gcodeURL), oldHash = try digest(oldGcode)
        await value.renamePlate(0, to: "Reviewed plate")
        XCTAssertNil(value.error); XCTAssertEqual(value.preview?.id, previewID)
        XCTAssertTrue(value.canLoadCompletedPlatePreview); XCTAssertNil(value.printPackage)
        XCTAssertEqual(value.gcodeURL, oldGcode)
        await value.prepareSlicedPackageExport(); XCTAssertNil(value.error)
        let current = try XCTUnwrap(value.printPackage)
        XCTAssertEqual(current.revision, value.documentRevision)
        XCTAssertNotEqual(current.revision, oldPackage.revision)
        let freshGcode = try XCTUnwrap(value.gcodeURL)
        XCTAssertEqual(try digest(freshGcode), oldHash)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: freshGcode.deletingLastPathComponent().appendingPathComponent("report.json"))) as? [String: Any])
        XCTAssertEqual(report["reused"] as? Bool, true, "A metadata edit must not rerun slicing")
        XCTAssertEqual((report["artifact_revision"] as? NSNumber)?.uint64Value, oldPackage.revision)
        let changed = await value.updateSettings(["wall_loops": value.effectiveSettings["wall_loops"] == "7" ? "8" : "7"])
        XCTAssertTrue(changed.didCommit); XCTAssertNil(value.error)
        XCTAssertFalse(value.canLoadCompletedPlatePreview); XCTAssertNil(value.printPackage)
    }
}
