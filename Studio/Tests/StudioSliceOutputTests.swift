import XCTest
import CryptoKit
@testable import Studio

final class StudioSliceOutputTests: XCTestCase {
    // Miniature vectors use DocumentSession.cpp's actual 12-field wire schema,
    // pinned EMoveType values (Travel=8, Extrude=10), and ExtrusionRole values.
    private let schema = ["x0", "y0", "z0", "x1", "y1", "z1", "layer", "tool", "role", "type", "width", "height"]
    private var extrusion: [Any] { [10, 20, 0.2, 11, 21, 0.2, 0, 0, 2, 10, 0.4, 0.2] }
    private var travel: [Any] { [11, 21, 0.2, 12, 22, 0.8, 1, 255, 0, 8, 0, 0] }
    private var object: [String: Any] {
        ["schema_version": 1, "revision": 7, "layer_z": [0.2, 0.4],
         "segment_schema": schema, "segments": [extrusion, travel],
         "source_segment_count": 2, "display_only_sampling": false, "sampling_stride": 1]
    }
    private func data(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
    private func assertInvalid(_ object: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: data(object), expectedRevision: 7), file: file, line: line)
    }
    private func replacingRevision(_ revision: String) throws -> Data {
        let json = String(decoding: try data(object), as: UTF8.self)
        return Data(json.replacingOccurrences(of: "\"revision\":7", with: "\"revision\":\(revision)").utf8)
    }

    func testValidNativeSchemaPreservesValuesAndSamplingFlag() throws {
        let decoded = try StudioSliceOutput.decode(data: data(object), expectedRevision: 7)
        XCTAssertEqual(decoded.revision, 7)
        XCTAssertEqual(decoded.layerHeights, [0.2, 0.4])
        XCTAssertEqual(Array(decoded.segments), [[10, 20, 0.2, 11, 21, 0.2, 0, 0, 2, 10, 0.4, 0.2],
                                         [11, 21, 0.2, 12, 22, 0.8, 1, 255, 0, 8, 0, 0]])
        XCTAssertFalse(decoded.sampled)
        var sampled = object
        sampled["display_only_sampling"] = true
        sampled["sampling_stride"] = 2
        sampled["source_segment_count"] = 4
        XCTAssertTrue(try StudioSliceOutput.decode(data: data(sampled), expectedRevision: 7).sampled)
    }

    func testSourceLayerReferencesAllowOffsetsAndInterpolatedArcHeights() throws {
        var value = object
        // The native producer uses print_z for association, not endpoint Z.
        // print_z is omitted from each emitted segment. Arc interpolation and
        // per-extruder offsets therefore need not equal the layer's height.
        value["segments"] = [[-30, 500, 1.3, 200, -10, 1.31, 0, 1, 21, 10, 0.4, 0.2],
                             [200, -10, 1.31, 201, -9, 1.35, 1, 1, 0, 8, 0, 0]]
        XCTAssertEqual(try StudioSliceOutput.decode(data: data(value), expectedRevision: 7).segments.count, 2)
    }

    func testRevisionIsExactAndRejectsStaleBooleanAndNonNumericValues() throws {
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: data(object), expectedRevision: 8)) { error in
            guard case StudioSliceOutputError.staleRevision = error else { return XCTFail("Unexpected error: \(error)") }
        }
        for value in [true as Any, "7", 7.5, -1, NSNull()] {
            var invalid = object; invalid["revision"] = value
            try assertInvalid(invalid)
        }
        for revision: UInt64 in [9_007_199_254_740_993, UInt64.max] {
            let bytes = try replacingRevision(String(revision))
            XCTAssertEqual(try StudioSliceOutput.decode(data: bytes, expectedRevision: revision).revision, revision)
            XCTAssertThrowsError(try StudioSliceOutput.decode(data: bytes, expectedRevision: revision - 1))
        }
        for revision in ["18446744073709551616", "7.0000000000000001", "7e-9999", "7.0", "7e0"] {
            XCTAssertThrowsError(try StudioSliceOutput.decode(data: replacingRevision(revision), expectedRevision: 7), revision)
        }
    }

    func testHeaderCannotHideInvalidOrDuplicateValuesInNestedObjectsOrEscapedKeys() throws {
        let json = String(decoding: try data(object), as: UTF8.self)
        let nested = json.replacingOccurrences(of: "\"revision\":7", with: "\"revision\":7.0000000000000001,\"other\":{\"revision\":7}")
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: Data(nested.utf8), expectedRevision: 7))
        let duplicate = json.replacingOccurrences(of: "\"revision\":7", with: "\"revision\":7,\"revi\\u0073ion\":7")
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: Data(duplicate.utf8), expectedRevision: 7))
        let escaped = json.replacingOccurrences(of: "\"revision\":7", with: "\"revi\\u0073ion\":7")
        XCTAssertEqual(try StudioSliceOutput.decode(data: Data(escaped.utf8), expectedRevision: 7).revision, 7)
        let fractionalSchema = json.replacingOccurrences(of: "\"schema_version\":1", with: "\"schema_version\":1.0000000000000001")
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: Data(fractionalSchema.utf8), expectedRevision: 7))
    }

    /// The engine's current rows add desktop's Speed, Fan, Temperature, Flow
    /// and Layer time; wipes (9) and option markers come along.
    func testValueColumnsWipesAndMarkers() throws {
        var current = object
        current["segment_schema"] = schema + ["speed", "fan", "temperature", "flow", "layer_time"]
        current["segments"] = [extrusion + [60, 100, 220, 5.5, 12] as [Any], travel + [300, 0, 0, 0, 0] as [Any],
                               [12, 22, 0.8, 13, 22, 0.8, 1, 0, 0, 9, 0, 0, 200, 0, 0, 0, 0] as [Any]]
        current["markers"] = [[10, 20, 0.2, 0, 3], [11, 21, 0.2, 0, 1], [12, 22, 0.4, 1, 4]]
        let decoded = try StudioSliceOutput.decode(data: data(current), expectedRevision: 7)
        XCTAssertEqual(decoded.segments.first?.count, 17)
        XCTAssertEqual(decoded.segments.first?[12], 60)
        XCTAssertEqual(decoded.segments.last?[9], 9, "A wipe is kept")
        XCTAssertEqual(decoded.markers.map { $0[4] }, [3, 1, 4])
        XCTAssertTrue(try StudioSliceOutput.decode(data: data(object), expectedRevision: 7).markers.isEmpty, "Older previews have none")
        var badMarker = current; badMarker["markers"] = [[10, 20, 0.2, 0, 9]]
        try assertInvalid(badMarker)
        var badLayer = current; badLayer["markers"] = [[10, 20, 0.2, 5, 3]]
        try assertInvalid(badLayer)
        var negative = current
        negative["segments"] = [extrusion + [-1, 0, 0, 0, 0] as [Any]]
        try assertInvalid(negative)
        var mixed = current; mixed["segments"] = [extrusion]
        try assertInvalid(mixed)
        // Desktop's AUX Fan Speed column comes last.
        var aux = current
        aux["segment_schema"] = schema + ["speed", "fan", "temperature", "flow", "layer_time", "aux_fan"]
        aux["segments"] = [extrusion + [60, 100, 220, 5.5, 12, 40] as [Any]]
        let withAux = try StudioSliceOutput.decode(data: data(aux), expectedRevision: 7)
        XCTAssertEqual(withAux.segments.first?[17], 40)
        let preview = SlicePreview(layerHeights: withAux.layerHeights, segments: withAux.segments, sampled: false)
        XCTAssertEqual(preview.ranges[.auxFan], 40...40)
        XCTAssertEqual(StudioPreviewScheme.available(in: preview, printerModel: "Bambu Lab H2C").contains(.auxFanSpeed), true)
        XCTAssertFalse(StudioPreviewScheme.available(in: preview, printerModel: "Bambu Lab A1").contains(.auxFanSpeed), "No side fan")
        var lined = aux
        lined["segment_schema"] = schema + ["speed", "fan", "temperature", "flow", "layer_time", "aux_fan", "gcode_line"]
        lined["segments"] = [extrusion + [60, 100, 220, 5.5, 12, 40, 1234] as [Any]]
        XCTAssertEqual(try StudioSliceOutput.decode(data: data(lined), expectedRevision: 7).segments.first?[18], 1234, "Desktop's G-code line")
        let older = SlicePreview(layerHeights: decoded.layerHeights, segments: decoded.segments, sampled: false)
        XCTAssertFalse(StudioPreviewScheme.available(in: older, printerModel: "Bambu Lab H2C").contains(.auxFanSpeed), "Older rows carry no AUX fan")
    }

    func testTimelineSchemaAndMarkerIdentitiesAreValidated() throws {
        var current = object
        current["segment_schema"] = schema + ["speed", "fan", "temperature", "flow", "layer_time", "aux_fan", "gcode_line", "source_move"]
        let segment = extrusion + [60, 100, 220, 5.5, 12, 40, 1234, 28] as [Any]
        let marker: [Any] = [10, 20, 0.2, 0, 3, 27, 1233]
        current["segments"] = [segment]
        current["marker_schema"] = ["x", "y", "z", "layer", "type", "source_move", "gcode_line"]
        current["markers"] = [marker]
        let decoded = try StudioSliceOutput.decode(data: data(current), expectedRevision: 7)
        XCTAssertEqual(decoded.segments[0][19], 28)
        XCTAssertEqual(decoded.markers[0][5], 27)
        XCTAssertEqual(SlicePreview(layerHeights: decoded.layerHeights, segments: decoded.segments,
                                   sampled: false, markers: decoded.markers).optionTypes, [3])
        var missing = current; missing.removeValue(forKey: "marker_schema")
        try assertInvalid(missing)
        var badSchema = current; badSchema["marker_schema"] = ["x", "y", "z", "layer", "type"]
        try assertInvalid(badSchema)
        for value: Any in [-1, 0.5, 9_007_199_254_740_992.0, true, "27"] {
            for column in [18, 19] {
                var row = segment; row[column] = value
                var invalid = current; invalid["segments"] = [row]
                try assertInvalid(invalid)
            }
            for column in [5, 6] {
                var row = marker; row[column] = value
                var invalid = current; invalid["markers"] = [row]
                try assertInvalid(invalid)
            }
        }
        var truncated = current; truncated["markers"] = [Array(marker.prefix(5))]
        try assertInvalid(truncated)
        var legacy = object; legacy["markers"] = [Array(marker.prefix(5))]
        XCTAssertEqual(try StudioSliceOutput.decode(data: data(legacy), expectedRevision: 7).markers[0].count, 5)
    }

    func testSchemaAndSamplingFieldsAreStrict() throws {
        for value in [true as Any, "1", 2, 1.5, NSNull()] {
            var invalid = object; invalid["schema_version"] = value
            try assertInvalid(invalid)
        }
        for value in [1 as Any, "false", NSNull()] {
            var invalid = object; invalid["display_only_sampling"] = value
            try assertInvalid(invalid)
        }
        for value in [Array(schema.dropLast()), schema.reversed().map { $0 }, [String]()] {
            var invalid = object; invalid["segment_schema"] = value
            try assertInvalid(invalid)
        }
        for key in ["schema_version", "revision", "segment_schema", "display_only_sampling", "layer_z", "segments"] {
            var invalid = object; invalid.removeValue(forKey: key)
            try assertInvalid(invalid)
        }
    }

    func testLayersMustBeFiniteNumericNonemptyAndStrictlyIncreasing() throws {
        for layers: [Any] in [[], [0.2, 0.2], [0.4, 0.2], [true], ["0.2"], [NSNull()]] {
            var invalid = object; invalid["layer_z"] = layers
            try assertInvalid(invalid)
        }
        var invalid = object; invalid["layer_z"] = [0.2, "NONFINITE"] as [Any]
        let json = String(decoding: try data(invalid), as: UTF8.self)
        let overflow = json.replacingOccurrences(of: "\"NONFINITE\"", with: "1e9999")
        XCTAssertNotEqual(json, overflow)
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: Data(overflow.utf8), expectedRevision: 7))
    }

    func testSegmentRowsRequireExactlyTwelveFiniteNumbers() throws {
        for row in [Array(extrusion.dropLast()), extrusion + [0], [Any]()] {
            var invalid = object; invalid["segments"] = [row]
            try assertInvalid(invalid)
        }
        for index in 0..<12 {
            for value in [true as Any, "0", NSNull()] {
                var row = extrusion; row[index] = value
                var invalid = object; invalid["segments"] = [row]
                try assertInvalid(invalid)
            }
        }
        for segments: Any in [[Any](), ["not a segment"], NSNull()] {
            var invalid = object; invalid["segments"] = segments
            try assertInvalid(invalid)
        }
        var row = extrusion; row[10] = "NONFINITE"
        var invalidObject = object; invalidObject["segments"] = [row]
        let json = String(decoding: try data(invalidObject), as: UTF8.self)
        for value in ["1e9999", "-1e9999", "NaN", "Infinity"] {
            let invalid = json.replacingOccurrences(of: "\"NONFINITE\"", with: value)
            XCTAssertNotEqual(invalid, json)
            XCTAssertThrowsError(try StudioSliceOutput.decode(data: Data(invalid.utf8), expectedRevision: 7))
        }
    }

    func testIntegerReferencesAndPinnedEnumBounds() throws {
        let invalidFields: [(Int, Double)] = [(6, -1), (6, 0.5), (6, 2),
                                             (7, -1), (7, 0.5), (7, 256),
                                             (8, -1), (8, 0.5), (8, 22),
                                             // 9 is a wipe now (desktop's Wipe option); 0, 11 and fractions stay out.
                                             (9, 0), (9, 8.5), (9, 11),
                                             (10, -0.1), (11, -0.1)]
        for (index, value) in invalidFields {
            var row = extrusion; row[index] = value
            var invalid = object; invalid["segments"] = [row]
            try assertInvalid(invalid)
        }
        for role in 0..<22 {
            var row = extrusion; row[8] = role
            var valid = object; valid["segments"] = [row]
            XCTAssertEqual(try StudioSliceOutput.decode(data: data(valid), expectedRevision: 7).segments[0][8], Double(role))
        }
    }

    func testRejectsMoreSegmentsThanNativeProducerLimit() throws {
        var value = object
        value["segments"] = Array(repeating: extrusion, count: StudioSliceOutput.maximumSegments + 1)
        try assertInvalid(value)
    }

    func testMalformedJSONRejects() {
        for json in ["", "{", "[]", "null", "true", "{\"segments\":[]}"] {
            XCTAssertThrowsError(try StudioSliceOutput.decode(data: Data(json.utf8), expectedRevision: 7))
        }
    }

    func testLoadPreservesPreviewOnSuccessAndValidationFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("slice-output-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("preview.json")
        let bytes = try data(object)
        try bytes.write(to: url)
        XCTAssertEqual(try StudioSliceOutput.load(url: url, expectedRevision: 7).segments.count, 2)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 8))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let malformed = Data("{bad".utf8)
        try malformed.write(to: url)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
        XCTAssertEqual(try Data(contentsOf: url), malformed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["preview.json"])
    }

    func testLoadRejectsOversizedAndNonFileInputs() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("oversized-preview-\(UUID()).json")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(StudioSliceOutput.maximumFileBytes + 1))
        try file.close()
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7)) { error in
            guard case StudioSliceOutputError.fileTooLarge = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, StudioSliceOutput.maximumFileBytes + 1)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: URL(string: "https://example.com/preview.json")!, expectedRevision: 7))
    }
}

