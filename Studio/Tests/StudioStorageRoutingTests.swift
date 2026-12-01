import CryptoKit
import Foundation
import PrinterFileTransfer
import XCTest
@testable import Studio

/// Offline generated and synthetic archives; fake mapping replies only.
@MainActor final class StudioStorageRoutingTests: XCTestCase {
    private var directories: [URL] = []
    override func tearDown() async throws {
        for url in directories { try? FileManager.default.removeItem(at: url) }
        try await super.tearDown()
    }
    private func file(_ data: Data, name: String = "unrelated-project-name.3mf") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); directories.append(root)
        let url = root.appendingPathComponent(name); try data.write(to: url); return url
    }
    private func xml(dynamic: Bool = false, plate: Int = 3) -> String {
        let groups = dynamic ? "7,9" : "7"
        return """
        <?xml version="1.0"?><config><plate>
        <metadata key="index" value="\(plate)"/><metadata key="printer_model_id" value="O1C2"/>
        <metadata key="nozzle_diameters" value="0.4,0.4"/>
        <metadata key="filament_maps" value="2 1 2"/>
        <metadata key="enable_filament_dynamic_map" value="\(dynamic ? "true" : "false")"/>
        <filament id="1" tray_info_idx="GFA00" type="PLA" color="#FFFFFF" used_g="2" group_id="\(groups)" nozzle_diameter="0.4" volume_type="Standard"/>
        <filament id="3" tray_info_idx="GFG02" type="PETG" color="#123456" used_g="3" group_id="9" nozzle_diameter="0.4" volume_type="High Flow"/>
        <nozzle id="7" extruder_id="2" nozzle_diameter="0.4" volume_type="Standard"/>
        <nozzle id="9" extruder_id="2" nozzle_diameter="0.4" volume_type="High Flow"/>
        </plate></config>
        """
    }
    private func gcode(dynamic: Bool = false) -> String {
        """
        ; Synthetic fixture, never sent or executed
        ; CONFIG_BLOCK_START
        ; filament_map_mode = Nozzle Manual
        ; filament_map = 2,1,2
        ; filament_nozzle_map = 7,0,9
        ; filament_volume_map = 0,0,1
        ; filament_type = PLA;PLA;PETG
        ; filament_ids = GFA00;GFA00;GFG02
        ; filament_colour = #FFFFFF;#FFFFFF;#123456
        ; nozzle_diameter = 0.4,0.4
        ; CONFIG_BLOCK_END
        T1000
        T1001
        T2 H9
        G1 X10 Y10 E1
        T0 H7
        G1 X20 Y20 E1
        \(dynamic ? "T0 H9\nG1 X15 Y15 E1" : "T2 H9\nG1 X15 Y15 E1")
        T65535
        T65279
        """
    }
    private func sequences(dynamic: Bool = false, plate: Int = 3) -> [String: Any] {
        ["plate_\(plate)": [dynamic ? "filament_sequence" : "sequence": dynamic ? [3, 1, 1] : [3, 1, 3],
                           "nozzle_sequence": [9, 7, 9], "optimal_assignment": [0, 1]]]
    }
    private func archive(dynamic: Bool = false, xml: String? = nil, sequence: [String: Any]? = nil, code: String? = nil,
                         member: Int = 3) throws -> Data {
        StudioStorageZip.archive([
            ("Metadata/slice_info.config", Data((xml ?? self.xml(dynamic: dynamic)).utf8), true),
            ("Metadata/filament_sequence.json", try JSONSerialization.data(withJSONObject: sequence ?? sequences(dynamic: dynamic)), true),
            ("Metadata/plate_\(member).gcode", Data((code ?? gcode(dynamic: dynamic)).utf8), true)])
    }
    private func read(_ archive: Data) throws -> StudioStorageModelInfo.Plate {
        try XCTUnwrap(StudioStorageModelInfo.read(url: file(archive)).plates.first)
    }
    private func slots() -> [StudioBridgePrintSlot] {
        [.init(amsID: 0, slotID: 2, material: "PLA", color: "FFFFFF", filamentID: "GFA00", extruder: 2),
         .init(amsID: 254, slotID: 0, material: "PETG", color: "123456", filamentID: "GFG02", extruder: 2)]
    }
    private func context() -> StudioStoragePrinterContext {
        .init(homeNetwork: true, idle: true, printerIsH2C: true, slots: slots(), nozzlesReported: true,
              toolheadDiameters: [0: 0.6, 1: 0.4], hasHotendRack: true)
    }
    private func plan(_ plate: StudioStorageModelInfo.Plate, mapping: [Int]? = nil) throws -> StudioStoragePrintPlan {
        .build(path: try PrinterStoragePath(components: ["arbitrary.gcode.3mf"]), fileName: "arbitrary.gcode.3mf",
               plate: plate, context: context(), nozzleMapping: mapping)
    }
    private func nozzle(_ id: Int, flow: String = "HS01", diameter: Double = 0.4, status: Int = 0) -> StudioPrinterNozzle {
        .init(id: id, position: nil, location: nil, diameter: diameter, type: flow, status: status,
              filamentID: "GFA00", color: "FFFFFFFF", wear: 0)
    }
    private func review(_ plate: StudioStorageModelInfo.Plate, remote: Bool = false, archiveSHA: String = String(repeating: "a", count: 64)) throws -> StudioStorageHotendReview {
        let identity = StudioH2CObservationBinding(deviceKey: String(repeating: "b", count: 64), transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
        let binding = StudioStoragePrintBinding(printerSHA256: identity.deviceKey, mqttSession: identity.transportSessionID,
            remoteStorage: remote ? .init(printerSHA256: identity.deviceKey, controllerID: UUID(), sessionID: UUID()) : nil)
        let inventory = StudioPrinterSyncInventory(kind: .printer, binding: identity, model: "Bambu Lab H2C",
            nozzles: [nozzle(0), nozzle(1), nozzle(16), nozzle(17, flow: "HH01"), nozzle(18, diameter: 0.6)])
        return .init(binding: binding, archiveSHA256: archiveSHA, plate: plate, inventory: inventory,
            ams: .init(kind: .filaments, binding: identity, model: "Bambu Lab H2C"), filaments: try plan(plate).filaments, replacementTarget: nil)
    }
    private func replace(_ review: StudioStorageHotendReview, binding: StudioStoragePrintBinding? = nil,
                         archiveSHA: String? = nil, inventory: StudioPrinterSyncInventory? = nil,
                         filaments: [StudioBridgePrintFilament]? = nil) -> StudioStorageHotendReview {
        .init(binding: binding ?? review.binding, archiveSHA256: archiveSHA ?? review.archiveSHA256, plate: review.plate,
              inventory: inventory ?? review.inventory, ams: review.ams, filaments: filaments ?? review.filaments, replacementTarget: review.replacementTarget)
    }

    func testRetainedGeneratedH2CArchiveMatchesItsExactMemberAndCompletedRoutes() throws {
        guard let url = Bundle(for: Self.self).url(forResource: "stored-h2c-completed.gcode", withExtension: "3mf", subdirectory: "RoutingFixtures") else {
            throw XCTSkip("The retained wire/archive fixture is available in the internal audit checkout.")
        }
        let info = try StudioStorageModelInfo.read(url: url), zip = try StudioStorageZip(url: url)
        let plate = try XCTUnwrap(info.plates.first), routing = try XCTUnwrap(plate.routing, plate.routingProblem ?? "missing")
        XCTAssertNil(plate.routingProblem); XCTAssertEqual(routing.materials.map(\.id), [1, 2])
        XCTAssertEqual(routing.nozzles.map(\.group), [0, 3]); XCTAssertEqual(routing.nozzles.map(\.flow), [0, 1])
        XCTAssertEqual(routing.sequence, [0, 1]); XCTAssertEqual(routing.nozzleSequence, [0, 3])
        let bytes = try XCTUnwrap(zip.data("Metadata/plate_1.gcode", limit: StudioStorageRouting.gcodeLimit))
        XCTAssertEqual(routing.gcodeSHA256, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertGreaterThan(routing.extrusionMoves, 0)
    }
    func testSparseStaticMaterialsUseExactOrderAndAMSPlusExternalRoutes() throws {
        let plate = try read(archive()), route = try XCTUnwrap(plate.routing)
        XCTAssertEqual(route.sequence, [2, 0, 2]); XCTAssertEqual(route.nozzleSequence, [9, 7, 9])
        XCTAssertEqual(try plan(plate).problems, [StudioStoragePrintPlan.hotendText])
        let mapped = try plan(plate, mapping: [16, -1, 17]); XCTAssertTrue(mapped.canPrint)
        let command = StudioStorageCommand.projectFile(mapped)
        XCTAssertEqual(command["param"] as? String, "Metadata/plate_3.gcode")
        XCTAssertEqual(command["ams_mapping"] as? [Int], [2, -1, -1])
        XCTAssertEqual(command["nozzle_mapping"] as? [Int], [16, -1, 17])
        let query = try StudioBridgePrintPlan.nozzleQueryV0(filaments: mapped.filaments, routing: route.completed,
            diameters: plate.nozzleDiameters, changeSequence: route.sequence, nozzles: [], replacementTarget: nil, calibration: 2, manualMode: 0)
        XCTAssertEqual(query["filament_seq"] as? [Int], [-1, 1, -1, 0])
        let ams = try XCTUnwrap(query["ams_mapping"] as? [Int]); XCTAssertEqual(ams[1], 2); XCTAssertEqual(ams[3], 254 << 8)
    }
    func testDynamicGroupsRetainBothFlowsAndUseGroupNamespace() throws {
        let plate = try read(archive(dynamic: true)), route = try XCTUnwrap(plate.routing)
        XCTAssertEqual(route.materials.first?.groups, [7, 9])
        let query = try StudioBridgePrintPlan.nozzleQueryV1(routing: route.completed, diameters: plate.nozzleDiameters)
        let groups = try XCTUnwrap(query["group_info"] as? [[String: Any]])
        XCTAssertEqual(groups.map { $0["id"] as? Int }, [7, 9])
        XCTAssertEqual(groups.map { $0["vol"] as? String }, ["Standard", "High Flow"])
        XCTAssertFalse(try plan(plate, mapping: [16, -1, 17]).canPrint, "V0 material-index mapping cannot stand for V1 groups")
    }
    func testMountedOnlyReportCannotSkipRightHotendAssignment() throws {
        let plate = try read(archive())
        var mountedOnly = context()
        mountedOnly.hasHotendRack = false
        mountedOnly.toolheadDiameters = [0: 0.4, 1: 0.4]
        let pending = StudioStoragePrintPlan.build(path: try PrinterStoragePath(components: ["mounted.gcode.3mf"]),
            fileName: "mounted.gcode.3mf", plate: plate, context: mountedOnly)
        XCTAssertTrue(pending.needsNozzleMapping)
        XCTAssertTrue(pending.canReview)
        XCTAssertFalse(pending.canPrint, "Matching mounted diameter cannot bypass flow and health checks")
        XCTAssertEqual(pending.problems, [StudioStoragePrintPlan.hotendText])

        let original = try review(plate)
        var inventory = original.inventory
        inventory.nozzles = [nozzle(0), nozzle(1)]
        let onlyMounted = replace(original, inventory: inventory)
        let incompatible = StudioStorageHotendSelection(review: onlyMounted, recommended: [0, -1, 0], mapping: [0, -1, 0])
        XCTAssertFalse(incompatible.valid(for: onlyMounted), "One standard mounted hotend cannot satisfy a high-flow route")

        let selected = StudioStorageHotendSelection(review: original, recommended: [0, -1, 17], mapping: [0, -1, 17])
        XCTAssertTrue(selected.valid(for: original), "A compatible mounted right hotend may be assigned")
        inventory = original.inventory; inventory.nozzles[0] = nozzle(0, status: 1)
        let unhealthy = replace(original, inventory: inventory)
        XCTAssertFalse(StudioStorageHotendSelection(review: unhealthy, recommended: [0, -1, 17], mapping: [0, -1, 17]).valid(for: unhealthy))
    }
    func testMissingOrMismatchedSequenceMemberToolGroupAndConfigFailClosed() throws {
        let invalid: [Data] = try [
            archive(sequence: [:]), archive(sequence: sequences(plate: 1)), archive(member: 1),
            archive(code: gcode().replacingOccurrences(of: "T2 H9", with: "T2 H8")),
            archive(code: gcode().replacingOccurrences(of: "T2 H9", with: "T1 H9")),
            archive(code: gcode().replacingOccurrences(of: "; filament_map = 2,1,2", with: "; filament_map = 1,1,2")),
            archive(code: gcode().replacingOccurrences(of: "; filament_volume_map = 0,0,1", with: "; filament_volume_map = 0,0,0")),
            archive(code: gcode().replacingOccurrences(of: "PLA;PLA;PETG", with: "ABS;PLA;PETG")),
            archive(xml: xml().replacingOccurrences(of: "group_id=\"7\"", with: "group_id=\"7,9\"")),
            archive(xml: xml().replacingOccurrences(of: "id=\"9\" extruder_id=\"2\"", with: "id=\"9\" extruder_id=\"1\"")),
            archive(sequence: ["plate_3": ["sequence": [true, 1, 3], "nozzle_sequence": [9, 7, 9]]])]
        for data in invalid {
            let plate = try read(data)
            XCTAssertNil(plate.routing); XCTAssertFalse(try plan(plate, mapping: [16, -1, 17]).canPrint)
        }
    }
    func testDuplicateMembersLocalNameMismatchAndEntitiesAreRefused() throws {
        let duplicate = StudioStorageZip.archive([("Metadata/slice_info.config", Data(xml().utf8), false),
            ("Metadata/slice_info.config", Data(xml(dynamic: true).utf8), false)])
        XCTAssertThrowsError(try StudioStorageZip(url: file(duplicate)))
        var altered = StudioStorageZip.archive([("Metadata/slice_info.config", Data(xml().utf8), false)])
        altered[30] = UInt8(ascii: "X")
        XCTAssertThrowsError(try StudioStorageModelInfo.read(url: file(altered)))
        for declaration in ["<!DOCTYPE config [<!ENTITY x 'expanded'>]>", "<!DOCTYPE config SYSTEM 'file:///not-read'>"] {
            XCTAssertThrowsError(try StudioSliceInfoReader.plates(Data((declaration + xml()).utf8)))
        }
    }
    func testDuplicateJSONKeysDepthAndDuplicatePlateMetadataAreRefused() throws {
        for raw in [#"{"plate_3":{"sequence":[1],"sequence":[3]}}"#,
                    String(repeating: "[", count: 10) + "0" + String(repeating: "]", count: 10)] {
            XCTAssertThrowsError(try StudioStorageRouting.sequenceJSON(Data(raw.utf8)))
        }
        let duplicate = xml().replacingOccurrences(of: "<metadata key=\"index\" value=\"3\"/>",
            with: "<metadata key=\"index\" value=\"3\"/><metadata key=\"index\" value=\"1\"/>")
        XCTAssertThrowsError(try StudioStorageModelInfo.read(url: file(archive(xml: duplicate))))
    }
    func testFakeQuerySendsOnlyReadOnlyV0AndNeverReplaysAfterLostReply() async throws {
        let review = try review(read(archive())), expected = [16, -1, 17]
        var sends = 0
        let result = try await StudioStorageHotendSelection.request(review: review, nozzles: [], send: { query in
            sends += 1; XCTAssertEqual(query["command"] as? String, "get_auto_nozzle_mapping")
            XCTAssertNil(query["url"]); XCTAssertNil(query["param"])
            return ["result": "success", "mapping": expected]
        }, current: { review })
        XCTAssertEqual(sends, 1); XCTAssertTrue(result.valid(for: review))
        do {
            _ = try await StudioStorageHotendSelection.request(review: review, nozzles: [], send: { _ in sends += 1; throw URLError(.networkConnectionLost) }, current: { review })
            XCTFail("Lost reply accepted")
        } catch { XCTAssertEqual(sends, 2, "One explicit new query, no retry") }
    }
    func testLateQueryReplyAfterEitherSessionOrFileChangeIsRejected() async throws {
        let original = try review(read(archive()), remote: true)
        let changedBindings = [
            StudioStoragePrintBinding(printerSHA256: original.binding.printerSHA256, mqttSession: UUID(), remoteStorage: original.binding.remoteStorage),
            StudioStoragePrintBinding(printerSHA256: original.binding.printerSHA256, mqttSession: original.binding.mqttSession,
                remoteStorage: .init(printerSHA256: original.binding.printerSHA256, controllerID: original.binding.remoteStorage?.controllerID, sessionID: UUID()))]
        let variants = changedBindings.map { replace(original, binding: $0) } + [replace(original, archiveSHA: String(repeating: "c", count: 64))]
        for changed in variants {
            var current = original
            do {
                _ = try await StudioStorageHotendSelection.request(review: original, nozzles: [], send: { _ in
                    current = changed; return ["result": "success", "mapping": [16, -1, 17]]
                }, current: { current })
                XCTFail("Late reply accepted")
            } catch {}
        }
    }
    func testStaticManualChoiceRequiresSameFlowSideHealthAndReview() throws {
        let original = try review(read(archive()))
        var selection = StudioStorageHotendSelection(review: original, recommended: [16, -1, 17], mapping: [0, -1, 17])
        XCTAssertTrue(selection.valid(for: original), "Compatible right toolhead can replace standard rack hotend")
        for id in [1, 17, 18, 255] { selection.mapping[0] = id; XCTAssertFalse(selection.valid(for: original)) }
        selection.mapping[0] = 0
        var inventory = original.inventory; inventory.nozzles[0] = nozzle(0, status: 1)
        XCTAssertFalse(selection.valid(for: replace(original, inventory: inventory)))
        var filaments = original.filaments; filaments[0].slot = nil
        XCTAssertFalse(selection.valid(for: replace(original, filaments: filaments)))
    }
    func testDynamicQueryRejectsManualOverrideWrongNamespaceAndMissingGroup() async throws {
        let review = try review(read(archive(dynamic: true)))
        var mapping = Array(repeating: -1, count: 10); mapping[7] = 16; mapping[9] = 17
        let selected = try await StudioStorageHotendSelection.request(review: review, nozzles: [], send: { body in
            XCTAssertEqual(body["version"] as? Int, 1)
            return ["result": "success", "version": 1, "mapping": mapping]
        }, current: { review })
        var manual = selected; manual.mapping[7] = 0; XCTAssertFalse(manual.valid(for: review))
        for reply in [["result": "success", "version": 0, "mapping": mapping] as [String: Any],
                      ["result": "success", "version": 1, "mapping": [16, -1, 17]]] {
            do { _ = try await StudioStorageHotendSelection.request(review: review, nozzles: [], send: { _ in reply }, current: { review }); XCTFail("Incomplete/wrong mapping accepted") } catch {}
        }
    }
}
