import Foundation
import XCTest
@testable import Studio

final class StudioRetainedRecoveryTests: XCTestCase {
    private func fixture() throws -> (URL, StudioLibraryProject, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioRetainedRecovery-" + UUID().uuidString)
        let project = StudioLibraryProject(id: UUID(), archiveID: UUID(), title: "Project", modified: Date(),
            objectCount: 1, triangles: [], fileBookmark: nil, changedSinceExport: true)
        let folder = root.appendingPathComponent("Library/" + project.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        try JSONEncoder().encode(project).write(to: folder.appendingPathComponent("project.json"))
        let source = folder.appendingPathComponent(project.archiveID.uuidString + ".3mf")
        try Data("owned archive bytes".utf8).write(to: source)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, project, source)
    }

    func testRetainsSameInodeAndDoesNotChangeRecoveryPointer() throws {
        let (root, project, source) = try fixture()
        let pointer = root.appendingPathComponent("last-project.json")
        let previous = Data("previous pointer".utf8)
        try previous.write(to: pointer)
        let retained = try StudioProjectLibrary.retainFullRecoveryArchive(project, root: root)
        let manager = FileManager.default
        let a = try manager.attributesOfItem(atPath: source.path), b = try manager.attributesOfItem(atPath: retained.path)
        XCTAssertEqual(a[.systemFileNumber] as? NSNumber, b[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(a[.systemNumber] as? NSNumber, b[.systemNumber] as? NSNumber)
        XCTAssertEqual(try Data(contentsOf: pointer), previous)
        XCTAssertEqual(try StudioProjectHistory.metadata(project.archiveID, root: root)?.projectID, project.id)
        XCTAssertEqual(try StudioProjectLibrary.retainFullRecoveryArchive(project, root: root), retained)
    }

    func testConflictingVersionCannotReplaceHistoryOrPointer() throws {
        let (root, project, _) = try fixture()
        let target = root.appendingPathComponent("Projects/" + project.archiveID.uuidString + ".3mf")
        let pointer = root.appendingPathComponent("last-project.json")
        let oldArchive = Data("other bytes".utf8), oldPointer = Data("previous pointer".utf8)
        try oldArchive.write(to: target); try oldPointer.write(to: pointer)
        XCTAssertThrowsError(try StudioProjectLibrary.retainFullRecoveryArchive(project, root: root))
        XCTAssertEqual(try Data(contentsOf: target), oldArchive)
        XCTAssertEqual(try Data(contentsOf: pointer), oldPointer)
    }

    func testChangedManifestEmptyAndPoseIdentityAreRejected() throws {
        let (root, project, _) = try fixture()
        var changed = project; changed.title = "New title"
        try JSONEncoder().encode(changed).write(to: root.appendingPathComponent("Library/" + project.id.uuidString + "/project.json"))
        XCTAssertThrowsError(try StudioProjectLibrary.retainFullRecoveryArchive(project, root: root))
        var empty = changed; empty.empty = true
        XCTAssertThrowsError(try StudioProjectLibrary.retainFullRecoveryArchive(empty, root: root))
        let pose = root.appendingPathComponent("Projects/" + project.archiveID.uuidString + ".pose.3mf")
        try Data("pose collision".utf8).write(to: pose)
        XCTAssertThrowsError(try StudioProjectLibrary.retainFullRecoveryArchive(changed, root: root))
        XCTAssertEqual(try Data(contentsOf: pose), Data("pose collision".utf8))
    }
}
