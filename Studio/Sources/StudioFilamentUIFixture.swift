import Foundation

#if targetEnvironment(simulator)
/// Simulator-only UI-test printer for AMS and filament setup ("filament"
/// fixture). It answers the app's filament commands the way an H2C does and
/// changes its own report, so every screen can be exercised with no printer.
/// Values are synthetic; nothing here reaches a network or a real device.
@MainActor final class StudioFilamentUIFixture {
    static let shared = StudioFilamentUIFixture()
    /// Every command the app sent, newest last (JSON objects without sequence IDs).
    private(set) var sent: [[String: Any]] = []
    private var event: (@Sendable (StudioLANEvent) -> Void)?
    /// The simulated report (feature fixture handlers edit it, then publish()).
    var report: [String: Any] = [:]
    private var blockedDryingRequestsRemaining = 0
    private var checkingDryingRequestsRemaining = 0
    private var change: Task<Void, Never>?
    private var reading: Task<Void, Never>?
    private var delayedFanReport: Task<Void, Never>?
    private var heldFanGear: Any?
    private var delayedControlReports: [String: Task<Void, Never>] = [:]
    private var delayedLampModes: [String: String] = [:]
    /// The "flow-dynamics" variant: fun bits 7, 40 and 60, and calibration prints run to FINISH.
    private(set) var flowDynamics = false
    /// The fun flags of the flow-dynamics variant (bits 7, 40 and 60).
    static let flowDynamicsFun = "1000010000000080"
    private var spoolPrint: Task<Void, Never>?

