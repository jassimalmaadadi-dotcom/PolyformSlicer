import SwiftUI

// Bambu Studio's Print Options dialog (spec 06: PrintOptionsDialog.cpp,
// DeviceCore/DevPrintOptions.cpp, and the door, storage and camera commands
// in DeviceManager.cpp / CameraPopup.cpp) for the H2C, on this iPad's own
// local session.
//
// Offered when the printer reports support: AI detections with pausing
// sensitivity (xcam_control_set), foreign-object and displacement checks,
// build plate detection, first-layer inspection, purify air at print end,
// auto-recovery from step loss, store sent files on external storage,
// notification sounds, filament tangle, nozzle clumping (sensor), open door
// detection, print status snapshot and auto-record monitoring.
// Never offered here: AMS auto-refill (print_option auto_switch_filament
// belongs to the AMS settings sheet), the AMS-based air-printing check (no
// H2C placement), idle heating protection (Safety Options dialog, which H2C
// does not have), camera resolution (H2C has one) and the API-only
// timelapse toggle.

// MARK: - Options

/// One printer setting in the Print Options sheet.
enum StudioPrintOption: String, CaseIterable, Hashable, Sendable {
    /// Legacy "Enable AI monitoring of printing" (printers without xcam.cfg).
    case aiMonitoring
    case spaghetti, pileup, clump, airPrint, foreignObject, displacement
    /// One build-plate row (marker protocol); type and alignment otherwise.
    case plateMarker, plateType, plateAlign
    case firstLayer
    case purifyAir, autoRecovery, storeSentFiles, promptSound, filamentTangle
    /// On/off nozzle clumping (sensor), and the newer Auto / On / Off mode.
    case nozzleBlob, smartNozzleBlob
    case doorCheck, snapshot, autoRecord

    /// xcam_control_set module_name (DevPrintOptions.cpp).
    var xcamModule: String? {
        switch self {
        case .aiMonitoring: return "printing_monitor"
        case .spaghetti: return "spaghetti_detector"
        case .pileup: return "pileup_detector"
        case .clump: return "clump_detector"
        case .airPrint: return "airprint_detector"
        case .foreignObject: return "fod_check"
        case .displacement: return "model_movement_check"
        case .plateMarker, .plateType: return "buildplate_marker_detector"
        case .plateAlign: return "plate_offset_switch"
        case .firstLayer: return "first_layer_inspector"
        default: return nil
        }
    }

    /// Detectors that send and report a pausing sensitivity.
    var hasSensitivity: Bool { [.aiMonitoring, .spaghetti, .pileup, .clump, .airPrint].contains(self) }

    /// How long a sent value stays shown before the report is trusted again:
    /// HOLD_TIME_3SEC for every option, HOLD_TIME_6SEC for the snapshot row.
    var holdSeconds: TimeInterval { self == .snapshot ? 6 : 3 }

    var accessibilityID: String { "options." + rawValue }
}

/// Bambu's pausing sensitivities (PrintOptionsDialog sensitivity_level_to_msg_string).
enum StudioDetectionSensitivity: String, CaseIterable, Sendable, Identifiable {
    case low, medium, high

    var id: String { rawValue }
    var title: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }

    /// print.xcam.cfg 2-bit fields: 0 low, 1 medium, 2 high (3 keeps the previous value: unknown here).
    init?(xcamCode: UInt64) {
        switch xcamCode {
        case 0: self = .low
        case 1: self = .medium
        case 2: self = .high
        default: return nil
        }
    }

    /// print.cfg bits 13-14 (legacy AI monitoring): 0 never_halt, 1 low, 2 medium, 3 high.
    init?(legacyCode: UInt64) {
        switch legacyCode {
        case 1: self = .low
        case 2: self = .medium
        case 3: self = .high
        default: return nil
        }
    }

    var xcamCode: UInt64 {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }
}

// MARK: - Commands

/// The exact fields Bambu Studio sends for each option. The store adds
/// sequence_id; nothing here sends or retries.
enum StudioPrintOptionsCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    static let routes: Set<String> = [
        "xcam.xcam_control_set", "print.print_option", "system.set_door_stat", "system.print_cache_set",
        "camera.ipcam_cap_pic_set", "camera.ipcam_record_set",
    ]

    /// One command in its Bambu envelope ("xcam", "print", "system", "camera").
    struct Request {
        let envelope: String
        let fields: [String: Any]
        var route: String { envelope + "." + (fields["command"] as? String ?? "") }
    }

    /// DevPrintOptions::command_xcam_control. `enable` and `print_halt` are the
    /// old protocol and always sent (print_halt is always true); the
    /// sensitivity only for the detectors that have one.
    static func xcamControl(module: String, enabled: Bool, sensitivity: StudioDetectionSensitivity? = nil) -> Request {
        var fields: [String: Any] = ["command": "xcam_control_set", "module_name": module, "control": enabled,
                                     "enable": enabled, "print_halt": true]
        if let sensitivity { fields["halt_print_sensitivity"] = sensitivity.rawValue }
        return Request(envelope: "xcam", fields: fields)
    }

    /// command_set_printing_option: option bit 0 is auto-recovery.
    static func autoRecovery(_ enabled: Bool) -> Request {
        printOption(["option": enabled ? 1 : 0, "auto_recovery": enabled])
    }

    static func promptSound(_ enabled: Bool) -> Request { printOption(["sound_enable": enabled]) }
    static func filamentTangle(_ enabled: Bool) -> Request { printOption(["filament_tangle_detect": enabled]) }
    static func nozzleBlob(_ enabled: Bool) -> Request { printOption(["nozzle_blob_detect": enabled]) }

    /// nozzle_blob_detect_v2: 0 off, 1 on, 2 auto.
    static func smartNozzleBlob(_ mode: Int) -> Request? {
        (0...2).contains(mode) ? printOption(["nozzle_blob_detect_v2": mode]) : nil
    }

    /// air_purification: 0 off, 1 internal circulation, 2 exhaust.
    static func purifyAir(_ mode: Int) -> Request? {
        (0...2).contains(mode) ? printOption(["air_purification": mode]) : nil
    }

    /// set_door_stat config: 0 off, 1 notification, 2 pause printing.
    static func doorCheck(_ mode: Int) -> Request? {
        (0...2).contains(mode) ? Request(envelope: "system", fields: ["command": "set_door_stat", "config": mode]) : nil
    }

    static func storeSentFiles(_ enabled: Bool) -> Request {
        Request(envelope: "system", fields: ["command": "print_cache_set", "config": enabled])
    }

    static func snapshot(_ enabled: Bool) -> Request {
        Request(envelope: "camera", fields: ["command": "ipcam_cap_pic_set", "control": enabled ? "enable" : "disable"])
    }

    static func autoRecord(_ enabled: Bool) -> Request {
        Request(envelope: "camera", fields: ["command": "ipcam_record_set", "control": enabled ? "enable" : "disable"])
    }

    /// The command for a new value (0/1 for on/off options; the modes above
    /// otherwise). Detectors with a sensitivity need one; nil when invalid.
    static func request(_ option: StudioPrintOption, value: Int,
                        sensitivity: StudioDetectionSensitivity? = nil) -> Request? {
        switch option {
        case .purifyAir: return purifyAir(value)
        case .doorCheck: return doorCheck(value)
        case .smartNozzleBlob: return smartNozzleBlob(value)
        default: break
        }
        guard value == 0 || value == 1 else { return nil }
        let enabled = value == 1
        switch option {
        case .aiMonitoring, .spaghetti, .pileup, .clump, .airPrint:
            guard let sensitivity, let module = option.xcamModule else { return nil }
            return xcamControl(module: module, enabled: enabled, sensitivity: sensitivity)
        case .foreignObject, .displacement, .plateMarker, .plateType, .plateAlign, .firstLayer:
            guard let module = option.xcamModule else { return nil }
            return xcamControl(module: module, enabled: enabled)
        case .autoRecovery: return autoRecovery(enabled)
        case .storeSentFiles: return storeSentFiles(enabled)
        case .promptSound: return promptSound(enabled)
        case .filamentTangle: return filamentTangle(enabled)
        case .nozzleBlob: return nozzleBlob(enabled)
        case .snapshot: return snapshot(enabled)
        case .autoRecord: return autoRecord(enabled)
        case .purifyAir, .doorCheck, .smartNozzleBlob: return nil
        }
    }

    private static func printOption(_ fields: [String: Any]) -> Request {
        Request(envelope: "print", fields: fields.merging(["command": "print_option"]) { _, new in new })
    }
}

