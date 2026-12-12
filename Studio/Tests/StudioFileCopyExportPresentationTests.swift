import XCTest
@testable import Studio

@MainActor final class StudioFileCopyExportPresentationTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("StudioFileCopyExportTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func item(_ data: Data = Data("project copy".utf8)) -> StudioExport {
        StudioExport(document: StudioFileDocument(data: data), type: .studioProject, name: "Project.3mf")
    }

    func testExportNameExplainsEveryBlockedSave() {
        for name in ["", " ", " Plate", "Plate ", ".3mf", "a/b", "a\\b", "a:b", "a\nb", String(repeating: "é", count: 100)] {
            XCTAssertNotNil(StudioLocalFilesExport.nameProblem(name), name)
        }
        for name in ["Plate", "Plate 2.gcode.3mf", "لوحة", String(repeating: "a", count: 228)] {
            XCTAssertNil(StudioLocalFilesExport.nameProblem(name), name)
        }
    }

    func testLocalFilesPublishesUniqueCompletePackagesAndPreservesExistingBytes() async throws {
        let files = FileManager.default, top = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: top, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: top) }
        let source = top.appendingPathComponent("Original.gcode.3mf"), data = Data(repeating: 42, count: 8192)
        try data.write(to: source)
        let folder = top.appendingPathComponent("Exports")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let prior = folder.appendingPathComponent("Plate.gcode.3mf")
        try Data([99]).write(to: prior)
        async let first = Task.detached { try StudioLocalFilesExport.save(source, named: "Plate", to: folder) }.value
        async let second = Task.detached { try StudioLocalFilesExport.save(source, named: "Plate.gcode.3mf", to: folder) }.value
        let copies = try await [first, second]
        XCTAssertEqual(Set(copies.map(\.lastPathComponent)), ["Plate (2).gcode.3mf", "Plate (3).gcode.3mf"])
        for url in copies { XCTAssertEqual(try Data(contentsOf: url), data) }
        XCTAssertEqual(try Data(contentsOf: prior), Data([99]))
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertThrowsError(try StudioLocalFilesExport.save(source, named: "../replace", to: folder))
        XCTAssertThrowsError(try StudioLocalFilesExport.save(top.appendingPathComponent("missing"), named: "Fresh", to: folder))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).count, 3)
    }

    func testStagingPreservesBytesAndContainsUnsafeNameWithinUniqueDirectory() throws {
        let root = try root(), bytes = Data([0, 255, 4, 8])
        let first = try StudioFileCopyExportStaging.create(data: bytes, name: "../folder/Project.3mf", preferredExtension: "3mf", root: root)
        let second = try StudioFileCopyExportStaging.create(data: bytes, name: "../folder/Project.3mf", preferredExtension: "3mf", root: root)
        XCTAssertNotEqual(first.directory, second.directory)
        XCTAssertEqual(first.url.deletingLastPathComponent(), first.directory)
        XCTAssertEqual(first.directory.deletingLastPathComponent().standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(first.url.pathExtension, "3mf")
        XCTAssertFalse(first.url.lastPathComponent.hasPrefix("."))
        XCTAssertEqual(try Data(contentsOf: first.url), bytes)
        first.remove(); first.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.directory.path))
        XCTAssertEqual(try Data(contentsOf: second.url), bytes)
    }

    func testSuccessCompletesOnceAndRemovesOnlyStagingCopy() async throws {
        let root = try root()
        let destination = root.appendingPathComponent("saved-project.3mf")
        let bytes = Data("original export bytes".utf8)
        var results: [Result<URL, Error>] = []
        let session = StudioFileCopyExportSession(item: item(bytes), root: root) { results.append($0) }
        await session.prepare()
        let staged = try XCTUnwrap(session.request?.url)
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        try FileManager.default.copyItem(at: staged, to: destination)
        session.pickerCompleted(destination: destination)
        session.pickerCompleted(destination: destination)
        session.cancel()
        await session.prepare()
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(try results[0].get(), destination)
        XCTAssertNil(session.request)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testPickerCancellationRemovesStagingAndCompletesOnce() async throws {
        let root = try root()
        var results: [Result<URL, Error>] = []
        let session = StudioFileCopyExportSession(item: item(), root: root) { results.append($0) }
        await session.prepare()
        let staged = try XCTUnwrap(session.request?.url)
        session.pickerCompleted(destination: nil); session.cancel()
        XCTAssertEqual(results.count, 1)
        guard case .failure(let error) = results[0] else { return XCTFail("Cancel must not report an export") }
        XCTAssertEqual((error as NSError).code, NSUserCancelledError)
        XCTAssertNil(session.request)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
    }

    func testCancellationBeforeLateStagingPreventsPickerAndCleansReturnedCopy() async throws {
        let root = try root(), gate = LateCopyGate()
        let copy = try StudioFileCopyExportStaging.create(data: Data([1, 2]), name: "Late.3mf", preferredExtension: "3mf", root: root)
        var results: [Result<URL, Error>] = []
        let session = StudioFileCopyExportSession(item: item(), root: root, stage: { _, _, _, _ in
            await gate.wait(); return copy
        }) { results.append($0) }
        let preparation = Task { await session.prepare() }
        await gate.waitUntilStarted()
        session.cancel(); preparation.cancel()
        await gate.release(); await preparation.value
        XCTAssertEqual(results.count, 1)
        XCTAssertNil(session.request)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.directory.path))
        guard case .failure(let error) = results[0] else { return XCTFail("Late preparation cannot turn cancellation into success") }
        XCTAssertEqual((error as NSError).code, NSUserCancelledError)
    }

    func testStagingFailureCompletesOnceWithoutPresentingPicker() async throws {
        let root = try root()
        var results: [Result<URL, Error>] = []
        let session = StudioFileCopyExportSession(item: item(), root: root, stage: { _, _, _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }) { results.append($0) }
        await session.prepare(); session.cancel(); await session.prepare()
        XCTAssertEqual(results.count, 1)
        XCTAssertNil(session.request)
        guard case .failure(let error) = results[0] else { return XCTFail("Staging failure cannot report success") }
        XCTAssertEqual((error as NSError).code, CocoaError.fileWriteOutOfSpace.rawValue)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}

private actor LateCopyGate {
    private var started = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            waiting = continuation; started = true
            for waiter in startedWaiters { waiter.resume() }
            startedWaiters.removeAll()
        }
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }
    func release() { waiting?.resume(); waiting = nil }
}
