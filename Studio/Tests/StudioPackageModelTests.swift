import Compression
import XCTest
import UIKit
import Foundation
import CryptoKit
@testable import Studio

private actor PreviewLoadGate {
    private(set) var paused = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async {
        guard !released else { return }
        paused = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

#if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
private final class WeakPlatePreviewStorage {
    weak var value: AnyObject?
    init(_ rows: StudioPreviewRows) { value = rows.diagnosticStorageOwner }
}
private actor PlatePreviewStorageProbe {
    private var owners: [WeakPlatePreviewStorage] = []
    private(set) var urls: [URL] = []
    private(set) var maximumLiveOwners = 0
    private var armed = false
    private(set) var paused = false
    private var continuation: CheckedContinuation<Void, Never>?
    func record(_ rows: StudioPreviewRows, url: URL) {
        owners.append(WeakPlatePreviewStorage(rows)); urls.append(url)
        maximumLiveOwners = max(maximumLiveOwners, liveOwners)
    }
    var liveOwners: Int { owners.filter { $0.value != nil }.count }
    func arm() { armed = true; paused = false }
    func pauseIfArmed() async {
        guard armed else { return }
        armed = false; paused = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { armed = false; continuation?.resume(); continuation = nil; paused = false }
}
#endif

/// Real STL -> native slice_package -> verified file copy. No package/report is
/// fabricated; the refresh-failure case changes only presentation responses.
final class StudioPackageModelTests: XCTestCase {
    @MainActor
    func testControllerPreparationUsesVerifiedPackageWithoutPresentingFiles() async throws {
        let root = try storageRoot("controller-package")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        try await loadCube(model, root: root)
        let prepared = await model.prepareControllerPackage()
        try success(model)
        let package = try XCTUnwrap(prepared)
        XCTAssertEqual(package, model.printPackage)
        XCTAssertEqual(package.revision, model.profileRevision)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256)
        XCTAssertNil(model.packageExportRequest)
        XCTAssertFalse(model.showExporter)
        XCTAssertFalse(model.isPresentingPackageExport)
        let reused = await model.prepareControllerPackage()
        XCTAssertEqual(reused, package)
        let edited = await model.updateSettings(["layer_height": "0.24"])
        if case .notApplied(let message) = edited { XCTFail(message) }
        XCTAssertNil(model.printPackage)
        try await refreshEditedPreview(model)
        let updated = await model.prepareControllerPackage()
        try success(model)
        XCTAssertEqual(updated?.revision, model.profileRevision)
        XCTAssertNotEqual(updated?.url, package.url)
        XCTAssertNil(model.packageExportRequest)
    }

    @MainActor
    func testControllerPreparationCanceledAtLoaderDoesNotReturnStalePackage() async throws {
        let root = try storageRoot("controller-background")
        let gate = PreviewLoadGate()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await gate.pause()
            return loaded
        })
        try await loadCube(model, root: root)
        let task = Task { await model.prepareControllerPackage() }
        for _ in 0..<2_400 {
            if await gate.paused { break }
            if !model.busy, model.error != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let paused = await gate.paused
        XCTAssertTrue(paused, model.error ?? "Package loader did not reach its cancellation boundary.")
        // Going to the background no longer cancels; an explicit Cancel does.
        model.cancel()
        await gate.release()
        let prepared = await task.value
        XCTAssertNil(prepared)
        XCTAssertNil(model.printPackage)
        XCTAssertNil(model.packageExportRequest)
    }

    @MainActor
    func testPackageExportCopiesVerifiedArtifactAndMutationInvalidatesEveryReference() async throws {
        let root = try storageRoot("package-workflow")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        try await loadCube(model, root: root)
        await model.prepareSlicedPackageExport()
        try success(model)
        let package = try XCTUnwrap(model.printPackage)
        let request = try XCTUnwrap(model.packageExportRequest)
        let originalPreview = try XCTUnwrap(model.preview?.id)
        XCTAssertEqual(package.revision, model.profileRevision)
        XCTAssertTrue(model.hasCurrentPrintPackage)
        XCTAssertNotNil(model.preview); XCTAssertNotNil(model.summary); XCTAssertNotNil(model.completedRouting)
        XCTAssertEqual(try sha256(request.url), package.archiveSHA256)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256)
        XCTAssertNotEqual(request.url, package.url)
        XCTAssertTrue(request.url.lastPathComponent.hasSuffix(".gcode.3mf"))
        model.packageExportCompleted(requestID: request.id, destination: nil)
        await model.prepareSlicedPackageExport()
        try success(model)
        let reused = try XCTUnwrap(model.packageExportRequest)
        XCTAssertEqual(model.printPackage, package)
        XCTAssertNotEqual(reused.url, request.url, "Every Files presentation gets its own verified copy.")
        // A callback from the old picker cannot clear the new request.
        model.packageExportCompleted(requestID: request.id, destination: request.url)
        XCTAssertEqual(model.packageExportRequest?.id, reused.id)
        let edited = await model.updateSettings(["layer_height": "0.24"])
        if case .notApplied(let message) = edited { XCTFail(message) }
        XCTAssertNil(model.printPackage); XCTAssertNil(model.packageExportRequest)
        XCTAssertEqual(model.preview?.id, originalPreview)
        XCTAssertTrue(model.hasStaleLivePreview)
        XCTAssertNotNil(model.summary); XCTAssertNil(model.completedRouting)
        XCTAssertFalse(model.canExportGcode); XCTAssertFalse(model.hasCurrentPrintPackage)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256, "Invalidation does not delete a committed artifact.")
        await model.undo()
        try success(model)
        XCTAssertGreaterThan(model.profileRevision, package.revision)
        XCTAssertNil(model.printPackage, "Undo returning to old settings still creates a new revision.")
        XCTAssertFalse(model.canExportSlicedPackage)
        await model.refreshLiveSlice(try XCTUnwrap(model.liveSliceRequest))
        try success(model)
        await model.prepareSlicedPackageExport()
        try success(model)
        XCTAssertNotNil(model.packageExportRequest)
        XCTAssertNotEqual(model.printPackage?.url, package.url)
        XCTAssertEqual(model.printPackage?.revision, model.profileRevision)
    }

    @MainActor
    func testToolpathReviewIsTheOnlyNoticeAndApprovalDoesNotSurviveAnEdit() async throws {
        let root = try storageRoot("conflict-review")
        var packageCommands = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root,
                                responseInterceptor: { request, response in
            guard request["command"] as? String == "slice_package" else { return response }
            packageCommands += 1
            return ["success": false, "conflict_confirmation_required": true, "error": "Toolpaths cross on layer 2."]
        })
        try await loadCube(model, root: root)
        await model.prepareSlicedPackageExport()
        let review = try XCTUnwrap(model.packageConflict)
        XCTAssertEqual(review.purpose, .export)
        XCTAssertEqual(review.plate, 0)
        XCTAssertEqual(review.message, "Toolpaths cross on layer 2.")
        XCTAssertNil(model.error)
        XCTAssertNil(model.packageExportRequest)
        XCTAssertEqual(packageCommands, 1)
        model.packageConflict = nil
        let edited = await model.updateSettings(["layer_height": "0.24"])
        XCTAssertTrue(edited.didCommit); try success(model)
        await model.prepareSlicedPackageExport(confirmedConflict: review)
        XCTAssertTrue(model.error?.contains("settings changed") == true)
        XCTAssertNil(model.packageExportRequest)
        XCTAssertEqual(packageCommands, 1, "A stale acceptance cannot reach the slicer.")
    }

    @MainActor
    func testFailedFilesStagingKeepsSameRevisionPreviewAndPackage() async throws {
        let root = try storageRoot("package-copy-failure")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        try await loadCube(model, root: root)
        await model.prepareSlicedPackageExport(); try success(model)
        let package = try XCTUnwrap(model.printPackage)
        let first = try XCTUnwrap(model.packageExportRequest)
        model.packageExportCompleted(requestID: first.id, destination: nil)
        let preview = try XCTUnwrap(model.preview), revision = model.profileRevision
        let exports = root.appendingPathComponent("PackageExports")
        try FileManager.default.moveItem(at: exports, to: root.appendingPathComponent("RetainedExportCopies"))
        try Data("This owned fixture blocks only a new Files staging directory.".utf8).write(to: exports, options: .withoutOverwriting)
        await model.prepareSlicedPackageExport()
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(model.printPackage, package)
        XCTAssertEqual(model.preview?.segments, preview.segments)
        XCTAssertEqual(model.preview?.layerHeights, preview.layerHeights)
        XCTAssertTrue(model.canExportGcode)
        XCTAssertNil(model.packageExportRequest)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256)
    }

    @MainActor
    func testPaintedControllerPackagePreservesTwoMaterialsAfterExplicitTowerEdit() async throws {
        let root = try storageRoot("controller-painted-package")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture(); try success(model)
        XCTAssertEqual(model.selection.filaments.count, 2)
        let edited = await model.updateSettings(["enable_prime_tower": "0", "filament_colour": "#F00000;#0000F0"])
        if case .notApplied(let message) = edited { XCTFail(message) }
        let revision = model.profileRevision, settings = model.effectiveSettings, title = model.title
        let prepared = await model.prepareControllerPackage()
        let package = try XCTUnwrap(prepared)
        try success(model)
        XCTAssertEqual(package, model.printPackage)
        XCTAssertEqual(package.revision, revision)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256)
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(model.effectiveSettings, settings)
        XCTAssertEqual(model.title, title)
        XCTAssertEqual(model.selection.filaments.count, 2)
        XCTAssertNotNil(model.preview); XCTAssertTrue(model.canExportGcode)
        XCTAssertNil(model.packageExportRequest); XCTAssertFalse(model.showExporter)
    }

    /// A two-material project with a prime tower now exports a print
    /// package, and its plate first-layer data carries the tower the way
    /// Bambu Studio writes it ("wipe_tower", id 1000 on plate 1).
    @MainActor
    func testPrimeTowerPackageCarriesTowerFirstLayer() async throws {
        let root = try storageRoot("package-prime-tower")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture(); try success(model)
        XCTAssertEqual(model.effectiveSettings["enable_prime_tower"], "1", "The sample prints two materials with a tower")
        let revision = model.profileRevision
        let prepared = await model.prepareControllerPackage()
        try success(model)
        let package = try XCTUnwrap(prepared)
        XCTAssertEqual(package.revision, revision)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256)

        let plate = try XCTUnwrap(try JSONSerialization.jsonObject(with: try zipEntry(package.url, named: "Metadata/plate_1.json"))
                                  as? [String: Any])
        let entries = try XCTUnwrap(plate["bbox_objects"] as? [[String: Any]])
        let tower = try XCTUnwrap(entries.first { $0["name"] as? String == "wipe_tower" }, "The tower is in the first-layer data")
        XCTAssertEqual((tower["id"] as? NSNumber)?.intValue, 1000)
        let box = try XCTUnwrap((tower["bbox"] as? [NSNumber])?.map(\.doubleValue))
        XCTAssertEqual(box.count, 4)
        XCTAssertTrue(box.allSatisfy(\.isFinite) && box[0] < box[2] && box[1] < box[3])
        XCTAssertGreaterThan((tower["area"] as? NSNumber)?.doubleValue ?? 0, 0)
        XCTAssertEqual((tower["layer_height"] as? NSNumber)?.doubleValue ?? 0,
                       Double(model.effectiveSettings["initial_layer_print_height"] ?? "") ?? -1, accuracy: 0.0001)
        let all = try XCTUnwrap((plate["bbox_all"] as? [NSNumber])?.map(\.doubleValue))
        XCTAssertTrue(all[0] <= box[0] && all[1] <= box[1] && all[2] >= box[2] && all[3] >= box[3], "Plate bounds include the tower")
        XCTAssertEqual(entries.filter { $0["name"] as? String != "wipe_tower" }.count, model.objects.count)
    }

    /// Reads one file from a 3MF (zip): stored or raw-deflate entries.
    private func zipEntry(_ url: URL, named name: String) throws -> Data {
        let bytes = [UInt8](try Data(contentsOf: url))
        func u16(_ offset: Int) -> Int { Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 }
        func u32(_ offset: Int) -> Int { u16(offset) | u16(offset + 2) << 16 }
        var end = bytes.count - 22
        while end >= 0 && u32(end) != 0x06054b50 { end -= 1 }
        guard end >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        var cursor = u32(end + 16)
        for _ in 0..<u16(end + 10) {
            guard u32(cursor) == 0x02014b50 else { throw CocoaError(.fileReadCorruptFile) }
            let method = u16(cursor + 10), compressed = u32(cursor + 20), size = u32(cursor + 24)
            let nameLength = u16(cursor + 28), extraLength = u16(cursor + 30), commentLength = u16(cursor + 32)
            let local = u32(cursor + 42)
            if String(decoding: bytes[(cursor + 46)..<(cursor + 46 + nameLength)], as: UTF8.self) == name {
                let start = local + 30 + u16(local + 26) + u16(local + 28)
                let payload = Array(bytes[start..<(start + compressed)])
                if method == 0 { return Data(payload) }
                guard method == 8 else { throw CocoaError(.fileReadCorruptFile) }
                var output = [UInt8](repeating: 0, count: size)
                let written = compression_decode_buffer(&output, size, payload, compressed, nil, COMPRESSION_ZLIB)
                guard written == size else { throw CocoaError(.fileReadCorruptFile) }
                return Data(output)
            }
            cursor += 46 + nameLength + extraLength + commentLength
        }
        throw CocoaError(.fileNoSuchFile)
    }

    @MainActor
    func testBackgroundAfterCoreCompletionCannotAdoptOrPresentPackage() async throws {
        let root = try storageRoot("package-background")
        let gate = PreviewLoadGate()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await gate.pause()
            return loaded
        })
        try await loadCube(model, root: root)
        let task = Task { await model.prepareSlicedPackageExport() }
        for _ in 0..<2_400 {
            if await gate.paused { break }
            if !model.busy, model.error != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let paused = await gate.paused
        XCTAssertTrue(paused, model.error ?? "The completed preview loader never reached its controlled boundary.")
        model.cancel()
        await gate.release(); await task.value
        XCTAssertNil(model.preview); XCTAssertNil(model.summary); XCTAssertNil(model.completedRouting)
        XCTAssertNil(model.printPackage); XCTAssertNil(model.packageExportRequest)
        XCTAssertFalse(model.canExportGcode)
        let artifacts = try artifactHashes(root)
        XCTAssertTrue(artifacts.keys.contains { $0.path.hasSuffix(".gcode.3mf") }, "Canceling UI adoption must retain the core's committed package.")
    }

    @MainActor
    func testAcceptedTransformWithFailedRefreshInvalidatesPackageWithoutRetryingMutation() async throws {
        let root = try storageRoot("package-refresh-failure")
        var injectFailure = false, refreshFailure = false, transforms = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "transform", response["success"] as? Bool == true {
                transforms += 1
                if injectFailure {
                    injectFailure = false; refreshFailure = true
                    var value = response; value.removeValue(forKey: "document"); value["document_refresh_required"] = true
                    return value
                }
            }
            if request["command"] as? String == "snapshot", refreshFailure {
                refreshFailure = false
                return ["success": false, "error": "Injected presentation refresh failure after a real transform."]
            }
            return response
        })
        try await loadCube(model, root: root)
        await model.prepareSlicedPackageExport(); try success(model)
        let package = try XCTUnwrap(model.printPackage)
        let request = try XCTUnwrap(model.packageExportRequest)
        model.packageExportCompleted(requestID: request.id, destination: nil)
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(model.objects.first?.instances.first)
        var offset = instance.offset; offset[0] += 5
        injectFailure = true
        await model.transform(object, offset: offset, rotation: instance.rotation, scale: instance.scale)
        XCTAssertEqual(transforms, 1)
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.needsDocumentRefresh)
        XCTAssertFalse(model.canSlice); XCTAssertFalse(model.canExportGcode)
        XCTAssertNil(model.printPackage); XCTAssertNil(model.preview); XCTAssertNil(model.completedRouting)
        XCTAssertTrue(model.dirty)
        XCTAssertEqual(try sha256(package.url), package.archiveSHA256)
        // The next valid snapshot reveals the actual single committed edit.
        await model.prepareProjectExport(); try success(model)
        XCTAssertFalse(model.needsDocumentRefresh)
        XCTAssertEqual(model.objects.first?.instances.first?.offset, offset)
        XCTAssertGreaterThan(model.profileRevision, package.revision)
        await model.undo(); try success(model)
        XCTAssertEqual(model.objects.first?.instances.first?.offset, instance.offset)
        XCTAssertEqual(transforms, 1)
    }

    // MARK: Slice once, print and export from it (UX backlog batch 3)

    @MainActor
    func testSlicePlateBuildsThePackageThatPrintAndExportReuse() async throws {
        let root = try storageRoot("slice-reuse")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        try await loadCube(model, root: root)
        await model.slice(); try success(model)
        let package = try XCTUnwrap(model.printPackage, "Slice plate must also make the verified print package")
        XCTAssertTrue(model.hasCurrentPrintPackage)
        let slicesBefore = try sliceDirectories(root)
        let preview = try XCTUnwrap(model.preview)
        let prepared = await model.prepareControllerPackage(); try success(model)
        XCTAssertEqual(prepared, package, "Print plate reuses the slice made by Slice plate")
        XCTAssertEqual(try sliceDirectories(root), slicesBefore, "No second slice of the same plate")
        XCTAssertEqual(model.preview?.segments, preview.segments)
        await model.prepareSlicedPackageExport(); try success(model)
        let request = try XCTUnwrap(model.packageExportRequest)
        XCTAssertEqual(try sha256(request.url), package.archiveSHA256, "Export copies the same package")
        XCTAssertEqual(try sliceDirectories(root), slicesBefore)
        model.packageExportCompleted(requestID: request.id, destination: nil)
        // Any change makes the old slice stale; then (and only then) it slices again.
        let edited = await model.updateSettings(["layer_height": "0.24"])
        if case .notApplied(let message) = edited { XCTFail(message) }
        try await refreshEditedPreview(model)
        let fresh = await model.prepareControllerPackage(); try success(model)
        XCTAssertNotEqual(fresh?.url, package.url)
        XCTAssertEqual(fresh?.revision, model.profileRevision)
        XCTAssertEqual(try sliceDirectories(root).count, slicesBefore.count + 1)
    }

    @MainActor
    func testSliceAllMakesEveryPlatePrintableWithoutSlicingAgain() async throws {
        let root = try storageRoot("slice-all-reuse")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        try await loadCube(model, root: root)
        await model.addPlate(); try success(model)
        await model.addShape(.cube, size: 10); try success(model)
        XCTAssertEqual(model.plateLayout.nonEmptyPlates.count, 2)
        XCTAssertTrue(model.canSliceAllPlates)
        await model.sliceAllPlates(); try success(model)
        XCTAssertEqual(model.plateSummaries.count, 2)
        let slicesBefore = try sliceDirectories(root)
        XCTAssertEqual(slicesBefore.count, 2, "One slice per plate")
        let shownIdentity = model.preview?.id
        let first = await model.prepareControllerPackage(plate: 0); try success(model)
        XCTAssertEqual(first?.revision, model.profileRevision)
        XCTAssertEqual(model.plateLayout.active, 1); XCTAssertEqual(model.slicedPlate, 1)
        XCTAssertEqual(model.preview?.id, shownIdentity); XCTAssertEqual(model.printPackagePlateNumber, 2)
        XCTAssertNotNil(model.verifiedPackageRouting(try XCTUnwrap(first), plate: 0))
        XCTAssertNil(model.verifiedPackageRouting(try XCTUnwrap(first), plate: 1))
        let second = await model.prepareControllerPackage(plate: 1); try success(model)
        XCTAssertEqual(model.printPackagePlateNumber, 2)
        XCTAssertNotEqual(first?.url, second?.url)
        XCTAssertEqual(try sliceDirectories(root), slicesBefore, "Print on either plate reuses Slice all")
    }


    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    @MainActor
    func testTenPlateCacheReleasesInactiveStorageAndRevisitsWithoutReslicing() async throws {
        let root = try storageRoot("ten-plate-residency"), probe = PlatePreviewStorageProbe()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await probe.record(loaded.segments, url: url)
            return loaded
        })
        try await loadCube(model, root: root)
        for _ in 1..<10 {
            await model.addPlate(); try success(model)
            await model.addShape(.cube, size: 4); try success(model)
        }
        XCTAssertEqual(model.plateLayout.nonEmptyPlates.count, 10)
        await model.sliceAllPlates(); try success(model)
        XCTAssertEqual(model.plateSummaries.count, 10)
        let files = try sliceDirectories(root)
        XCTAssertEqual(files.count, 10)
        let liveAfterAll = await probe.liveOwners, peakDuringAll = await probe.maximumLiveOwners
        XCTAssertEqual(liveAfterAll, 1, "Only the displayed plate's actual immutable row owner may remain alive")
        XCTAssertLessThanOrEqual(peakDuringAll, 2, "Slice all must release each inactive result before accumulating the next")
        for index in [0, 4, 9, 2] {
            await model.selectPlate(index); try success(model)
            XCTAssertEqual(model.slicedPlate, index); XCTAssertEqual(model.printPackagePlateNumber, index + 1)
            XCTAssertFalse(try XCTUnwrap(try XCTUnwrap(model.preview).segments).isEmpty)
            let live = await probe.liveOwners
            XCTAssertEqual(live, 1, "Returning to plate \(index + 1) must release the previous materialized plate")
        }
        let shownIdentity = model.preview?.id, loadsBeforePackage = await probe.urls.count
        let package = await model.prepareControllerPackage(plate: 7); try success(model)
        XCTAssertNotNil(package)
        XCTAssertEqual(model.plateLayout.active, 2); XCTAssertEqual(model.slicedPlate, 2)
        XCTAssertEqual(model.preview?.id, shownIdentity); XCTAssertEqual(model.printPackagePlateNumber, 3)
        XCTAssertNotNil(model.verifiedPackageRouting(try XCTUnwrap(package), plate: 7))
        XCTAssertNil(model.verifiedPackageRouting(try XCTUnwrap(package), plate: 2))
        let loadsAfterPackage = await probe.urls.count
        XCTAssertEqual(loadsAfterPackage, loadsBeforePackage, "Inactive package reuse must not materialize or adopt its preview")
        XCTAssertEqual(try sliceDirectories(root), files, "RAM eviction must never trigger re-slicing or replace print artifacts")
        let liveAfterPackage = await probe.liveOwners
        XCTAssertEqual(liveAfterPackage, 1)
    }

    @MainActor
    func testFreshSliceJoinsPreviewButRespectsLaterWorkspaceOrHomeNavigation() async throws {
        for scenario in ["join", "device", "returnedPrepare", "home"] {
            let root = try storageRoot("slice-navigation-" + scenario), gate = PreviewLoadGate()
            defer { Task { await gate.release() } }
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
                let result = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
                await gate.pause(); return result
            })
            try await loadCube(model, root: root)
            let running = Task { await model.slice() }
            for _ in 0..<2400 {
                if await gate.paused { break }
                if !model.busy, model.error != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let paused = await gate.paused
            XCTAssertTrue(paused, model.error ?? "Slice did not reach preview loading")
            switch scenario {
            case "join": model.workspace = .preview
            case "device": model.workspace = .device
            case "returnedPrepare": model.workspace = .device; model.workspace = .prepare
            default: model.workspaceWillShowHome()
            }
            await gate.release(); await running.value; try success(model)
            XCTAssertNotNil(model.plateSummaries[0], "The completed slice remains cached")
            if scenario == "join" {
                XCTAssertEqual(model.workspace, .preview); XCTAssertNotNil(model.preview); XCTAssertEqual(model.slicedPlate, 0)
            } else {
                XCTAssertNil(model.preview); XCTAssertNil(model.slicedPlate)
                XCTAssertEqual(model.workspace, scenario == "device" ? .device : .prepare)
            }
        }
    }

    @MainActor
    func testSliceAllDoesNotNavigateAwayFromDevice() async throws {
        let root = try storageRoot("slice-all-navigation"), gate = PreviewLoadGate()
        defer { Task { await gate.release() } }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let result = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await gate.pause(); return result
        })
        try await loadCube(model, root: root)
        await model.addPlate(); await model.addShape(.cube, size: 4); try success(model)
        let running = Task { await model.sliceAllPlates() }
        for _ in 0..<2400 {
            if await gate.paused { break }
            if !model.busy, model.error != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let paused = await gate.paused
        XCTAssertTrue(paused, model.error ?? "Slice All did not reach preview loading")
        model.workspace = .device
        await gate.release(); await running.value; try success(model)
        XCTAssertEqual(model.workspace, .device); XCTAssertNil(model.preview)
        XCTAssertEqual(model.plateSummaries.count, 2, "Navigation preserves every completed plate")
    }

    @MainActor
    func testFreshSliceCompletingAfterPlateSelectionOnlyCachesItsResult() async throws {
        let root = try storageRoot("fresh-slice-selection-owner"), probe = PlatePreviewStorageProbe()
        defer { Task { await probe.release() } }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await probe.pauseIfArmed()
            return loaded
        })
        try await loadCube(model, root: root)
        await model.addPlate(); await model.addShape(.cube, size: 4); try success(model)
        await model.selectPlate(0); try success(model)
        await probe.arm()
        let slicing = Task { await model.slice() }
        try await waitForPreviewPause(probe)
        let selecting = Task { await model.selectPlate(1) }
        for _ in 0..<500 {
            if model.plateLayout.active == 1 { break }
            await Task.yield()
        }
        XCTAssertEqual(model.plateLayout.active, 1, "Selection becomes optimistic while its core read waits for the slice lane")
        await probe.release(); await slicing.value; await selecting.value
        try success(model)
        XCTAssertEqual(model.plateLayout.active, 1); XCTAssertNil(model.preview); XCTAssertNil(model.slicedPlate)
        XCTAssertEqual(model.workspace, .prepare, "A completed old plate must not reopen Preview")
        XCTAssertNotNil(model.plateSummaries[0], "The valid completed result stays available on disk")
        let files = try sliceDirectories(root)
        model.workspace = .preview
        await model.showSlicedPlate(0); try success(model)
        XCTAssertEqual(model.slicedPlate, 0); XCTAssertNotNil(model.preview)
        XCTAssertEqual(try sliceDirectories(root), files, "Returning to the completed plate must not slice again")
    }

    @MainActor
    func testFreshInactivePackageDoesNotAdoptItsPlateOrRouting() async throws {
        let root = try storageRoot("inactive-package-no-adoption"), probe = PlatePreviewStorageProbe()
        defer { Task { await probe.release() } }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await probe.pauseIfArmed()
            return loaded
        })
        try await loadCube(model, root: root)
        await model.addPlate(); await model.addShape(.cube, size: 4); try success(model)
        await model.selectPlate(0); await model.slice(); try success(model)
        let identity = model.preview?.id, displayedPackage = model.printPackage
        await probe.arm()
        let cancelledPreparation = Task { await model.prepareControllerPackage(plate: 1) }
        try await waitForPreviewPause(probe)
        model.cancel(); await probe.release()
        let cancelledResult = await cancelledPreparation.value
        XCTAssertNil(cancelledResult)
        XCTAssertEqual(model.preview?.id, identity); XCTAssertEqual(model.printPackage, displayedPackage)
        XCTAssertEqual(model.plateLayout.active, 0); XCTAssertEqual(model.slicedPlate, 0)
        let preparedInactive = await model.prepareControllerPackage(plate: 1)
        let inactive = try XCTUnwrap(preparedInactive)
        try success(model)
        XCTAssertEqual(model.plateLayout.active, 0); XCTAssertEqual(model.slicedPlate, 0)
        XCTAssertEqual(model.preview?.id, identity); XCTAssertEqual(model.printPackage, displayedPackage)
        XCTAssertNotNil(model.verifiedPackageRouting(inactive, plate: 1))
        XCTAssertNil(model.verifiedPackageRouting(inactive, plate: 0))
        let files = try sliceDirectories(root)
        let reused = await model.prepareControllerPackage(plate: 1); try success(model)
        XCTAssertEqual(reused, inactive); XCTAssertEqual(try sliceDirectories(root), files)
        XCTAssertEqual(model.preview?.id, identity); XCTAssertEqual(model.slicedPlate, 0)
    }

    @MainActor
    func testCachedPreviewRejectsLateSelectionsAndRecoversFromCorruptFilesWithoutReslicing() async throws {
        let root = try storageRoot("plate-rehydrate-ownership"), probe = PlatePreviewStorageProbe()
        defer { Task { await probe.release() } }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await probe.record(loaded.segments, url: url)
            await probe.pauseIfArmed()
            return loaded
        })
        try await loadCube(model, root: root)
        for _ in 1..<3 { await model.addPlate(); await model.addShape(.cube, size: 4); try success(model) }
        await model.sliceAllPlates(); try success(model)
        let files = try sliceDirectories(root), loadedURLs = await probe.urls
        let firstURL = try XCTUnwrap(loadedURLs.first)
        await probe.arm()
        let older = Task { await model.selectPlate(0) }
        try await waitForPreviewPause(probe)
        XCTAssertEqual(model.loadingPlatePreview, 0); XCTAssertNil(model.preview); XCTAssertNil(model.slicedPlate)
        await model.selectPlate(1); try success(model)
        let newerIdentity = try XCTUnwrap(model.preview?.id)
        await probe.release(); await older.value
        XCTAssertEqual(model.plateLayout.active, 1); XCTAssertEqual(model.slicedPlate, 1)
        XCTAssertEqual(model.preview?.id, newerIdentity, "A late plate-zero load must not overwrite the newly displayed plate")
        XCTAssertNil(model.loadingPlatePreview)

        let binary = firstURL.deletingLastPathComponent().appendingPathComponent("preview-overview.bin")
        let original = try Data(contentsOf: binary)
        try Data(repeating: 0, count: original.count).write(to: binary, options: .atomic)
        await model.selectPlate(0)
        XCTAssertNotNil(model.error); XCTAssertNil(model.preview); XCTAssertNil(model.slicedPlate)
        XCTAssertEqual(model.plateSummaries.count, 3, "An unreadable preview must retain completed plate artifacts for retry")
        try original.write(to: binary, options: .atomic)
        let draft = StudioSettingsDraft()
        model.settingsDraft = draft
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        draft.setValue("-1", for: "layer_height")
        XCTAssertFalse(model.canSlice); XCTAssertTrue(model.canLoadCompletedPlatePreview)
        let revisionBeforeRead = model.profileRevision
        await model.showSlicedPlate(0); try success(model)
        XCTAssertEqual(model.slicedPlate, 0); XCTAssertEqual(model.profileRevision, revisionBeforeRead)
        XCTAssertEqual(draft.values["layer_height"], "-1", "Read-only reload must neither apply nor discard the invalid draft")
        XCTAssertEqual(try sliceDirectories(root), files)
        draft.discardChanges()

        await probe.arm()
        let cancelled = Task { await model.selectPlate(2) }
        try await waitForPreviewPause(probe)
        cancelled.cancel(); await probe.release(); await cancelled.value
        XCTAssertNil(model.loadingPlatePreview)
        XCTAssertNil(model.preview, "A cancelled loader must not publish its complete-but-unowned result")
        await model.selectPlate(2); try success(model)
        XCTAssertEqual(model.slicedPlate, 2)
        XCTAssertEqual(try sliceDirectories(root), files)

        await probe.arm()
        let previousProjectLoad = Task { await model.selectPlate(0) }
        try await waitForPreviewPause(probe)
        let oldProject = model.historyProjectID
        await model.newProject(); try success(model)
        XCTAssertNotEqual(model.historyProjectID, oldProject)
        await probe.release(); await previousProjectLoad.value
        XCTAssertNil(model.preview); XCTAssertNil(model.loadingPlatePreview); XCTAssertTrue(model.plateSummaries.isEmpty)
        XCTAssertEqual(model.workspace, .prepare, "An old project's cached completion must not reopen Preview")
    }
    @MainActor private func waitForPreviewPause(_ probe: PlatePreviewStorageProbe) async throws {
        for _ in 0..<2000 {
            if await probe.paused { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        await probe.release()
        throw NSError(domain: "StudioPackageModelTests", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Cached preview did not reach its controlled loader boundary"])
    }
    #endif

    @MainActor
    func testAllPlateFilesExportKeepsCurrentPrintablePackageAndEveryPlateIdentity() async throws {
        let root = try storageRoot("all-plate-export")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        try await loadCube(model, root: root)
        await model.addPlate(); try success(model) // Keep an empty gap.
        await model.renamePlate(1, to: "Empty gap"); try success(model)
        await model.addPlate(); try success(model)
        await model.addShape(.cube, size: 14); try success(model)
        await model.renamePlate(2, to: "Locked third"); try success(model)
        await model.setPlateLocked(2, true); try success(model)
        let prepared = await model.prepareControllerPackage()
        let current = try XCTUnwrap(prepared)
        try success(model)
        let active = model.plateLayout.active, revision = model.profileRevision
        let settings = model.effectiveSettings
        let preview = try XCTUnwrap(model.preview)
        await model.prepareAllPlatesSlicedPackageExport(); try success(model)
        let exported = try XCTUnwrap(model.packageExportRequest)
        XCTAssertEqual(model.printPackage, current); XCTAssertEqual(model.printPackagePlateNumber, 3)
        XCTAssertEqual(model.preview?.segments, preview.segments); XCTAssertEqual(model.preview?.layerHeights, preview.layerHeights)
        XCTAssertEqual(model.plateLayout.active, active); XCTAssertEqual(model.profileRevision, revision)
        XCTAssertEqual(model.effectiveSettings, settings); XCTAssertTrue(model.hasCurrentPrintPackage)
        XCTAssertTrue(exported.url.lastPathComponent.contains("All plates"))
        XCTAssertNotEqual(exported.url, current.url)
        let first = try zipEntry(exported.url, named: "Metadata/plate_1.gcode")
        let third = try zipEntry(exported.url, named: "Metadata/plate_3.gcode")
        XCTAssertFalse(first.isEmpty); XCTAssertFalse(third.isEmpty)
        XCTAssertThrowsError(try zipEntry(exported.url, named: "Metadata/plate_2.gcode"))
        let records = String(decoding: try zipEntry(exported.url, named: "Metadata/model_settings.config"), as: UTF8.self)
        XCTAssertTrue(records.contains("Empty gap")); XCTAssertTrue(records.contains("Locked third"))
        let receipts = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Slices"), includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("collection-receipt.json") }.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(receipts.count, 1)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: try XCTUnwrap(receipts.first))) as? [String: Any])
        XCTAssertEqual(receipt["artifact_kind"] as? String, "sliced_plate_collection")
        XCTAssertEqual(receipt["archive_sha256"] as? String, try sha256(exported.url))
        XCTAssertThrowsError(try StudioPrintPackage(path: try XCTUnwrap(receipt["path"] as? String), receipt: receipt,
            expectedRevision: revision, sourceCommit: try XCTUnwrap(receipt["source_sha"] as? String)))
        model.packageExportCompleted(requestID: exported.id, destination: nil)
        await model.selectPlate(1); try success(model)
        XCTAssertFalse(model.canExportSlicedPackage)
        XCTAssertTrue(model.canExportAllPlatesSlicedPackage, "An empty selected plate must not hide populated plates from collection export")
    }

    // MARK: Background slicing (UX backlog batch 3)

    @MainActor
    func testGoingToBackgroundKeepsSliceRunningAndHandsTimeBack() async throws {
        let root = try storageRoot("background-continue")
        let activity = FakeBackgroundActivity()
        let gate = PreviewLoadGate()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, sliceOutputLoader: { url, revision in
            let loaded = try await Task.detached { try StudioSliceOutput.load(url: url, expectedRevision: revision) }.value
            await gate.pause()
            return loaded
        }, backgroundActivity: activity.value)
        try await loadCube(model, root: root)
        let task = Task { await model.slice() }
        for _ in 0..<2_400 {
            if await gate.paused { break }
            if !model.busy, model.error != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let paused = await gate.paused
        XCTAssertTrue(paused, model.error ?? "The slice never reached its loader boundary.")
        XCTAssertTrue(model.slicing)
        XCTAssertEqual(activity.begun, 1, "A running slice asks for background time")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("slice-in-progress").path))
        model.enteredBackground()
        // iPadOS wants its time back: hand it back, never cancel the slice.
        activity.expire()
        XCTAssertEqual(activity.ended, activity.begun)
        XCTAssertTrue(model.slicing, "The slice keeps going")
        await gate.release(); await task.value
        try success(model)
        XCTAssertNotNil(model.preview, "The result is kept, not thrown away")
        XCTAssertNotNil(model.printPackage)
        XCTAssertNotEqual(model.status, "Slicing canceled")
        XCTAssertEqual(activity.ended, activity.begun, "Every background task is ended")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("slice-in-progress").path))
    }

    @MainActor
    func testSliceStoppedByClosingStudioIsReportedOnNextLaunch() async throws {
        let root = try storageRoot("background-killed")
        // What a slice leaves behind when iPadOS closes Studio mid-slice.
        try Data().write(to: root.appendingPathComponent("slice-in-progress"))
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, backgroundActivity: FakeBackgroundActivity().value)
        await model.start()
        XCTAssertTrue(model.initialized)
        XCTAssertEqual(model.error, "Slicing stopped when Polyform Slicer closed. Slice again.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("slice-in-progress").path))
        let again = StudioModel(autosavePolicy: .immediate, storageRoot: root, backgroundActivity: FakeBackgroundActivity().value)
        await again.start()
        XCTAssertNil(again.error, "Said once")
    }

    @MainActor private func sliceDirectories(_ root: URL) throws -> Set<String> {
        let base = root.appendingPathComponent("Slices")
        guard FileManager.default.fileExists(atPath: base.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(atPath: base.path))
    }

    @MainActor
    func testPendingProcessEditsBlockSendingButKeepReadOnlyPreviewAndRecoverAfterDiscard() async throws {
        let root = try storageRoot("pending-process-print-review")
        let model = StudioModel(storageRoot: root)
        try await loadCube(model, root: root)
        let built = await model.prepareControllerPackage(); try success(model)
        let package = try XCTUnwrap(built)
        let slices = try sliceDirectories(root)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        model.settingsDraft = draft
        for raw in ["0.28", "-1"] {
            draft.setValue(raw, for: "layer_height")
            XCTAssertTrue(draft.hasChanges)
            XCTAssertFalse(model.canExportGcode)
            XCTAssertFalse(model.hasCurrentPrintPackage)
            XCTAssertNil(model.verifiedPackageRouting(package, plate: 0))
            XCTAssertNotNil(model.printPreparationProblem(package, plate: 0))
            XCTAssertTrue(model.canLoadCompletedPlatePreview, "Inspection may keep the previously applied result")
            XCTAssertNotNil(model.preview)
            draft.discardChanges()
            XCTAssertNil(model.printPreparationProblem(package, plate: 0))
            XCTAssertTrue(model.hasCurrentPrintPackage)
            XCTAssertTrue(model.canExportGcode)
            XCTAssertEqual(try sliceDirectories(root), slices, "Discard must not silently reslice")
        }
    }

    @MainActor
    func testPendingObjectEditsBlockTheSameSingleNozzlePrintReview() async throws {
        let root = try storageRoot("pending-object-print-review")
        let model = StudioModel(storageRoot: root)
        try await loadCube(model, root: root)
        let built = await model.prepareControllerPackage(); try success(model)
        let package = try XCTUnwrap(built)
        let object = try XCTUnwrap(model.objects.first)
        let target = StudioOwnSettingsTarget(object: object, volume: nil)
        let session = model.scopedSettingsSession(for: target)
        session.draft.setValue("30%", for: "sparse_infill_density")
        XCTAssertTrue(model.hasPendingOwnSettings)
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 0))
        XCTAssertFalse(model.hasCurrentPrintPackage)
        XCTAssertFalse(model.canExportGcode)
        XCTAssertTrue(model.canLoadCompletedPlatePreview)
        model.discardOwnSettingsEdits()
        XCTAssertFalse(model.hasPendingOwnSettings)
        XCTAssertNil(model.printPreparationProblem(package, plate: 0))
        XCTAssertTrue(model.hasCurrentPrintPackage)
        XCTAssertNotNil(model.verifiedPackageRouting(package, plate: 0))
    }

    @MainActor
    func testAcceptedEditInvalidatesFrozenPrintReviewThroughUndoAndReprepare() async throws {
        let root = try storageRoot("changed-print-review")
        let model = StudioModel(storageRoot: root)
        try await loadCube(model, root: root)
        let built = await model.prepareControllerPackage(); try success(model)
        let package = try XCTUnwrap(built)
        XCTAssertNil(model.printPreparationProblem(package, plate: 0))
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 1), "A package is bound to its plate")
        let edited = await model.updateSettings(["layer_height": "0.28"])
        XCTAssertTrue(edited.didCommit); try success(model)
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 0))
        await model.undo(); try success(model)
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 0), "Undo cannot resurrect an unverified old artifact")
        try await refreshEditedPreview(model)
        let refreshed = await model.prepareControllerPackage(); try success(model)
        let fresh = try XCTUnwrap(refreshed)
        XCTAssertNil(model.printPreparationProblem(fresh, plate: 0))
        XCTAssertNotNil(model.printPreparationProblem(package, plate: 0))
    }

    // StudioView schedules the fresh slice when an edit retires the old one.
    // These model tests drive that same entry point before asking to print.
    @MainActor private func refreshEditedPreview(_ model: StudioModel) async throws {
        XCTAssertFalse(model.canExportSlicedPackage)
        let premature = await model.prepareControllerPackage()
        XCTAssertNil(premature, "The previous print package must remain inaccessible")
        let request = try XCTUnwrap(model.liveSliceRequest)
        await model.refreshLiveSlice(request)
        try success(model)
        XCTAssertTrue(model.hasCurrentPrintPackage)
    }

    @MainActor private func loadCube(_ model: StudioModel, root: URL) async throws {
        await model.start(); try success(model)
        let applied = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(applied); try success(model)
        let cube = root.appendingPathComponent("ordinary-cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube); try success(model)
        XCTAssertTrue(model.canSlice)
    }
    @MainActor private func success(_ model: StudioModel, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNil(model.error, model.error ?? "", file: file, line: line)
        if let error = model.error { throw NSError(domain: "StudioPackageModelTests", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
    }
    private func storageRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPackageModelTests/\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func artifactHashes(_ root: URL) throws -> [URL: String] {
        let base = root.appendingPathComponent("Slices")
        guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return [:] }
        var result: [URL: String] = [:]
        for case let url as URL in files where url.pathExtension == "gcode" || url.path.hasSuffix(".gcode.3mf") { result[url] = try sha256(url) }
        return result
    }
}

/// Records background-task requests; the test decides when time runs out.
@MainActor private final class FakeBackgroundActivity {
    private(set) var begun = 0
    private(set) var ended = 0
    private var expiration: (@MainActor @Sendable () -> Void)?
    var value: StudioBackgroundActivity {
        StudioBackgroundActivity(begin: { [self] _, expired in
            begun += 1; expiration = expired
            return UIBackgroundTaskIdentifier(rawValue: begun)
        }, end: { [self] _ in ended += 1 })
    }
    func expire() { expiration?() }
}
