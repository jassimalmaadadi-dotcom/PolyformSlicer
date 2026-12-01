import Foundation

// AMS and filament setup, as Bambu Studio's Device page does it (pinned
// source 47a13eeb: AMSMaterialsSetting, AMSSetting, AMSDryControl,
// StatusPanel load/unload, DevFilaSystem, DevExtruderSystem, DevCalib).
// Pure values and the exact MQTT command fields; sending is the store's job.

/// One filament slot as the printer addresses it.
struct StudioFilamentSlot: Hashable, Sendable, Identifiable {
    /// 0...3 AMS / AMS 2 Pro, 128...135 AMS HT, 255 / 254 external spool (right / left).
    let amsID: Int
    /// 0...3; always 0 for AMS HT and external spools.
    let slotID: Int

    var id: String { "\(amsID):\(slotID)" }
    var isExternal: Bool { amsID == 255 || amsID == 254 }
    var isHT: Bool { (128...135).contains(amsID) }
    /// DevFilaSystem::GetTrayIndexMap: the global tray index that
    /// extrusion_cali_* and ams_change_filament's "target" use.
    var trayIndex: Int { isExternal || isHT ? amsID : amsID * 4 + slotID }
    /// ams_filament_setting's tray_id. Bambu Studio sends 254 for both
    /// external spools (DeviceManager.cpp command_ams_filament_settings).
    var settingTrayID: Int { isExternal ? 254 : slotID }
    /// The extruder an external spool feeds (255 right = 0, 254 left = 1).
    var externalExtruderID: Int? { amsID == 255 ? 0 : (amsID == 254 ? 1 : nil) }

    /// A1...D4, HT-A..., Ext-R / Ext-L (Ext when there is only one).
    func name(externalCount: Int = 2) -> String {
        if isExternal { return externalCount > 1 ? (amsID == 255 ? "Ext-R" : "Ext-L") : "Ext" }
        if isHT { return "HT-" + String(UnicodeScalar(65 + amsID - 128)!) }
        return String(UnicodeScalar(65 + amsID)!) + String(slotID + 1)
    }

    /// The name people read: "Left spool" / "Right spool" ("External spool" when
    /// there is only one), else the slot address. `name()` stays the identifier.
    func displayName(externalCount: Int = 2) -> String {
        guard isExternal else { return name(externalCount: externalCount) }
        if externalCount <= 1 { return "External spool" }
        return amsID == 255 ? "Right spool" : "Left spool"
    }

    init(amsID: Int, slotID: Int) { self.amsID = amsID; self.slotID = slotID }

    init?(unit: StudioPrinterAMS, tray: StudioPrinterTray) {
        guard let ams = unit.id.flatMap(Int.init), let slot = tray.id.flatMap(Int.init) else { return nil }
        if (0..<4).contains(ams), (0..<4).contains(slot) { self.init(amsID: ams, slotID: slot) }
        else if (128...135).contains(ams), slot == 0 { self.init(amsID: ams, slotID: 0) }
        else { return nil }
    }

    init?(external tray: StudioPrinterTray) {
        switch tray.externalPhysicalExtruderID {
        case 0: self.init(amsID: 255, slotID: 0)
        case 1: self.init(amsID: 254, slotID: 0)
        default: return nil
        }
    }
}

/// Bambu's filament-change steps (DevDefs.h DevFilamentStep; FilamentLoad.cpp names).
enum StudioFilamentStep {
    static func name(_ code: Int) -> String? {
        switch code {
        case 2: return "Heat the nozzle"
        case 3: return "Cut filament"
        case 4: return "Pull back current filament"
        case 5: return "Push new filament into extruder"
        case 6: return "Grab new filament"
        case 7: return "Purge old filament"
        case 8: return "Check filament location"
        case 9: return "Switch extruder"
        case 10: return "Switch hotend"
        case 11: return "Wait for AMS cooling"
        case 12: return "Switch current filament at Filament Track Switch"
        case 13: return "Pull back current filament at Filament Track Switch"
        case 14: return "Switch track at Filament Track Switch"
        default: return nil
        }
    }
    /// FilamentLoad.cpp default lists when the printer sends no "cfs".
    static func defaultSteps(loading: Bool, external: Bool, filamentInExtruder: Bool) -> [Int] {
        if !loading { return [2, 3, 4] }
        if external { return [2, 5, 6, 7] }
        return filamentInExtruder ? [2, 3, 4, 5, 7] : [2, 5, 7]
    }
}

/// What a printer error asks the owner to do during a filament change.
enum StudioFilamentPrompt: Equatable {
    /// "Filament extruded, continue" (ams_control done) / "Not extruded yet, retry" (resume).
    case confirmExtruded(extruderID: Int)
    /// Feed filament into the extruder's PTFE tube, then "Finished, continue" (resume).
    case feedExternal(extruderID: Int)
}

/// Reasons Bambu's AMS Dryness Control gives for "Unable to dry temporarily".
enum StudioDryingBlock {
    /// Preserve Bambu's display priority: one primary reason, power, then the rest.
    static func messages(_ reasons: [Int]?) -> [String]? {
        guard let reasons, !reasons.isEmpty, reasons != [6] else { return nil }
        var codes = [6, 0, 2, 3, 10].first(where: reasons.contains).map { [$0] } ?? []
        if reasons.contains(1) { codes.append(1) }
        codes += reasons.filter { [8, 5, 4, 7, 9].contains($0) }
        if let unknown = reasons.first(where: { !(0...10).contains($0) }) { codes.append(unknown) }
        var seen = Set<String>()
        return codes.map(text).filter { seen.insert($0).inserted }
    }

    static func text(_ code: Int) -> String {
        switch code {
        case 0, 6: return "A task is in progress."
        case 1: return "Insufficient power: too many AMS units are drying at once."
        case 2: return "The AMS is busy."
        case 3: return "Filament is in the AMS outlet. Unload it first."
        case 4: return "Another drying process is starting. Wait a few seconds."
        case 5: return "Drying is not available in 2D mode."
        case 7: return "The printer is updating."
        case 8: return "Insufficient power. Plug in the AMS power adapter."
        case 9: return "The printer is blocking a new drying cycle."
        case 10: return "Filament is in the AMS outlet. Unload it manually."
        default: return "The printer is blocking drying. Check the printer screen for details."
        }
    }
}

extension StudioPrinterAMS {
    var dryingControlState: StudioDeviceControlModels.DryingState? {
        if let dryingState { return .init(rawValue: dryingState) }
        // Legacy reports can supply minutes without an explicit phase.
        return (remainingDryMinutes ?? 0) > 0 ? .drying : .off
    }
}

enum StudioAMSDryingAction: Equatable, Sendable {
    case start, stop, unload

    init?(fields: [String: Any], amsID: Int) {
        guard fields["ams_id"] as? Int == amsID else { return nil }
        switch (fields["command"] as? String, fields["mode"] as? Int) {
        case ("ams_filament_drying", 1): self = .start
        case ("ams_filament_drying", 0): self = .stop
        case ("ams_change_filament", nil) where fields["target"] as? Int == 255 && fields["slot_id"] as? Int == 255:
            self = .unload
        default: return nil
        }
    }