// MARK: - Report

/// What the printer reports for each option, decoded from the merged
/// push_status the way DevPrintOptionsParser / DeviceManager do (later
/// sources win), with the H2C printer profile (resources/printers/O1C.json)
/// overriding the printer's own support flags as Bambu Studio merges it.
/// An unreported value is nil: never shown as on or off.
struct StudioPrintOptionsReport: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var supported = false
        /// 0/1 for on/off options; purify 0 off, 1 internal, 2 exhaust; door
        /// 0 off, 1 notification, 2 pause (3 undefined); nozzle clumping mode
        /// 0 off, 1 on, 2 auto (3 unrecognised).
        var value: Int?
        var sensitivity: StudioDetectionSensitivity?
    }

    enum BuildPlateLayout: Equatable, Sendable {
        case hidden
        /// One row (support_build_plate_marker_detect_type: 1 position, 2 type and position).
        case marker(detectType: Int)
        /// "Build plate detection" with Type and/or Alignment rows.
        case typeAndAlign(type: Bool, align: Bool)
    }

    private(set) var entries: [StudioPrintOption: Entry] = [:]
    private(set) var buildPlateLayout = BuildPlateLayout.hidden
    /// An air-duct part with fan id 3 (the chamber exhaust fan): purify offers Internal / Exhaust.
    private(set) var hasExhaustFan = false
    /// gcode_state PAUSE / RUNNING / SLICING / PREPARE (MachineObject::is_in_printing).
    private(set) var isPrinting = false
    /// Storage: 0 none, 1 normal, 2 abnormal, 3 read-only (DevStorage).
    private(set) var storageState = 0
    /// A filament in the job mapping is stringing-prone for a mounted nozzle.
    private(set) var stringingProneFilamentLoaded = false

    subscript(option: StudioPrintOption) -> Entry { entries[option] ?? Entry() }

    /// H2C printer codes (resources/printers/O1C.json, O1C2.json and its O1C2-V2 subseries).
    static let h2cModels: Set<String> = ["O1C", "O1C2", "O1C2-V2"]
    /// The keys this feature reads from O1C.json "print" (O1C2 is identical for them).
    static let h2cProfile: [String: PrinterJSON] = [
        "support_ai_monitoring": .boolean(true),
        "support_first_layer_inspect": .boolean(false),
        "support_auto_recovery_step_loss": .boolean(true),
        "support_save_remote_print_file_to_storage": .boolean(true),
        "support_prompt_sound": .boolean(false),
        "support_build_plate_marker_detect": .boolean(true),
        "support_build_plate_marker_detect_type": .number("2", integerToken: true),
    ]
    /// Top-level support_safety_options: only these have the Safety Options
    /// dialog, which owns open door detection there.
    static let safetyOptionModels: Set<String> = ["N6", "N7"]

    init(snapshot: StudioPrinterSnapshot) {
        let tree = snapshot.reportTree
        let model = snapshot.printerModel
        // Bambu Studio knows the model from discovery; a report without
        // printer_type falls back to the module table's H2C product name.
        let isH2C = model.map { Self.h2cModels.contains($0) } ?? (snapshot.productName == "Bambu Lab H2C")
        func profile(_ key: String) -> PrinterJSON? { (isH2C ? Self.h2cProfile[key] : nil) ?? tree[key] }
        let newProtocol = snapshot.usesNewProtocol
        let home = Self.integer(tree["home_flag"]).map { UInt64(UInt32(truncatingIfNeeded: $0)) }
        let cfg = tree["cfg"]?.text
        let fun = tree["fun"]?.nonemptyText
        let fun2 = tree["fun2"]?.text
        let xcam = tree["xcam"]?.object
        let xcamCfg = Self.integer(xcam?["cfg"]).map { UInt64(UInt32(truncatingIfNeeded: $0)) }
        func homeBit(_ bit: Int) -> Int? { home.map { Int(($0 >> UInt64(bit)) & 1) } }
        func cfgBits(_ offset: Int, _ count: Int = 1) -> Int? { Self.hexBits(cfg, offset, count).map { Int($0) } }
        func funBit(_ bit: Int) -> Bool? { fun.flatMap { StudioFlagBits.hex($0, bit: bit) } }
        func fun2Bit(_ bit: Int) -> Bool { fun2.flatMap { StudioFlagBits.hex($0, bit: bit) } ?? false }
        func xcamBits(_ offset: Int, _ count: Int = 1) -> UInt64? {
            xcamCfg.map { ($0 >> UInt64(offset)) & ((UInt64(1) << UInt64(count)) - 1) }
        }
        func int01(_ value: Bool?) -> Int? { value.map { $0 ? 1 : 0 } }

        // #2 legacy AI monitoring: only without the per-detector xcam.cfg protocol.
        var monitoring = Entry(supported: profile("support_ai_monitoring")?.bool == true && xcamCfg == nil)
        if let xcam {
            if xcamCfg == nil {
                if let on = xcam["printing_monitor"]?.bool {
                    monitoring.value = int01(on)
                } else if let on = xcam["spaghetti_detector"]?.bool {
                    monitoring.value = int01(on)
                    if xcam["print_halt"]?.bool == true { monitoring.sensitivity = .medium }
                }
            }
            if let level = xcam["halt_print_sensitivity"]?.text { monitoring.sensitivity = StudioDetectionSensitivity(rawValue: level) }
        }
        if let on = cfgBits(15) {
            monitoring.value = on
            monitoring.sensitivity = cfgBits(13, 2).flatMap { StudioDetectionSensitivity(legacyCode: UInt64($0)) }
        }
        entries[.aiMonitoring] = monitoring

        // #3-#6: fun bits 42-45; xcam.cfg value bit + 2-bit sensitivity.
        let refined: [(StudioPrintOption, Int, Int)] = [(.spaghetti, 42, 7), (.pileup, 43, 10), (.clump, 44, 13), (.airPrint, 45, 16)]
        for (option, support, bit) in refined {
            var entry = Entry(supported: funBit(support) == true)
            if let value = xcamBits(bit) {
                entry.value = Int(value)
                entry.sensitivity = xcamBits(bit + 1, 2).flatMap { StudioDetectionSensitivity(xcamCode: $0) }
            }
            entries[option] = entry
        }
        // #7 / #8: fun2 bits 13 / 14; xcam.cfg bits 21 / 22.
        entries[.foreignObject] = Entry(supported: fun2Bit(13), value: xcamBits(21).map { Int($0) })
        entries[.displacement] = Entry(supported: fun2Bit(14), value: xcamBits(22).map { Int($0) })

        // #9-#11 build plate. Marker support: the xcam key's presence, then the profile.
        let marker = int01(xcam?["buildplate_marker_detector"]?.bool)
        var markerSupported = xcam.map { $0["buildplate_marker_detector"] != nil } ?? false
        if let forced = profile("support_build_plate_marker_detect")?.bool { markerSupported = forced }
        let typeSupported = xcamCfg != nil
        let alignSupported = fun2Bit(2)
        entries[.plateMarker] = Entry(supported: markerSupported, value: marker)
        entries[.plateType] = Entry(supported: typeSupported, value: marker)
        entries[.plateAlign] = Entry(supported: alignSupported, value: xcamBits(20).map { Int($0) })
        if typeSupported || alignSupported {
            buildPlateLayout = .typeAndAlign(type: typeSupported, align: alignSupported)
        } else if markerSupported {
            buildPlateLayout = .marker(detectType: Self.integer(profile("support_build_plate_marker_detect_type")) ?? 1)
        }

        // #12 first layer inspection (support_first_layer_inspect: false on H2C).
        var firstLayer = Entry(supported: profile("support_first_layer_inspect")?.bool == true)
        if let on = xcam?["first_layer_inspector"]?.bool { firstLayer.value = int01(on) }
        if let on = cfgBits(12) { firstLayer.value = on }
        entries[.firstLayer] = firstLayer

        // #13/#14 purify air: fun2 bit 4, cfg bits 36-37; exhaust from device.airduct (new protocol).
        entries[.purifyAir] = Entry(supported: fun2Bit(4), value: cfgBits(36, 2))
        if newProtocol, let parts = tree["device"]?.object?["airduct"]?.object?["parts"]?.array {
            hasExhaustFan = parts.contains { part in
                Self.integer(part.object?["id"]).map { ($0 >> 4) & 0xFF == 3 } ?? false
            }
        }

        // #15 auto-recovery: home_flag 4, then option bit 0, auto_recovery, cfg 16.
        var recovery = Entry(supported: profile("support_auto_recovery_step_loss")?.bool == true)
        if let on = homeBit(4) { recovery.value = on }
        if let option = Self.integer(tree["option"]) { recovery.value = option & 1 }
        if let on = tree["auto_recovery"]?.bool { recovery.value = int01(on) }
        if let on = cfgBits(16) { recovery.value = on }
        entries[.autoRecovery] = recovery

        // #16 store sent files: cfg bit 19 (new protocol only).
        entries[.storeSentFiles] = Entry(supported: profile("support_save_remote_print_file_to_storage")?.bool == true,
                                         value: newProtocol ? cfgBits(19) : nil)

        // #17 notification sounds: home_flag 18, fun 8, then support_prompt_sound (false on H2C).
        var soundSupported = homeBit(18) == 1
        if let bit = funBit(8) { soundSupported = bit }
        if let forced = profile("support_prompt_sound")?.bool { soundSupported = forced }
        var sound = Entry(supported: soundSupported, value: homeBit(17))
        if let on = cfgBits(22) { sound.value = on }
        entries[.promptSound] = sound

        // #18 filament tangle: home_flag 19, fun 9, then support_filament_tangle_detect.
        var tangleSupported = homeBit(19) == 1
        if let bit = funBit(9) { tangleSupported = bit }
        if let forced = profile("support_filament_tangle_detect")?.bool { tangleSupported = forced }
        var tangle = Entry(supported: tangleSupported, value: homeBit(20))
        if let on = cfgBits(23) { tangle.value = on }
        entries[.filamentTangle] = tangle

        // #19 nozzle clumping (on/off): home_flag 25 / fun 13; value home_flag 24, cfg 24.
        var blobSupported = homeBit(25) == 1
        if let bit = funBit(13) { blobSupported = bit }
        var blob = Entry(supported: blobSupported, value: homeBit(24))
        if let on = cfgBits(24) { blob.value = on }
        entries[.nozzleBlob] = blob
        // #20 nozzle clumping mode: fun2 bit 15, cfg bits 43-44.
        entries[.smartNozzleBlob] = Entry(supported: fun2Bit(15), value: cfgBits(43, 2))

        // #22/#23 open door detection: fun bit 12, cfg bits 20-21 (new protocol);
        // printers with the Safety Options dialog keep it there.
        let safetyDialog = model.map { Self.safetyOptionModels.contains($0) } ?? false
        entries[.doorCheck] = Entry(supported: newProtocol && funBit(12) == true && !safetyDialog,
                                    value: newProtocol ? cfgBits(20, 2) : nil)

        // #24 snapshot: cfg bits 38-39, 0 / 3 unsupported, 1 off, 2 on.
        if let raw = cfgBits(38, 2), raw == 1 || raw == 2 {
            entries[.snapshot] = Entry(supported: true, value: raw == 2 ? 1 : 0)
        }

        // #28 auto-record monitoring: shown when the camera exists (ipcam_dev, default yes);
        // ipcam.ipcam_record, then cfg bit 3 on the new protocol.
        let ipcam = tree["ipcam"]?.object
        var record = Entry(supported: ipcam?["ipcam_dev"]?.text.map { $0 == "1" } ?? true)
        if let text = ipcam?["ipcam_record"]?.text { record.value = text == "enable" ? 1 : 0 }
        if newProtocol, let on = cfgBits(3) { record.value = on }
        entries[.autoRecord] = record

        // Storage: sdcard, then home_flag bits 8-9, then aux bits 12-13 (new protocol).
        storageState = tree["sdcard"]?.bool == true ? 1 : 0
        if let home { storageState = Int((home >> 8) & 3) }
        if newProtocol, let aux = tree["aux"]?.nonemptyText, let state = Self.hexBits(aux, 12, 2) { storageState = Int(state) }

        isPrinting = snapshot.isPrintingJob
        stringingProneFilamentLoaded = Self.stringingProneLoaded(snapshot)
    }

    func isVisible(_ option: StudioPrintOption) -> Bool {
        switch option {
        case .plateMarker:
            if case .marker = buildPlateLayout { return true }
            return false
        case .plateType:
            if case let .typeAndAlign(type, _) = buildPlateLayout { return type }
            return false
        case .plateAlign:
            if case let .typeAndAlign(_, align) = buildPlateLayout { return align }
            return false
        case .nozzleBlob:
            return self[.nozzleBlob].supported && !self[.smartNozzleBlob].supported
        default:
            return self[option].supported
        }
    }

    /// The report shows this value (and this sensitivity, when one was sent).
    func reports(_ option: StudioPrintOption, value: Int, sensitivity: StudioDetectionSensitivity? = nil) -> Bool {
        let entry = self[option]
        return entry.value == value && (sensitivity == nil || entry.sensitivity == sensitivity)
    }

    static let aiDetections: [StudioPrintOption] = [.spaghetti, .pileup, .clump, .airPrint, .foreignObject, .displacement]
    var showsAIDetections: Bool { Self.aiDetections.contains(where: isVisible) }
    var hasVisibleOptions: Bool { StudioPrintOption.allCases.contains(where: isVisible) }

    /// MachineObject::any_loaded_filament_is_stringing_prone: the job mapping
    /// ((ams << 8) | slot, 0xFFFF unused) against each mounted nozzle's diameter.
    private static func stringingProneLoaded(_ snapshot: StudioPrinterSnapshot) -> Bool {
        let mapping = snapshot.reportTree["mapping"]?.array?.compactMap(\.unsigned).map { UInt16(truncatingIfNeeded: $0) } ?? []
        guard !mapping.isEmpty else { return false }
        var diameters = snapshot.extruders.compactMap(\.id).compactMap { snapshot.mountedNozzle(extruderID: $0)?.diameter }
        if diameters.isEmpty, snapshot.extruders.count <= 1 { diameters = snapshot.nozzles.compactMap(\.diameter) }
        diameters = diameters.filter { $0 > 0 }
        guard !diameters.isEmpty else { return false }
        return mapping.contains { value in
            guard value != 0xFFFF else { return false }
            let ams = Int(value >> 8), slot = Int(value & 0xFF)
            let tray = snapshot.tray(for: StudioFilamentSlot(amsID: ams, slotID: ams >= 128 ? 0 : slot))
            guard let filament = tray?.filamentID, !filament.isEmpty else { return false }
            return diameters.contains { isStringingProne(filament, nozzleDiameter: $0) }
        }
    }

    /// DeviceManager.cpp stringing-prone tables (firmware g_leak_pron_idx_*).
    static func isStringingProne(_ filamentID: String, nozzleDiameter: Double) -> Bool {
        guard !filamentID.isEmpty, nozzleDiameter >= 0.3 else { return false }
        if nozzleDiameter < 0.5 { return ["GFA11", "GFU90", "GFU00", "GFU02", "GFU98"].contains(filamentID) }
        return ["GFA11", "GFU00"].contains(filamentID)
    }

    /// A JSON integer (Bambu reads these with get<int>; strings do not count).
    private static func integer(_ value: PrinterJSON?) -> Int? {
        guard case let .number(text, isInteger)? = value, isInteger else { return nil }
        return Int(text)
    }

    /// Bits of a hex flag string of any length.
    static func hexBits(_ raw: String?, _ offset: Int, _ count: Int = 1) -> UInt64? {
        guard let raw, count > 0, count <= 64 else { return nil }
        var value: UInt64 = 0
        for index in 0..<count {
            guard let bit = StudioFlagBits.hex(raw, bit: offset + index) else { return nil }
            if bit { value |= UInt64(1) << UInt64(index) }
        }
        return value
    }
}

