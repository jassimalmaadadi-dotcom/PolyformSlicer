import XCTest
@testable import Studio

@MainActor final class StudioPreviewMoveDeliveryTests: XCTestCase {
    private func owner(source: UUID = UUID(), layer: Int = 3, lower: Int? = nil,
                       fraction: Double? = 0.5, visible: Bool = true) -> StudioPreviewMoveOwner {
        .init(source: source, layer: layer, lowestLayer: lower, fraction: fraction, visible: visible)
    }

    func testFailedResidentCommandCannotReportForAnotherOwnerOrAfterNewerCompletion() {
        let project = UUID(), view = owner(), gate = StudioPreviewCommandCompletion()
        let original = StudioPreviewCommandOwner(project: project, view: view)
        let replacements = [StudioPreviewCommandOwner(project: UUID(), view: view)]
            + [owner(), owner(source: view.source!, layer: 4), owner(source: view.source!, lower: 2),
               owner(source: view.source!, fraction: 0.75), owner(source: view.source!, visible: false)]
                .map { StudioPreviewCommandOwner(project: project, view: $0) }
        for replacement in replacements {
            let old = gate.begin(original)
            XCTAssertFalse(gate.shouldReportFailure(old, current: replacement, succeeded: false), "A late Metal failure belongs to the old source/project/view")
            XCTAssertFalse(gate.shouldReportFailure(old, current: original, succeeded: false), "A consumed stale completion cannot reappear after navigation back")
        }
        let old = gate.begin(original), latest = gate.begin(original)
        XCTAssertFalse(gate.shouldReportFailure(latest, current: original, succeeded: true))
        XCTAssertFalse(gate.shouldReportFailure(old, current: original, succeeded: false), "A late older failure cannot cover the newer successful frame")
        let current = gate.begin(original)
        XCTAssertTrue(gate.shouldReportFailure(current, current: original, succeeded: false))
        XCTAssertFalse(gate.shouldReportFailure(current, current: original, succeeded: false), "One failed command can present an error once")
    }

    func testHeldCallbackCannotWriteAnotherSourceLayerRangeFractionOrWorkspace() {
        let first = owner()
        let replacements = [owner(), owner(source: first.source!, layer: 4),
            owner(source: first.source!, lower: 2), owner(source: first.source!, fraction: 0.75),
            owner(source: first.source!, visible: false)]
        for next in replacements {
            var queued: [() -> Void] = [], delivered: [Int?] = []
            let delivery = StudioPreviewMoveDelivery(enqueue: { queued.append($0) })
            delivery.update(owner: first, move: 17) { delivered.append($0) }
            delivery.update(owner: next, move: 17) { delivered.append($0) }
            XCTAssertEqual(queued.count, 2, "A new owner must publish even the same numeric row")
            queued[0](); XCTAssertTrue(delivered.isEmpty, "The old row belongs to a different display state")
            queued[1](); XCTAssertEqual(delivered, [17])
        }
    }

    func testEarlyOwnerChangeAndDismantleInvalidateHeldCallbacks() {
        var queued: [() -> Void] = [], delivered: [Int?] = []
        let delivery = StudioPreviewMoveDelivery(enqueue: { queued.append($0) })
        let first = owner()
        delivery.update(owner: first, move: 7) { delivered.append($0) }
        // An update can fail GPU allocation before reaching row delivery.
        delivery.begin(owner: owner())
        queued.removeFirst()(); XCTAssertTrue(delivered.isEmpty)
        delivery.update(owner: first, move: 8) { delivered.append($0) }
        delivery.invalidate() // The production dismantle/keyboard-step path.
        queued.removeFirst()(); XCTAssertTrue(delivered.isEmpty)
    }

    func testIdenticalUpdatesDeduplicateButNilAndNewMovesAreDelivered() {
        var queued: [() -> Void] = [], delivered: [Int?] = []
        let delivery = StudioPreviewMoveDelivery(enqueue: { queued.append($0) })
        let current = owner()
        for _ in 0..<5 { delivery.update(owner: current, move: nil) { delivered.append($0) } }
        XCTAssertEqual(queued.count, 1)
        queued.removeFirst()(); XCTAssertEqual(delivered, [nil])
        delivery.update(owner: current, move: 5) { delivered.append($0) }
        queued.removeFirst()(); XCTAssertEqual(delivered, [nil, 5])
    }
}