    var reportTimeoutMessage: String {
        switch self {
        case .start: return "Sent, but drying isn't reported yet. Check the AMS before trying again."
        case .stop: return "The printer accepted the command but still reports drying. Check the AMS before trying again."
        case .unload: return "The printer accepted the unload. Check the AMS outlet before trying again."
        }
    }
}

enum StudioAMSDryingCommandState: Equatable, Sendable {
    case sending(StudioAMSDryingAction)
    case awaitingReport(StudioAMSDryingAction)
    case unconfirmed(StudioAMSDryingAction, String)
    case failed(StudioAMSDryingAction, String)

    var blocksSend: Bool {
        if case .failed = self { return false }
        return true
    }

    var message: String? {
        switch self {
        case .sending, .awaitingReport: return nil
        case .unconfirmed(_, let message), .failed(_, let message): return message
        }
    }
}

extension StudioPrinterSnapshot {
    // Capability and state bits (DeviceManager.cpp parse_json; DevExtruderSystem).
    private func flag(_ key: String, bit: Int, hex: Bool) -> Bool? {
        guard let raw = reportedFlags[key] else { return nil }
        if !hex { return UInt64(raw).map { ($0 >> UInt64(bit)) & 1 == 1 } }
        return StudioFlagBits.hex(raw, bit: bit)
    }
    /// fun2 bit 5: the AMS supports remote drying (AMS Dryness Control).
    var supportsRemoteDrying: Bool { flag("fun2", bit: 5, hex: true) == true }
    /// fun2 bit 6: hide "Update remaining capacity".
    var hidesRemainingSetting: Bool { flag("fun2", bit: 6, hex: true) == true }
    /// fun2 bit 23: ams_filament_setting may carry cols / ctype.
    var supportsMultiColorSetting: Bool { flag("fun2", bit: 23, hex: true) == true }
    /// Desktop only offers distinct user filament identities when the printer
    /// reports support (parse_home_flag bit 22, or new-protocol fun bit 11).
    var supportsUserFilamentPresets: Bool { StudioFilamentPresetSupport.reported(in: reportedFlags) }
    /// flag3 bit 3: slot information may be edited while printing.
    var allowsSlotEditWhilePrinting: Bool { flag("flag3", bit: 3, hex: false) == true }
    /// flag3 bit 13, or the H2C printer profile (support_ams_filament_change_abort).
    var supportsFilamentChangeAbort: Bool {
        flag("flag3", bit: 13, hex: false) == true || ["O1C", "O1C2", "O1C2-V2"].contains(printerModel ?? "")
    }
    /// The new protocol: cfg/fun/aux/stat present (check_enable_np).
    var usesNewProtocol: Bool { ["cfg", "fun", "aux", "stat"].allSatisfy { reportedFlags[$0] != nil } }

    /// job_attr bits 4...7 above 1 (laser/cut work): Bambu only resumes on the printer.
    var resumeBlockedOnPrinter: Bool { jobAttribute.map { ($0 >> 4) & 0xF > 1 } ?? false }
    static let resumeOnPrinterText = "To keep you safe, this kind of task can only be resumed on the printer."
    /// aux bit 29: a Filament Track Switch is installed (DevFilaSwitch).
    var hasFilamentTrackSwitch: Bool { flag("aux", bit: 29, hex: true) == true }

    /// DevFilaSystem info bits: binding 14 means switch; port 0=B, 1=A.
    func trackSwitchPort(_ unit: StudioPrinterAMS) -> Int? {
        guard hasFilamentTrackSwitch, let raw = unit.rawInfo.flatMap({ UInt64($0, radix: 16) }),
              (raw >> 8) & 15 == 14, [UInt64(0), 1].contains((raw >> 24) & 15) else { return nil }
        return Int((raw >> 24) & 15)
    }

    var trackSwitchSetupBlock: String? {
        guard hasFilamentTrackSwitch else { return nil }
        guard let report = filamentTrackSwitch, let state = report.calibrationState else {
            return "Waiting for the Filament Track Switch status."
        }
        guard state == 0 else { return "Finish Filament Track Switch setup on the printer before loading or unloading." }
        let units = ams.filter { $0.isPresent != false }
        guard amsReported, !units.isEmpty, units.allSatisfy({ trackSwitchPort($0) != nil }),
              let outputs = report.outputs, Set(outputs) == Set([0, 1]),
              extruder(0) != nil, extruder(1) != nil else {
            return "Set up the Filament Track Switch on the printer, then refresh its status."
        }
        return nil
    }

    /// Only topology, not changing temperatures/progress. A displayed destination
    /// choice must be reopened if the switch or AMS connections change.
    var trackSwitchRoutingKey: String {
        let units = ams.map { "\($0.id ?? "?"):\(trackSwitchPort($0).map(String.init) ?? "?"):\($0.isPresent == false)" }.sorted()
        return "\(hasFilamentTrackSwitch)|\(filamentTrackSwitch?.calibrationState ?? -1)|\(filamentTrackSwitch?.outputs ?? [])|" + units.joined(separator: ";")
    }

    /// The hotend mounted on a physical extruder (0 right, 1 left), from device.nozzle.
    func mountedNozzle(extruderID: Int) -> StudioPrinterNozzle? {
        nozzles.first { $0.location == "extruder" && $0.position == extruderID }
    }
    /// AMSMaterialsSetting's "nozzle flow is not set" condition for the slot's extruder.
    func nozzleFlowUnset(for slot: StudioFilamentSlot) -> Bool {
        guard let extruder = extruderID(for: slot) else { return false }
        return mountedNozzle(extruderID: extruder)?.flowName == nil
    }

    /// A printer error that asks the owner to act on a filament change
    /// (hms_action_31B: 07FF8007/07FE8007 [7, 8]; 07FFC006/07FEC006 [9]).
    var filamentChangePrompt: StudioFilamentPrompt? {
        guard let error = printError.map({ UInt32(truncatingIfNeeded: $0) }) else { return nil }
        let extruder: Int
        switch error >> 16 { case 0x07FF: extruder = 0; case 0x07FE: extruder = 1; default: return nil }
        switch error & 0xFFFF {
        case 0x8007: return .confirmExtruded(extruderID: extruder)
        case 0xC006: return .feedExternal(extruderID: extruder)
        default: return nil
        }
    }

    var amsMainStatus: Int? { amsStatus.map { ($0 >> 8) & 0xFF } }
    var amsSubStatus: Int? { amsStatus.map { $0 & 0xFF } }
    var extruderSwitchState: Int? { extruderState.map { Int(($0 >> 12) & 7) } }
    var loadingExtruderID: Int? { extruderState.map { Int(($0 >> 15) & 0xF) } }
    /// StatusPanel::update_filament_loading_panel's "loading" test.
    var isChangingFilament: Bool {
        if usesNewProtocol, amsMainStatus != 7, let state = extruderState { return (state >> 19) & 1 == 1 }
        return amsMainStatus == 1
    }
    var isPrintingJob: Bool { ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(state ?? "") }
    var isPaused: Bool { state == "PAUSE" }