extension StudioPrinterSnapshot {
    /// Print Options values and visibility from this report.
    var printOptions: StudioPrintOptionsReport { StudioPrintOptionsReport(snapshot: self) }
}

// MARK: - Texts

/// Bambu Studio's wording (PrintOptionsDialog.cpp, CameraPopup.cpp). Where
/// Studio shows the same title for different settings, a short subtitle
/// tells them apart (spec 06 §1.6).
enum StudioPrintOptionsText {
    struct Texts: Equatable {
        let title: String
        var subtitle: String? = nil
        var caption: String? = nil
    }

    static let aiDetectionsTitle = "AI detections"
    static let aiDetectionsCaption = "The printer alerts you or pauses when it detects any of these problems."
    static let buildPlateTitle = "Build plate detection"
    static let buildPlateCaption = "Ensures the build plate type and placement are correct."
    static let sensitivityLabel = "Pause sensitivity"
    static let unavailableDuringTask = "Unavailable during the task"
    static let storageRequired = "Can't start this without storage."

    static func texts(_ option: StudioPrintOption, _ report: StudioPrintOptionsReport) -> Texts {
        switch option {
        case .aiMonitoring:
            return Texts(title: "Enable AI monitoring of printing")
        case .spaghetti:
            return Texts(title: "Spaghetti detection", caption: "Detects spaghetti failures (loose, scattered filament).")
        case .pileup:
            return Texts(title: "Purge chute pile-up detection", caption: "Monitors if the waste is piled up in the purge chute.")
        case .clump:
            return Texts(title: "Nozzle clumping detection", subtitle: "Camera",
                         caption: "Checks whether filament or other objects are clumping on the nozzle.")
        case .airPrint:
            return Texts(title: "Air printing detection", subtitle: "Camera",
                         caption: "Detects air printing caused by nozzle clogging or filament grinding.")
        case .foreignObject:
            return Texts(title: "Foreign object detection",
                         caption: "Checks for any objects on the build plate at the start of a print to avoid collisions.")
        case .displacement:
            return Texts(title: "Printed part displacement detection",
                         caption: "Monitors the printed part during printing and alerts immediately if it shifts or collapses.")
        case .plateMarker:
            if case .marker(detectType: 2) = report.buildPlateLayout {
                return Texts(title: "Build plate detection",
                             caption: "Identifies the type and position of the build plate on the heatbed. Pauses printing if a mismatch is detected.")
            }
            return Texts(title: "Enable detection of build plate position",
                         caption: "Pauses printing when build plate misalignment is detected.")
        case .plateType:
            return Texts(title: "Type detection",
                         caption: "Pauses printing when the detected build plate type does not match the selected one.")
        case .plateAlign:
            return Texts(title: "Alignment detection", caption: "Pauses printing when build plate misalignment is detected.")
        case .firstLayer:
            return Texts(title: "First layer inspection")
        case .purifyAir:
            return Texts(title: "Purify air at print end", caption: report.hasExhaustFan
                ? "Purifies the chamber air as the print finishes, based on the selected mode."
                : "Purifies the chamber air through internal circulation as each print finishes.")
        case .autoRecovery:
            return Texts(title: "Auto-recovery from step loss")
        case .storeSentFiles:
            return Texts(title: "Store sent files on external storage",
                         caption: "Saves files sent from Bambu Studio, Bambu Handy and MakerWorld to external storage.")
        case .promptSound:
            return Texts(title: "Enable notification sounds")
        case .filamentTangle:
            return Texts(title: "Filament tangle detection")
        case .nozzleBlob, .smartNozzleBlob:
            return Texts(title: "Nozzle clumping detection", subtitle: "Sensor",
                         caption: "Checks whether filament or other objects are clumping on the nozzle.")
        case .doorCheck:
            return Texts(title: "Open door detection", caption: "Choose the behavior when the door is opened during tasks.")
        case .snapshot:
            return Texts(title: "Print status snapshot",
                         caption: "Automatically capture and upload print photos, showing defects during printing and the final result for remote viewing.")
        case .autoRecord:
            return Texts(title: "Auto-record monitoring", caption: "The printer records a monitoring video of each print to its storage.")
        }
    }

