import Foundation
import XCTest
@testable import Studio

final class StudioSliceResourceSamplerTests: XCTestCase {
    typealias Sampler = StudioSliceResourceSampler
    private func counters(_ user: Double, _ system: Double = 0, _ memory: UInt64 = 100) -> Sampler.Counters {
        .init(userCPUSeconds: user, systemCPUSeconds: system, physicalFootprint: memory)
    }
    private func summary() -> Sampler.Summary {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(10))
        value.observe(uptime: 1, counters: counters(12, 1, 200))
        return value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 1)
    }
    func testMulticoreCPUUsesProcessSecondsWithoutClampingOrCoreDivision() throws {
        let result = summary()
        XCTAssertEqual(try XCTUnwrap(result.cpu_seconds), 3, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(result.average_cpu_percent), 300, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(result.peak_interval_cpu_percent), 300, accuracy: 0.000001)
    }
    func testAverageUsesWholeWallTimeWhilePeakUsesActualSamplingIntervals() throws {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(0))
        value.observe(uptime: 0.1, counters: counters(0.6, 0, 400))
        value.observe(uptime: 0.4, counters: counters(0.9, 0, 250))
        let result = value.summary(scope: .sliceAll, outcome: .failed, endedAt: 0.4)
        XCTAssertEqual(try XCTUnwrap(result.average_cpu_percent), 225, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(result.peak_interval_cpu_percent), 600, accuracy: 0.000001)
        XCTAssertEqual(result.phys_footprint_start_bytes, 100)
        XCTAssertEqual(result.phys_footprint_end_bytes, 250)
        XCTAssertEqual(result.phys_footprint_peak_observed_bytes, 400)
    }
    func testCounterRollbackMakesWholeOperationCPUUnavailableRatherThanNegative() {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(10, 2))
        value.observe(uptime: 1, counters: counters(9, 2, 300))
        value.observe(uptime: 2, counters: counters(10, 3, 200))
        let result = value.summary(scope: .slicePlate, outcome: .cancelled, endedAt: 2)
        XCTAssertNil(result.cpu_seconds); XCTAssertNil(result.average_cpu_percent)
        XCTAssertEqual(result.invalid_intervals, 1); XCTAssertEqual(result.phys_footprint_peak_observed_bytes, 300)
    }
    func testObservedSampleGapShowsTimerStarvationAndMissingSamples() throws {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(0))
        value.observe(uptime: 0.1, counters: counters(0.2))
        value.observe(uptime: 0.2, counters: nil)
        value.observe(uptime: 1.6, counters: counters(2))
        let result = value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 1.6)
        XCTAssertEqual(try XCTUnwrap(result.maximum_observed_sample_gap_seconds), 1.5, accuracy: 0.000001)
        XCTAssertEqual(result.counter_failures, 1)
    }
    func testPublicDarwinSelfCountersReturnFiniteCPUAndPositiveFootprint() throws {
        let value = try XCTUnwrap(Sampler.readCounters())
        XCTAssertTrue(value.userCPUSeconds.isFinite); XCTAssertGreaterThanOrEqual(value.userCPUSeconds, 0)
        XCTAssertTrue(value.systemCPUSeconds.isFinite); XCTAssertGreaterThanOrEqual(value.systemCPUSeconds, 0)
        XCTAssertGreaterThan(value.physicalFootprint, 0)
    }
    func testZeroIntervalDoesNotDivideByZeroOrDiscardCumulativeCPU() throws {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(0))
        value.observe(uptime: 0, counters: counters(0.1))
        XCTAssertNil(value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 0).average_cpu_percent)
        value.observe(uptime: 0.1, counters: counters(0.2))
        let result = value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 0.1)
        XCTAssertEqual(try XCTUnwrap(result.average_cpu_percent), 200, accuracy: 0.000001)
        XCTAssertEqual(result.invalid_intervals, 1)
    }
    func testClockRollbackAndNonfiniteValuesCannotProduceMisleadingCPU() throws {
        var value = Sampler.Accumulator(startedAt: 10)
        value.observe(uptime: 10, counters: counters(0))
        value.observe(uptime: 9, counters: counters(1))
        value.observe(uptime: .nan, counters: counters(2))
        value.observe(uptime: 11, counters: counters(3))
        let result = value.summary(scope: .slicePlate, outcome: .failed, endedAt: 11)
        XCTAssertNil(result.average_cpu_percent); XCTAssertEqual(result.invalid_intervals, 2)
        XCTAssertNoThrow(try JSONEncoder().encode(result))
    }
    func testMissingEndpointsAreUnavailableAndMissingMiddleSampleKeepsValidAverage() throws {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(0)); value.observe(uptime: 0.1, counters: nil)
        value.observe(uptime: 1, counters: counters(2))
        XCTAssertEqual(try XCTUnwrap(value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 1).average_cpu_percent), 200)
        XCTAssertNil(value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 2).average_cpu_percent)
        XCTAssertNil(value.summary(scope: .slicePlate, outcome: .succeeded, endedAt: 2).phys_footprint_end_bytes)
        var missing = Sampler.Accumulator(startedAt: 0)
        missing.observe(uptime: 0, counters: nil); missing.observe(uptime: 1, counters: counters(2))
        XCTAssertNil(missing.summary(scope: .slicePlate, outcome: .failed, endedAt: 1).average_cpu_percent)
    }
    func testNaNOrNegativeCPUIsRejectedButDoesNotEraseMemoryAlreadyObserved() {
        var value = Sampler.Accumulator(startedAt: 0)
        value.observe(uptime: 0, counters: counters(0, 0, 300))
        value.observe(uptime: 0.1, counters: counters(.nan, 0, 999))
        value.observe(uptime: 0.2, counters: counters(-1, 0, 999))
        let result = value.summary(scope: .slicePlate, outcome: .failed, endedAt: 0.2)
        XCTAssertEqual(result.counter_failures, 2); XCTAssertEqual(result.phys_footprint_peak_observed_bytes, 300)
    }
    func testOverlapStaleCallbacksAndDuplicateFinishCannotMixOperations() throws {
        let box = SliceResourceCounterBox()
        let sampler = Sampler(clock: { box.time }, counters: { box.read() }, automaticSampling: false, writer: { _ in })
        let first = try XCTUnwrap(sampler.begin(scope: .slicePlate))
        XCTAssertNil(sampler.begin(scope: .sliceAll)); XCTAssertEqual(box.reads, 1)
        box.set(time: 1, cpu: 2, memory: 200)
        XCTAssertEqual(sampler.finish(first, outcome: .succeeded)?.scope, .slicePlate)
        let second = try XCTUnwrap(sampler.begin(scope: .sliceAll)); let reads = box.reads
        sampler.sample(first)
        XCTAssertNil(sampler.finish(first, outcome: .failed)); XCTAssertEqual(box.reads, reads)
        box.set(time: 2, cpu: 5, memory: 400)
        let result = try XCTUnwrap(sampler.finish(second, outcome: .cancelled))
        XCTAssertEqual(try XCTUnwrap(result.average_cpu_percent), 300, accuracy: 0.000001)
        XCTAssertEqual(result.scope, .sliceAll); XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertNil(sampler.finish(second, outcome: .succeeded))
    }
    func testOnlyTerminalCapturePublishesOneAggregate() async throws {
        let box = SliceResourceCounterBox(), written = expectation(description: "one completed resource summary")
        written.assertForOverFulfill = true
        let sampler = Sampler(clock: { box.time }, counters: { box.read() }, automaticSampling: false,
                              writer: { result in XCTAssertEqual(result.outcome, .failed); written.fulfill() })
        let token = try XCTUnwrap(sampler.begin(scope: .slicePlate))
        box.set(time: 0.1, cpu: 0.2, memory: 200); sampler.sample(token)
        box.set(time: 0.2, cpu: 0.3, memory: 150)
        XCTAssertNotNil(sampler.finish(token, outcome: .failed)); XCTAssertNil(sampler.finish(token, outcome: .failed))
        await fulfillment(of: [written], timeout: 2)
    }
    func testManyTicksProduceOnlyBoundedCountersNoSampleLogOrIdentity() throws {
        var value = Sampler.Accumulator(startedAt: 0)
        for tick in 0...10_000 { value.observe(uptime: Double(tick) / 10, counters: counters(Double(tick) / 5)) }
        let data = try JSONEncoder().encode(value.summary(scope: .sliceAll, outcome: .succeeded, endedAt: 1000))
        XCTAssertLessThan(data.count, Sampler.maximumJSONBytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["sample_count"] as? Int, 10_001)
        XCTAssertFalse(json.values.contains { $0 is [Any] || $0 is [String: Any] })
        XCTAssertTrue(Set(json.keys).isDisjoint(with: ["project", "path", "name", "printer", "pid", "error", "samples"]))
    }
    func testDeviceMetadataCapturesStartAndEndWithoutDeviceIdentity() throws {
        let box = SliceResourceCounterBox(), environment = SliceResourceDeviceBox()
        let sampler = Sampler(clock: { box.time }, counters: { box.read() }, automaticSampling: false,
                              deviceContext: { environment.read() }, writer: { _ in })
        let token = try XCTUnwrap(sampler.begin(scope: .slicePlate))
        environment.set(.init(physical_memory_bytes: 8_000_000_000, active_processor_count: 6,
                              logical_processor_count: 8, thermal_state: "serious", low_power_mode: true))
        box.set(time: 1, cpu: 1, memory: 200)
        let result = try XCTUnwrap(sampler.finish(token, outcome: .succeeded))
        XCTAssertEqual(result.device_start?.active_processor_count, 8)
        XCTAssertEqual(result.device_end?.active_processor_count, 6)
        XCTAssertEqual(result.device_end?.thermal_state, "serious")
        XCTAssertEqual(result.device_end?.low_power_mode, true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        let device = try XCTUnwrap(json["device_start"] as? [String: Any])
        XCTAssertEqual(Set(device.keys), ["physical_memory_bytes", "active_processor_count", "logical_processor_count", "thermal_state", "low_power_mode"])
        XCTAssertEqual((device["physical_memory_bytes"] as? NSNumber)?.uint64Value, 8_000_000_000)
    }

    func testDefaultDiagnosticDirectoryIsBuildScopedAndCannotEscape() {
        let documents = URL(fileURLWithPath: "/tmp/studio-documents", isDirectory: true)
        let base = documents.resolvingSymlinksInPath().appendingPathComponent("Studio/Diagnostics", isDirectory: true)
        XCTAssertEqual(Sampler.defaultDiagnosticDirectory(documents: documents, build: "47"),
                       base.appendingPathComponent("build-47", isDirectory: true))
        XCTAssertNotEqual(Sampler.defaultDiagnosticDirectory(documents: documents, build: "46"),
                          Sampler.defaultDiagnosticDirectory(documents: documents, build: "47"))
        let unsafe = Sampler.defaultDiagnosticDirectory(documents: documents, build: "../../other\n")
        XCTAssertEqual(unsafe.deletingLastPathComponent(), base)
        XCTAssertEqual(unsafe.lastPathComponent, "build-.._.._other_")
        XCTAssertEqual(Sampler.defaultDiagnosticDirectory(documents: documents, build: nil).lastPathComponent, "build-unknown")
        XCTAssertLessThanOrEqual(Sampler.defaultDiagnosticDirectory(documents: documents, build: String(repeating: "a", count: 1000)).lastPathComponent.count, 70)
    }
    func testWriterUsesExclusiveBoundedFilesAndNeverPrunesExistingResults() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = summary()
        for _ in 0..<Sampler.maximumFiles { XCTAssertTrue(Sampler.write(value, directory: directory)) }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let before = try Dictionary(uniqueKeysWithValues: names.map { name in (name, try Data(contentsOf: directory.appendingPathComponent(name))) })
        XCTAssertFalse(Sampler.write(value, directory: directory))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, Sampler.maximumFiles)
        for (name, data) in before {
            let file = directory.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: file), data)
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
    }
}

private final class SliceResourceCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var uptime = 0.0, cpu = 0.0, memory: UInt64 = 100, count = 0
    var time: Double { lock.lock(); defer { lock.unlock() }; return uptime }
    var reads: Int { lock.lock(); defer { lock.unlock() }; return count }
    func set(time: Double, cpu: Double, memory: UInt64) { lock.lock(); uptime = time; self.cpu = cpu; self.memory = memory; lock.unlock() }
    func read() -> StudioSliceResourceSampler.Counters {
        lock.lock(); defer { lock.unlock() }; count += 1
        return .init(userCPUSeconds: cpu, systemCPUSeconds: 0, physicalFootprint: memory)
    }
}

private final class SliceResourceDeviceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = StudioSliceResourceSampler.DeviceContext(physical_memory_bytes: 8_000_000_000,
        active_processor_count: 8, logical_processor_count: 8, thermal_state: "nominal", low_power_mode: false)
    func set(_ next: StudioSliceResourceSampler.DeviceContext) { lock.lock(); value = next; lock.unlock() }
    func read() -> StudioSliceResourceSampler.DeviceContext { lock.lock(); defer { lock.unlock() }; return value }
}