    func extruder(_ id: Int?) -> StudioPrinterExtruder? { extruders.first { $0.id == id } }

    /// The extruder a slot feeds (AMS binding; external spools by side).
    func extruderID(for slot: StudioFilamentSlot) -> Int? {
        if let side = slot.externalExtruderID { return side }
        if hasFilamentTrackSwitch {
            let loaded = [0, 1].filter { loadedSlot(extruderID: $0) == slot && extruderHasFilament($0) }
            return loaded.count == 1 ? loaded[0] : nil
        }
        return ams.first { $0.id == String(slot.amsID) }?.boundExtruderID
    }

    func tray(for slot: StudioFilamentSlot) -> StudioPrinterTray? {
        if slot.isExternal { return externalSpools.first { StudioFilamentSlot(external: $0) == slot } }
        guard let unit = ams.first(where: { $0.id == String(slot.amsID) }) else { return nil }
        return unit.trays.first { StudioFilamentSlot(unit: unit, tray: $0) == slot }
    }

    /// The slot an extruder is fed from now (snow), when known.
    func loadedSlot(extruderID: Int) -> StudioFilamentSlot? {
        guard let extruder = extruder(extruderID), let current = extruder.currentAMS,
              let ams = Int(current.amsID), let tray = Int(current.trayID), tray != 255 else { return nil }
        if ams == 255 || ams == 254 { return StudioFilamentSlot(amsID: ams, slotID: 0) }
        return StudioFilamentSlot(amsID: ams, slotID: tray)
    }

    func extruderHasFilament(_ id: Int) -> Bool {
        extruder(id).flatMap { $0.rawInfo }.flatMap { UInt64($0) }.map { ($0 >> 1) & 1 == 1 } == true
    }

    /// Why Load is unavailable for a slot, or nil when it can be offered.
    /// Order and texts follow StatusPanel sGetSwitchInfo / AMSControl.
    func loadBlock(for slot: StudioFilamentSlot, destination: Int? = nil) -> String? {
        if let reason = changeBlock(for: slot) { return reason }
        guard let tray = tray(for: slot) else { return "The selected slot is not reported." }
        if let destination, (!hasFilamentTrackSwitch || ![0, 1].contains(destination)) {
            return "Choose a currently available nozzle."
        }
        let target = hasFilamentTrackSwitch ? destination : extruderID(for: slot)
        if let extruder = target, loadedSlot(extruderID: extruder) == slot, extruderHasFilament(extruder) {
            return "This slot is already loaded."
        }
        if !slot.isExternal, tray.isPresent == false { return "The selected slot is empty." }
        if (tray.filamentID ?? "").isEmpty || (tray.material ?? "").isEmpty {
            return "Set this slot's filament first. The printer needs the filament type to load it."
        }
        return nil
    }

