import XCTest
@testable import Studio

@MainActor final class StudioScopedSettingsAdditionalTests: XCTestCase {
    private func storage() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScopedAdditional-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func sample(_ root: URL) async -> StudioModel {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        return model
    }
    private func h2c(_ model: StudioModel) async throws {
        var profile = ProfileSelection()
        profile.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        profile.filamentMap = [1, 2]; profile.filamentVolumeMap = [0, 0]
        let ok = await model.selectProfiles(profile)
        XCTAssertTrue(ok); XCTAssertNil(model.error)
        XCTAssertEqual(model.effectiveSettings["outer_wall_speed"]?.split(separator: ",").count, 2)
    }

    func testImportedSinglePartPreservesDistinctObjectAndPartOverrides() async throws {
        let root = storage(), author = await sample(root)
        await author.newProject(); await author.addShape(.cube)
        XCTAssertNil(author.error)
        let object = try XCTUnwrap(author.objects.first)
        XCTAssertEqual(object.volumes.count, 1, "Fixture must have one actual part")
        let volume = try XCTUnwrap(object.volumes.first)
        let global = author.effectiveSettings["wall_loops"]
        let objectApplied = await author.setObjectSettings(object, set: ["wall_loops": "4"])
        XCTAssertTrue(objectApplied); XCTAssertNil(author.error)
        let liveObject = try XCTUnwrap(author.objects.first)
        let partApplied = await author.setObjectSettings(liveObject, volume: volume, set: ["wall_loops": "7"])
        XCTAssertTrue(partApplied); XCTAssertNil(author.error)
        await author.prepareProjectExport()
        let exported = try XCTUnwrap(author.exportItem)
        let file = root.appendingPathComponent("single-part-object-overrides.3mf")
        try exported.document.data.write(to: file)
        let imported = StudioModel(autosavePolicy: .immediate, storageRoot: storage())
        await imported.start(); await imported.open(url: file)
        XCTAssertNil(imported.error)
        let result = try XCTUnwrap(imported.objects.first)
        XCTAssertEqual(result.volumes.count, 1)
        XCTAssertEqual(result.ownSettings["wall_loops"], "4")
        XCTAssertEqual(result.volumes[0].ownSettings["wall_loops"], "7")
        XCTAssertEqual(imported.effectiveSettings["wall_loops"], global)
        let session = imported.scopedSettingsSession(for: .init(object: result, volume: result.volumes[0]))
        let values = try imported.scopedSettingsValues(session)
        XCTAssertEqual(values.inherited["wall_loops"], "4")
        XCTAssertEqual(values.effective["wall_loops"], "7")
        await imported.resetScopedSettings(session, items: [(key: "wall_loops", index: nil)])
        XCTAssertNil(imported.objects.first?.volumes.first?.ownSettings["wall_loops"])
        XCTAssertEqual(imported.objects.first?.ownSettings["wall_loops"], "4")
        await imported.undo()
        XCTAssertEqual(imported.objects.first?.volumes.first?.ownSettings["wall_loops"], "7")
    }

    func testResetBothNozzleOverridesErasesVectorTogether() async throws {
        let model = await sample(storage()); try await h2c(model)
        let object = try XCTUnwrap(model.objects.first)
        let applied = await model.setObjectSettings(object, set: ["outer_wall_speed": "100,110"])
        XCTAssertTrue(applied); XCTAssertNil(model.error)
        let live = try XCTUnwrap(model.objects.first)
        let session = model.scopedSettingsSession(for: .init(object: live, volume: nil))
        await model.resetScopedSettings(session, items: [(key: "outer_wall_speed", index: 0), (key: "outer_wall_speed", index: 1)])
        XCTAssertNil(model.error)
        XCTAssertNil(model.objects.first?.ownSettings["outer_wall_speed"])
        await model.undo()
        XCTAssertEqual(model.objects.first?.ownSettings["outer_wall_speed"], "100,110")
    }

    func testQueuedNozzleResetDoesNotOverwriteNewOtherNozzle() async throws {
        final class Gate { var continuation: CheckedContinuation<Void, Never>? }
        let gate = Gate(), model = await sample(storage()); try await h2c(model)
        let object = try XCTUnwrap(model.objects.first)
        let applied = await model.setObjectSettings(object, set: ["outer_wall_speed": "100,110"])
        XCTAssertTrue(applied)
        let live = try XCTUnwrap(model.objects.first)
        let session = model.scopedSettingsSession(for: .init(object: live, volume: nil))
        let blocker = Task { try await model.lane.run(.read, label: "Test lane barrier") {
            await withCheckedContinuation { gate.continuation = $0 }
        } }
        let started = expectation(for: NSPredicate { _, _ in gate.continuation != nil }, evaluatedWith: nil)
        await fulfillment(of: [started], timeout: 3)
        guard gate.continuation != nil else { blocker.cancel(); return XCTFail("Lane barrier did not start") }
        defer { gate.continuation?.resume(); gate.continuation = nil }
        let otherEdit = Task { await model.setObjectSettings(live, set: ["outer_wall_speed": "100,120"]) }
        let firstQueued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.filter { $0 == .edit }.count == 1 }, evaluatedWith: nil)
        await fulfillment(of: [firstQueued], timeout: 3)
        let reset = Task { await model.resetScopedSettings(session, items: [(key: "outer_wall_speed", index: 0)]) }
        let bothQueued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.filter { $0 == .edit }.count == 2 }, evaluatedWith: nil)
        await fulfillment(of: [bothQueued], timeout: 3)
        gate.continuation?.resume(); gate.continuation = nil
        _ = try await blocker.value
        let otherApplied = await otherEdit.value
        await reset.value
        XCTAssertTrue(otherApplied)
        XCTAssertEqual(model.objects.first?.ownSettings["outer_wall_speed"], "100,120")
        XCTAssertNotNil(model.notice, "A stale reset should be refused, not silently overwrite the other nozzle")
    }
}
