import XCTest
@testable import Studio

/// SOURCE-ONLY PROPOSAL. No test/build performed; root chooses later lane.
@MainActor final class StudioDuplicateRecoveryBoundaryTests: XCTestCase {
    func testStandardQuietDeadlineIsStillPendingAtOriginalForceKillTime() throws {
        var schedule = StudioAutosaveSchedule(policy:.standard)
        let owner = StudioAutosaveSchedule.Owner(projectID:UUID(),generation:0)
        _ = schedule.record(owner:owner,revision:1,at:35.29)
        _ = schedule.record(owner:owner,revision:2,at:43.64)
        let latest = try XCTUnwrap(schedule.record(owner:owner,revision:3,at:48.16))
        XCTAssertEqual(latest.deadline,58.16,accuracy:0.0001)
        XCTAssertEqual(schedule.pending,latest)
        XCTAssertLessThan(51.30,latest.deadline)
    }

    func testDuplicateUndoRedoMustFlushFullCheckpointBeforeCommittedReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("duplicate-boundary-"+UUID().uuidString)
        var recoverySaves = 0
        // Controlled delayed policy isolates explicit flush from timer racing.
        // This is not a measurement of the real standard10-second idle policy.
        let model = StudioModel(autosavePolicy:.init(idle:60,maximum:120),storageRoot:root,responseInterceptor:{ request,response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { recoverySaves += 1 }
            return response
        })
        await model.start(); await model.openSampleFixture()
        XCTAssertNil(model.error); XCTAssertEqual(model.objects.count,1)
        let pointer = root.appendingPathComponent("last-project.json"), initial = try Data(contentsOf:root.appendingPathComponent("last-project.json"))
        let before = recoverySaves
        model.selectedObjectID = try XCTUnwrap(model.objects.first).id
        await model.cloneSelection(); XCTAssertNil(model.error); XCTAssertEqual(model.objects.count,2)
        await model.undo(); XCTAssertNil(model.error); XCTAssertEqual(model.objects.count,1)
        await model.redo(); XCTAssertNil(model.error); XCTAssertEqual(model.objects.count,2)
        XCTAssertTrue(model.dirty)
        XCTAssertEqual(recoverySaves,before)
        XCTAssertEqual(try Data(contentsOf:pointer),initial,"Visible native edits are not a committed recovery checkpoint")
        let flushed = await model.flushAutosave()
        XCTAssertTrue(flushed); XCTAssertNil(model.error); XCTAssertFalse(model.dirty)
        XCTAssertEqual(recoverySaves,before+1,"Structural duplicate/Undo/Redo requires a full checkpoint")
        XCTAssertNotEqual(try Data(contentsOf:pointer),initial)
        let reopened = StudioModel(storageRoot:root)
        await reopened.start()
        XCTAssertNil(reopened.error); XCTAssertEqual(reopened.objects.count,2)
        XCTAssertEqual(reopened.effectiveSettings,model.effectiveSettings)
    }
}