    /// Why Unload is unavailable for a slot, or nil when it can be offered.
    func unloadBlock(for slot: StudioFilamentSlot) -> String? {
        if let reason = changeBlock(for: slot) { return reason }
        guard let extruder = extruderID(for: slot) else { return "No extruder is reported for this slot." }
        guard extruderHasFilament(extruder), loadedSlot(extruderID: extruder) == slot else {
            // Say what is loaded instead, so the owner knows which slot to unload.
            if extruderHasFilament(extruder), let other = loadedSlot(extruderID: extruder) {
                return "\(other.name()) is loaded in the \(Self.nozzleSide(extruder)) nozzle, not this slot. Unload \(other.name()) instead."
            }
            return "Nothing is loaded from this slot."
        }
        let isA2L = printerModel == "N9" || ((printerModel ?? "").isEmpty && productName == "Bambu Lab A2L")
        if isA2L {
            // A2L TPU guide: soft TPU needs manual heated unloading, not cutter automation.
            // Only the actually loaded printer slot is consulted; no project preset/name.
            guard let loaded = tray(for: slot), let material = loaded.material else {
                return "The loaded filament is not identified. Use the printer's manual unloading procedure."
            }
            // Static public printer-material vocabulary, not a selected project profile.
            let type = material.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let knownTypes: Set<String> = ["PLA", "ABS", "ASA", "ASA-CF", "PETG", "PCTG", "TPU", "TPU-AMS", "PC", "PA", "PA-CF", "PA-GF", "PA6-CF", "PLA-CF", "PET-CF", "PETG-CF", "PVA", "HIPS", "PLA-AERO", "PPS", "PPS-CF", "PPA-CF", "PPA-GF", "ABS-GF", "ASA-AERO", "PE", "PP", "EVA", "PHA", "BVOH", "PE-CF", "PP-CF", "PP-GF"]
            guard knownTypes.contains(type) else {
                return "The loaded filament is not identified. Use the printer's manual unloading procedure."
            }
            let id = (loaded.filamentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let nozzleID = (mountedNozzle(extruderID: extruder)?.filamentID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let softIDs: Set<String> = ["GFU90", "GFU00"]
            let declaredTPU = type.hasPrefix("TPU") || id.hasPrefix("GFU") || nozzleID.hasPrefix("GFU") ||
                (loaded.subBrand ?? "").uppercased().contains("TPU")
            let regularUnit = ams.first { $0.id == String(slot.amsID) }
            let knownAMSType: Bool
            switch regularUnit?.typeCode {
            case 1, 2, 3: knownAMSType = (0..<4).contains(slot.amsID) && (0..<4).contains(slot.slotID)
            case 4: knownAMSType = (128..<136).contains(slot.amsID) && slot.slotID == 0
            default: knownAMSType = false
            }
            let regularAMSTPU = !slot.isExternal && knownAMSType && type == "TPU-AMS" && ["GFU98", "GFU02"].contains(id) &&
                (nozzleID.isEmpty || nozzleID == id)
            if declaredTPU && (!regularAMSTPU || softIDs.contains(id)) {
                return "This TPU or feeding path needs manual unloading. Follow the printer's TPU unloading instructions."
            }
        }
        return nil
    }

    /// Physical extruder 0 is the right nozzle, 1 the left.
    static func nozzleSide(_ extruder: Int) -> String { extruder == 1 ? "left" : "right" }

    private func changeBlock(for slot: StudioFilamentSlot) -> String? {
        if isPrintingJob && !isPaused { return "The printer is busy with a print." }
        if hasFilamentTrackSwitch {
            if slot.isExternal { return "External spool loading and unloading are unavailable with a Filament Track Switch." }
            if let issue = trackSwitchSetupBlock { return issue }
            guard let unit = ams.first(where: { $0.id == String(slot.amsID) }), unit.isPresent != false,
                  trackSwitchPort(unit) != nil else { return "This AMS has no confirmed Filament Track Switch connection." }
        }
        if isPaused && !slot.isExternal { return "While a print is paused, only external spools can be loaded or unloaded." }
        if isChangingFilament || amsMainStatus == 1 { return "The printer is already changing filament." }
        return nil
    }

    /// Why the slot's filament information cannot be edited now.
    var slotEditBlock: String? {
        isPrintingJob && !allowsSlotEditWhilePrinting ? "Setting slot information while printing is not supported." : nil
    }

    /// Why the AMS cannot read this spool's RFID tag now (it rolls the spool).
    func rfidBlock(for slot: StudioFilamentSlot) -> String? {
        if slot.isExternal { return "External spools have no RFID reader." }
        if isPrintingJob { return "The printer is busy with a print." }
        if isChangingFilament || amsMainStatus == 1 { return "The printer is changing filament. Read the tag when it finishes." }
        guard let extruder = extruderID(for: slot) else {
            return "This AMS isn't linked to an extruder. Read the tag from the printer's screen."
        }
        if extruderHasFilament(extruder) {
            // Name the loaded slot: it may not be this one, and its own Unload is the fix.
            let side = Self.nozzleSide(extruder)
            if let loaded = loadedSlot(extruderID: extruder) {
                return "\(loaded.name()) is loaded in the \(side) nozzle. Unload \(loaded.name()) first, then read this tag."
            }
            return "Filament is loaded in the \(side) nozzle. Unload it from the printer's screen, then read this tag."
        }
        if tray(for: slot)?.isReading == true { return "The AMS is reading this spool now." }
        return nil
    }

    /// The step list and current step for the filament-change card.
    func filamentChangeProgress() -> (steps: [Int], current: Int?, external: Bool)? {
        guard isChangingFilament else { return nil }
        let extruderID = loadingExtruderID ?? 0
        let loading = extruder(extruderID)
        let target = loading?.targetAMS
        let targetAMS = target.flatMap { Int($0.amsID) }
        // Dual-extruder printers report an unload target as 0xFFFF, which
        // DevExtruderSystem decodes to AMS 255 / slot 255 (the parser keeps it nil).
        let unloading = target == nil || (target?.trayID == "255" && targetAMS == 255)
        let external = (targetAMS == 255 || targetAMS == 254) && target?.trayID != "255"
        // A cfs list wins when it names known steps. Otherwise decide "was
        // filament in the nozzle" from the slot it is fed from (snow), which
        // holds still during the change, not the sensor bit that flips mid-cut.
        let named = filamentChangeSteps?.filter { StudioFilamentStep.name($0) != nil } ?? []
        let targetSlot = target.flatMap { reference -> StudioFilamentSlot? in
            guard let ams = Int(reference.amsID), let tray = Int(reference.trayID) else { return nil }
            return StudioFilamentSlot(amsID: ams, slotID: ams >= 128 ? 0 : tray)
        }
        let fedFrom = loadedSlot(extruderID: extruderID)
        let steps = !named.isEmpty ? named
            : StudioFilamentStep.defaultSteps(loading: !unloading, external: external,
                                              filamentInExtruder: fedFrom != nil && fedFrom != targetSlot)
        var current = loading?.step.flatMap { $0 >= 2 ? $0 : nil }
        if current == nil, let sub = amsSubStatus {
            // StatusPanel's ams_status fallback when the extruder reports no step.
            switch sub {
            case 0x02: current = 2
            case 0x03: current = external ? nil : 3
            case 0x04: current = external ? nil : 4
            case 0x05: current = 5
            case 0x06: current = external ? 8 : 5
            case 0x07: current = 7
            case 0x08, 0x0B: current = 8
            default: current = nil
            }
        }
        return (steps, current, external)
    }
}

enum StudioFlagBits {
    /// Bit `bit` of a hex flag string of any length (fun2 grows past 64 bits).
    static func hex(_ raw: String, bit: Int) -> Bool? {
        let digits = Array(raw.utf8)
        guard !digits.isEmpty, bit >= 0 else { return nil }
        var nibbles: [UInt8] = []
        for byte in digits {
            switch byte {
            case 48...57: nibbles.append(byte - 48)
            case 65...70: nibbles.append(byte - 55)
            case 97...102: nibbles.append(byte - 87)
            default: return nil
            }
        }
        let index = bit / 4
        guard index < nibbles.count else { return false }
        return nibbles[nibbles.count - 1 - index] & (1 << (bit % 4)) != 0
    }
}

/// One flow-dynamics (pressure advance) profile from extrusion_cali_get.
struct StudioFlowProfile: Equatable, Sendable, Identifiable {
    let caliIndex: Int
    let filamentID: String
    let settingID: String
    let name: String
    let k: Double
    let extruderID: Int
    let nozzleID: String
    /// 0 right, 1 left, >= 0x10 rack holder; -1 unknown.
    let nozzlePosition: Int
    let diameter: Double
    var id: String { "\(extruderID):\(nozzlePosition):\(caliIndex):\(filamentID)" }

    /// AMSMaterialsSetting labels: "R | name", "L | name", "3 | name" (rack).
    var label: String {
        switch nozzlePosition {
        case 0: return "R | " + name
        case 1: return "L | " + name
        case 0x10...0x1F: return "\((nozzlePosition & 0xF) + 1) | " + name
        default: return name
        }
    }
    /// The nozzle flow from nozzle_id ("HS00-0.4": S standard, H high flow).
    var flowName: String? {
        switch nozzleID.dropFirst().first {
        case "S": return "Standard"
        case "H": return "High Flow"
        case "U": return "TPU High Flow"
        case "B": return "E3D High Flow"
        default: return nil
        }
    }

    /// DevCalib.cpp ParseCaliTable: rows with k outside [0, 10] are dropped.
    static func parse(reply: [String: Any]) -> [StudioFlowProfile]? {
        if reply["result"] as? String == "fail" { return nil }
        guard let rows = reply["filaments"] as? [[String: Any]] else { return nil }
        func number(_ value: Any?) -> Double? {
            if let value = value as? NSNumber { return value.doubleValue }
            if let value = value as? String { return Double(value) }
            return nil
        }
        let envelopeDiameter = number(reply["nozzle_diameter"]) ?? 0.4
        return rows.compactMap { row in
            guard let k = number(row["k_value"]), k >= 0, k <= 10 else { return nil }
            return StudioFlowProfile(caliIndex: (row["cali_idx"] as? NSNumber)?.intValue ?? -1,
                filamentID: row["filament_id"] as? String ?? "", settingID: row["setting_id"] as? String ?? "",
                name: row["name"] as? String ?? "", k: k,
                extruderID: (row["extruder_id"] as? NSNumber)?.intValue ?? 0,
                nozzleID: row["nozzle_id"] as? String ?? "",
                nozzlePosition: (row["nozzle_pos"] as? NSNumber)?.intValue ?? -1,
                diameter: number(row["nozzle_diameter"]) ?? envelopeDiameter)
        }
    }
}

/// filaments_blacklist.json rules that apply to H2C (pinned resources/printers).
enum StudioFilamentRules {
    struct Finding: Equatable { let prohibited: Bool; let text: String }

    static func check(type: String, vendor: String, name: String, slot: StudioFilamentSlot) -> [Finding] {
        let inAMS = !slot.isExternal
        let upper = type.uppercased()
        var findings: [Finding] = []
        if inAMS && upper == "TPU" { findings.append(.init(prohibited: true, text: "TPU is not supported by AMS.")) }
        if inAMS && vendor == "Bambu Lab" && upper == "PET-CF" {
            findings.append(.init(prohibited: true, text: "AMS does not support 'Bambu Lab PET-CF'."))
        }
        if upper == "TPU" || upper == "TPU-AMS" {
            findings.append(.init(prohibited: false, text: "Do a cold pull before printing TPU to avoid clogs. The printer has a cold pull routine."))
        }
        if upper == "PVA" {
            findings.append(.init(prohibited: false, text: inAMS
                ? "Damp PVA will become flexible and get stuck inside AMS. Dry it before use."
                : "Damp PVA is flexible and may get stuck in the extruder. Dry it before use."))
        }
        if inAMS && (upper.hasSuffix("CF") || upper.hasSuffix("GF")) {
            findings.append(.init(prohibited: false, text: "CF/GF filaments are hard and brittle. They can break or get stuck in the AMS. Use with caution."))
        }
        if inAMS && vendor == "Bambu Lab" && name.contains("PLA Glow") {
            findings.append(.init(prohibited: false, text: "PLA Glow may wear the AMS first-stage feeder. Use an external spool instead."))
        }
        return findings
    }

    /// Everything Bambu checks before saving a slot (sCheckFilamentInfo):
    /// the blacklist above, per-extruder printability, and hotend-dependent warnings.
    static func check(_ choice: StudioFilamentChoice, slot: StudioFilamentSlot, snapshot: StudioPrinterSnapshot) -> [Finding] {
        var findings = check(type: choice.type, vendor: choice.vendor, name: choice.name, slot: slot)
        let label = choice.name.isEmpty ? choice.type : choice.name
        if let extruder = snapshot.extruderID(for: slot) {
            let side = extruder == 0 ? "right" : "left"
            switch choice.extruderLevel(physicalID: extruder) {
            case 1: findings.insert(.init(prohibited: true, text: "\(label) is not supported by the \(side) extruder."), at: 0)
            case 2: findings.append(.init(prohibited: false, text: "'\(label)' may print badly on the \(side) nozzle."))
            case 3: findings.append(.init(prohibited: false, text: "'\(label)' may print less well on the \(side) nozzle."))
            default: break
            }
            if let nozzle = snapshot.mountedNozzle(extruderID: extruder), nozzle.flowName == "High Flow",
               let diameter = nozzle.diameter {
                let upper = choice.type.uppercased()
                let small = abs(diameter - 0.4) < 0.01
                if small && (upper.hasSuffix("CF") || choice.name.hasSuffix("PA6-GF")) {
                    findings.append(.init(prohibited: false, text: "\(label) has a risk of nozzle clogging with a 0.4 mm high-flow hotend. Use with caution."))
                }
                if slot.isExternal && (choice.name.hasSuffix("TPU 85A") || choice.name.hasSuffix("TPU 90A")) && diameter <= 0.81 {
                    findings.append(.init(prohibited: false, text: "\(label) has a risk of nozzle clogging with a high-flow hotend. Use with caution."))
                }
            }
        }
        if snapshot.printerModel == "O1C2", choice.type.uppercased() == "TPU" {
            findings.append(.init(prohibited: false, text: "TPU needs a different feeding path and loading procedure, or it can clog or jam. Read Bambu's TPU guide before using it."))
        }
        return findings
    }
}

/// The exact print-command fields Bambu Studio sends (DeviceManager.cpp,
/// DevFilaSystemCtrl.cpp, CalibUtils.cpp). The store adds sequence_id.
enum StudioFilamentCommand {
    enum Control: String { case resume, abort, done }
    enum InputError: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case let .invalid(text) = self { return text }; return nil }
    }

