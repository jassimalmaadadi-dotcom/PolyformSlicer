import Foundation
import XCTest
@testable import Studio

@MainActor final class StudioSurfacePreservationTests: XCTestCase {
    private func svg() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SVG-lifetime-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("synthetic.svg")
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M0 0L1 0L1 1Z\"/></svg>".utf8).write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return file
    }

    func testQueuedSVGReaderRetainsSourceThroughForcedSheetClosure() async throws {
        let file = try svg(), expected = try Data(contentsOf: file)
        var removals = 0
        let lifetime = StudioSVGSourceLifetime(file: file) { source in
            XCTAssertEqual(source, file); removals += 1
            try? FileManager.default.removeItem(at: source.deletingLastPathComponent())
        }
        XCTAssertTrue(lifetime.beginUse())
        var gate: CheckedContinuation<Void, Never>?
        let reader = Task {
            defer { lifetime.finishUse() }
            await withCheckedContinuation { gate = $0 }
            return try Data(contentsOf: file)
        }
        for _ in 0..<1000 where gate == nil { await Task.yield() }
        let ready = try XCTUnwrap(gate)
        lifetime.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "A queued add still owns its input")
        XCTAssertEqual(removals, 0)
        ready.resume()
        let actual = try await reader.value
        XCTAssertEqual(actual, expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(removals, 1)
        lifetime.close(); lifetime.finishUse()
        XCTAssertEqual(removals, 1, "Cleanup is exactly once")
        XCTAssertFalse(lifetime.beginUse())
    }

    func testFailedVisibleSVGAttemptKeepsItsInputForRetry() throws {
        let file = try svg(), lifetime = StudioSVGSourceLifetime(file: file)
        XCTAssertTrue(lifetime.beginUse()); XCTAssertFalse(lifetime.beginUse())
        XCTAssertFalse(lifetime.transferToPlacement(), "An active add cannot transfer the same source")
        lifetime.finishUse() // A failed engine operation leaves the sheet open.
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(lifetime.beginUse(), "The same private input can be retried")
        lifetime.finishUse(); lifetime.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSurfacePlacementTakesOwnershipAndIdleCancelCleansOnlyItsSource() throws {
        let transferredFile = try svg(), cancelledFile = try svg()
        let transferred = StudioSVGSourceLifetime(file: transferredFile)
        XCTAssertTrue(transferred.transferToPlacement())
        transferred.close(); transferred.finishUse()
        XCTAssertTrue(FileManager.default.fileExists(atPath: transferredFile.path), "pendingSVG now owns the source")
        XCTAssertFalse(transferred.beginUse()); XCTAssertFalse(transferred.transferToPlacement())
        let cancelled = StudioSVGSourceLifetime(file: cancelledFile)
        cancelled.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: transferredFile.path))
        XCTAssertFalse(cancelled.beginUse()); XCTAssertFalse(cancelled.transferToPlacement())
    }

    func testUnchangedTransformKeepsEveryOriginalBitDespiteRoundedDisplay() throws {
        let original = [0.123456789123, -0.0001234567, 289.999999999]
        let fields = original.map(StudioVolumeTransformFields.text)
        let resolved = try XCTUnwrap(StudioVolumeTransformFields.values(fields, original: original))
        XCTAssertEqual(resolved.map(\.bitPattern), original.map(\.bitPattern))
    }

    func testEditingOneTransformAxisKeepsOtherPreciseValues() throws {
        let original = [0.123456789123, -2.987654321, 289.999999999]
        var fields = original.map(StudioVolumeTransformFields.text)
        fields[1] = "-4.123456789"
        let resolved = try XCTUnwrap(StudioVolumeTransformFields.values(fields, original: original))
        XCTAssertEqual(resolved[0].bitPattern, original[0].bitPattern)
        XCTAssertEqual(resolved[1], -4.123456789)
        XCTAssertEqual(resolved[2].bitPattern, original[2].bitPattern)
    }

    func testRoundedNegativeZeroIsReadableWithoutChangingTheOriginalTransform() throws {
        let original = [-0.0, -0.0001, -0.0049]
        let fields = original.map(StudioVolumeTransformFields.text)
        XCTAssertEqual(fields, ["0", "0", "0"])
        let resolved = try XCTUnwrap(StudioVolumeTransformFields.values(fields, original: original))
        XCTAssertEqual(resolved.map(\.bitPattern), original.map(\.bitPattern))
    }

    func testFormattingOnlyEditDoesNotQuantizeSource() throws {
        let original = [1.23456789, 2.3456789, 3.456789]
        var fields = original.map(StudioVolumeTransformFields.text)
        fields[0] = "1.2300"
        let resolved = try XCTUnwrap(StudioVolumeTransformFields.values(fields, original: original))
        XCTAssertEqual(resolved.map(\.bitPattern), original.map(\.bitPattern))
    }

    func testPercentScalePreservesUneditedFactorsAndConvertsOnlyChangedAxis() throws {
        let original = [1.23456789, 1.0000001, 0.000000123]
        var fields = original.map { StudioVolumeTransformFields.text($0 * 100) }
        let unchanged = try XCTUnwrap(StudioVolumeTransformFields.values(fields, original: original, multiplier: 100))
        XCTAssertEqual(unchanged.map(\.bitPattern), original.map(\.bitPattern))
        fields[1] = "250"
        let edited = try XCTUnwrap(StudioVolumeTransformFields.values(fields, original: original, multiplier: 100))
        XCTAssertEqual(edited[0].bitPattern, original[0].bitPattern)
        XCTAssertEqual(edited[1], 2.5)
        XCTAssertEqual(edited[2].bitPattern, original[2].bitPattern)
    }

    func testMalformedTransformFieldsCannotProduceAPartialUpdate() {
        for values in [["", "1", "2"], ["nan", "1", "2"], ["1e309", "1", "2"], ["1", "2"]] {
            XCTAssertNil(StudioVolumeTransformFields.values(values, original: [1, 2, 3]))
        }
        XCTAssertNil(StudioVolumeTransformFields.values(["1", "2", "3"], original: [1, 2]))
        XCTAssertNil(StudioVolumeTransformFields.values(["1", "2", "3"], original: [1, .infinity, 3]))
        XCTAssertNil(StudioVolumeTransformFields.values(["1", "2", "3"], original: [1, 2, 3], multiplier: 0))
    }
}
