import XCTest
@testable import Studio

final class StudioMeshVertexCodecTests: XCTestCase {
    private func wire(_ values: [Float]) -> [String: Any] {
        var words = values.map { $0.bitPattern.littleEndian }
        let data = words.withUnsafeMutableBytes { Data($0) }
        return ["vertices_f32le_base64": data.base64EncodedString(), "vertex_float_count": values.count]
    }
    func testCompactPayloadPreservesEveryFloatBitAndLegacyPositionsAndNormals() throws {
        let floats: [Float] = [0.125,-2.5,3,0,0,1, 4,5,-6,0,0,1, 7,8,9,0,0,1]
        let decoded = try StudioMeshVertexCodec.decode(wire(floats))
        XCTAssertEqual(decoded.map(\.bitPattern), floats.map(\.bitPattern))
        XCTAssertEqual(try StudioMeshVertexCodec.decode(["vertices": floats.map(NSNumber.init(value:))]), floats)
        XCTAssertEqual(try StudioMeshVertexCodec.decode(wire([])), [])
    }
    func testMalformedAndNonfinitePayloadsCannotPublishPartialGeometry() throws {
        var payload = wire([Float](repeating: 0, count: 18))
        payload["vertex_float_count"] = 17; XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
        payload["vertex_float_count"] = true; XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
        payload["vertex_float_count"] = StudioMeshVertexCodec.maximumFloatCount + 18
        XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
        payload = wire([Float](repeating: 0, count: 18)); payload["vertices_f32le_base64"] = "not base64"
        XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
        payload = wire([Float](repeating: .infinity, count: 18)); XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
        payload = wire([Float](repeating: .nan, count: 18)); XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
        payload = wire([Float](repeating: 0, count: 18)); payload["vertices"] = [NSNumber](repeating: 0, count: 18)
        XCTAssertThrowsError(try StudioMeshVertexCodec.decode(payload))
    }
}
