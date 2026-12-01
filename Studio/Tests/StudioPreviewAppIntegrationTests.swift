import XCTest
import SwiftUI
import UIKit
import MetalKit
import CryptoKit
@testable import Studio

@MainActor final class StudioPreviewAppIntegrationTests: XCTestCase {
    private func root(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }

    func testLiveSliceKeepsToolpathsReadOnlyAndOnlyAdoptsLatestSettings() async throws {
        var revisions: [UInt64] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try root("LiveSlice-"),
                                responseInterceptor: { request, result in
            if request["command"] as? String == "slice_package",
               let revision = request["expected_revision"] as? UInt64 {
                revisions.append(revision)
            }
            return result
        })
        await model.start()
        XCTAssertNil(model.error)
        await model.addShape(.cube, size: 15)
        await model.slice()
        let first = try XCTUnwrap(model.preview)
        let firstPackage = try XCTUnwrap(model.printPackage)
        let firstGcode = try XCTUnwrap(model.previewGcodeFile)
        XCTAssertTrue(model.hasCurrentPrintPackage)

        let threeWalls = await model.updateSettings(["wall_loops": "3"])
        XCTAssertTrue(threeWalls.didCommit)
        let earlier = try XCTUnwrap(model.liveSliceRequest)
        XCTAssertEqual(model.preview?.id, first.id)
        XCTAssertEqual(model.previewGcodeFile, firstGcode)
        XCTAssertNotNil(model.summary)
        XCTAssertFalse(model.canExportGcode)
        XCTAssertFalse(model.canExportToolpaths)
        XCTAssertFalse(model.canExportSlicedPackage)
        XCTAssertFalse(model.hasCurrentPrintPackage)
        XCTAssertNotNil(model.printPreparationProblem(firstPackage, plate: 0))

        let obsolete = Task { await model.refreshLiveSlice(earlier) }
        let fourWalls = await model.updateSettings(["wall_loops": "4"])
        XCTAssertTrue(fourWalls.didCommit)
        let latest = try XCTUnwrap(model.liveSliceRequest)
        XCTAssertGreaterThan(latest, earlier)
        await obsolete.value
        XCTAssertEqual(model.preview?.id, first.id)
        XCTAssertEqual(revisions, [firstPackage.revision])