    /// Everything here changes printer state; the ones marked physical move, heat or feed.
    static let names: Set<String> = ["ams_filament_setting", "extrusion_cali_sel", "extrusion_cali_get",
        "ams_change_filament", "ams_control", "ams_get_rfid", "ams_user_setting", "print_option",
        "ams_filament_drying", "auto_stop_ams_dry"]

    /// AMSMaterialsSetting::on_select_ok. Colours are RRGGBBAA.
    static func setSlot(_ slot: StudioFilamentSlot, filamentID: String, settingID: String, type: String,
                        color: String, colors: [String], colorType: Int, temperatureMin: Int, temperatureMax: Int,
                        multiColor: Bool) throws -> [String: Any] {
        guard !filamentID.isEmpty, !type.isEmpty else { throw InputError.invalid("Choose a filament first.") }
        guard (0...500).contains(temperatureMin), (0...500).contains(temperatureMax), temperatureMin <= temperatureMax,
              temperatureMax > 0 else { throw InputError.invalid("This filament has no valid nozzle temperature range.") }
        let color = color.uppercased(), colors = colors.map { $0.uppercased() }
        guard isColor(color), colors.allSatisfy(isColor) else { throw InputError.invalid("Choose a valid color.") }
        var fields: [String: Any] = ["command": "ams_filament_setting", "ams_id": slot.amsID, "slot_id": slot.slotID,
            "tray_id": slot.settingTrayID, "tray_info_idx": filamentID, "setting_id": settingID, "tray_color": color,
            "nozzle_temp_min": temperatureMin, "nozzle_temp_max": temperatureMax, "tray_type": type]
        if multiColor {
            let all = colors.isEmpty ? [color] : colors
            fields["cols"] = all
            fields["ctype"] = all.count > 1 ? colorType : 2
        }
        return fields
    }

    /// AMSMaterialsSetting::on_select_reset: clears the slot (white, alpha 0).
    static func resetSlot(_ slot: StudioFilamentSlot) -> [String: Any] {
        ["command": "ams_filament_setting", "ams_id": slot.amsID, "slot_id": slot.slotID, "tray_id": slot.settingTrayID,
         "tray_info_idx": "", "setting_id": "", "tray_color": "FFFFFF00", "nozzle_temp_min": 0, "nozzle_temp_max": 0,
         "tray_type": ""]
    }

    /// CalibUtils::select_PA_calib_result; cali_idx -1 is the default profile.
    static func selectFlowProfile(_ slot: StudioFilamentSlot, caliIndex: Int, filamentID: String,
                                  nozzleDiameter: Double) -> [String: Any] {
        ["command": "extrusion_cali_sel", "tray_id": slot.trayIndex, "ams_id": slot.amsID,
         "slot_id": slot.isExternal || slot.isHT ? 0 : slot.slotID, "cali_idx": caliIndex,
         "filament_id": filamentID, "nozzle_diameter": diameterText(nozzleDiameter)]
    }

    /// The whole flow-dynamics table (multi-extruder printers ask for it at once).
    static func fetchFlowProfiles() -> [String: Any] { ["command": "extrusion_cali_get", "filament_id": ""] }