    /// The description under the nozzle clumping mode (wire mode 0 off, 1 on, 2 auto).
    static func nozzleClumpingDescription(_ mode: Int?) -> String {
        switch mode {
        case 2: return "Automatically match the corresponding switch strategy for leak-prone filaments (disable blob detection) and regular filaments (enable blob detection)."
        case 1: return "Detect whether the nozzle is wrapped by filament or other foreign matter."
        case 0: return "After disabling, nozzle wrapping cannot be detected, which may lead to print failure or nozzle damage."
        default: return "Checks whether filament or other objects are clumping on the nozzle."
        }
    }
}

// MARK: - Sheet

/// Bambu Studio's Print Options dialog. Each change sends one command on
/// this iPad's own session and is never sent again automatically. The new
/// value is shown at once as pending, reports for it are ignored for Bambu's
/// hold window (3 s, 6 s for the snapshot), then the reported value is shown
/// again and a change the printer did not apply is pointed out.
struct StudioPrintOptionsSheet: View {
    @ObservedObject var device: StudioDeviceStore
    @Environment(\.dismiss) private var dismiss
    /// Optimistic values per option; `until` is nil while the command is waiting for its answer.
    @State private var held: [StudioPrintOption: Hold] = [:]
    @State private var sending: StudioPrintOption?
    @State private var failure: Notice?
    @State private var notice: Notice?
    @State private var confirmation: Confirmation?