    func attach(_ event: @escaping @Sendable (StudioLANEvent) -> Void, trackSwitch: Bool = false, flowDynamics: Bool = false) {
        self.event = event
        report = (try? JSONSerialization.jsonObject(with: Data(Self.initial.utf8)) as? [String: Any])?["print"] as? [String: Any] ?? [:]
        Self.seedPrintOptions(&report) // an H2C reporting every Print Options capability
        Self.seedHotends(&report)      // and a hotend rack with mixed states
        if trackSwitch { Self.seedTrackSwitch(&report) }
        self.flowDynamics = flowDynamics
        if flowDynamics { report["fun"] = Self.flowDynamicsFun; StudioFlowDynamicsSimulator.reset() }
        sent = []; change?.cancel(); reading?.cancel(); delayedFanReport?.cancel(); heldFanGear = nil
        delayedControlReports.values.forEach { $0.cancel() }; delayedControlReports = [:]; delayedLampModes = [:]
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_PENDING_SPEED"] == "1",
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            report["gcode_state"] = "RUNNING"; report["spd_lvl"] = 2; report["spd_mag"] = 100
            let cfg = UInt64(report["cfg"] as? String ?? "0", radix: 16) ?? 0
            report["cfg"] = String((cfg & ~(7 << 8)) | (2 << 8), radix: 16)
        }
        // Isolated visual audit only: exercise the outlet warning without
        // unloading, heating, or invoking any simulated actuator command.
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_AWAY_SURFACE"] == "drying-blocked" {
            var ams = report["ams"] as? [String: Any] ?? [:]
            var units = ams["ams"] as? [[String: Any]] ?? []
            if let index = units.firstIndex(where: { $0["id"] as? String == "0" }) {
                units[index]["dry_sf_reason"] = [3]
            }
            ams["ams"] = units; report["ams"] = ams
        }
        let environment = ProcessInfo.processInfo.environment
        let isolatedFilamentFixture = environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] == "filament" &&
            environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil
        let hasDryingBlock = isolatedFilamentFixture && environment["STUDIO_UI_TEST_AMS_HT_DRYING_BLOCK"] == "1"
        blockedDryingRequestsRemaining = hasDryingBlock ? 2 : 0
        let hasDryingCheck = isolatedFilamentFixture && !hasDryingBlock &&
            environment["STUDIO_UI_TEST_AMS_HT_DRYING_CHECKING"] == "1"
        checkingDryingRequestsRemaining = hasDryingCheck ? 2 : 0
        if hasDryingCheck { setDryingCheckFixtureActivity("128", checking: true, remainingMinutes: 0) }
        if hasDryingBlock {
            var all = units()
            if let index = all.firstIndex(where: { $0["id"] as? String == "128" }),
               let info = UInt64(all[index]["info"] as? String ?? "", radix: 16) {
                all[index]["info"] = String(info & ~(15 << 4) & ~(3 << 22), radix: 16)
                all[index]["dry_time"] = 0
                all[index]["dry_setting"] = ["dry_filament": "", "dry_temperature": -1, "dry_duration": -1]
                all[index]["dry_sf_reason"] = [9]
                all[index]["temp"] = "28.0"
            }
            if let index = all.firstIndex(where: { $0["id"] as? String == "0" }) {
                all[index]["dry_sf_reason"] = [99]
            }
            setUnits(all)
        }
        // Isolated look check only: an H2-style air duct (Cooling / Heating with a filter) so the
        // stage's air block can be seen and tested in both modes. Synthetic; no printer is involved.
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_AWAY_SURFACE"] == "air" {
            var device = report["device"] as? [String: Any] ?? [:]
            let part: (Int) -> [String: Any] = { ["id": $0 << 4, "func": $0, "state": 0, "range": 6_553_600] }
            device["airduct"] = ["modeCur": 0, "subMode": 0,
                                 "modeList": [["modeId": 0, "ctrl": [16, 32, 48], "off": [96]],
                                              ["modeId": 1, "ctrl": [16], "off": [32, 48]]],
                                 "parts": [part(1), part(2), part(3), part(6)]] as [String: Any]
            report["device"] = device
            report["fun"] = "1000400000000000"      // the fixture's own flags plus bit 46: the cooling filter
        }
        // The phone's owner-approved calibration fixture includes motor-noise
        // cancellation. Only the isolated fake report changes; live capability
        // decoding and the iPad's existing fixtures stay untouched.
        if StudioPhoneLaunch.isPhone,
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_PHONE_CALIBRATION_OPTIONS"] == "1",
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
           let flags = UInt64(report["fun"] as? String ?? "", radix: 16) {
            report["fun"] = String(flags | (UInt64(1) << 10), radix: 16)
        }
        publish()
        spoolPrint?.cancel(); spoolPrint = nil
        if let mode = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SPOOL_PRINT"],
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            spoolPrint = StudioSpoolUIFixture.run(self, stopAt: mode == "stop-40" ? 40 : nil)
        }
    }

    func detach() {
        event = nil; change?.cancel(); reading?.cancel(); delayedFanReport?.cancel(); heldFanGear = nil; spoolPrint?.cancel()
        delayedControlReports.values.forEach { $0.cancel() }; delayedControlReports = [:]; delayedLampModes = [:]
    }

    /// Explicitly synthetic topology: AMS 2 Pro on B, AMS HT on A.
    static func seedTrackSwitch(_ report: inout [String: Any]) {
        let aux = UInt64(report["aux"] as? String ?? "0", radix: 16) ?? 0
        report["aux"] = String(aux | (1 << 29), radix: 16)
        var device = report["device"] as? [String: Any] ?? [:]
        device["fila_switch"] = ["in": [1, -1], "out": [0, 1], "stat": 0]
        report["device"] = device
        var ams = report["ams"] as? [String: Any] ?? [:]
        var units = ams["ams"] as? [[String: Any]] ?? []
        for index in units.indices {
            let old = UInt64(units[index]["info"] as? String ?? "0", radix: 16) ?? 0
            let port: UInt64 = units[index]["id"] as? String == "128" ? 1 : 0
            units[index]["info"] = String((old & ~(UInt64(15) << 8) & ~(UInt64(15) << 24)) | (14 << 8) | (port << 24), radix: 16)
        }
        ams["ams"] = units; report["ams"] = ams
    }

    func publish() {
        guard let event, let data = try? JSONSerialization.data(withJSONObject: ["print": report]) else { return }
        event(.message(data))
    }

    /// The checking and blocked HT variants answer reads with synthetic status changes.
    func publishRequestedStatus(interactive: Bool) {
        if checkingDryingRequestsRemaining > 0 {
            if interactive {
                // On the first read, a sibling begins drying while the selected
                // HT still checks. Only the second read changes the HT's state.
                let sibling = checkingDryingRequestsRemaining == 2
                checkingDryingRequestsRemaining -= 1
                setDryingCheckFixtureActivity(sibling ? "0" : "128", checking: false,
                                              remainingMinutes: sibling ? 57 : 718)
            }
            publish()
            return
        }
        guard blockedDryingRequestsRemaining > 0 else { publish(); return }
        blockedDryingRequestsRemaining -= 1
        if blockedDryingRequestsRemaining == 0 {
            var all = units()
            if let index = all.firstIndex(where: { $0["id"] as? String == "128" && $0["dry_sf_reason"] as? [Int] == [9] }) {
                all[index]["dry_sf_reason"] = [Int]()
                setUnits(all)
            }
        }
        publish()
    }

    private func setDryingCheckFixtureActivity(_ id: String, checking: Bool, remainingMinutes: Int) {
        var all = units()
        guard let index = all.firstIndex(where: { $0["id"] as? String == id }),
              let info = UInt64(all[index]["info"] as? String ?? "", radix: 16) else { return }
        let cleared = info & ~(UInt64(15) << 4) & ~(UInt64(3) << 22)
        let activity: UInt64 = checking ? (1 << 4) : (2 << 4) | (1 << 22)
        all[index]["info"] = String(cleared | activity, radix: 16)
        all[index]["dry_time"] = remainingMinutes
        all[index]["dry_setting"] = ["dry_filament": "PLA", "dry_temperature": 45, "dry_duration": 12]
        all[index]["dry_sf_reason"] = checking ? [Int]() : [6]
        setUnits(all)
    }

    func receive(_ json: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any], object.count == 1,
              let envelope = object.keys.first, var command = object[envelope] as? [String: Any],
              let name = command["command"] as? String,
              let sequence = command["sequence_id"] as? String else { return false }
        command.removeValue(forKey: "sequence_id"); sent.append(command)
        var reply: [String: Any] = ["command": name, "sequence_id": sequence, "result": "success"]
        // Feature fixtures (print controls, options, errors, firmware) first.
        let before = report
        if Self.featureHandlers.contains(where: { $0(self, envelope, name, command, &reply) }) {
            delayFanReportIfRequested(envelope: envelope, command: command, reply: reply, before: before)
            delayControlReportIfRequested(envelope: envelope, command: command, reply: reply, before: before)
            respond(envelope, reply); return true
        }
        guard envelope == "print" else { reply["result"] = "fail"; respond(envelope, reply); return true }
        switch name {
        case "ams_filament_setting": setSlot(command)
        case "extrusion_cali_get": reply["filaments"] = Self.flowProfiles; reply["nozzle_diameter"] = "0.4"
        case "extrusion_cali_sel": updateTray(command["ams_id"] as? Int, command["slot_id"] as? Int) { $0["cali_idx"] = command["cali_idx"] }
        case "ams_change_filament": startChange(command)
        case "ams_control": control(command["param"] as? String)
        case "ams_get_rfid": readTag(command["ams_id"] as? Int, command["slot_id"] as? Int)
        case "ams_user_setting":
            setFlag(0, command["tray_read_option"] as? Bool); setFlag(1, command["startup_read_option"] as? Bool)
            setFlag(17, command["calibrate_remain_flag"] as? Bool)
        case "print_option": setFlag(18, command["auto_switch_filament"] as? Bool)
        case "ams_filament_drying": dry(command)
        case "auto_stop_ams_dry":
            // Bambu's HMS "Stop Drying": stop every AMS that is drying.
            for unit in units() { if let id = unit["id"] as? String, let ams = Int(id) { dry(["ams_id": ams, "mode": 0]) } }
        default: reply["result"] = "fail"
        }
        respond(envelope, reply)
        return true
    }

    typealias FeatureHandler = @MainActor (StudioFilamentUIFixture, String, String, [String: Any], inout [String: Any]) -> Bool
    /// Each returns true when it handled (envelope, command) and edited the reply/report.
    static let featureHandlers: [FeatureHandler] = [
        printControlFixture, printOptionsFixture, printerErrorsFixture, firmwareFixture,
        // Before storage (calibration project_file) and calibration (set with tray_id ≥ 0).
        flowDynamicsFixture, storageFixture, hotendsFixture, calibrationFixture,
    ]

    /// ControlCard may inspect the pending state before explicitly publishing only its fan telemetry.
    /// Like the Sync fixture release, this cannot send a command or reach an ordinary session.
    private static var holdsFanReport: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil &&
            environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] == "filament" &&
            environment["STUDIO_UI_TEST_FAN_REPORT_HOLD"] == "1"
    }
    var canReleaseHeldFanReport: Bool { Self.holdsFanReport && event != nil && heldFanGear != nil }
    func releaseHeldFanReport() {
        guard canReleaseHeldFanReport, let gear = heldFanGear else { return }
        heldFanGear = nil
        report["fan_gear"] = gear
        publish()
    }

    /// This opt-in test delays only the fixture's legacy fan report, never a reply.
    /// Keeping the old fan field also prevents thermal publications confirming early.
    private func delayFanReportIfRequested(envelope: String, command: [String: Any], reply: [String: Any], before: [String: Any]) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
              environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] == "filament",
              (environment["STUDIO_UI_TEST_FAN_REPORT_DELAY"] == "1" || Self.holdsFanReport),
              envelope == "print", reply["result"] as? String == "success",
              command["command"] as? String == "gcode_line",
              (command["param"] as? String)?.hasPrefix("M106 P") == true else { return }
        let gear = report["fan_gear"]
        report["fan_gear"] = before["fan_gear"]
        delayedFanReport?.cancel()
        heldFanGear = nil
        if Self.holdsFanReport {
            heldFanGear = gear; delayedFanReport = nil
            return
        }
        delayedFanReport = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, self.event != nil else { return }
            self.report["fan_gear"] = gear
            self.publish()
        }
    }

    /// Opt-in synthetic delayed telemetry. Acknowledgements still arrive on
    /// time. Only the requested scalar fields are held; unrelated reports can
    /// continue, proving that they cannot prematurely confirm a local request.
    private func delayControlReportIfRequested(envelope: String, command: [String: Any], reply: [String: Any], before: [String: Any]) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
              environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] == "filament",
              environment["STUDIO_UI_TEST_CONTROL_REPORT_DELAY"] == "1",
              reply["result"] as? String == "success" else { return }
        let key: String
        let apply: @MainActor () -> Void
        if envelope == "system", command["command"] as? String == "ledctrl",
           let node = command["led_node"] as? String, let mode = command["led_mode"] as? String {
            key = "lamp"
            delayedLampModes[node] = mode
            let modes = delayedLampModes
            report["lights_report"] = before["lights_report"]
            let currentCFG = UInt64(report["cfg"] as? String ?? "0", radix: 16) ?? 0
            let oldCFG = UInt64(before["cfg"] as? String ?? "0", radix: 16) ?? 0
            report["cfg"] = String((currentCFG & ~(1 << 7)) | (oldCFG & (1 << 7)), radix: 16)
            apply = {
                var lights = self.report["lights_report"] as? [[String: Any]] ?? []
                for (node, mode) in modes {
                    if let index = lights.firstIndex(where: { $0["node"] as? String == node }) { lights[index]["mode"] = mode }
                    else { lights.append(["node": node, "mode": mode]) }
                }
                self.report["lights_report"] = lights
                if let mode = modes["chamber_light"] {
                    let cfg = UInt64(self.report["cfg"] as? String ?? "0", radix: 16) ?? 0
                    self.report["cfg"] = String(mode == "on" ? cfg | (1 << 7) : cfg & ~(1 << 7), radix: 16)
                }
            }
        } else if envelope == "print", command["command"] as? String == "print_speed" {
            key = "speed"
            let level = report["spd_lvl"], percent = report["spd_mag"]
            report["spd_lvl"] = before["spd_lvl"]; report["spd_mag"] = before["spd_mag"]
            let currentCFG = UInt64(report["cfg"] as? String ?? "0", radix: 16) ?? 0
            let oldCFG = UInt64(before["cfg"] as? String ?? "0", radix: 16) ?? 0
            report["cfg"] = String((currentCFG & ~(7 << 8)) | (oldCFG & (7 << 8)), radix: 16)
            apply = {
                self.report["spd_lvl"] = level; self.report["spd_mag"] = percent
                let cfg = UInt64(self.report["cfg"] as? String ?? "0", radix: 16) ?? 0
                self.report["cfg"] = String((cfg & ~(7 << 8)) | (currentCFG & (7 << 8)), radix: 16)
            }
        } else { return }
        delayedControlReports[key]?.cancel()
        delayedControlReports[key] = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard !Task.isCancelled, self.event != nil else { return }
            apply(); self.publish()
            self.delayedControlReports[key] = nil
        }
    }

    private func respond(_ envelope: String, _ reply: [String: Any]) {
        let answer = reply
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard let event = self.event, let data = try? JSONSerialization.data(withJSONObject: [envelope: answer]) else { return }
            event(.message(data))
            self.publish()
        }
    }

    // MARK: Simulated printer

    private func units() -> [[String: Any]] { (report["ams"] as? [String: Any])?["ams"] as? [[String: Any]] ?? [] }
    private func setUnits(_ value: [[String: Any]]) {
        var ams = report["ams"] as? [String: Any] ?? [:]; ams["ams"] = value; report["ams"] = ams
    }

    private func updateTray(_ amsID: Int?, _ slotID: Int?, _ edit: (inout [String: Any]) -> Void) {
        guard let amsID else { return }
        if amsID == 255 || amsID == 254 {
            var slots = report["vir_slot"] as? [[String: Any]] ?? []
            if let index = slots.firstIndex(where: { $0["id"] as? String == String(amsID) }) { edit(&slots[index]) }
            report["vir_slot"] = slots; return
        }
        var all = units()
        guard let unit = all.firstIndex(where: { $0["id"] as? String == String(amsID) }) else { return }
        var trays = all[unit]["tray"] as? [[String: Any]] ?? []
        if let index = trays.firstIndex(where: { $0["id"] as? String == String(slotID ?? 0) }) { edit(&trays[index]) }
        all[unit]["tray"] = trays; setUnits(all)
    }

    /// Feature fixtures: edit a tray by the global index extrusion_cali_* use.
    func updateTray(globalIndex index: Int, _ edit: (inout [String: Any]) -> Void) {
        if index == 255 || index == 254 || (128...135).contains(index) { updateTray(index, 0, edit) }
        else { updateTray(index / 4, index % 4, edit) }
    }

    /// Feature fixtures: one field of a tray (AMS or external spool).
    func trayField(amsID: Int, slotID: Int, _ key: String) -> Any? {
        if amsID == 255 || amsID == 254 {
            return (report["vir_slot"] as? [[String: Any]])?.first { $0["id"] as? String == String(amsID) }?[key]
        }
        let unit = units().first { $0["id"] as? String == String(amsID) }
        return (unit?["tray"] as? [[String: Any]])?.first { $0["id"] as? String == String(slotID) }?[key]
    }

    /// Feature fixtures: the extruder an AMS unit feeds (info bits 8...11).
    func boundExtruder(amsID: Int) -> Int? {
        units().first { $0["id"] as? String == String(amsID) }
            .flatMap { Int(($0["info"] as? String) ?? "", radix: 16) }.map { ($0 >> 8) & 0xF }
    }

    private func setSlot(_ command: [String: Any]) {
        let ams = command["ams_id"] as? Int
        let slot = (ams == 255 || ams == 254) ? 0 : command["slot_id"] as? Int
        updateTray(ams, slot) { tray in
            tray["tray_info_idx"] = command["tray_info_idx"]; tray["setting_id"] = command["setting_id"]
            tray["tray_type"] = command["tray_type"]; tray["tray_color"] = command["tray_color"]
            tray["nozzle_temp_min"] = String(command["nozzle_temp_min"] as? Int ?? 0)
            tray["nozzle_temp_max"] = String(command["nozzle_temp_max"] as? Int ?? 0)
            tray["cols"] = command["cols"] ?? [command["tray_color"] ?? ""]
            if let ctype = command["ctype"] { tray["ctype"] = ctype }
        }
    }

    private func setFlag(_ bit: Int, _ value: Bool?) {
        guard let value else { return }
        var cfg = UInt64(report["cfg"] as? String ?? "0", radix: 16) ?? 0
        if value { cfg |= 1 << UInt64(bit) } else { cfg &= ~(1 << UInt64(bit)) }
        report["cfg"] = String(cfg, radix: 16)
    }

    private var extruders: [[String: Any]] {
        get { ((report["device"] as? [String: Any])?["extruder"] as? [String: Any])?["info"] as? [[String: Any]] ?? [] }
        set {
            var device = report["device"] as? [String: Any] ?? [:]
            var extruder = device["extruder"] as? [String: Any] ?? [:]
            extruder["info"] = newValue; device["extruder"] = extruder; report["device"] = device
        }
    }
    private func setExtruderState(loading: Int?) {
        var device = report["device"] as? [String: Any] ?? [:]
        var extruder = device["extruder"] as? [String: Any] ?? [:]
        // Keep count, current/target extruder and switch state (bits 0...14).
        var state = (extruder["state"] as? Int ?? 2) & 0x7FFF
        if let loading { state |= (loading << 15) | (1 << 19) }
        extruder["state"] = state; device["extruder"] = extruder; report["device"] = device
    }

    private var pendingExternal: (extruderID: Int, target: Int)?

    private func startChange(_ command: [String: Any]) {
        guard let ams = command["ams_id"] as? Int else { return }
        let unload = command["target"] as? Int == 255 && command["slot_id"] as? Int == 255
        let slot = command["slot_id"] as? Int ?? 0
        let external = !unload && (ams == 255 || ams == 254)
        let extruderID: Int
        if let chosen = command["extruder_id"] as? Int, [0, 1].contains(chosen) { extruderID = chosen }
        else if unload, let loaded = extruders.first(where: { (($0["snow"] as? Int ?? -1) >> 8) == ams }), let id = loaded["id"] as? Int { extruderID = id }
        else if ams == 255 { extruderID = 0 } else if ams == 254 { extruderID = 1 }
        else { extruderID = units().first { $0["id"] as? String == String(ams) }.flatMap { Int(($0["info"] as? String) ?? "", radix: 16) }.map { ($0 >> 8) & 0xF } ?? 0 }
        let target = unload ? 0xFFFF : (ams << 8) | (ams >= 128 ? 0 : slot)
        let hadFilament = extruders.first { $0["id"] as? Int == extruderID }.flatMap { $0["info"] as? Int }.map { $0 & 2 != 0 } ?? false
        // External loads stop at "check filament location" and raise the
        // 07FF8007 / 07FE8007 prompt until the owner answers (done / resume).
        let steps = unload ? [2, 3, 4] : (external ? [2, 5, 6] : (hadFilament ? [2, 3, 4, 5, 7] : [2, 5, 7]))
        run(steps, extruderID: extruderID, target: target, finish: !external) {
            guard external else { return }
            self.pendingExternal = (extruderID, target)
            self.editExtruder(extruderID) { $0["stat"] = 8 }
            self.report["print_error"] = Int(Int32(bitPattern: extruderID == 0 ? 0x07FF8007 : 0x07FE8007))
            self.publish()
        }
    }

    private func run(_ steps: [Int], extruderID: Int, target: Int, finish: Bool, then: @escaping @MainActor () -> Void = {}) {
        change?.cancel()
        change = Task { @MainActor in
            self.setExtruderState(loading: extruderID)
            for step in steps {
                self.editExtruder(extruderID) { $0["star"] = target; $0["stat"] = step; $0["temp"] = 220 | (220 << 16) }
                self.publish()
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            }
            if finish {
                self.editExtruder(extruderID) { extruder in
                    extruder["snow"] = target; extruder["star"] = 0xFFFF; extruder["stat"] = 0
                    extruder["info"] = target == 0xFFFF ? 8 : 14; extruder["temp"] = 180 | (0 << 16)
                }
                self.setExtruderState(loading: nil); self.publish()
            }
            then()
        }
    }

    private func editExtruder(_ id: Int, _ edit: (inout [String: Any]) -> Void) {
        var all = extruders
        if let index = all.firstIndex(where: { $0["id"] as? Int == id }) { edit(&all[index]) }
        extruders = all
    }

    private func control(_ param: String?) {
        if let pending = pendingExternal, param == "done" || param == "resume" {
            report["print_error"] = 0
            if param == "done" {
                pendingExternal = nil
                run([7], extruderID: pending.extruderID, target: pending.target, finish: true)
            } else {
                run([5, 6], extruderID: pending.extruderID, target: pending.target, finish: false) {
                    self.editExtruder(pending.extruderID) { $0["stat"] = 8 }
                    self.report["print_error"] = Int(Int32(bitPattern: pending.extruderID == 0 ? 0x07FF8007 : 0x07FE8007))
                    self.publish()
                }
            }
            return
        }
        guard param == "abort" else { return }
        pendingExternal = nil; report["print_error"] = 0
        change?.cancel(); setExtruderState(loading: nil)
        var all = extruders
        for index in all.indices { all[index]["stat"] = 0; all[index]["star"] = 0xFFFF }
        extruders = all; publish()
    }

    private func readTag(_ amsID: Int?, _ slotID: Int?) {
        guard let amsID else { return }
        let bit = amsID >= 128 ? 16 + amsID - 128 : amsID * 4 + (slotID ?? 0)
        var ams = report["ams"] as? [String: Any] ?? [:]
        ams["tray_reading_bits"] = String(1 << bit, radix: 16); report["ams"] = ams
        reading?.cancel()
        reading = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            var ams = self.report["ams"] as? [String: Any] ?? [:]
            ams["tray_reading_bits"] = "0"; self.report["ams"] = ams; self.publish()
        }
    }

    private func dry(_ command: [String: Any]) {
        guard let amsID = command["ams_id"] as? Int else { return }
        var all = units()
        guard let index = all.firstIndex(where: { $0["id"] as? String == String(amsID) }),
              var info = Int(all[index]["info"] as? String ?? "", radix: 16) else { return }
        info &= ~(0xF << 4); info &= ~(3 << 22)
        if command["mode"] as? Int == 1 {
            info |= (2 << 4) | (1 << 22)
            all[index]["dry_time"] = (command["duration"] as? Int ?? 0) * 60
            all[index]["dry_setting"] = ["dry_filament": command["filament"] ?? "", "dry_temperature": command["temp"] ?? 0,
                                         "dry_duration": command["duration"] ?? 0]
        } else {
            all[index]["dry_time"] = 0
            all[index]["dry_setting"] = ["dry_filament": "", "dry_temperature": -1, "dry_duration": -1]
        }
        all[index]["info"] = String(info, radix: 16); setUnits(all)
    }

    static let flowProfiles: [[String: Any]] = [
        ["cali_idx": 1, "filament_id": "GFA00", "setting_id": "GFSA00", "name": "PLA Basic HF test", "k_value": "0.018",
         "n_coef": "1.4", "extruder_id": 0, "nozzle_id": "HH00-0.4", "nozzle_pos": 0, "nozzle_diameter": "0.4"],
        ["cali_idx": 2, "filament_id": "GFA01", "setting_id": "GFSA01", "name": "PLA Matte", "k_value": "0.024",
         "n_coef": "1.4", "extruder_id": 0, "nozzle_id": "HS00-0.4", "nozzle_pos": 0, "nozzle_diameter": "0.4"],
        ["cali_idx": 3, "filament_id": "GFA01", "setting_id": "GFSA01", "name": "PLA Matte rack", "k_value": "0.022",
         "n_coef": "1.4", "extruder_id": 0, "nozzle_id": "HS00-0.4", "nozzle_pos": 18, "nozzle_diameter": "0.4"],
        ["cali_idx": 4, "filament_id": "GFG02", "setting_id": "GFSG02", "name": "PETG HF", "k_value": "0.035",
         "n_coef": "1.4", "extruder_id": 1, "nozzle_id": "HS00-0.4", "nozzle_pos": 1, "nozzle_diameter": "0.4"],
    ]

    /// H2C (O1C2) idle: AMS 2 Pro on the right with three spools, AMS HT on
    /// the left drying PETG, external spools on both sides. The Bambu Lab spools carry tags that
    /// pass Bambu's "01" gate and synthetic tray_uuid values (ASCII "SYNTHETIC" then a slot
    /// number), so the spool inventory can recognise them offline; no real tag is involved.
    static let initial = #"""
    {"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","mc_percent":0,
    "cfg":"60003","fun":"1000000000000000","fun2":"800020","aux":"0","stat":"0","flag3":8200,"home_flag":0,
    "cali_version":3,"ams_status":0,"bed_temper":24,"bed_target_temper":0,"chamber_temper":26,
    "device":{"extruder":{"state":2,"info":[
      {"id":0,"info":14,"snow":1,"star":65535,"stat":0,"temp":180,"hnow":0,"filam_bak":[3]},
      {"id":1,"info":8,"snow":65535,"star":65535,"stat":0,"temp":26,"hnow":1,"filam_bak":[]}]},
     "nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS00","stat":0,"wear":2},{"id":1,"diameter":0.4,"type":"HS00","stat":0,"wear":1},
       {"id":16,"diameter":0.4,"type":"HH00","stat":0,"wear":0},{"id":18,"diameter":0.4,"type":"HS00","stat":0,"wear":0}]}},
    "ams":{"ams_exist_bits":"11","tray_exist_bits":"10007","tray_reading_bits":"0","insert_flag":true,"power_on_flag":true,
     "calibrate_remain_flag":true,"ams":[
      {"id":"0","info":"40000003","humidity_raw":"38","humidity":"4","temp":"27.5","dry_time":0,"dry_sf_reason":[],
       "dry_setting":{"dry_filament":"","dry_temperature":-1,"dry_duration":-1},"tray":[
        {"id":"0","tag_uid":"A1B2C3D4E5F60108","tray_uuid":"53594E5448455449430000000000A001","tray_info_idx":"GFA00","setting_id":"GFSA00","tray_type":"PLA","tray_sub_brands":"PLA Basic",
         "tray_color":"FFFFFFFF","cols":["FFFFFFFF"],"ctype":2,"nozzle_temp_min":"190","nozzle_temp_max":"230","remain":82,"tray_weight":"1000","cali_idx":-1,"k":0.02},
        {"id":"1","tag_uid":"B1B2C3D4E5F60108","tray_uuid":"53594E5448455449430000000000A002","tray_info_idx":"GFA01","setting_id":"GFSA01","tray_type":"PLA","tray_sub_brands":"PLA Matte",
         "tray_color":"161616FF","cols":["161616FF"],"ctype":2,"nozzle_temp_min":"190","nozzle_temp_max":"230","remain":45,"tray_weight":"1000","cali_idx":2,"k":0.024},
        {"id":"2","tag_uid":"0000000000000000","tray_info_idx":"GFG99","setting_id":"","tray_type":"PETG","tray_color":"F98C36FF",
         "cols":["F98C36FF"],"nozzle_temp_min":"220","nozzle_temp_max":"260","remain":-1,"cali_idx":-1},
        {"id":"3"}]},
      {"id":"128","info":"40400124","humidity_raw":"21","humidity":"5","temp":"58.0","dry_time":185,"dry_sf_reason":[6],
       "dry_setting":{"dry_filament":"PETG","dry_temperature":65,"dry_duration":6},"tray":[
        {"id":"0","tag_uid":"C1B2C3D4E5F60108","tray_uuid":"53594E54484554494300000000008001","tray_info_idx":"GFG02","setting_id":"GFSG02","tray_type":"PETG","tray_sub_brands":"PETG HF",
         "tray_color":"2850E0FF","cols":["2850E0FF"],"ctype":2,"nozzle_temp_min":"230","nozzle_temp_max":"260","remain":60,"tray_weight":"1000","cali_idx":4}]}]},
    "vir_slot":[{"id":"255","tag_uid":"0000000000000000","tray_info_idx":"","tray_type":"","tray_color":"","remain":0},
     {"id":"254","tag_uid":"0000000000000000","tray_info_idx":"GFU99","setting_id":"","tray_type":"TPU","tray_color":"0ACC38FF",
      "nozzle_temp_min":"200","nozzle_temp_max":"240","remain":0}]}}
    """#
}

/// The spool inventory's offline proof (STUDIO_UI_TEST_SPOOL_PRINT=finish or stop-40): a counted
/// Generic PETG spool in A3 with 640 g left and the plan of a 120 g print from it are written to
/// the test session's spools file once, as Studio writes a plan when it sends a print; then the
/// fixture printer runs that print, RUNNING 0→100 % and FINISH, or holds at 40 % until the
/// existing Stop control fails it. Synthetic values only; nothing reaches a printer.
enum StudioSpoolUIFixture {
    static let marker = "fixture-spool-print"
    static let plannedGrams = 120.0
    static let printerSerial = "STUDIOTEST0001"

    /// Runs before the app's inventory opens the file. A relaunch of the same session keeps
    /// what is there, so a settled print stays settled.
    @MainActor static func seed(environment: [String: String]) {
        guard environment["STUDIO_UI_TEST_SPOOL_PRINT"] != nil, environment["STUDIO_UI_TEST_SESSION"] != nil else { return }
        let url = StudioSpoolInventory.applicationURL(environment: environment)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let inventory = StudioSpoolInventory(url: url)
        let printer = StudioRemotePrintPolicy.printerSerialSHA256(printerSerial)
        let slot = StudioFilamentSlot(amsID: 0, slotID: 2)
        let draft = StudioSpoolDraft(name: "Generic PETG", filamentID: "GFG99", material: "PETG", colors: ["F98C36FF"], remainingGrams: 640)
        guard let spool = inventory.add(draft, mountOn: slot, printerSHA256: printer) else { return }
        var usage = StudioSpoolUsage(jobID: UUID(), printerSHA256: printer, createdAt: Date(),
                                     lines: [.init(slot: slot, plannedGrams: plannedGrams, spoolID: spool.id)])
        usage.marker = marker
        inventory.recordUsage(usage)
    }

    @MainActor static func run(_ fixture: StudioFilamentUIFixture, stopAt: Double?) -> Task<Void, Never> {
        Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            fixture.report["gcode_file"] = marker + ".gcode.3mf"
            fixture.report["subtask_name"] = "Spool fixture print"
            fixture.report["gcode_state"] = "PREPARE"; fixture.report["mc_percent"] = 0
            fixture.publish()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            var percent = 0
            fixture.report["gcode_state"] = "RUNNING"
            while percent <= 100 {
                // Stop (the print controls' simulator) or a pause takes the print out of RUNNING.
                let state = fixture.report["gcode_state"] as? String
                if state == "FAILED" { return }
                if state == "RUNNING" {
                    fixture.report["mc_percent"] = percent
                    fixture.publish()
                    if let stopAt, Double(percent) >= stopAt {
                        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                        continue
                    }
                    percent += 20
                }
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            }
            fixture.report["gcode_state"] = "FINISH"; fixture.report["mc_percent"] = 100
            fixture.publish()
        }
    }
}
#endif