    /// command_ams_change_filament(load). Temperatures are the midpoints of
    /// the loaded and target spools' ranges, -1 when unknown.
    static func load(_ slot: StudioFilamentSlot, currentTemperature: Int, targetTemperature: Int, extruderID: Int? = nil) -> [String: Any] {
        var fields: [String: Any] = ["command": "ams_change_filament", "curr_temp": currentTemperature, "tar_temp": targetTemperature,
         "ams_id": slot.amsID, "target": slot.trayIndex, "slot_id": slot.slotID]
        if let extruderID { fields["extruder_id"] = extruderID }
        return fields
    }

    /// Unload: Bambu Studio sends target/slot 255 and its default 210 °C.
    static func unload(_ slot: StudioFilamentSlot) -> [String: Any] {
        ["command": "ams_change_filament", "curr_temp": 210, "tar_temp": 210, "ams_id": slot.amsID,
         "target": 255, "slot_id": 255]
    }

    /// Retry (resume), Stop (abort) or "filament extruded, continue" (done).
    static func control(_ action: Control) -> [String: Any] { ["command": "ams_control", "param": action.rawValue] }

    static func readRFID(_ slot: StudioFilamentSlot) -> [String: Any] {
        ["command": "ams_get_rfid", "ams_id": slot.amsID, "slot_id": slot.slotID]
    }

    /// AMSSetting: every toggle re-sends all three values for every AMS (-1).
    static func amsSettings(powerOnRead: Bool, insertRead: Bool, remainingEstimate: Bool) -> [String: Any] {
        ["command": "ams_user_setting", "ams_id": -1, "startup_read_option": powerOnRead,
         "tray_read_option": insertRead, "calibrate_remain_flag": remainingEstimate]
    }

    static func autoRefill(_ enabled: Bool) -> [String: Any] {
        ["command": "print_option", "auto_switch_filament": enabled]
    }

    /// DevFilaSystemCtrl::CtrlAmsStartDrying (mode 1 = on time, hours).
    static func startDrying(amsID: Int, typeCode: Int?, filamentType: String, temperature: Int, hours: Int,
                            rotateSpools: Bool, coolingTemperature: Int) throws -> [String: Any] {
        guard let range = dryingRange(typeCode: typeCode) else { throw InputError.invalid("This AMS cannot dry filament.") }
        guard range.contains(temperature) else {
            throw InputError.invalid("Choose \(range.lowerBound)–\(range.upperBound) °C for this AMS.")
        }
        guard (1...24).contains(hours) else { throw InputError.invalid("Choose 1–24 hours.") }
        guard !filamentType.isEmpty else { throw InputError.invalid("Choose the filament to dry.") }
        return ["command": "ams_filament_drying", "ams_id": amsID, "mode": 1, "filament": filamentType,
                "temp": temperature, "duration": hours, "humidity": 0, "rotate_tray": rotateSpools,
                "cooling_temp": coolingTemperature, "close_power_conflict": false]
    }

    static func stopDrying(amsID: Int) -> [String: Any] {
        ["command": "ams_filament_drying", "ams_id": amsID, "mode": 0, "filament": "", "temp": 0, "duration": 0,
         "humidity": 0, "rotate_tray": false, "cooling_temp": 0, "close_power_conflict": false]
    }

    /// AMS 2 Pro 45–65 °C, AMS HT 45–85 °C (AMSDryControl).
    static func dryingRange(typeCode: Int?) -> ClosedRange<Int>? {
        switch typeCode { case 3: return 45...65; case 4: return 45...85; default: return nil }
    }

    static func diameterText(_ value: Double) -> String {
        for known in [0.2, 0.4, 0.6, 0.8] where abs(value - known) < 0.001 { return String(format: "%.1f", known) }
        return "0"
    }

    private static func isColor(_ value: String) -> Bool {
        value.utf8.count == 8 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    }
}

/// The printer's reported support for distinct user filament identities.
enum StudioFilamentPresetSupport {
    static func reported(in flags: [String: String]) -> Bool {
        if ["cfg", "fun", "aux", "stat"].allSatisfy({ flags[$0] != nil }) {
            return flags["fun"].flatMap { StudioFlagBits.hex($0, bit: 11) } == true
        }
        guard let raw = flags["home_flag"], let value = Int64(raw) else { return false }
        return (UInt64(bitPattern: value) >> 22) & 1 == 1
    }
}

/// Resolves the connected printer, independently of the project's printer.
/// Unknown model, nozzle or ambiguous presets deliberately produce no list.
enum StudioFilamentPrinterProfile {
    /// `diameter` names the nozzle size to match instead of the right nozzle's
    /// (the flow dynamics wizard calibrates the nozzles it was given).
    static func resolve(snapshot: StudioPrinterSnapshot?, printers: [StudioPreset], diameter chosen: Double? = nil,
                        modelNameForCode: (String) -> String? = bundledModelName) -> String? {
        guard let snapshot else { return nil }
        let model: String
        if let code = snapshot.printerModel, !code.isEmpty {
            guard let reported = modelNameForCode(code) else { return nil }
            model = reported
        } else {
            guard let reported = snapshot.productName, !reported.isEmpty else { return nil }
            model = reported
        }
        let legacy = snapshot.nozzles.filter { $0.location == nil && $0.position == nil }
        guard let diameter = chosen ?? snapshot.mountedNozzle(extruderID: 0)?.diameter ?? (legacy.count == 1 ? legacy[0].diameter : nil),
              diameter.isFinite, diameter > 0 else { return nil }
        let matches = printers.filter {
            $0.system == true && $0.printerModel == model && !$0.nozzleDiameters.isEmpty &&
                $0.nozzleDiameters.allSatisfy { abs($0 - diameter) < 0.0001 }
        }
        return matches.count == 1 ? matches[0].name : nil
    }

    static func bundledModelName(_ code: String) -> String? {
        // The V2 H2C code is already recognized by StudioDeviceStore's
        // same-session inventory policy; its resource is O1C2.json.
        let resource = code == "O1C2-V2" ? "O1C2" : code
        guard !resource.isEmpty, resource.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || $0 == 45 || $0 == 95 }),
              let url = Bundle.main.url(forResource: resource, withExtension: "json", subdirectory: "CoreResources/printers"),
              let data = try? Data(contentsOf: url),
              let versions = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return nil }
        let names = Set(versions.values.compactMap { $0["display_name"] as? String }.filter { !$0.isEmpty })
        return names.count == 1 ? names.first : nil
    }
}

/// A firmware filament identity, with project-only names shown as associations.
struct StudioFilamentChoice: Identifiable, Equatable, Sendable {
    let filamentID: String
    let settingID: String
    let name: String
    let vendor: String
    let type: String
    let temperatureMin: Int
    let temperatureMax: Int
    let colors: [String]
    /// filament_dev_ams_drying_temperature / _time: [AMS 2 Pro idle, AMS HT idle, AMS 2 Pro printing, AMS HT printing].
    let dryingTemperatures: [Double]
    let dryingHours: [Double]
    let heatDistortionTemperature: Double?
    let softeningTemperature: Double?
    let dryingLimitations: [String]
    /// The tray_type Bambu sends (support filaments: PLA-S / PA-S / ABS-S).
    var trayType: String = ""
    /// filament_printable / filament_extruder_compatibility by logical extruder,
    /// and the printer's logical -> physical extruder map.
    var printable: Int? = nil
    var extruderCompatibility: Int? = nil
    var physicalExtruderMap: [Int] = []
    /// A root user filament has its own reported firmware identity. An
    /// inherited slicing preset only contributes a searchable association.
    var isUserPreset = false
    var projectPresetNames: [String] = []
    var id: String { filamentID }