#if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
final class StudioPreviewRenderMetricsTests: XCTestCase {
    private func work(source: UInt64 = 1, layer: Int = 3, beads: Int = 100, travel: Int = 20,
                      markers: Int = 5, drawable: Double = 0.01, encode: Double = 0.02) -> StudioPreviewRenderMetrics.Work {
        .init(sourceGeneration: source, layer: layer, preview: true, beadInstances: beads,
            beadTrianglesPerInstance: 32, travelInstances: travel, markerInstances: markers,
            drawableSeconds: drawable, encodeSeconds: encode)
    }
    func testActualSubmissionCountsAndGPUCompletionTimesStayDistinct() throws {
        var metrics = StudioPreviewRenderMetrics.Accumulator(started: 10)
        metrics.submit(work(), at: 10)
        metrics.submit(work(source: 2, layer: 5, beads: 60, travel: 0), at: 10.1)
        metrics.finish(.init(completed: true, latencySeconds: 0.25, gpuStart: 20, gpuEnd: 20.1))
        metrics.finish(.init(completed: true, latencySeconds: 0.4, gpuStart: 20.1, gpuEnd: 20.3))
        let report = metrics.report(ended: 11, reason: "idle")
        XCTAssertEqual(report.committed_command_buffers, 2)
        XCTAssertEqual(report.completed_command_buffers, 2)
        XCTAssertEqual(report.pending_command_buffers, 0)
        XCTAssertEqual(report.maximum_pending_command_buffers, 2)
        XCTAssertEqual(report.bead_instances, 160); XCTAssertEqual(report.bead_triangles, 160 * 32)
        XCTAssertEqual(report.travel_instances, 20); XCTAssertEqual(report.marker_instances, 10)
        XCTAssertEqual(report.maximum_bead_instances, 100)
        XCTAssertEqual(report.first_source_generation, 1); XCTAssertEqual(report.last_source_generation, 2)
        XCTAssertEqual(report.first_layer, 3); XCTAssertEqual(report.last_layer, 5)
        XCTAssertEqual(report.drawable_acquire_seconds, 0.02, accuracy: 0.000001)
        XCTAssertEqual(report.cpu_encode_seconds, 0.04, accuracy: 0.000001)
        XCTAssertEqual(report.completion_latency_seconds, 0.65, accuracy: 0.000001)
        XCTAssertEqual(report.completion_latency_maximum_seconds, 0.4)
        XCTAssertEqual(report.gpu_seconds, 0.3, accuracy: 0.000001)
        XCTAssertEqual(report.gpu_maximum_seconds, 0.2, accuracy: 0.000001)
        XCTAssertEqual(report.valid_gpu_samples, 2)
        XCTAssertNoThrow(try JSONEncoder().encode(report))
    }

    func testMetalFailureCodesRemainNumericBoundedAndSeparateFromSuccessfulCommands() throws {
        var metrics = StudioPreviewRenderMetrics.Accumulator(started: 1)
        for code in 0..<20 {
            metrics.submit(work(), at: 1)
            metrics.finish(.init(completed: false, latencySeconds: 0.1, gpuStart: 0, gpuEnd: 0, errorCode: code))
        }
        metrics.submit(work(), at: 1)
        metrics.finish(.init(completed: false, latencySeconds: 0.1, gpuStart: 0, gpuEnd: 0, errorCode: 7))
        metrics.submit(work(), at: 1)
        metrics.finish(.init(completed: false, latencySeconds: 0.1, gpuStart: 0, gpuEnd: 0))
        metrics.submit(work(), at: 1)
        metrics.finish(.init(completed: true, latencySeconds: 0.1, gpuStart: 2, gpuEnd: 3, errorCode: 99))
        let report = metrics.report(ended: 2, reason: "idle")
        XCTAssertEqual(report.failed_command_buffers, 22); XCTAssertEqual(report.completed_command_buffers, 1)
        XCTAssertEqual(report.command_buffer_error_codes.count, 16)
        XCTAssertEqual(report.command_buffer_error_codes[7], 2); XCTAssertNil(report.command_buffer_error_codes[99])
        XCTAssertEqual(report.failed_commands_without_recorded_error_code, 5)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        let codes = try XCTUnwrap(json["command_buffer_error_codes"] as? [String: Int])
        XCTAssertEqual(codes["7"], 2)
    }

    func testUnavailableFailedAndPendingCommandsCannotLookLikeZeroTimeSuccess() throws {
        var metrics = StudioPreviewRenderMetrics.Accumulator(started: 1)
        metrics.submit(work(drawable: .nan), at: 1)
        metrics.submit(work(), at: 1.1)
        metrics.submit(work(), at: 1.2)
        metrics.finish(.init(completed: true, latencySeconds: 0.1, gpuStart: 0, gpuEnd: 0))
        metrics.finish(.init(completed: false, latencySeconds: .infinity, gpuStart: 2, gpuEnd: 3))
        let report = metrics.report(ended: 11, reason: "limit")
        XCTAssertEqual(report.completed_command_buffers, 1)
        XCTAssertEqual(report.failed_command_buffers, 1)
        XCTAssertEqual(report.pending_command_buffers, 1)
        XCTAssertEqual(report.valid_completion_latency_samples, 1)
        XCTAssertEqual(report.valid_gpu_samples, 0)
        XCTAssertEqual(report.invalid_timing_samples, 2)
        XCTAssertNoThrow(try JSONEncoder().encode(report))
    }

    func testPreviewDiagnosticWriterUsesExclusiveBoundedExistingStorageRules() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var metrics = StudioPreviewRenderMetrics.Accumulator(started: 1)
        metrics.submit(work(), at: 1)
        let report = metrics.report(ended: 2, reason: "limit")
        XCTAssertTrue(StudioSliceResourceSampler.writeDiagnostic(report, prefix: "preview-render-", maximumFiles: 1, directory: directory))
        XCTAssertFalse(StudioSliceResourceSampler.writeDiagnostic(report, prefix: "preview-render-", maximumFiles: 1, directory: directory))
        XCTAssertFalse(StudioSliceResourceSampler.writeDiagnostic(report, prefix: "../outside-", maximumFiles: 1, directory: directory))
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let data = try Data(contentsOf: XCTUnwrap(files.first))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(decoded["kind"] as? String, "studio_preview_render")
        XCTAssertNil(decoded["source"]); XCTAssertNil(decoded["path"]); XCTAssertNil(decoded["project_id"])
    }
}
#endif