    private struct Hold {
        let value: Int
        let sensitivity: StudioDetectionSensitivity?
        let token: UUID
        var until: Date?
    }
    private struct Notice {
        let option: StudioPrintOption
        let text: String
        /// For "not applied" / "not confirmed": the value that was sent. The
        /// text is shown only while the report still differs from it.
        var expected: (value: Int, sensitivity: StudioDetectionSensitivity?)? = nil

        func isSettled(by report: Report?) -> Bool {
            guard let expected, let report else { return false }
            return report.reports(option, value: expected.value, sensitivity: expected.sensitivity)
        }
    }
    private typealias Report = StudioPrintOptionsReport
    /// xcam / system / camera answers are not guaranteed (Studio never waits
    /// for them); a missing answer is settled by the next report.
    private static let replyTimeout: TimeInterval = 6

    private enum Confirmation: Identifiable {
        case snapshot, nozzleClumpingOn, doorOff
        var id: Self { self }
        var title: String {
            switch self {
            case .snapshot: return "Turn on print status snapshots?"
            case .nozzleClumpingOn: return "Turn on nozzle clumping detection?"
            case .doorOff: return "Turn off open door detection?"
            }
        }
        var message: String {
            switch self {
            case .snapshot:
                return "The printer will take photos of finished prints and upload them to the cloud. Turn on?"
            case .nozzleClumpingOn:
                return "This job uses a filament that strings easily. Clumping detection may lower print quality. Turn on?"
            case .doorOff:
                return "The printer won't notify you or pause when the door is opened during a task, so moving parts and hot surfaces stay reachable while it works."
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    if let status = statusNote {
                        Label(status, systemImage: "info.circle")
                            .studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(StudioColor.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                            .accessibilityIdentifier("options.status")
                    }
                    if let report = device.snapshot?.printOptions { content(report) }
                }
                .padding(StudioSpace.x20)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(StudioColor.window)
            .navigationTitle("Print options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    // Each change is sent as it is made; Done only closes, so it stays neutral.
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("options.close")
                }
            }
        }
        .tint(StudioColor.textPrimary)
        .presentationBackground(StudioColor.window)
        // A tall sheet: most of the options are in view at once.
        .frame(idealHeight: 820)
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .alert(confirmation?.title ?? "", isPresented: Binding(get: { confirmation != nil },
                                                               set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { kind in
            confirmationButtons(kind)
        } message: { kind in
            Text(kind.message)
        }
        .onChange(of: device.snapshot) { _, snapshot in
            // A later report showing the sent value settles the row's message.
            let report = snapshot?.printOptions
            if failure?.isSettled(by: report) == true { failure = nil }
            if notice?.isSettled(by: report) == true { notice = nil }
        }
    }

    private var statusNote: String? {
        if device.snapshot == nil { return "Waiting for the printer's report." }
        if !device.canSendControlCommands {
            return "Connect to the printer to change these settings."
        }
        return device.identityChangeBlock
    }

    // MARK: Layout

    @ViewBuilder private func content(_ report: Report) -> some View {
        if !report.hasVisibleOptions {
            Text("The printer hasn't reported any print options that can be changed here.")
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("options.empty")
        }
        // Bambu shows the legacy AI monitoring row above the AI Detections header.
        if report.isVisible(.aiMonitoring) {
            card(nil, id: "options.section.aiMonitoring") { optionRow(.aiMonitoring, report) }
        }
        if report.showsAIDetections {
            card(StudioPrintOptionsText.aiDetectionsTitle, caption: StudioPrintOptionsText.aiDetectionsCaption,
                 id: "options.section.ai") {
                rows(visible(Report.aiDetections, report), report)
            }
        }
        buildPlateCard(report)
        let printing = visible([.firstLayer, .autoRecovery, .smartNozzleBlob, .nozzleBlob, .filamentTangle, .promptSound], report)
        if !printing.isEmpty {
            card("Printing", id: "options.section.printing") { rows(printing, report) }
        }
        let chamber = visible([.purifyAir, .doorCheck], report)
        if !chamber.isEmpty {
            card("Chamber and door", id: "options.section.chamber") { rows(chamber, report) }
        }
        let storage = visible([.storeSentFiles, .snapshot, .autoRecord], report)
        if !storage.isEmpty {
            card("Storage and camera", id: "options.section.storage") { rows(storage, report) }
        }
    }

    @ViewBuilder private func buildPlateCard(_ report: Report) -> some View {
        switch report.buildPlateLayout {
        case .hidden:
            EmptyView()
        case .marker:
            card(nil, id: "options.section.buildPlate") { optionRow(.plateMarker, report) }
        case .typeAndAlign:
            card(StudioPrintOptionsText.buildPlateTitle, caption: StudioPrintOptionsText.buildPlateCaption,
                 id: "options.section.buildPlate") {
                rows(visible([.plateType, .plateAlign], report), report)
            }
        }
    }

    private func visible(_ options: [StudioPrintOption], _ report: Report) -> [StudioPrintOption] {
        options.filter(report.isVisible)
    }

    private func card<Content: View>(_ title: String?, caption: String? = nil, id: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if let title {
                Text(title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
            }
            if let caption {
                Text(caption).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
        .padding(StudioSpace.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private func rows(_ options: [StudioPrintOption], _ report: Report) -> some View {
        ForEach(Array(options.enumerated()), id: \.element) { index, option in
            if index > 0 { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
            optionRow(option, report)
        }
    }

    @ViewBuilder private func optionRow(_ option: StudioPrintOption, _ report: Report) -> some View {
        switch option {
        case .aiMonitoring, .spaghetti, .pileup, .clump, .airPrint: detectionRow(option, report)
        case .purifyAir: modeRow(.purifyAir, report, modes: [(1, "Internal circulation"), (2, "Exhaust")],
                                 showsModes: report.hasExhaustFan)
        case .doorCheck: modeRow(.doorCheck, report, modes: [(1, "Notification"), (2, "Pause printing")], showsModes: true)
        case .smartNozzleBlob: nozzleClumpingRow(report)
        default: toggleRow(option, report)
        }
    }

    // MARK: Rows

    private func toggleRow(_ option: StudioPrintOption, _ report: Report) -> some View {
        let texts = StudioPrintOptionsText.texts(option, report)
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            toggle(option, report, texts)
            caption(texts.caption, option)
            if option == .snapshot {
                Text("Needs the cloud. Off in LAN Only Mode.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(option.accessibilityID + ".cloud")
            }
            statusLines(option, report)
        }
    }

    private func detectionRow(_ option: StudioPrintOption, _ report: Report) -> some View {
        let texts = StudioPrintOptionsText.texts(option, report)
        let shown = displayed(option, report)
        let levels: [(value: StudioDetectionSensitivity?, label: String)] =
            (shown.sensitivity == nil ? [(value: nil, label: "Not reported")] : []) +
            StudioDetectionSensitivity.allCases.map { (value: .some($0), label: $0.title) }
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            toggle(option, report, texts)
            caption(texts.caption, option)
            if !StudioPhoneLaunch.isPhone || shown.value != 0 || shown.sensitivity == nil {
                StudioMenuValue(StudioPrintOptionsText.sensitivityLabel, selection: Binding<StudioDetectionSensitivity?>(
                    get: { shown.sensitivity },
                    set: { level in if let level { changeSensitivity(option, to: level, report: report) } }),
                    options: levels, identifier: option.accessibilityID + ".sensitivity")
                .disabled(!canPickSensitivity(option, report))
            }
            statusLines(option, report)
        }
    }

    /// Purify air (Internal Circulation / Exhaust) and open door detection
    /// (Notification / Pause printing): a switch plus a two-way mode.
    private func modeRow(_ option: StudioPrintOption, _ report: Report, modes: [(value: Int, title: String)],
                         showsModes: Bool) -> some View {
        let texts = StudioPrintOptionsText.texts(option, report)
        let shown = displayed(option, report)
        let selected = shown.value.flatMap { value in modes.contains { $0.value == value } ? value : nil }
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            toggle(option, report, texts)
            caption(texts.caption, option)
            if showsModes {
                // No segment is lit while the mode is unreported (-1 matches none).
                StudioSegmented(texts.title, selection: Binding<Int>(
                    get: { selected ?? -1 },
                    set: { mode in changeMode(option, to: mode, report: report) }),
                    options: modes.map { (value: $0.value, label: $0.title) },
                    identifierPrefix: option.accessibilityID + ".mode")
                .disabled(!canToggle(option, report) || (shown.value ?? 0) == 0)
                .accessibilityIdentifier(option.accessibilityID + ".mode")
            }
            if option == .purifyAir, report.isPrinting {
                Text(StudioPrintOptionsText.unavailableDuringTask)
                    .studioFont(.caption).foregroundStyle(StudioColor.warning)
                    .accessibilityIdentifier(option.accessibilityID + ".locked")
            }
            statusLines(option, report)
        }
    }

    private func nozzleClumpingRow(_ report: Report) -> some View {
        let option = StudioPrintOption.smartNozzleBlob
        let texts = StudioPrintOptionsText.texts(option, report)
        let shown = displayed(option, report)
        let mode = shown.value.flatMap { (0...2).contains($0) ? $0 : nil }
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            title(texts)
            Text(StudioPrintOptionsText.nozzleClumpingDescription(mode))
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(option.accessibilityID + ".tip")
            // Bambu's order: Auto, On, Off (wire 2, 1, 0). -1 (unreported) lights none.
            StudioSegmented(texts.title, selection: Binding<Int>(
                get: { mode ?? -1 },
                set: { value in changeNozzleClumping(to: value, report: report) }),
                options: [(value: 2, label: "Auto"), (value: 1, label: "On"), (value: 0, label: "Off")],
                identifierPrefix: option.accessibilityID)
            .disabled(!canSend || shown.value == nil)
            .accessibilityIdentifier(option.accessibilityID)
            statusLines(option, report, showsUnknown: true)
        }
    }

    /// A reported value gets its switch; an unreported one shows "Not reported"
    /// in the switch's place, never a guessed Off.
    @ViewBuilder private func toggle(_ option: StudioPrintOption, _ report: Report, _ texts: StudioPrintOptionsText.Texts) -> some View {
        if let isOn = displayed(option, report).value.map({ $0 != 0 }) {
            Toggle(isOn: Binding(get: { isOn }, set: { requestToggle(option, to: $0, report: report) })) {
                title(texts)
            }
            .tint(StudioColor.accent)
            .frame(minHeight: StudioSize.minimumTarget)
            .disabled(!canToggle(option, report))
            .accessibilityIdentifier(option.accessibilityID)
        } else {
            HStack(spacing: StudioSpace.x8) {
                title(texts)
                Spacer(minLength: StudioSpace.x8)
                Text("Not reported")
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier(option.accessibilityID + ".unknown")
            }
            .frame(minHeight: StudioSize.minimumTarget)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(option.accessibilityID)
        }
    }

    private func title(_ texts: StudioPrintOptionsText.Texts) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x2) {
            Text(texts.title).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
            if let subtitle = texts.subtitle {
                Text(subtitle).studioFont(.badge).foregroundStyle(StudioColor.textTertiary)
            }
        }
    }

    @ViewBuilder private func caption(_ text: String?, _ option: StudioPrintOption) -> some View {
        if let text {
            Text(text)
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(option.accessibilityID + ".tip")
        }
    }

    /// `showsUnknown`: rows without a switch say "Not reported" here (a switch row shows it in place).
    @ViewBuilder private func statusLines(_ option: StudioPrintOption, _ report: Report, showsUnknown: Bool = false) -> some View {
        let id = option.accessibilityID
        if showsUnknown, displayed(option, report).value == nil {
            Text("Not reported")
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .accessibilityIdentifier(id + ".unknown")
        }
        // A change that is on its way says nothing: the control already shows it. Only a failure gets a line.
        if let failure, failure.option == option, !failure.isSettled(by: report) {
            Label(failure.text, systemImage: "exclamationmark.triangle.fill")
                .studioFont(.caption).foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(id + ".error")
        }
        if let notice, notice.option == option, !notice.isSettled(by: report) {
            Label(notice.text, systemImage: "info.circle")
                .studioFont(.caption).foregroundStyle(StudioColor.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(id + ".notice")
        }
    }

    @ViewBuilder private func confirmationButtons(_ kind: Confirmation) -> some View {
        switch kind {
        case .snapshot:
            Button("Confirm") { send(.snapshot, value: 1) }
            Button("Cancel", role: .cancel) {}
        case .nozzleClumpingOn:
            // Bambu makes Cancel the default for this in-print change.
            Button("Cancel", role: .cancel) {}
            Button("Confirm") { send(.smartNozzleBlob, value: 1) }
        case .doorOff:
            Button("Turn off", role: .destructive) { send(.doorCheck, value: 0) }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Values

    /// The value to show: the optimistic one while it is held, else the report.
    private func displayed(_ option: StudioPrintOption, _ report: Report)
        -> (value: Int?, sensitivity: StudioDetectionSensitivity?) {
        let reported = report[option]
        guard let hold = held[option], hold.until.map({ $0 > Date() }) ?? true else {
            return (reported.value, reported.sensitivity)
        }
        return (hold.value, hold.sensitivity ?? reported.sensitivity)
    }

    private var canSend: Bool {
        device.snapshot != nil && device.canSendControlCommands && device.identityChangeBlock == nil && device.controlCommandInFlight == nil
    }

    /// An unreported value (or sensitivity) is never guessed; purify air is
    /// locked while a task runs, as in Bambu Studio.
    private func canToggle(_ option: StudioPrintOption, _ report: Report) -> Bool {
        let shown = displayed(option, report)
        guard canSend, shown.value != nil else { return false }
        if option.hasSensitivity, shown.sensitivity == nil { return false }
        if option == .purifyAir, report.isPrinting { return false }
        return true
    }

    /// Bambu enables the sensitivity only while the detector is on; an
    /// unreported sensitivity can be chosen first so the switch can be used.
    private func canPickSensitivity(_ option: StudioPrintOption, _ report: Report) -> Bool {
        let shown = displayed(option, report)
        guard canSend, let value = shown.value else { return false }
        return value != 0 || shown.sensitivity == nil
    }

    // MARK: Changes

    private func requestToggle(_ option: StudioPrintOption, to isOn: Bool, report: Report) {
        guard canToggle(option, report) else { return }
        let shown = displayed(option, report)
        guard let current = shown.value, (current != 0) != isOn else { return }
        failure = nil
        notice = nil
        switch option {
        case .snapshot where isOn:
            confirmation = .snapshot
        case .doorCheck where !isOn:
            confirmation = .doorOff
        case .autoRecord where isOn && report.storageState != 1:
            failure = Notice(option: option, text: StudioPrintOptionsText.storageRequired)
        default:
            // Purify air and door detection turn on in their first mode
            // (Internal Circulation / Notification), as Bambu Studio does.
            send(option, value: isOn ? 1 : 0, sensitivity: option.hasSensitivity ? shown.sensitivity : nil)
        }
    }

    private func changeSensitivity(_ option: StudioPrintOption, to level: StudioDetectionSensitivity, report: Report) {
        let shown = displayed(option, report)
        guard canPickSensitivity(option, report), let value = shown.value, shown.sensitivity != level else { return }
        failure = nil
        notice = nil
        send(option, value: value, sensitivity: level)
    }

    private func changeMode(_ option: StudioPrintOption, to mode: Int, report: Report) {
        guard canToggle(option, report), let current = displayed(option, report).value,
              current != 0, current != mode else { return }
        failure = nil
        notice = nil
        send(option, value: mode)
    }

    private func changeNozzleClumping(to mode: Int, report: Report) {
        guard canSend, let current = displayed(.smartNozzleBlob, report).value, current != mode else { return }
        failure = nil
        notice = nil
        if mode == 1, current == 2, report.isPrinting, report.stringingProneFilamentLoaded {
            confirmation = .nozzleClumpingOn
            return
        }
        send(.smartNozzleBlob, value: mode)
    }

    /// One command. Errors stay on the row; nothing is retried. After the
    /// hold the report decides what is shown.
    private func send(_ option: StudioPrintOption, value: Int, sensitivity: StudioDetectionSensitivity? = nil) {
        guard canSend, StudioPrintOptionsCommand.request(option, value: value, sensitivity: sensitivity) != nil else { return }
        let token = UUID()
        held[option] = Hold(value: value, sensitivity: sensitivity, token: token, until: nil)
        failure = nil
        notice = nil
        sending = option
        Task {
            guard let request = StudioPrintOptionsCommand.request(option, value: value, sensitivity: sensitivity) else { return }
            var unconfirmed = false
            do {
                _ = try await device.sendControlCommand(request.fields, envelope: request.envelope, timeout: Self.replyTimeout)
            } catch StudioFilamentCommandError.unconfirmed {
                // No answer: the report settles it after the hold.
                unconfirmed = true
            } catch StudioFilamentCommandError.receivedUnconfirmed {
                // QoS 1: the printer got it but didn't answer; the report settles it.
                unconfirmed = true
            } catch {
                if sending == option { sending = nil }
                release(option, token: token)
                failure = Notice(option: option, text: Self.message(for: error))
                return
            }
            if sending == option { sending = nil }
            let hold = option.holdSeconds
            if held[option]?.token == token { held[option]?.until = Date().addingTimeInterval(hold) }
            try? await Task.sleep(for: .seconds(hold))
            // A newer change owns this option now.
            guard held[option]?.token == token else { return }
            release(option, token: token)
            guard let report = device.snapshot?.printOptions,
                  !report.reports(option, value: value, sensitivity: sensitivity) else { return }
            let expected = (value: value, sensitivity: sensitivity)
            if unconfirmed {
                failure = Notice(option: option, text: StudioFilamentCommandError.unconfirmed.errorDescription ?? "",
                                 expected: expected)
            } else if device.statusIsFresh {
                notice = Notice(option: option, text: "The printer didn't change this setting. Check the printer, then try again.",
                                expected: expected)
            }
        }
    }

    private func release(_ option: StudioPrintOption, token: UUID) {
        if held[option]?.token == token { held[option] = nil }
    }

    private static func message(for error: Error) -> String {
        if let error = error as? StudioFilamentCommandError, error == .busy {
            return "Another command is still waiting for the printer. Try again in a moment."
        }
        return error.localizedDescription
    }
}

// MARK: - Test printer

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's commands; false = not handled.
    /// Each command changes the simulated report where an H2C reports that
    /// setting, then publishes it. print_option with auto_switch_filament is
    /// the filament fixture's (AMS auto-refill).
    static let printOptionsFixture: FeatureHandler = { fixture, envelope, name, fields, reply in
        let route = envelope + "." + name
        guard StudioPrintOptionsCommand.routes.contains(route),
              !(route == "print.print_option" && fields["auto_switch_filament"] != nil) else { return false }
        var report = fixture.report
        StudioFilamentUIFixture.seedPrintOptions(&report)
        guard StudioFilamentUIFixture.applyPrintOption(route, fields, to: &report, reply: &reply) else { return false }
        fixture.report = report
        fixture.publish()
        return true
    }

    /// The fields an H2C with every Print Options capability reports, added
    /// once (when the report has no xcam yet): AI detectors (fun 42-45), door
    /// check (fun 12), plate alignment / purify / FOD / displacement / nozzle
    /// clumping mode (fun2 2, 4, 13, 14, 15), their values in cfg and
    /// xcam.cfg, and the camera. Bits the filament fixture uses are kept.
    static func seedPrintOptions(_ report: inout [String: Any]) {
        guard report["xcam"] == nil else { return }
        for bit in [12, 42, 43, 44, 45] { setHexBits(&report, "fun", offset: bit, to: 1) }
        for bit in [2, 4, 13, 14, 15] { setHexBits(&report, "fun2", offset: bit, to: 1) }
        setHexBits(&report, "cfg", offset: 3, to: 1)              // auto-record on
        setHexBits(&report, "cfg", offset: 16, to: 1)             // auto-recovery on
        setHexBits(&report, "cfg", offset: 19, to: 0)             // store sent files off
        setHexBits(&report, "cfg", offset: 20, count: 2, to: 2)   // door: pause printing
        setHexBits(&report, "cfg", offset: 36, count: 2, to: 1)   // purify: internal circulation
        setHexBits(&report, "cfg", offset: 38, count: 2, to: 1)   // snapshot supported, off
        setHexBits(&report, "cfg", offset: 43, count: 2, to: 2)   // nozzle clumping: auto
        // Spaghetti on (medium), pile-up on (high), clumping off (low),
        // air printing on (medium), alignment on, foreign objects on, displacement off.
        let xcamCfg = (1 << 7) | (1 << 8) | (1 << 10) | (2 << 11) | (1 << 16) | (1 << 17) | (1 << 20) | (1 << 21)
        report["xcam"] = ["cfg": xcamCfg, "buildplate_marker_detector": true] as [String: Any]
        var ipcam = report["ipcam"] as? [String: Any] ?? [:]
        if ipcam["ipcam_dev"] == nil { ipcam["ipcam_dev"] = "1" }
        if ipcam["ipcam_record"] == nil { ipcam["ipcam_record"] = "enable" }
        report["ipcam"] = ipcam
    }

    private static func applyPrintOption(_ route: String, _ fields: [String: Any], to report: inout [String: Any],
                                         reply: inout [String: Any]) -> Bool {
        switch route {
        case "xcam.xcam_control_set":
            guard let module = fields["module_name"] as? String, let enabled = fields["control"] as? Bool else {
                reply["result"] = "fail"; return true
            }
            let level = (fields["halt_print_sensitivity"] as? String).flatMap(StudioDetectionSensitivity.init(rawValue:))
            var xcam = report["xcam"] as? [String: Any] ?? [:]
            let bits: [String: (value: Int, sensitivity: Int?)] = [
                "spaghetti_detector": (7, 8), "pileup_detector": (10, 11), "clump_detector": (13, 14),
                "airprint_detector": (16, 17), "plate_offset_switch": (20, nil), "fod_check": (21, nil),
                "model_movement_check": (22, nil),
            ]
            if let field = bits[module] {
                var cfg = UInt64(xcam["cfg"] as? Int ?? 0)
                cfg = setting(cfg, offset: field.value, count: 1, to: enabled ? 1 : 0)
                if let offset = field.sensitivity, let level { cfg = setting(cfg, offset: offset, count: 2, to: level.xcamCode) }
                xcam["cfg"] = Int(cfg)
            } else if ["buildplate_marker_detector", "first_layer_inspector", "printing_monitor"].contains(module) {
                xcam[module] = enabled
                if module == "printing_monitor", let level { xcam["halt_print_sensitivity"] = level.rawValue }
            } else {
                reply["result"] = "fail"; return true
            }
            report["xcam"] = xcam
            reply["module_name"] = module
            reply["control"] = enabled
        case "print.print_option":
            var known = false
            let flags: [(key: String, bit: Int)] = [("auto_recovery", 16), ("sound_enable", 22),
                                                    ("filament_tangle_detect", 23), ("nozzle_blob_detect", 24)]
            for flag in flags {
                guard let enabled = fields[flag.key] as? Bool else { continue }
                setHexBits(&report, "cfg", offset: flag.bit, to: enabled ? 1 : 0); known = true
            }
            if let mode = fields["nozzle_blob_detect_v2"] as? Int, (0...2).contains(mode) {
                setHexBits(&report, "cfg", offset: 43, count: 2, to: UInt64(mode)); known = true
            }
            if let mode = fields["air_purification"] as? Int, (0...2).contains(mode) {
                setHexBits(&report, "cfg", offset: 36, count: 2, to: UInt64(mode)); known = true
            }
            return known
        case "system.set_door_stat":
            guard let mode = fields["config"] as? Int, (0...2).contains(mode) else { reply["result"] = "fail"; return true }
            setHexBits(&report, "cfg", offset: 20, count: 2, to: UInt64(mode))
        case "system.print_cache_set":
            guard let enabled = fields["config"] as? Bool else { reply["result"] = "fail"; return true }
            setHexBits(&report, "cfg", offset: 19, to: enabled ? 1 : 0)
        case "camera.ipcam_cap_pic_set":
            guard let control = fields["control"] as? String, ["enable", "disable"].contains(control) else {
                reply["result"] = "fail"; return true
            }
            setHexBits(&report, "cfg", offset: 38, count: 2, to: control == "enable" ? 2 : 1)
            reply["control"] = control
        case "camera.ipcam_record_set":
            guard let control = fields["control"] as? String, ["enable", "disable"].contains(control) else {
                reply["result"] = "fail"; return true
            }
            setHexBits(&report, "cfg", offset: 3, to: control == "enable" ? 1 : 0)
            var ipcam = report["ipcam"] as? [String: Any] ?? [:]
            ipcam["ipcam_record"] = control
            report["ipcam"] = ipcam
            reply["control"] = control
        default:
            return false
        }
        return true
    }

    private static func setHexBits(_ report: inout [String: Any], _ key: String, offset: Int, count: Int = 1, to value: UInt64) {
        let raw = UInt64(report[key] as? String ?? "0", radix: 16) ?? 0
        report[key] = String(setting(raw, offset: offset, count: count, to: value), radix: 16)
    }

    private static func setting(_ raw: UInt64, offset: Int, count: Int, to value: UInt64) -> UInt64 {
        let mask = ((UInt64(1) << UInt64(count)) - 1) << UInt64(offset)
        return (raw & ~mask) | ((value << UInt64(offset)) & mask)
    }
}
#endif
