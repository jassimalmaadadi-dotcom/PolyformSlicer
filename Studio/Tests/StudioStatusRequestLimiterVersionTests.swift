import Foundation
import XCTest
@testable import Studio

final class StudioStatusVersionEvidenceTests: XCTestCase {
    func testVersionMetadataBeforeFirstFullReportIsRetainedButNotAFullStatus() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let version = Data(#"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab H2C","sw_ver":"fixture"}]}}"#.utf8)
        XCTAssertNil(try reducer.consume(version))
        XCTAssertFalse(reducer.hasFullStatus)
        let full = Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","bed_temper":25}}"#.utf8)
        let snapshot = try XCTUnwrap(reducer.consume(full))
        XCTAssertEqual(snapshot.productName, "Bambu Lab H2C")
        XCTAssertTrue(reducer.hasFullStatus)
    }
}
