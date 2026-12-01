import XCTest
@testable import Studio
final class StudioMQTTCodecBootstrapTests: XCTestCase {
    func testIndependentVersionReadMatchesBundledBytes() throws {
        for sequence: UInt64 in [0, 7, 99_999_998, UInt64.max - 1] {
            let bundled = try StudioMQTTCodec.readQueries(serial: "TEST123", sequence: sequence)
            let independent = try StudioMQTTCodec.versionReadQuery(serial: "TEST123", sequence: sequence + 1)
            XCTAssertEqual(bundled[1], independent)
        }
        XCTAssertThrowsError(try StudioMQTTCodec.versionReadQuery(serial: "!", sequence: 1))
    }
}