final class StudioBinaryOverviewTests: XCTestCase {
    private func binaryHash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private let schema = ["x0","y0","z0","x1","y1","z1","layer","tool","role","type","width","height","speed","fan","temperature","flow","layer_time","aux_fan","gcode_line","source_move"]
    private var a: [Double] { [0,0,0.2,10,0,0.2,0,0,1,10,0.42,0.2,50,100,210,4.2,10,0,1,1] }
    private func fixture(rows: [[Double]], markers: [[Double]] = [], revision: UInt64 = 7, heights: [Double] = [0.2]) throws -> (URL, Data, [String: Any]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BinaryPreview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var data = Data("STOVW001".utf8)
        func integer(_ value: UInt64, bytes: Int) { for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8*i))) } }
        integer(revision, bytes: 8); integer(UInt64(heights.count), bytes: 4); integer(UInt64(rows.count), bytes: 4)
        integer(UInt64(markers.count), bytes: 4); integer(20, bytes: 4)
        for row in rows + markers { for value in row { integer(value.bitPattern, bytes: 8) } }
        let file = root.appendingPathComponent("preview.json")
        let metadata: [String: Any] = ["schema_version": 1, "revision": revision, "layer_z": heights, "segment_schema": schema,
            "segments": [], "markers": [], "marker_schema": ["x","y","z","layer","type","source_move","gcode_line"],
            "display_only_sampling": false, "binary_overview": ["schema_version": 1, "complete": true,
                "file": "preview-overview.bin", "sha256": binaryHash(data), "bytes": data.count,
                "segments": rows.count, "markers": markers.count]]
        try data.write(to: root.appendingPathComponent("preview-overview.bin"))
        try JSONSerialization.data(withJSONObject: metadata).write(to: file)
        return (file, data, metadata)
    }
    private func assertBinaryDomainInvalid(rows: [[Double]], markers: [[Double]] = [], heights: [Double] = [0.2],
                                           context: String, file: StaticString = #filePath, line: UInt = #line) throws {
        // fixture() recomputes SHA for the mutated bytes. This must reach the
        // numeric/order validator rather than merely failing integrity checks.
        let (url, _, _) = try fixture(rows: rows, markers: markers, heights: heights)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7), context, file: file, line: line) { error in
            guard case StudioSliceOutputError.invalidPreview = error else {
                return XCTFail("Expected invalidPreview for \(context), got \(error)", file: file, line: line)
            }
        }
    }

    func testEveryBinaryColumnRejectsNonfiniteAndUnrepresentableFloatValues() throws {
        let outsideFloat = Double(Float.greatestFiniteMagnitude).nextUp
        let invalid = [Double.nan, Double.infinity, -Double.infinity, outsideFloat, -outsideFloat]
        let marker: [Double] = [0, 0, 0.2, 0, 3, 2, 1]
        for column in 0..<20 { for value in invalid {
            var row = a; row[column] = value
            try assertBinaryDomainInvalid(rows: [row], context: "segment column \(column): \(value)")
        } }
        for column in 0..<7 { for value in invalid {
            var row = marker; row[column] = value
            try assertBinaryDomainInvalid(rows: [a], markers: [row], context: "marker column \(column): \(value)")
        } }
    }

    func testBinaryScalarDomainsRejectEveryNegativeTailAndInvalidIntegerBoundary() throws {
        for column in 10..<20 {
            var row = a; row[column] = -0.25
            try assertBinaryDomainInvalid(rows: [row], context: "negative segment tail \(column)")
        }
        let segmentDomains: [(Int, Double)] = [(6, 1), (7, 256), (8, 22), (18, 9_007_199_254_740_992), (19, 9_007_199_254_740_992)]
        for (column, upper) in segmentDomains { for value in [-1.0, 0.5, upper] {
            var row = a; row[column] = value
            try assertBinaryDomainInvalid(rows: [row], context: "segment integer column \(column): \(value)")
        } }
        for value in [-1.0, 0, 7, 8.5, 9.5, 10.5, 11] {
            var row = a; row[9] = value
            try assertBinaryDomainInvalid(rows: [row], context: "segment move type \(value)")
        }
        let marker: [Double] = [0, 0, 0.2, 0, 3, 2, 1]
        let markerDomains: [(Int, Double)] = [(3, 1), (4, 8), (5, 9_007_199_254_740_992), (6, 9_007_199_254_740_992)]
        for (column, upper) in markerDomains { for value in [-1.0, 0.5, upper] {
            var row = marker; row[column] = value
            try assertBinaryDomainInvalid(rows: [a], markers: [row], context: "marker integer column \(column): \(value)")
        } }
        var zeroType = marker; zeroType[4] = 0
        try assertBinaryDomainInvalid(rows: [a], markers: [zeroType], context: "marker type zero")
    }

    func testBinaryScalarOrderAllowsArcTiesAndNextLayerMoveResetButRejectsReverseOrder() throws {
        var tie = a; tie[0] = 10; tie[3] = 12
        var upper = a; upper[2] = 0.4; upper[5] = 0.4; upper[6] = 1; upper[19] = 0
        let marker: [Double] = [0, 0, 0.2, 0, 3, 2, 1]
        var markerTie = marker; markerTie[0] = 10
        var markerUpper = marker; markerUpper[2] = 0.4; markerUpper[3] = 1; markerUpper[5] = 0
        let heights = [0.2, 0.4]
        let rows = [a, tie, upper], markers = [marker, markerTie, markerUpper]
        let (url, _, _) = try fixture(rows: rows, markers: markers, heights: heights)
        let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        XCTAssertEqual(Array(loaded.segments), rows); XCTAssertEqual(Array(loaded.markers), markers)
        var backwards = a; backwards[19] = 0
        try assertBinaryDomainInvalid(rows: [a, backwards], context: "same-layer segment move reversed")
        try assertBinaryDomainInvalid(rows: [upper, a], heights: heights, context: "segment layer reversed")
        var markerBackwards = marker; markerBackwards[5] = 1
        try assertBinaryDomainInvalid(rows: [a], markers: [marker, markerBackwards], context: "same-layer marker move reversed")
        try assertBinaryDomainInvalid(rows: rows, markers: [markerUpper, marker], heights: heights, context: "marker layer reversed")
    }

    func testBinaryScalarBoundaryValuesAndNegativeZeroPreserveEveryStoredBit() throws {
        let limit = Double(Float.greatestFiniteMagnitude)
        var row = a
        row[0] = -limit; row[1] = limit; row[7] = 255; row[8] = 21
        row[18] = 9_007_199_254_740_991; row[19] = 9_007_199_254_740_991
        for column in [2, 3, 4, 5, 6] + Array(10..<18) { row[column] = -Double.zero }
        var marker: [Double] = [-limit, limit, -Double.zero, -Double.zero, 7, 9_007_199_254_740_991, 9_007_199_254_740_991]
        for type in [8.0, 9, 10] {
            row[9] = type
            let (url, _, _) = try fixture(rows: [row], markers: [marker])
            let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
            XCTAssertEqual(loaded.segments[0].map(\.bitPattern), row.map(\.bitPattern))
            XCTAssertEqual(loaded.markers[0].map(\.bitPattern), marker.map(\.bitPattern))
        }
        for type in 1...7 {
            marker[4] = Double(type)
            let (url, _, _) = try fixture(rows: [a], markers: [marker])
            XCTAssertEqual(try StudioSliceOutput.load(url: url, expectedRevision: 7).markers[0].map(\.bitPattern), marker.map(\.bitPattern))
        }
    }

    func testPreviewMoveMetadataForBinarySampledAndLegacyRows() throws {
        var b = a
        b[7] = 2; b[19] = 40
        let (url, _, metadata) = try fixture(rows: [a, b])
        var body = metadata
        let info: [String: Any] = ["schema_version": 1, "objects": [[1, 4, 19], [40, 42, 7]],
            "filaments": [["slot": 0, "extruder": 2, "group": 0, "extrusion_s": 74], ["slot": 2]]]
        body["move_info"] = info
        try JSONSerialization.data(withJSONObject: body).write(to: url)
        let binary = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        let details = try XCTUnwrap(binary.moveInfo)
        XCTAssertEqual(StudioPreviewMoveInfo.toolLabel(binary.segments[0], info: details), "Nozzle 2 · Group 0 · Filament 1")
        XCTAssertEqual(StudioPreviewMoveInfo.toolLabel(binary.segments[1], info: details), "Nozzle unknown · Filament 3")
        XCTAssertEqual(StudioSliceStatistics.extrusionTimeText(details.filament(0)?.extrusion_s), "Extrusion ≈1m14s")
        XCTAssertNil(details.filament(0)?.silent_extrusion_s)
        for invalid in [Float(0), -1, .nan, .infinity] { XCTAssertNil(StudioSliceStatistics.extrusionTimeText(invalid)) }
        XCTAssertNil(StudioSliceStatistics.extrusionTimeText(details.filament(2)?.extrusion_s))
        body.removeValue(forKey: "binary_overview")
        body["display_only_sampling"] = true
        body["segments"] = [b]
        let sampled = try StudioSliceOutput.decode(data: JSONSerialization.data(withJSONObject: body), expectedRevision: 7)
        XCTAssertEqual(sampled.moveInfo?.objectLabel(sourceMove: Int(sampled.segments[0][19])), 7)
        XCTAssertNil(sampled.moveInfo?.objectLabel(sourceMove: 39))
        body.removeValue(forKey: "move_info")
        let legacy = try StudioSliceOutput.decode(data: JSONSerialization.data(withJSONObject: body), expectedRevision: 7)
        XCTAssertNil(legacy.moveInfo)
        XCTAssertEqual(StudioPreviewMoveInfo.toolLabel(legacy.segments[0], info: legacy.moveInfo), "Nozzle unknown · Filament 3")
        var unknown = a; unknown[7] = 255
        XCTAssertEqual(StudioPreviewMoveInfo.toolLabel(unknown, info: details), "Nozzle unknown · Filament unknown")
        body["move_info"] = ["schema_version": 1, "objects": [[1, 3, 4], [3, 8, 5]],
                              "filaments": [["slot": 0, "extruder": 1, "group": 2], ["slot": 0, "extruder": 2, "group": 3]]] as [String: Any]
        let ambiguous = try StudioSliceOutput.decode(data: JSONSerialization.data(withJSONObject: body), expectedRevision: 7)
        XCTAssertTrue(ambiguous.moveInfo?.labels.isEmpty == true)
        XCTAssertNil(ambiguous.moveInfo?.filament(0))
    }

    func testLosslessBinaryPreservesEveryFieldMarkerAndTimeline() throws {
        var b = a; b[0] = 10; b[3] = 20; b[19] = 2; b[18] = 10
        let rows = [a, b], markers: [[Double]] = [[10,0,0.2,0,3,2,10]]
        let (url, _, metadata) = try fixture(rows: rows, markers: markers)
        let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        XCTAssertEqual(Array(loaded.segments), rows); XCTAssertEqual(Array(loaded.markers), markers); XCTAssertFalse(loaded.sampled)
        XCTAssertTrue(loaded.segments.isBinaryBacked); XCTAssertTrue(loaded.markers.isBinaryBacked)
        XCTAssertFalse(StudioPreviewRows(rows).isBinaryBacked)
        XCTAssertEqual(Array(loaded.segments.reversed()), rows.reversed().map { $0 })
        XCTAssertThrowsError(try StudioSliceOutput.decode(data: JSONSerialization.data(withJSONObject: metadata), expectedRevision: 7),
                             "A JSON descriptor alone cannot pretend to contain the preview")
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 8))
    }
    func testMappedAndLegacyPreparationHaveExactlyTheSameGeometryAndMetadata() throws {
        var arc = a; arc[0] = 10; arc[3] = 12 // same source move: an arc subdivision
        var wipe = a; wipe[0] = 12; wipe[3] = 14; wipe[9] = 9; wipe[19] = 2; wipe[18] = 8
        var upper = a; upper[2] = 0.4; upper[5] = 0.4; upper[6] = 1
        upper[7] = 2; upper[8] = 5; upper[19] = 3; upper[18] = 25
        var first = a; first[0] = -Double.zero
        let rows = [first, arc, wipe, upper]
        let markers: [[Double]] = [[10,0,0.2,0,3,1,1], [12,0,0.2,0,1,2,8], [0,0,0.4,1,4,3,25]]
        let heights = [0.2, 0.4]
        let (url, _, _) = try fixture(rows: rows, markers: markers, heights: heights)
        let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        let mapped = SlicePreview(layerHeights: heights, segments: loaded.segments, sampled: false, markers: loaded.markers)
        let legacy = SlicePreview(layerHeights: heights, segments: rows, sampled: false, markers: markers)
        XCTAssertEqual((try XCTUnwrap(mapped.segments))[0][0].bitPattern, first[0].bitPattern, "Lazy decoding preserves Double bits, including negative zero")
        let actual = try XCTUnwrap(mapped.preparedDraw), expected = try XCTUnwrap(legacy.preparedDraw)
        XCTAssertEqual(actual.segments, expected.segments); XCTAssertEqual(actual.markers, expected.markers)
        XCTAssertEqual(actual.sourceRows, expected.sourceRows); XCTAssertEqual(actual.sourceMoves, expected.sourceMoves)
        XCTAssertEqual(actual.ends, expected.ends); XCTAssertEqual(actual.layers, expected.layers)
        XCTAssertEqual(actual.markerSourceRows, expected.markerSourceRows); XCTAssertEqual(actual.markerMoves, expected.markerMoves)
        XCTAssertEqual(actual.markerLayers, expected.markerLayers); XCTAssertEqual(actual.printedBounds, expected.printedBounds)
        XCTAssertEqual(actual.segmentsAlreadyOrdered, expected.segmentsAlreadyOrdered)
        XCTAssertEqual(actual.markersAlreadyOrdered, expected.markersAlreadyOrdered)
        XCTAssertEqual(mapped.ranges, legacy.ranges); XCTAssertEqual(mapped.optionTypes, legacy.optionTypes)
        XCTAssertEqual(mapped.extrusionTools, legacy.extrusionTools); XCTAssertEqual(mapped.extrusionRoles, legacy.extrusionRoles)
        XCTAssertEqual(mapped.firstGcodeLines, [0: 1, 1: 25]); XCTAssertEqual(mapped.firstGcodeLines, legacy.firstGcodeLines)
        var copy = mapped; copy.id = UUID()
        XCTAssertTrue(StudioPreparedPreviewDraw.reusesSource(try XCTUnwrap(mapped.segments), try XCTUnwrap(copy.segments)))
        // A view's source lifetime includes its artifact being atomically replaced
        // or unlinked: the retained mapping still represents the validated inode.
        let binary = url.deletingLastPathComponent().appendingPathComponent("preview-overview.bin")
        try Data(repeating: 0, count: 32).write(to: binary, options: .atomic)
        try FileManager.default.removeItem(at: binary)
        XCTAssertEqual(Array(try XCTUnwrap(mapped.segments)), rows); XCTAssertEqual(Array(try XCTUnwrap(mapped.markers)), markers)
    }
    func testMappedMarkerDomainsAndChronologicalOrderAreStillValidated() throws {
        let valid: [Double] = [0,0,0.2,0,3,2,1]
        for (column, value) in [(0, Double.infinity), (3, 1), (4, 0), (4, 8), (5, 1.5), (6, -1)] {
            var bad = valid; bad[column] = value
            let (url, _, _) = try fixture(rows: [a], markers: [bad])
            XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7), "marker column \(column)")
        }
        var earlier = valid; earlier[5] = 1
        let (url, _, _) = try fixture(rows: [a], markers: [valid, earlier])
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
    }
    func testCancelledMappedLoadAndPreparationCannotReturnPartialRows() async throws {
        let rows = Array(repeating: a, count: 12_000)
        let (url, _, _) = try fixture(rows: rows)
        let task = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return try StudioSliceOutput.load(url: url, expectedRevision: 7)
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled load must not publish a preview") }
        catch is CancellationError {} catch { XCTFail("Expected cancellation, got \(error)") }
        let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        var checks = 0
        XCTAssertNil(StudioPreparedPreviewDraw.prepare(segments: loaded.segments, markers: loaded.markers,
            isCancelled: { checks += 1; return checks > 3 }))
        XCTAssertEqual(loaded.segments.count, rows.count)
        let copy = loaded
        XCTAssertTrue(StudioPreparedPreviewDraw.reusesSource(loaded.segments, copy.segments))
        let separatelyLoaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        XCTAssertFalse(StudioPreparedPreviewDraw.reusesSource(loaded.segments, separatelyLoaded.segments),
            "Equal large mappings must not be scanned on the main actor")
    }
    func testChecksumTruncationCountsAndCompanionLinkAreRejected() throws {
        let (url, original, metadata) = try fixture(rows: [a])
        let binary = url.deletingLastPathComponent().appendingPathComponent("preview-overview.bin")
        var corrupted = original; corrupted[40] ^= 1
        try corrupted.write(to: binary)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
        try original.dropLast().write(to: binary)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
        try original.write(to: binary)
        var bad = metadata, descriptor = metadata["binary_overview"] as! [String: Any]
        descriptor["segments"] = StudioSliceOutput.maximumBinarySegments + 1
        bad["binary_overview"] = descriptor
        try JSONSerialization.data(withJSONObject: bad).write(to: url)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
        try JSONSerialization.data(withJSONObject: metadata).write(to: url)
        let target = url.deletingLastPathComponent().appendingPathComponent("kept.bin")
        try FileManager.default.moveItem(at: binary, to: target)
        try FileManager.default.createSymbolicLink(at: binary, withDestinationURL: target)
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
        XCTAssertEqual(try Data(contentsOf: target), original)
    }
    func testInvalidFiniteIntegerDomainsAndOutOfOrderMovesAreRejected() throws {
        for (column, value) in [(0, Double.nan), (6, 1), (7, 256), (8, 22), (9, 11), (10, -0.2), (19, 1.5)] {
            var row = a; row[column] = value
            let (url, _, _) = try fixture(rows: [row])
            XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7), "column \(column)")
        }
        var b = a; b[19] = 0
        let (url, _, _) = try fixture(rows: [a, b])
        XCTAssertThrowsError(try StudioSliceOutput.load(url: url, expectedRevision: 7))
    }
    func testFormerBinaryCapIsExceededWithoutRetainingBoxedRows() throws {
        let count = 1_500_001
        let (url, fixtureData, metadata) = try fixture(rows: [a])
        var header = Data(fixtureData.prefix(32))
        for i in 0..<4 { header[20 + i] = UInt8(truncatingIfNeeded: UInt32(count) >> (8 * i)) }
        let row = Data(fixtureData.suffix(160))
        var batch = Data(); batch.reserveCapacity(4096 * row.count)
        for _ in 0..<4096 { batch.append(row) }
        let binary = url.deletingLastPathComponent().appendingPathComponent("preview-overview.bin")
        let file = try FileHandle(forWritingTo: binary)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
        var digest = SHA256()
        func write(_ bytes: Data) throws { try file.write(contentsOf: bytes); digest.update(data: bytes) }
        try write(header)
        var remaining = count
        while remaining > 0 {
            let chunk = min(remaining, 4096)
            try write(chunk == 4096 ? batch : Data(batch.prefix(chunk * 160)))
            remaining -= chunk
        }
        try file.close()
        var object = metadata, descriptor = metadata["binary_overview"] as! [String: Any]
        descriptor["segments"] = count; descriptor["bytes"] = 32 + count * 160
        descriptor["sha256"] = digest.finalize().map { String(format: "%02x", $0) }.joined()
        object["binary_overview"] = descriptor
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        XCTAssertEqual(loaded.segments.count, count); XCTAssertFalse(loaded.sampled)
        XCTAssertTrue(loaded.segments.isBinaryBacked)
        XCTAssertEqual(loaded.segments[0], a); XCTAssertEqual(loaded.segments[count / 2], a)
        XCTAssertEqual(loaded.segments[count - 1], a)
        XCTAssertEqual(loaded.segments.index(0, offsetBy: count - 1), count - 1)
    }
    func testMoreThanLegacySegmentBudgetLoadsWithoutSampling() throws {
        var rows = Array(repeating: a, count: 200_001)
        for i in rows.indices { rows[i][19] = Double(i) }
        let (url, _, _) = try fixture(rows: rows)
        let loaded = try StudioSliceOutput.load(url: url, expectedRevision: 7)
        XCTAssertEqual(loaded.segments.count, 200_001); XCTAssertFalse(loaded.sampled)
        XCTAssertEqual(loaded.segments.first, rows.first); XCTAssertEqual(loaded.segments.last, rows.last)
    }
}