        model.layerIndex = 10
        let previousHeight = try XCTUnwrap(first.layerHeights.dropFirst(10).first)
        await model.refreshLiveSlice(latest)
        let last = try XCTUnwrap(model.preview)
        XCTAssertNil(model.error)
        XCTAssertEqual(revisions, [firstPackage.revision, latest])
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "4")
        XCTAssertNotEqual(last.id, first.id)
        XCTAssertEqual(model.liveSlicePreviousPreviewID, first.id)
        XCTAssertEqual(last.layerHeights[model.layerIndex], previousHeight, accuracy: 0.001)
        XCTAssertFalse(model.hasStaleLivePreview)
        XCTAssertTrue(model.canExportGcode)
        XCTAssertTrue(model.canExportSlicedPackage)
        XCTAssertEqual(model.printPackage?.revision, latest)
        XCTAssertTrue(model.hasCurrentPrintPackage)
    }

    func testReturningToPreviewAfterAPrepareEditRefreshesWithoutPublishingStaleGcode() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try root("PrepareLiveSlice-"))
        await model.start()
        await model.addShape(.cube, size: 15)
        await model.slice()
        let initial = try XCTUnwrap(model.preview)
        let oldPackage = try XCTUnwrap(model.printPackage)

        model.workspace = .prepare
        let edit = await model.updateSettings(["layer_height": "0.16"])
        XCTAssertTrue(edit.didCommit)
        XCTAssertEqual(model.workspace, .prepare)
        XCTAssertNil(model.liveSliceRequest)
        XCTAssertFalse(model.canExportGcode)
        XCTAssertFalse(model.hasCurrentPrintPackage)
        XCTAssertNotNil(model.printPreparationProblem(oldPackage, plate: 0))

        model.workspace = .preview
        XCTAssertEqual(model.preview?.id, initial.id)
        let requested = try XCTUnwrap(model.liveSliceRequest)
        await model.refreshLiveSlice(requested)
        let updated = try XCTUnwrap(model.preview)
        XCTAssertNotEqual(updated.id, initial.id)
        XCTAssertNotEqual(updated.layerHeights.count, initial.layerHeights.count)
        XCTAssertTrue(model.hasCurrentPrintPackage)
        XCTAssertTrue(model.canExportGcode)
    }

    func testFailedLiveSliceKeepsLastPreviewAndCanRetry() async throws {
        var rejectSlice = false
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try root("LiveSliceRetry-"),
                                responseInterceptor: { request, result in
            if rejectSlice, request["command"] as? String == "slice_package" {
                return ["success": false, "error": "Test slice failure"]
            }
            return result
        })
        await model.start()
        await model.addShape(.cube, size: 10)
        await model.slice()
        let original = try XCTUnwrap(model.preview?.id)
        let change = await model.updateSettings(["wall_loops": "3"])
        XCTAssertTrue(change.didCommit)
        let requested = try XCTUnwrap(model.liveSliceRequest)
        rejectSlice = true
        await model.refreshLiveSlice(requested)
        XCTAssertEqual(model.preview?.id, original)
        XCTAssertTrue(model.hasStaleLivePreview)
        XCTAssertNotNil(model.activeSliceProblem)
        XCTAssertFalse(model.canExportSlicedPackage)

        rejectSlice = false
        model.retryLiveSlice()
        await model.refreshLiveSlice(try XCTUnwrap(model.liveSliceRequest))
        XCTAssertNil(model.activeSliceProblem)
        XCTAssertNotEqual(model.preview?.id, original)
        XCTAssertTrue(model.hasCurrentPrintPackage)
    }

    func testResidentAdmissionThresholdIncludesUnsampledCompletePreviewsAndMarkers() {
        let limit = StudioPreviewPreparation.maximumResidentSegments, markers = StudioPreviewPreparation.maximumResidentMarkers
        XCTAssertEqual(limit, 100_000); XCTAssertEqual(markers, 50_000)
        for count in [0, limit - 1, limit] {
            XCTAssertFalse(StudioPreviewPreparation.requiresChunks(segments: count, markers: markers, sampled: false))
        }
        for count in [limit + 1, 1_547_313, 2_000_000] {
            XCTAssertTrue(StudioPreviewPreparation.requiresChunks(segments: count, markers: 0, sampled: false), "Complete native binary must not imply one safe GPU command")
            XCTAssertTrue(StudioPreviewPreparation.requiresChunks(segments: count, markers: 0, sampled: false, reduceForUITest: true))
        }
        XCTAssertTrue(StudioPreviewPreparation.requiresChunks(segments: 1, markers: markers + 1, sampled: false))
        XCTAssertTrue(StudioPreviewPreparation.requiresChunks(segments: 1, markers: 0, sampled: true))
        XCTAssertFalse(StudioPreviewPreparation.requiresChunks(segments: 1, markers: 0, sampled: true, reduceForUITest: true))
    }

    func testActualUnsampledBinaryAboveResidentBudgetUsesAllExactArchiveRows() async throws {
        let fixture = try await StudioPreviewLargeFixture.prepare(in: root("UnsampledAdmission-"), revision: 7, segments: 100_001)
        let loaded = try await Task.detached {
            let file = try StudioPreviewLargeFixture.binaryOverview(fixture)
            return try StudioSliceOutput.load(url: file, expectedRevision: 7)
        }.value
        XCTAssertFalse(loaded.sampled); XCTAssertEqual(loaded.segments.count, 100_001)
        let preview = try await StudioPreviewPreparation.prepare(loaded, detail: fixture.prepared.sourceArchive)
        let source = try XCTUnwrap(preview.stream)
        XCTAssertNil(preview.resident); XCTAssertFalse(preview.sampled); XCTAssertTrue(preview.isPrepared)
        XCTAssertEqual(preview.sourceSegmentCount, loaded.segments.count)
        XCTAssertEqual(preview.drawSegmentCount, 100_001)
        XCTAssertEqual(source.index.layerHeights, [0.2, 0.4])
        XCTAssertEqual(source.index.drawMarkers, 2)
        XCTAssertTrue(source.index.segmentChunks.allSatisfy { $0.draw.count <= 100_000 })
        let moved = try await preview.currentMove(top: 1, lowest: 1, fraction: 1)
        XCTAssertEqual(try XCTUnwrap(moved).sourceRow, 100_000)
        XCTAssertEqual(try XCTUnwrap(moved).row, loaded.segments[100_000], "Exact native-binary metadata and the complete archive keep the same last source move")
        do { _ = try await StudioPreviewPreparation.prepare(loaded, detail: nil); XCTFail("A missing complete archive cannot fall back to an oversized resident command") }
        catch StudioSliceOutputError.invalidPreview {} catch { XCTFail("Unexpected missing-archive error: \(error)") }
    }

    func testActualModelGcodeAboveCapAdoptsExactDiskSourceExportsLastMoveAndRestoresProject() async throws {
        let root = try self.root("LargeGcodeModel-"), model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        await model.addShape(.cube, size: 5); await model.slice(); XCTAssertNil(model.error)
        let original = try XCTUnwrap(model.preview)
        XCTAssertNotNil(original.resident, "The ordinary small-preview path remains resident")
        let file = root.appendingPathComponent("Large.gcode")
        let nativeTemplate = try XCTUnwrap(model.previewGcodeFile)
        try await Task.detached { try StudioPreviewLargeFixture.gcode(file, validTemplate: nativeTemplate) }.value
        await model.openGcode(file)
        XCTAssertNil(model.error)
        let preview = try XCTUnwrap(model.preview), source = try XCTUnwrap(preview.stream)
        XCTAssertNil(preview.resident); XCTAssertFalse(preview.sampled)
        XCTAssertGreaterThan(preview.sourceSegmentCount, 2_000_000)
        XCTAssertGreaterThan(preview.drawSegmentCount, 2_000_000)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(preview.layerHeights.last), 4.19)
        XCTAssertTrue(source.index.complete); XCTAssertNotNil(model.gcodeViewer)
        let top = preview.layerHeights.count - 1
        let resolved = try await preview.currentMove(top: top, lowest: top, fraction: 1), move = try XCTUnwrap(resolved)
        XCTAssertEqual(move.row[3], 101, accuracy: 0.001); XCTAssertEqual(move.row[4], 100, accuracy: 0.001)
        let textSource = try await StudioGcodePageSource.open(try XCTUnwrap(model.previewGcodeFile))
        let page = try await textSource.page(around: Int(move.row[18]))
        XCTAssertEqual(page.lines[Int(move.row[18])], "G1 X101 Y100 E0.04 F6000", "The exact global map identifies the original source line")
        let request = try await StudioToolpathExportRequest.resolve(colorMode: .material, materialPalette: previewMaterialPalette(),
            preview: preview, layer: top, lowestLayer: top, hiddenRoles: [], hiddenTools: [], moveFraction: 1)
        XCTAssertEqual(request.lastLine, Int(move.row[18]))
        await model.prepareToolpathExport(request, previewID: preview.id)
        XCTAssertNil(model.error); XCTAssertTrue(model.showExporter)
        let originalGcode = try XCTUnwrap(model.previewGcodeFile), oldRevision = model.profileRevision
        let before = try await Task.detached { try Self.hashGcode(originalGcode) }.value
        let damaged = try XCTUnwrap(source.index.segmentChunks.last).gpu
        let damagedURL = source.artifact.directory.appendingPathComponent(damaged.name)
        var bytes = try Data(contentsOf: damagedURL); bytes[0] ^= 1; try bytes.write(to: damagedURL)
        await model.reloadCompletePreview(); XCTAssertNil(model.error)
        let repaired = try XCTUnwrap(model.preview?.stream)
        XCTAssertNotEqual(repaired.artifact.directory, source.artifact.directory)
        XCTAssertEqual(model.preview?.id, preview.id); XCTAssertEqual(model.profileRevision, oldRevision)
        XCTAssertEqual(model.previewGcodeFile, originalGcode)
        let after = try await Task.detached { try Self.hashGcode(originalGcode) }.value
        XCTAssertEqual(before, after, "Retry rebuilds only derived cache bytes, never the original G-code")
        model.closeGcode()
        XCTAssertNil(model.gcodeViewer); XCTAssertEqual(model.preview?.id, original.id)
        XCTAssertNotNil(model.preview?.resident)
    }
    nonisolated private static func hashGcode(_ url: URL) throws -> [UInt8] {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while true {
            let ended = try autoreleasepool { () throws -> Bool in
                try Task.checkCancellation()
                guard let bytes = try file.read(upToCount: 65_536), !bytes.isEmpty else { return true }
                hash.update(data: bytes); return false
            }
            if ended { break }
        }
        return Array(hash.finalize())
    }
    private func previewMaterialPalette() -> [SIMD4<Float>] { [SIMD4(1, 0.4, 0, 1), SIMD4(0.5, 0.5, 0.5, 1)] }

    func testPreviewShellsUseExactPlateMembersAndOrigin() {
        let plate = StudioPlate(index: 2, origin: .init(x: 600, y: 400), members: [
            .init(objectID: "shared", instanceID: "on-plate"),
            .init(objectID: "second", instanceID: "same-instance-id")])
        let shells = StudioPreviewShells(plate: plate)
        XCTAssertEqual(shells.offset, SIMD3<Float>(-600, -400, 0))
        XCTAssertTrue(shells.contains(objectID: "shared", instanceID: "on-plate"))
        XCTAssertFalse(shells.contains(objectID: "shared", instanceID: "other-plate"))
        XCTAssertFalse(shells.contains(objectID: "different", instanceID: "same-instance-id"))
        XCTAssertTrue(shells.contains(objectID: "second", instanceID: "same-instance-id"))
        let moved = StudioPreviewShells(members: [.init(objectID: "shared", instanceID: "other-plate")], offset: shells.offset)
        XCTAssertNotEqual(shells, moved, "An instance-only plate change must invalidate the frozen shell scene")
    }

    #if targetEnvironment(simulator)
    func testHostedProductionViewportCompletesWholeHeightThenResolvesGlobalLayerMove() async throws {
        let fixture = try await StudioPreviewLargeFixture.prepare(in: root("LargeHostedViewport-"), revision: 7)
        let source = try await StudioPreviewStreamSource.open(fixture.prepared), preview = SlicePreview(stream: source)
        let complete = expectation(description: "Actual production viewport completes all chunks")
        let moved = expectation(description: "Actual production viewport renders the selected global move")
        let sceneChanged = expectation(description: "Same layer/style renders a changed frozen shell scene")
        var phase = 0, observed: StudioPreviewCurrentMove?
        let vertices: [Float] = [-1,-1,1,0,0,1, 1,-1,1,0,0,1, 0,1,1,0,0,1]
        let meshes = (0..<10).map { i in SceneMesh(id: "mesh\(i)", objectID: i < 2 ? "active" : "other\(i)", instanceID: "instance\(i)", vertices: vertices, colorIndex: 0) }
        var canvas = StudioViewport(meshes: meshes, preview: preview, layer: 20, selectedObjectID: nil, showPreview: true,
                                    bedSize: SIMD2(256, 256), onSelect: { _ in })
        canvas.previewProjectID = UUID(); canvas.shownMarkers = [3]
        canvas.onCurrentMoveData = { move in
            if phase == 0 { phase = 1; complete.fulfill() }
            else if phase == 2, let move { observed = move; phase = 3; moved.fulfill() }
            else if phase == 4, let move { observed = move; phase = 5; sceneChanged.fulfill() }
        }
        let controller = UIHostingController(rootView: canvas)
        let active = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        let scene = try XCTUnwrap(active, "Hosted viewport qualification requires the owned foreground test scene")
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 384, height: 384); window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
        await fulfillment(of: [complete], timeout: 180)
        XCTAssertEqual(phase, 1)
        var views = [controller.view!], metal: MTKView?
        while let view = views.popLast() { if let value = view as? MTKView { metal = value }; views.append(contentsOf: view.subviews) }
        let metalView = try XCTUnwrap(metal), coordinator = try XCTUnwrap(metalView.delegate as? StudioViewport.Coordinator)
        XCTAssertTrue(metalView.window === window); XCTAssertFalse(metalView.framebufferOnly)
        XCTAssertEqual(coordinator.previewStreamTestResources.meshBytes, 0, "Ten hidden model meshes do not remain in GPU memory")
        XCTAssertEqual(coordinator.previewStreamTestResources.frame?.beadInstances, 2_000_001)
        XCTAssertEqual(coordinator.previewStreamTestResources.frame?.slotCapacity, 9_600_000)
        let allocation = try XCTUnwrap(coordinator.previewStreamTestResources.frame?.accumulationBytes)
        // Simulator Metal may report allocatedSize == 0 even for a completed
        // private render target. Probe that same API; preserve the assertion on
        // backends which actually report private allocation sizes.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 384, height: 384, mipmapped: false)
        descriptor.storageMode = .private; descriptor.usage = .renderTarget
        let probe = try XCTUnwrap(MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: descriptor))
        if probe.allocatedSize > 0 { XCTAssertGreaterThan(allocation, 0) }
        else { XCTAssertEqual(allocation, 0) }
        let texture = try XCTUnwrap(coordinator.previewStreamTestTexture)
        XCTAssertEqual(texture.width, Int(metalView.drawableSize.width)); XCTAssertEqual(texture.height, Int(metalView.drawableSize.height))
        XCTAssertEqual(texture.pixelFormat, .bgra8Unorm); XCTAssertEqual(texture.sampleCount, 1) // resolved complete output
        phase = 2; canvas.layer = 0; canvas.lowestLayer = 0; canvas.moveFraction = 0.5; canvas.previewColorMode = .feature
        canvas.previewShells = StudioPreviewShells(members: [.init(objectID: "active", instanceID: "instance0")], offset: .zero)
        controller.rootView = canvas
        await fulfillment(of: [moved], timeout: 60)
        XCTAssertEqual(try XCTUnwrap(observed).sourceRow, 49_999)
        XCTAssertEqual(try XCTUnwrap(observed).row[19], Double((1 << 40) + 49_999))
        XCTAssertEqual(try XCTUnwrap(observed).row[18], Double((1 << 40) + 50_009))
        XCTAssertEqual(coordinator.previewStreamTestResources.meshBytes, vertices.count * MemoryLayout<Float>.stride,
            "Only the sliced plate's instance is uploaded; another plate's copy of the same object is excluded")
        var queue = [controller.view!], status: UIButton?
        while let view = queue.popLast() {
            if view.accessibilityIdentifier == "preview.renderStatus" { status = view as? UIButton }
            queue.append(contentsOf: view.subviews)
        }
        XCTAssertNotNil(status, "The actual viewport mounted its native progress/retry control")
        XCTAssertTrue(window.isKeyWindow); XCTAssertFalse(window.isHidden)
        XCTAssertTrue(try XCTUnwrap(status).isHidden, "Only a completed generation removes Updating preview")
        phase = 4; canvas.previewShells = nil; controller.rootView = canvas
        await fulfillment(of: [sceneChanged], timeout: 60)
        XCTAssertEqual(phase, 5, "A scene-only change must complete a new frame despite unchanged source/layer/style")
        XCTAssertEqual(try XCTUnwrap(observed).sourceRow, 49_999)
        XCTAssertEqual(coordinator.previewStreamTestResources.meshBytes, 0, "The unchanged-layer frozen scene removes its shell GPU input")
        XCTAssertTrue(try XCTUnwrap(status).isHidden)
        canvas.showPreview = false; canvas.preview = nil; controller.rootView = canvas
        for _ in 0..<200 {
            if coordinator.previewStreamTestResources.meshBytes == 10 * vertices.count * MemoryLayout<Float>.stride { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(coordinator.previewStreamTestResources.meshBytes, 10 * vertices.count * MemoryLayout<Float>.stride,
            "Prepare restores every original mesh from CPU scene inputs")
        XCTAssertNil(coordinator.previewStreamTestResources.frame)
    }
    #endif

    func testOversizedGcodeWindowLineRefusesDisplayWithoutChangingItsFile() async throws {
        let file = try root("LongGcodeLine-").appendingPathComponent("text.gcode")
        let text = String(repeating: "A", count: 70_000) + "\nG1 X2\n"
        try Data(text.utf8).write(to: file)
        let lines = StudioGcodeLines(); await lines.load(file)
        XCTAssertEqual(lines.count, 2); XCTAssertNotNil(lines.issue)
        XCTAssertLessThanOrEqual(lines.cachedLineCount, 11)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
    }

    func testGcodeCachedPageSupersedesHeldReadDuringAToBToAScrub() async throws {
        let file = try root("HeldGcodePage-").appendingPathComponent("text.gcode")
        try Data((1...100).map { "G1 X\($0)\n" }.joined().utf8).write(to: file)
        let lines = StudioGcodeLines(); await lines.load(file)
        let pageA = (1...11).map { lines.line($0) }
        XCTAssertEqual(pageA, (1...11).map { Optional("G1 X\($0)") })
        let read = HeldGcodePageRead()
        let pendingB = Task {
            await lines.loadPage(80, readPage: { source, line in try await read.page(source: source, around: line) })
        }
        defer { Task { await read.release() } }
        for _ in 0..<200 {
            if await read.isHeld { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let held = await read.isHeld, actualBLine = await read.heldLine
        XCTAssertTrue(held, "The real page-B disk read must finish and remain held before selecting cached A")
        XCTAssertEqual(actualBLine, "G1 X80")
        guard held else { await read.release(); await pendingB.value; return }
        await lines.loadPage(1)
        XCTAssertEqual((1...11).map { lines.line($0) }, pageA)
        await read.release(); await pendingB.value
        XCTAssertEqual((1...11).map { lines.line($0) }, pageA, "Late B cannot replace the newer cached A request")
        XCTAssertNil(lines.line(80)); XCTAssertNil(lines.issue)
        XCTAssertEqual(lines.count, 100); XCTAssertEqual(lines.cachedLineCount, 11)
    }

    func testGcodeWindowSparseIndexAndBoundedPagesReachLastLineAndRejectMutation() async throws {
        let file = try root("SparseGcode-").appendingPathComponent("text.gcode")
        try await Task.detached {
            FileManager.default.createFile(atPath: file.path, contents: Data())
            let output = try FileHandle(forWritingTo: file); defer { try? output.close() }
            let block = Data(String(repeating: "G1 X1\nG1 X2\r\n", count: 1_000).utf8)
            for _ in 0..<1_000 { try output.write(contentsOf: block) }
            try output.write(contentsOf: Data("Last line α".utf8))
        }.value
        let lines = StudioGcodeLines()
        let cancelled = Task { await lines.load(file) }; cancelled.cancel(); await cancelled.value
        XCTAssertEqual(lines.count, 0)
        await lines.load(file)
        XCTAssertEqual(lines.count, 2_000_001); XCTAssertEqual(lines.line(1), "G1 X1"); XCTAssertEqual(lines.line(2), "G1 X2")
        XCTAssertLessThanOrEqual(lines.cachedLineCount, 11)
        XCTAssertLessThanOrEqual(lines.indexResidentBytes, (2_000_001 / 128 + 2) * 8)
        XCTAssertLessThanOrEqual(lines.indexResidentBytes, 1 << 20)
        await lines.loadPage(128); XCTAssertEqual(lines.line(128), "G1 X2"); XCTAssertEqual(lines.line(129), "G1 X1")
        await lines.loadPage(2_000_001)
        XCTAssertEqual(lines.line(2_000_000), "G1 X2"); XCTAssertEqual(lines.line(2_000_001), "Last line α")
        XCTAssertLessThanOrEqual(lines.cachedLineCount, 11)
        try Data("Changed\n".utf8).write(to: file)
        await lines.loadPage(1); XCTAssertNotNil(lines.issue)
        await lines.load(nil); XCTAssertEqual(lines.count, 0); XCTAssertEqual(lines.cachedLineCount, 0)
    }
}

/// Holds an actual source read's result, never a synthetic page or completion.
private actor HeldGcodePageRead {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var isHeld = false
    private(set) var heldLine: String?
    func page(source: StudioGcodePageSource, around line: Int) async throws -> StudioGcodePageSource.Page {
        let page = try await source.page(around: line)
        heldLine = page.lines[line]; isHeld = true
        if !released { await withCheckedContinuation { continuation = $0 } }
        return page
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
