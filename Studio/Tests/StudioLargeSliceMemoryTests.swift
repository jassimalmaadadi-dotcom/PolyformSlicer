import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Studio

/// Owner regression for the repeat-slice crash: a large real project sliced
/// several times in one session must stay under the iPad's memory budget.
/// The project is the owner's and lives outside the repository; other machines
/// skip this test.
final class StudioLargeSliceMemoryTests: XCTestCase {
    private final class FootprintSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var peakBytes: UInt64 = 0
        private var running = true
        static func footprint() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            return status == KERN_SUCCESS ? info.phys_footprint : 0
        }
        init() {
            let thread = Thread { [self] in
                while true {
                    lock.lock(); let go = running; lock.unlock()
                    if !go { return }
                    let now = Self.footprint()
                    lock.lock(); if now > peakBytes { peakBytes = now }; lock.unlock()
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            thread.qualityOfService = .utility; thread.start()
        }
        /// The highest footprint seen since the last call.
        func takePeak() -> UInt64 { lock.lock(); defer { peakBytes = 0; lock.unlock() }; return peakBytes }
        func stop() { lock.lock(); running = false; lock.unlock() }
    }

    @MainActor func testOwnerLargeProjectRepeatSlicesStayUnderTheDeviceBudget() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["STUDIO_LARGE_SLICE_FIXTURE"],
              !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Owner's private large-project fixture is not available.") }
        let repeats = Int(environment["STUDIO_LARGE_SLICE_REPEATS"] ?? "") ?? 2
        // Measured in the simulator on 10 Nov 2026: 2.0 GB a slice with the engine's
        // arc-point fix, 3.5 GB without it. The iPad allows the app 5 GiB and runs
        // about 1.4 GB higher than the simulator, so 3 GB here keeps real headroom there.
        let budget = UInt64((Double(environment["STUDIO_LARGE_SLICE_BUDGET_GB"] ?? "") ?? 3.0) * 1_000_000_000)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LargeSliceMemory-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        // Work on a private copy; the owner's file is never opened in place.
        let project = root.appendingPathComponent("large-project.3mf")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: project)

        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root.appendingPathComponent("storage", isDirectory: true))
        await model.start(); XCTAssertNil(model.error)
        await model.open(url: project); XCTAssertNil(model.error)
        XCTAssertTrue(model.hasObjects)
        let sampler = FootprintSampler(); defer { sampler.stop() }
        _ = sampler.takePeak()
        var peaks: [UInt64] = []
        for index in 0..<repeats {
            let before = FootprintSampler.footprint(), started = ProcessInfo.processInfo.systemUptime
            if index > 0 {
                // A real repeat: change a setting so the plate must be sliced again.
                let changed = await model.updateSettings(["wall_loops": index % 2 == 1 ? "3" : "2"])
                XCTAssertTrue(changed.didCommit, model.error ?? "settings edit refused")
            }
            await model.slice()
            let peak = sampler.takePeak(), after = FootprintSampler.footprint()
            peaks.append(peak)
            let line = String(format: "LARGE_SLICE_MEMORY slice=%d seconds=%.1f before_gb=%.2f peak_gb=%.2f after_gb=%.2f error=%@",
                              index + 1, ProcessInfo.processInfo.systemUptime - started, Double(before) / 1e9, Double(peak) / 1e9, Double(after) / 1e9,
                              model.error ?? "none")
            print(line); XCTContext.runActivity(named: line) { _ in }
            XCTAssertNil(model.error, "Slice \(index + 1) failed")
            XCTAssertNotNil(model.preview, "Slice \(index + 1) produced no Preview")
            XCTAssertLessThan(peak, budget, "Slice \(index + 1) peaked at \(peak / 1_000_000) MB, over the \(budget / 1_000_000) MB budget")
        }
        if let first = peaks.first, let last = peaks.last {
            XCTAssertLessThan(Double(last), Double(first) * 1.15 + 200_000_000, "Repeat slices must not keep growing: \(peaks.map { $0 / 1_000_000 }) MB")
        }
    }

    /// Prints the digest of the sample project's G-code, so an engine memory
    /// change can be shown to leave the printed output byte-for-byte the same.
    /// (The sample uses arc fitting, so arc and straight moves are both covered.)
    @MainActor func testSampleGcodeDigestForOutputComparison() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GcodeDigest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var digests: [String] = []
        for run in 0..<2 {
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: root.appendingPathComponent("run\(run)", isDirectory: true))
            await model.start(); XCTAssertNil(model.error)
            await model.openSampleFixture(); XCTAssertNil(model.error)
            await model.slice(); XCTAssertNil(model.error)
            let gcode = try XCTUnwrap(model.gcodeURL)
            let digest = SHA256.hash(data: try Data(contentsOf: gcode)).map { String(format: "%02x", $0) }.joined()
            digests.append(digest)
            print("SAMPLE_GCODE_SHA256 run=\(run + 1) bytes=\((try? FileManager.default.attributesOfItem(atPath: gcode.path)[.size] as? Int) ?? 0) sha256=\(digest)")
        }
        XCTAssertEqual(digests[0], digests[1], "The sample must slice to the same G-code twice, or it cannot serve as a comparison")
    }
}
