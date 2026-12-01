import XCTest
@testable import Studio

final class StudioFilamentConfirmationScopeTests: XCTestCase {
    func testFakeCommandSpyRejectsCancelledAndChangedScopes() {
        let session = UUID()
        let reviewed = StudioFilamentConfirmationScope(serial: "fixture", session: session, routing: "A:0",
            extruder: 0, nozzleID: 0, nozzleDiameter: 0.4, nozzleType: "HS01")
        let changed: [StudioFilamentConfirmationScope] = [
            .init(serial: "fixture", session: UUID(), routing: "A:0", extruder: 0, nozzleID: 0, nozzleDiameter: 0.4, nozzleType: "HS01"),
            .init(serial: "fixture", session: session, routing: "A:1", extruder: 0, nozzleID: 0, nozzleDiameter: 0.4, nozzleType: "HS01"),
            .init(serial: "fixture", session: session, routing: "A:0", extruder: 1, nozzleID: 1, nozzleDiameter: 0.4, nozzleType: "HS01"),
            .init(serial: "fixture", session: session, routing: "A:0", extruder: 0, nozzleID: 0, nozzleDiameter: 0.6, nozzleType: "HS01")
        ]
        var gate = StudioFilamentConfirmationGate<StudioFilamentConfirmationScope>()
        var fakeCommands = 0
        gate.request(reviewed)
        XCTAssertEqual(fakeCommands, 0)
        gate.cancel()
        if gate.takeConfirmed() == reviewed { fakeCommands += 1 }
        XCTAssertEqual(fakeCommands, 0, "Cancel sends no command")
        for current in changed {
            gate.request(reviewed)
            if gate.takeConfirmed() == current { fakeCommands += 1 }
            XCTAssertEqual(fakeCommands, 0, "Retired session, routing, side, or nozzle cannot send")
        }
        gate.request(reviewed)
        if gate.takeConfirmed() == reviewed { fakeCommands += 1 }
        XCTAssertEqual(fakeCommands, 1, "A confirmed unchanged scope permits one command")
    }
}
