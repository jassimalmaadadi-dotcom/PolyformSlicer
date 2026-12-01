import XCTest
@testable import Studio

@MainActor final class StudioObjectAssemblyTests: XCTestCase {
    func testObjectSelectionMergeSinglePartUndoAndOwnedProjectReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioAssembly-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube); await model.addShape(.cube)
        XCTAssertNil(model.error); XCTAssertEqual(model.objects.count, 2)
        model.multiSelectMode = true; model.selectAllObjects()
        XCTAssertEqual(model.selectedObjectIDs.count, 2)
        await model.assembleSelection()
        XCTAssertNil(model.error); XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(model.selectedObject?.volumes.count, 2); XCTAssertFalse(model.multiSelectMode)
        let id = try XCTUnwrap(model.selectedObjectID), project = model.historyProjectID, revision = model.documentRevision
        let stale = await model.mergeParts(objectID: id, projectID: UUID(), revision: revision)
        XCTAssertFalse(stale); XCTAssertEqual(model.documentRevision, revision)
        let merged = await model.mergeParts(objectID: id, projectID: project, revision: revision)
        XCTAssertTrue(merged); XCTAssertNil(model.error); XCTAssertEqual(model.selectedObject?.volumes.count, 1)
        await model.undo(); XCTAssertEqual(model.selectedObject?.volumes.count, 2)
        await model.redo(); XCTAssertEqual(model.selectedObject?.volumes.count, 1)
        let entry = try XCTUnwrap(model.libraryProjects.first { $0.id == project })
        let reopened = await model.openLibraryProject(entry)
        XCTAssertTrue(reopened); XCTAssertEqual(model.historyProjectID, project)
        XCTAssertEqual(model.objects.first?.volumes.count, 1)
    }
}