/// Optional, private benchmark of the owner's preserved large fixture. This is
/// simulator-process evidence only; no printer or camera is contacted.
final class StudioLargePreviewPipelineTests: XCTestCase {
    func testPreservedLargeJobLoadsEverySourceRowAndPreparesOffMain() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Private simulator fixture only")
        #else
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_SLICE_OUTPUT_METADATA"],
              !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Private large preview fixture unavailable") }
        let url = URL(fileURLWithPath: path)
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let revision = try XCTUnwrap((metadata["revision"] as? NSNumber)?.uint64Value)
        let result = try await Task.detached(priority: .userInitiated) {
            XCTAssertFalse(Thread.isMainThread)
            let start = ProcessInfo.processInfo.systemUptime
            let countersBefore = StudioSliceResourceSampler.readCounters()
            let loaded = try StudioSliceOutput.load(url: url, expectedRevision: revision)
            let loadedAt = ProcessInfo.processInfo.systemUptime
            let preview = SlicePreview(layerHeights: loaded.layerHeights, segments: loaded.segments,
                sampled: loaded.sampled, markers: loaded.markers)
            let doneAt = ProcessInfo.processInfo.systemUptime
            let countersAfter = StudioSliceResourceSampler.readCounters()
            let metrics: [String: Any] = ["environment": "simulator-process", "source_rows": loaded.segments.count,
                "markers": loaded.markers.count, "layers": loaded.layerHeights.count, "load_seconds": loadedAt - start,
                "prepare_seconds": doneAt - loadedAt, "total_seconds": doneAt - start,
                "footprint_before_bytes": countersBefore.map { $0.physicalFootprint as Any } ?? NSNull(),
                "footprint_after_bytes": countersAfter.map { $0.physicalFootprint as Any } ?? NSNull()]
            return (loaded, preview, try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]))
        }.value
        XCTAssertEqual(result.0.segments.count, 1_465_527)
        XCTAssertEqual(result.0.markers.count, 21_455)
        XCTAssertEqual(result.0.layerHeights.count, 518)
        XCTAssertFalse(result.0.sampled)
        let prepared = try XCTUnwrap(result.1.preparedDraw)
        XCTAssertFalse(prepared.segments.isEmpty)
        XCTAssertNotNil(prepared.printedBounds)
        XCTAssertEqual(prepared.sourceRows.count, prepared.segments.count)
        XCTAssertEqual(prepared.markerSourceRows.count, prepared.markers.count)
        let attachment = XCTAttachment(data: result.2, uniformTypeIdentifier: "public.json")
        attachment.name = "large-preview-simulator-metrics"; attachment.lifetime = .keepAlways; add(attachment)
        #endif
    }
}