    /// 0 fine, 1 not supported, 2 critical warning, 3 warning (DevFilaBlackList
    /// check_filaments_printable), for a physical extruder; nil when unknown.
    func extruderLevel(physicalID: Int) -> Int? {
        guard let index = physicalExtruderMap.firstIndex(of: physicalID) else { return nil }
        if let printable, (printable >> index) & 1 == 0 { return 1 }
        guard let compatibility = extruderCompatibility, index < 10 else { return printable == nil ? nil : 0 }
        return (compatibility >> (3 * index)) & 7
    }

    init(filamentID: String, settingID: String, name: String, vendor: String, type: String,
         temperatureMin: Int, temperatureMax: Int, colors: [String] = [], dryingTemperatures: [Double] = [],
         dryingHours: [Double] = [], heatDistortionTemperature: Double? = nil, softeningTemperature: Double? = nil,
         dryingLimitations: [String] = []) {
        self.filamentID = filamentID; self.settingID = settingID; self.name = name; self.vendor = vendor; self.type = type
        self.temperatureMin = temperatureMin; self.temperatureMax = temperatureMax; self.colors = colors
        self.dryingTemperatures = dryingTemperatures; self.dryingHours = dryingHours
        self.heatDistortionTemperature = heatDistortionTemperature; self.softeningTemperature = softeningTemperature
        self.dryingLimitations = dryingLimitations
        self.trayType = type
    }

    init?(_ preset: StudioPreset) {
        guard preset.compatible,
              preset.system == true || (preset.origin == .user && preset.isRoot),
              !preset.filamentID.isEmpty, !preset.filamentType.isEmpty else { return nil }
        func values(_ key: String) -> [Double] {
            (preset.device[key] ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        }
        let low = values("nozzle_temperature_range_low").first, high = values("nozzle_temperature_range_high").first
        guard let low, let high, low.isFinite, high.isFinite, low > 0, high >= low, high <= 500 else { return nil }
        let colors = (preset.device["default_filament_colour"] ?? "").split(separator: ";").compactMap { item -> String? in
            let hex = item.trimmingCharacters(in: CharacterSet(charactersIn: "\"# ")).uppercased()
            guard hex.count == 6 || hex.count == 8, hex.allSatisfy(\.isHexDigit) else { return nil }
            return hex.count == 6 ? hex + "FF" : hex
        }
        let limitations = (preset.device["filament_dev_ams_drying_ams_limitations"] ?? "")
            .split(separator: ";").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }.filter { !$0.isEmpty }
        let tray = preset.device["tray_type"].flatMap { $0.isEmpty ? nil : $0 }
        self.init(filamentID: preset.filamentID, settingID: preset.settingID, name: preset.displayName,
                  vendor: preset.filamentVendor, type: preset.filamentType,
                  temperatureMin: Int(low), temperatureMax: Int(high), colors: colors,
                  dryingTemperatures: values("filament_dev_ams_drying_temperature"),
                  dryingHours: values("filament_dev_ams_drying_time"),
                  heatDistortionTemperature: values("filament_dev_ams_drying_heat_distortion_temperature").first,
                  softeningTemperature: values("filament_dev_drying_softening_temperature").first,
                  dryingLimitations: limitations)
        trayType = tray ?? preset.filamentType
        printable = values("filament_printable").first.map { Int($0) }
        extruderCompatibility = values("filament_extruder_compatibility").first.map { Int($0) }
        isUserPreset = preset.system != true
    }

    var temperatureMidpoint: Int { (temperatureMin + temperatureMax) / 2 }

    /// Bambu's drying defaults for an AMS type (idle values; index 0 AMS 2 Pro, 1 AMS HT).
    func dryingDefaults(typeCode: Int?) -> (temperature: Int, hours: Int)? {
        let index = typeCode == 4 ? 1 : 0
        guard index < dryingTemperatures.count, index < dryingHours.count,
              dryingTemperatures[index] > 0, dryingHours[index] > 0 else { return nil }
        return (Int(dryingTemperatures[index]), Int(dryingHours[index]))
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || ([name, type, vendor] + projectPresetNames).contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    /// Desktop offers compatible system roots, then supported user roots.
    /// Save-as profiles share their base's filament ID: show their names as
    /// associations without replacing the base's firmware settings or limits.
    static func choices(from presets: [StudioPreset], physicalExtruderMap: [Int] = [],
                        supportsUserPresets: Bool = false) -> [StudioFilamentChoice] {
        var seen = Set<String>()
        let candidates = presets.filter { $0.system == true } +
            (supportsUserPresets ? presets.filter { $0.system != true && $0.origin == .user && $0.isRoot } : [])
        let associations = presets.filter { $0.compatible && $0.origin == .user && !$0.isRoot }
        return candidates.compactMap(StudioFilamentChoice.init)
            .filter { seen.insert($0.filamentID).inserted }
            .map {
                var choice = $0
                choice.physicalExtruderMap = physicalExtruderMap
                choice.projectPresetNames = Array(Set(associations.filter {
                    $0.filamentID == choice.filamentID && $0.filamentType == choice.type
                }.map(\.displayName))).sorted()
                return choice
            }
            .sorted { ($0.vendor == "Bambu Lab" ? 0 : 1, $0.name) < ($1.vendor == "Bambu Lab" ? 0 : 1, $1.name) }
    }
}

/// AMSMaterialsSetting's 24 default colours (RRGGBBAA).
enum StudioFilamentPalette {
    static let defaults = ["FFFFFF", "FFF144", "DCF478", "0ACC38", "057748", "0D6284", "0EE2A0", "76D9F4",
                           "46A8F9", "2850E0", "443089", "A03CF7", "F330F9", "D4B1DD", "F95D73", "F72323",
                           "7C4B00", "F98C36", "FCECD6", "D3C5A3", "AF7933", "898989", "BCBCBC", "161616"].map { $0 + "FF" }
}

extension StudioMQTTCodec {
    /// Bambu message envelopes the iPad may publish in (DeviceManager.cpp).
    static let appEnvelopes: Set<String> = ["print", "system", "xcam", "camera", "upgrade", "info"]

    /// Every "envelope.command" the iPad may publish: the shared print
    /// commands (also compiled by the Mac printer-link helper, which stays
    /// print-only) plus each feature's typed builders.
    static let appCommandRoutes: Set<String> = Set(printerCommands.map { "print." + $0 })
        .union(StudioFilamentCommand.names.map { "print." + $0 })
        .union(StudioPrintControlCommand.routes).union(StudioPrintOptionsCommand.routes)
        .union(StudioPrinterErrorCommand.routes).union(StudioFirmwareCommand.routes)
        .union(StudioStorageCommand.routes).union(StudioHotendCommand.routes).union(StudioCalibrationCommand.routes)
        .union(StudioFlowDynamicsCommand.routes)

    /// Same checks and framing as printerCommand, for the iPad's wider list.
    /// With `packetID`, a route in `acknowledgedRoutes` goes out as QoS 1
    /// (header 0x32, the ID after the topic); never DUP, never retained.
    static func appPrinterCommand(serial: String, json: Data, packetID: UInt16? = nil) throws -> Data {
        guard validSerial(serial), !json.isEmpty, json.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], object.count == 1,
              let envelope = object.keys.first, appEnvelopes.contains(envelope),
              let payload = object[envelope] as? [String: Any],
              let command = payload["command"] as? String, appCommandRoutes.contains(envelope + "." + command),
              let sequence = payload["sequence_id"] as? String, !sequence.isEmpty, sequence.utf8.count <= 20,
              sequence.utf8.allSatisfy({ (48...57).contains($0) }) else { throw StudioMQTTError.invalidInput }
        if envelope == "print", printerCommands.contains(command) { return try printerCommand(serial: serial, json: json) }
        // MQTT UTF-8 string: two-byte big-endian length, then the bytes (serial is validated ASCII).
        let topic = Data("device/\(serial)/request".utf8)
        var body = Data([UInt8(topic.count >> 8), UInt8(topic.count & 0xff)])
        body.append(topic)
        if let packetID, acknowledgedRoutes.contains(envelope + "." + command) {
            guard packetID > 1 else { throw StudioMQTTError.invalidInput } // 1 is the subscription's.
            body.append(contentsOf: [UInt8(packetID >> 8), UInt8(packetID & 0xff)])
            body.append(json)
            return try frame(header: 0x32, body: body) // QoS 1, DUP 0, no retain.
        }
        body.append(json)
        return try frame(header: 0x30, body: body) // QoS 0, no retain.
    }
}

// MARK: - Device panel quick actions (redesign E2)

/// Load and Unload from the Device page's filament panel: the same checks and
/// commands as the slot sheet's confirm (StudioFilamentSlotSheet), on one tap
/// (owner rule). Sent once; never retried. What happened next is read from
/// the printer's reports (the filament-change card), never assumed.
enum StudioFilamentQuickActions {
    enum Kind: String, Sendable { case load, unload }

    /// The slot sheet's load temperatures without a chosen preset: midpoints of
    /// the loaded and target spools' nozzle ranges, -1 when unknown.
    static func loadTemperatures(_ slot: StudioFilamentSlot, snapshot: StudioPrinterSnapshot, destination: Int? = nil) -> (current: Int, target: Int) {
        func midpoint(_ tray: StudioPrinterTray?) -> Int? {
            guard let low = tray?.nozzleTempMin, let high = tray?.nozzleTempMax, low > 0, high >= low else { return nil }
            return (low + high) / 2
        }
        let loaded = (destination ?? snapshot.extruderID(for: slot)).flatMap { snapshot.loadedSlot(extruderID: $0) }.flatMap { snapshot.tray(for: $0) }
        return (midpoint(loaded) ?? -1, midpoint(snapshot.tray(for: slot)) ?? -1)
    }

    /// The exact fields to send, or why nothing can be sent.
    static func fields(_ kind: Kind, slot: StudioFilamentSlot, snapshot: StudioPrinterSnapshot, destination: Int? = nil) -> Result<[String: Any], QuickActionBlock> {
        switch kind {
        case .load:
            if let block = snapshot.loadBlock(for: slot, destination: destination) { return .failure(QuickActionBlock(text: block)) }
            if snapshot.hasFilamentTrackSwitch && destination == nil { return .failure(QuickActionBlock(text: "Choose the left or right nozzle first.")) }
            let temperatures = loadTemperatures(slot, snapshot: snapshot, destination: destination)
            return .success(StudioFilamentCommand.load(slot, currentTemperature: temperatures.current, targetTemperature: temperatures.target, extruderID: destination))
        case .unload:
            if let block = snapshot.unloadBlock(for: slot) { return .failure(QuickActionBlock(text: block)) }
            return .success(StudioFilamentCommand.unload(slot))
        }
    }

    struct QuickActionBlock: LocalizedError, Equatable {
        let text: String
        var errorDescription: String? { text }
    }

    /// "The nozzle heats first" when the slot's nozzle is below the extrude
    /// threshold (shown inline; it doesn't block, the printer heats itself).
    static func heatNote(_ slot: StudioFilamentSlot, snapshot: StudioPrinterSnapshot) -> String? {
        guard let id = snapshot.extruderID(for: slot) else { return nil }
        let temperature = snapshot.extruders.first { $0.id == id }?.temperature
        guard let temperature, temperature < StudioPrintControlRules.extrudeMinimum else { return nil }
        return "The nozzle heats first."
    }

    enum Outcome: Equatable { case blocked(String), sent, failed(String) }

    @MainActor static func load(_ slot: StudioFilamentSlot, device: StudioDeviceStore, destination: Int? = nil,
                                expectedPrinter: String? = nil, expectedRouting: String? = nil,
                                expectedScope: StudioFilamentConfirmationScope? = nil) async -> Outcome {
        await perform(.load, slot: slot, device: device, destination: destination,
                      expectedPrinter: expectedPrinter, expectedRouting: expectedRouting, expectedScope: expectedScope)
    }

    @MainActor static func unload(_ slot: StudioFilamentSlot, device: StudioDeviceStore,
                                  expectedScope: StudioFilamentConfirmationScope? = nil) async -> Outcome {
        await perform(.unload, slot: slot, device: device, expectedScope: expectedScope)
    }

    @MainActor private static func perform(_ kind: Kind, slot: StudioFilamentSlot, device: StudioDeviceStore,
                                          destination: Int? = nil, expectedPrinter: String? = nil, expectedRouting: String? = nil,
                                          expectedScope: StudioFilamentConfirmationScope? = nil) async -> Outcome {
        guard device.canSendControlCommands, let snapshot = device.snapshot else {
            return .blocked("Connect to the printer to make changes.")
        }
        if let expectedScope, StudioFilamentConfirmationScope.capture(slot: slot, device: device, destination: destination) != expectedScope {
            return .blocked("The printer or filament grouping changed. Choose again.")
        }
        if let expectedPrinter, device.endpoint?.serial != expectedPrinter { return .blocked("The printer changed. Choose a nozzle again.") }
        if let expectedRouting, snapshot.trackSwitchRoutingKey != expectedRouting { return .blocked("The filament grouping changed. Choose a nozzle again.") }
        guard device.filamentCommandInFlight == nil else {
            return .blocked("Another filament command is still waiting for the printer. Nothing was sent.")
        }
        switch fields(kind, slot: slot, snapshot: snapshot, destination: destination) {
        case .failure(let block): return .blocked(block.text)
        case .success(let fields):
            do {
                _ = try await device.sendFilamentCommand(fields, expectedSession: expectedScope?.session)
                return .sent
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }
}
