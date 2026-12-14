import Foundation

/// Product copy for reported device data. Physical IDs, profile IDs and wire
/// states are deliberately not used as user-facing names.
enum StudioDevicePresentation {
    /// Display-only observation from a current subscribed LAN session. It
    /// cannot authorize a command, identify a print job or settle an outcome.
    struct LocalPrinterStatus: Equatable, Sendable {
        let serialSHA256: String
        let state: String
    }

    /// Join the two read models only through the CURRENT Connect identity
    /// proof. A retained selection hash or matching display name is insufficient.
    static func localPrinterState(_ local: LocalPrinterStatus?, controller: StudioControllerStatus?,
                                  controllerIsFresh: Bool) -> String? {
        guard controllerIsFresh, let controller, controller.api_version == 1,
              controller.worker.connected, let age = controller.worker.heartbeat_age_seconds,
              age.isFinite, (0...15).contains(age),
              controller.printer?.state == "unknown",
              let identity = controller.printer?.identity, identity.isValid,
              let local, local.serialSHA256 == identity.serial_sha256,
              ["IDLE", "RUNNING", "PAUSE", "PREPARE", "SLICING", "FINISH", "FAILED"].contains(local.state)
        else { return nil }
        return jobState(local.state)
    }

    /// A display warning only. Reuse the exact current-identity join above;
    /// neither this text nor its absence establishes print-command eligibility.
    static func localActiveJobWarning(_ local: LocalPrinterStatus?, controller: StudioControllerStatus?,
                                      controllerIsFresh: Bool) -> String? {
        guard let local, ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(local.state),
              localPrinterState(local, controller: controller, controllerIsFresh: controllerIsFresh) != nil
        else { return nil }
        return "The printer is busy with another job."
    }

    struct CurrentPrinterStatus: Equatable {
        enum Source: Equatable { case local, mac }
        let source: Source
        let heading: String
        /// A summary only when an actual report establishes it. Mac printer
        /// state alone cannot identify a file, its completion time or sender.
        let jobText: String?
    }

    /// Read the stores' existing current-session and selected-printer proofs.
    /// This value is presentation only; it must never feed a command gate.
    @MainActor static func currentPrinterStatus(device: StudioDeviceStore,
                                                controller: StudioControllerStore) -> CurrentPrinterStatus? {
        currentPrinterStatus(local: device.snapshot, localIsFresh: device.statusIsFresh,
            controller: controller.status, controllerIsFresh: controller.statusIsFresh,
            monitoringSerialSHA256: device.endpoint.map { StudioControllerConfiguration.sha256(Data($0.serial.utf8)) })
    }

    /// Fresh local telemetry takes priority. A fresh, identity-bound Mac
    /// state may replace retained local telemetry, but never imports a stale
    /// local job name or invents details for a Mac-only printing observation.
    static func currentPrinterStatus(local: StudioPrinterSnapshot?, localIsFresh: Bool,
                                     controller: StudioControllerStatus?, controllerIsFresh: Bool,
                                     monitoringSerialSHA256: String?, now: Date = Date()) -> CurrentPrinterStatus? {
        if localIsFresh, let local {
            return .init(source: .local, heading: jobState(local.state), jobText: idleJobText(local))
        }
        guard controllerIsFresh, let controller, controller.api_version == 1,
              controller.worker.connected, let heartbeat = controller.worker.heartbeat_age_seconds,
              heartbeat.isFinite, (0...15).contains(heartbeat), let printer = controller.printer,
              let identity = printer.identity, identity.isValid,
              monitoringSerialSHA256 == nil || monitoringSerialSHA256 == identity.serial_sha256 else { return nil }
        let age = now.timeIntervalSince(printer.observed_at)
        guard age.isFinite, (-5...30).contains(age) else { return nil }
        let heading: String
        switch printer.state.lowercased() {
        case "idle": return .init(source: .mac, heading: "Idle", jobText: "No active print")
        case "running", "printing": heading = "Printing"
        case "pause", "paused": heading = "Paused"
        case "prepare", "preparing": heading = "Preparing"
        case "slicing": heading = "Slicing"
        case "heating": heading = "Heating"
        case "calibrating": heading = "Calibrating"
        case "finish", "finished", "completed": heading = "Completed"
        case "failed": heading = "Print failed"
        default: return nil
        }
        return .init(source: .mac, heading: heading, jobText: nil)
    }

    /// Retained telemetry is useful, but must not look like a current reading.
    /// Reported durations are never reduced by the time spent disconnected.
    struct ReportContext {
        let phase: StudioDeviceStore.Phase
        var isCurrent: Bool { phase == .connected }
        // The same titles connected or not (owner, 12 Nov 2026: no connection or technical status
        // on the screen). The header's dot says whether the readings are live.
        var progressTitle: String { "Printing progress" }
        var temperaturesTitle: String { "Temperatures" }
        var currentTemperatureLabel: String { "Current" }
        var filamentsTitle: String { "Filaments" }
        var notice: String? { nil }
        func jobState(_ snapshot: StudioPrinterSnapshot) -> String { StudioDevicePresentation.jobState(snapshot.state) }
        func remainingTime(_ snapshot: StudioPrinterSnapshot) -> String? {
            guard let remaining = StudioDevicePresentation.remainingTime(snapshot) else { return nil }
            return remaining
        }
        func dryingStatus(_ unit: StudioPrinterAMS) -> String? {
            guard let drying = StudioDevicePresentation.dryingStatus(unit) else { return nil }
            return drying
        }
    }

    static func connectionAction(endpoint: StudioPrinterEndpoint?, name: String, host: String,
                                 serial: String, accessCodeChanged: Bool) -> String {
        guard let endpoint else { return "Connect" }
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let serial = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return name == endpoint.name && host == endpoint.host && serial == endpoint.serial && !accessCodeChanged
            ? "Reconnect" : "Update connection"
    }

    static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)))
    }

    static func duration(_ minutes: Double) -> String {
        guard minutes.isFinite else { return "Not reported" }
        let value = max(0, Int(min(minutes, 1_000_000)))
        return value >= 60 ? "\(value / 60)h \(value % 60)m" : "\(value)m"
    }

    // MachineObject::is_in_printing_status / is_printing_finished, pinned 02.08.04.57.
    static func jobState(_ state: String?) -> String {
        switch state {
        case "IDLE": return "Idle"
        case "RUNNING": return "Printing"
        case "PAUSE": return "Paused"
        case "PREPARE": return "Preparing"
        case "SLICING": return "Slicing"
        case "FINISH": return "Completed"
        case "FAILED": return "Print failed"
        default: return "Status not reported"
        }
    }

    static func remainingTime(_ snapshot: StudioPrinterSnapshot) -> String? {
        guard let state = snapshot.state, ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(state),
              let minutes = snapshot.remainingMinutes else { return nil }
        return duration(minutes) + " remaining"
    }

    static func jobTitle(_ snapshot: StudioPrinterSnapshot) -> String {
        if let name = snapshot.jobName, !name.isEmpty { return StudioFlowDynamicsMode.displayJobName(name) }
        return snapshot.state == "IDLE" ? "No active print" : "Print name not reported"
    }

    /// Internal staging addresses are retained in details, not presented as
    /// project names. Never infer the currently open project is this job.
    static func jobDisplayTitle(_ snapshot: StudioPrinterSnapshot, isCurrent: Bool = true) -> String {
        guard isControllerStagedJob(snapshot.jobName) else { return jobTitle(snapshot) }
        switch snapshot.state {
        case "FINISH": return "Completed print"
        case "FAILED": return "Print failed"
        case "IDLE": return "No active print"
        case "RUNNING", "PAUSE", "PREPARE", "SLICING": return isCurrent ? "Current print" : "Print"
        default: return "Print file"
        }
    }

    static func isControllerStagedJob(_ name: String?) -> Bool {
        guard let name, name.hasPrefix("stage-"), name.hasSuffix(".gcode.3mf") else { return false }
        let identifier = String(name.dropFirst(6).dropLast(10))
        guard identifier.count == 36, let parsed = UUID(uuidString: identifier) else { return false }
        return parsed.uuidString.lowercased() == identifier.lowercased()
    }

    // Exact display_name and subseries from resources/printers/*.json. Unknown
    // hardware identifiers are preserved by telemetry, never printed as models.
    static func exactModelName(code: String) -> String? {
        if let rack = StudioRackPrinter(code: code) { return rack.model }
        let names = [
            "BL-P001": "Bambu Lab X1 Carbon", "BL-P002": "Bambu Lab X1",
            "C11": "Bambu Lab P1P", "C12": "Bambu Lab P1S", "C13": "Bambu Lab X1E",
            "N1": "Bambu Lab A1 mini", "N2S": "Bambu Lab A1",
            "N6": "Bambu Lab X2D", "N6-V2": "Bambu Lab X2D",
            "N7": "Bambu Lab P2S", "N7-V2": "Bambu Lab P2S",
            "N8": "Bambu Lab N8", "N8-V2": "Bambu Lab N8", "N9": "Bambu Lab A2L",
            "O1C": "Bambu Lab H2C", "O1C2": "Bambu Lab H2C", "O1C2-V2": "Bambu Lab H2C",
            "O1D": "Bambu Lab H2D", "O1D-V2": "Bambu Lab H2D",
            "O1E": "Bambu Lab H2D Pro", "O1E-V2": "Bambu Lab H2D Pro",
            "O1S": "Bambu Lab H2S", "O1S-V2": "Bambu Lab H2S"
        ]
        return names[code]
    }

    static func modelName(_ snapshot: StudioPrinterSnapshot) -> String {
        if let model = snapshot.printerModel, let name = exactModelName(code: model) { return name }
        if let product = snapshot.productName, !product.isEmpty { return exactModelName(code: product) ?? product }
        return snapshot.printerModel == nil ? "Not reported" : "Model not recognized"
    }

    static func extruderName(_ extruder: StudioPrinterExtruder) -> String {
        switch extruder.side {
        case "left": return "Left nozzle"
        case "right": return "Right nozzle"
        default: return "Nozzle"
        }
    }

    static func orderedExtruders(_ extruders: [StudioPrinterExtruder]) -> [StudioPrinterExtruder] {
        extruders.enumerated().sorted {
            let left = $0.element.side == "left" ? 0 : $0.element.side == "right" ? 1 : 2
            let right = $1.element.side == "left" ? 0 : $1.element.side == "right" ? 1 : 2
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }

    static func temperature(_ value: Double?) -> String {
        value.map { number($0) + " °C" } ?? "—"
    }

    // DevAms::GetDisplayName normalizes each AMS family to its visible number.
    static func amsName(_ unit: StudioPrinterAMS) -> String {
        let name: String
        switch unit.typeCode {
        case 1: name = "AMS"
        case 2, 5: name = "AMS Lite"
        case 3: name = "AMS 2 Pro"
        case 4: name = "AMS HT"
        default: name = "AMS"
        }
        guard let id = unit.id.flatMap(Int.init),
              ([1, 2, 3].contains(unit.typeCode ?? -1) && (0...3).contains(id))
                || (unit.typeCode == 5 && (16...31).contains(id))
                || (unit.typeCode == 4 && (128...152).contains(id)) else { return name }
        let index = id > 127 ? id - 127 : (16...31).contains(id) ? id - 15 : id + 1
        return name + " " + String(index)
    }

    static func slotName(_ tray: StudioPrinterTray, unit: StudioPrinterAMS? = nil) -> String {
        guard let id = tray.id.flatMap(Int.init), (0...3).contains(id) else { return "Slot" }
        // A1... for four-slot AMS units; AMS HT as HT-A..., the way Bambu's
        // Device page and this app's slot sheet name it. Fall back without
        // inventing an address.
        if let amsID = unit?.id.flatMap(Int.init) {
            if unit?.typeCode == 4, (128...152).contains(amsID) {
                return "HT-" + String(UnicodeScalar(65 + amsID - 128)!)
            }
            if [1, 2, 3].contains(unit?.typeCode ?? -1), (0...25).contains(amsID) {
                return String(UnicodeScalar(65 + amsID)!) + String(id + 1)
            }
        }
        return "Slot \(id + 1)"
    }

    static func externalSpoolName(_ tray: StudioPrinterTray) -> String {
        switch tray.side {
        case "left": return "Left spool"
        case "right": return "Right spool"
        default: return "External spool"
        }
    }

    static func materialName(_ tray: StudioPrinterTray) -> String {
        if tray.isPresent == false { return "Empty" }
        if let material = tray.material, !material.isEmpty { return material }
        return tray.isPresent == true ? "Filament not set" : "Not reported"
    }

    /// `spool`: the inventory's amount for this slot's spool, used only when the printer gives none.
    static func remainingFilament(_ tray: StudioPrinterTray, spool: StudioSpoolAmount? = nil) -> String? {
        guard tray.isPresent != false else { return nil }
        if let grams = tray.remainingGrams { return number(grams) + " g remaining" }
        if let percent = tray.remainingPercent { return "≈" + number(percent) + "% remaining" }
        return spool.map { $0.text + " remaining" }
    }

    // DevAms::DryStatus. These labels never imply a control is available.
    static func dryingStatus(_ unit: StudioPrinterAMS) -> String? {
        let title: String
        switch unit.dryingState {
        case nil:
            // Without remote-drying status bits, Bambu infers drying from dry_time > 0.
            guard let minutes = unit.remainingDryMinutes, minutes > 0 else { return nil }
            return "Drying · " + duration(minutes) + " remaining"
        case 0: return nil
        case 1: title = "Checking before drying"
        case 2: title = unit.dryingSubstate == 1 ? "Heating for drying" : "Drying"
        case 3: title = "Cooling"
        case 4: title = "Stopping drying"
        case 5: return "Drying needs attention"
        case 6: return "Drying heater needs attention"
        case 7: return "Factory testing"
        default: return nil
        }
        if unit.dryingState != 1, let minutes = unit.remainingDryMinutes, minutes > 0 {
            return title + " · " + duration(minutes) + " remaining"
        }
        return title
    }

    static func hotendLocation(_ nozzle: StudioPrinterNozzle, snapshot: StudioPrinterSnapshot) -> String {
        if nozzle.location == "extruder" {
            if let extruder = snapshot.extruders.first(where: { $0.id == nozzle.position }) {
                return extruderName(extruder)
            }
            return "Installed nozzle"
        }
        // DevNozzle::GetDisplayLocation: physical rack positions display +1.
        if nozzle.location == "rack", let position = nozzle.position, position >= 0 {
            return "Rack slot \(position + 1)"
        }
        return "Hotend"
    }

    static func hotendSize(_ nozzle: StudioPrinterNozzle) -> String {
        nozzle.diameter.map { number($0) + " mm" } ?? "Size not reported"
    }

    static func hotendDetails(_ nozzle: StudioPrinterNozzle) -> String? {
        let parts = [nozzle.materialName, nozzle.flowName].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    struct HotendGroup: Identifiable {
        let id: String
        let title: String
        let nozzles: [StudioPrinterNozzle]
    }

    static func hotendGroups(_ snapshot: StudioPrinterSnapshot) -> [HotendGroup] {
        let installed = snapshot.nozzles.filter { $0.location == "extruder" }.sorted {
            let left = hotendLocation($0, snapshot: snapshot)
            let right = hotendLocation($1, snapshot: snapshot)
            return left < right
        }
        let rack = snapshot.nozzles.filter { $0.location == "rack" }.sorted { ($0.position ?? .max) < ($1.position ?? .max) }
        let other = snapshot.nozzles.filter { $0.location != "extruder" && $0.location != "rack" }
        return [HotendGroup(id: "toolhead", title: "Toolhead", nozzles: installed),
                HotendGroup(id: "rack", title: "Hotend rack", nozzles: rack),
                HotendGroup(id: "other", title: "Reported hotends", nozzles: other)].filter { !$0.nozzles.isEmpty }
    }

    // MARK: Live activity (stg / stg_cur)

    typealias StageStep = (code: Int, name: String, status: StudioPrinterStageStatus)

    /// What the printer is doing right now during an active job, e.g.
    /// "Auto bed leveling". Omitted when it would only repeat the job state.
    static func activity(_ snapshot: StudioPrinterSnapshot) -> String? {
        guard let state = snapshot.state, ["PREPARE", "RUNNING", "PAUSE"].contains(state),
              let text = snapshot.activity?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.caseInsensitiveCompare(jobState(state)) != .orderedSame else { return nil }
        return text
    }

    /// Paused jobs and pause stages read in orange, never with a spinner.
    static func activityIsPause(_ snapshot: StudioPrinterSnapshot) -> Bool {
        snapshot.state == "PAUSE" || snapshot.stage.map(StudioPrinterStage.isPause) == true
    }

    /// Bambu's calibration-style checklist, shown only while the printer is
    /// still getting ready: an active stage other than Printing (0), no
    /// printed layer yet, and the current stage found in the plan (an
    /// unplanned stage would otherwise show every step as not started).
    static func preparationSteps(_ snapshot: StudioPrinterSnapshot) -> [StageStep] {
        guard let state = snapshot.state, ["PREPARE", "RUNNING", "PAUSE"].contains(state),
              let stage = snapshot.stage, stage != 0, (snapshot.currentLayer ?? 0) <= 0 else { return [] }
        let steps = snapshot.stageSteps
        return steps.contains { $0.status != .upcoming } ? steps : []
    }

    /// "3 of 8": the current step's position, or how many are done.
    static func stepProgress(_ steps: [StageStep]) -> String {
        let position = steps.firstIndex { $0.status == .current }.map { $0 + 1 }
            ?? steps.filter { $0.status == .done }.count
        return "\(position) of \(steps.count)"
    }

    // MARK: Filament feeding each nozzle (extruder.info[].snow)

    /// The spool a nozzle is fed from right now. `slot` is nil when the
    /// printer reports no filament in that nozzle.
    struct NozzleFilament: Equatable, Sendable {
        let slot: String?
        let material: String?
        let color: String?

        /// "A1 PLA", "A1" or "No filament".
        var text: String {
            guard let slot else { return "No filament" }
            return [slot, material].compactMap { $0 }.joined(separator: " ")
        }
        var accessibilityText: String {
            guard let slot else { return "no filament loaded" }
            return "filament " + [slot, material].compactMap { $0 }.joined(separator: ", ")
        }
    }

    /// Bambu's DevExtder::HasFilamentInExt: extruder.info[].info bit 1; nil when not reported.
    static func hasFilament(_ extruder: StudioPrinterExtruder) -> Bool? {
        extruder.rawInfo.flatMap { UInt64($0) }.map { $0 & 2 != 0 }
    }

    /// The filament in a nozzle. Loaded comes from the nozzle's own flag (as
    /// Bambu decides it); snow only says which slot. Nil when not reported.
    static func nozzleFilament(_ extruder: StudioPrinterExtruder, snapshot: StudioPrinterSnapshot) -> NozzleFilament? {
        guard extruder.id != nil, let loaded = hasFilament(extruder) else { return nil }
        guard loaded else { return NozzleFilament(slot: nil, material: nil, color: nil) }
        guard let slot = extruder.currentAMS else { return nil }
        let tray = snapshot.tray(for: slot)
        let material = tray?.material.flatMap { $0.isEmpty ? nil : $0 }
        return NozzleFilament(slot: StudioPrinterSnapshot.slotLabel(slot), material: material, color: tray?.color)
    }

    /// Nozzles currently fed from this tray. AMS trays match on unit and
    /// tray IDs; external spools (no unit) match the tray snow resolves to.
    static func feedingExtruders(_ snapshot: StudioPrinterSnapshot, tray: StudioPrinterTray,
                                 unitID: String?) -> [StudioPrinterExtruder] {
        orderedExtruders(snapshot.extruders).filter { extruder in
            guard hasFilament(extruder) == true, let slot = extruder.currentAMS else { return false }
            if let unitID {
                guard let trayID = tray.id else { return false }
                return sameID(slot.amsID, unitID) && sameID(slot.trayID, trayID)
            }
            return snapshot.tray(for: slot) == tray
        }
    }

    /// Report IDs are decimal strings; compare numerically when possible.
    private static func sameID(_ left: String, _ right: String) -> Bool {
        if let a = Int(left), let b = Int(right) { return a == b }
        return left == right
    }
}

// MARK: - Redesign (Device, batch E1)

extension StudioDevicePresentation {
    /// A job the printer is working on now (or was, in the last report).
    static func isActiveJob(_ snapshot: StudioPrinterSnapshot) -> Bool {
        ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(snapshot.state ?? "")
    }

    /// The estimated finish clock time from the printer's remaining minutes:
    /// "done 7:46 PM", "about 7:46 PM" when the report is not current, with
    /// "tomorrow" (or the weekday) when the finish falls on a later day.
    static func finishTime(_ snapshot: StudioPrinterSnapshot, reportedAt: Date?, isCurrent: Bool = true,
                           now: Date = Date(), timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
        guard isActiveJob(snapshot), let minutes = snapshot.remainingMinutes, minutes >= 0, let reportedAt else { return nil }
        let finish = reportedAt.addingTimeInterval(minutes * 60)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var text = (isCurrent ? "done " : "about ") + StudioFinishTimeFormatters.shared.string(finish, template: "jmm", locale: locale, timeZone: timeZone)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: finish)).day ?? 0
        if days == 1 {
            text += " tomorrow"
        } else if days > 1 {
            text += " " + StudioFinishTimeFormatters.shared.string(finish, template: "EEE", locale: locale, timeZone: timeZone)
        }
        return text
    }

    /// The print card's line when nothing is printing: "No active print" or
    /// "Last print: Bracket, Finished". Nil while a job is active.
    static func idleJobText(_ snapshot: StudioPrinterSnapshot) -> String? {
        guard !isActiveJob(snapshot) else { return nil }
        guard ["IDLE", "FINISH", "FAILED"].contains(snapshot.state) else { return nil }
        let name = snapshot.jobName.flatMap { $0.isEmpty || isControllerStagedJob($0) ? nil : StudioFlowDynamicsMode.displayJobName($0) }
        switch snapshot.state {
        case "FINISH": return name.map { "Last print: \($0), Finished" } ?? "No active print"
        // The heading already says it failed; Bambu keeps FAILED until the next job.
        case "FAILED": return name.map { "Last print: \($0)" } ?? "No active print"
        default: return "No active print"
        }
    }

    /// The stage's Print tab with nothing printing (owner's pick, 11 Nov 2026:
    /// "Ready", the last print, the temperatures, the light). It says "Ready"
    /// only on a current report of an idle printer; anything else keeps the
    /// page layout's wording.
    struct Idle: Equatable {
        struct LastPrint: Equatable { let name: String; let result: String }
        let title: String
        let subtitle: String?
        let lastPrint: LastPrint?
    }

    static func idle(_ snapshot: StudioPrinterSnapshot, isCurrent: Bool, stopped: Bool) -> Idle? {
        guard !isActiveJob(snapshot) else { return nil }
        let ready = isCurrent && !stopped && ["IDLE", "FINISH"].contains(snapshot.state ?? "")
        let name = snapshot.jobName.flatMap { $0.isEmpty || isControllerStagedJob($0) ? nil : StudioFlowDynamicsMode.displayJobName($0) }
        let last: Idle.LastPrint?
        switch snapshot.state {
        case "FINISH": last = name.map { .init(name: $0, result: "Finished") }
        case "FAILED": last = name.map { .init(name: $0, result: stopped ? "Stopped" : "Failed") }
        default: last = nil
        }
        return Idle(title: ready ? "Ready" : idleHeading(snapshot, isCurrent: isCurrent, stopped: stopped),
                    subtitle: ready ? "Nothing is printing" : nil, lastPrint: last)
    }

    static func idleHeading(_ snapshot: StudioPrinterSnapshot, isCurrent: Bool, stopped: Bool) -> String {
        if stopped { return "Stopped" }
        switch snapshot.state {
        case "IDLE", "FINISH": return "Idle"
        // Idle, but still distinct from a finished job. A current error has its own banner.
        case "FAILED": return "Last print failed"
        default: return "Printer status"
        }
    }

    /// The printer-mode line. The printer's reports do not include its LAN-only
    /// or Developer Mode settings, so those read "Unknown" instead of a guess;
    /// only what this connection itself shows is stated.
    static func printerMode(phase: StudioDeviceStore.Phase, remote: Bool, hasPrinter: Bool) -> String {
        // One plain phrase: the printer's reports never name its mode, and the connection has its
        // own row. The help card explains how to switch.
        guard hasPrinter else { return "No printer connected" }
        switch phase {
        case .connected, .stale, .reconnecting, .connecting, .authenticating, .awaitingStatus: return "Not reported by the printer"
        default: return "Unknown while not connected"
        }
    }

    static let printerModeFootnote = "The printer's reports don't say which mode it is in, so Polyform Slicer shows Unknown rather than guessing."

    static func lanSettingsLocation(code: String?) -> String {
        switch code {
        case "C11", "C12": return "Open Settings, then WLAN, on the printer."
        case "N1", "N2S": return "Look for LAN Only on the third page of the printer’s Settings."
        case let code? where exactModelName(code: code) != nil:
            return "Look for LAN Only in the printer’s Settings."
        default: return "Check the printer’s network settings for LAN Only or WLAN."
        }
    }

    static func modeHelp(code: String?) -> [(title: String, text: String)] { [
        ("Before switching", "LAN Only disconnects Bambu cloud services. Leave it off if you rely on cloud access."),
        ("Local connection", lanSettingsLocation(code: code) + " Use the eight-character access code shown on the printer."),
        ("Controls and camera", "Availability depends on the printer and its firmware. Enable Developer Mode if required for local control. Check LAN Only Liveview if your printer offers it."),
        ("Non-local connection", "Pair a Mac or Windows PC on the printer’s network using its six-digit Companion code.")
    ] }

    static let modeChangedText = "The printer's connection dropped. If you just changed its mode (LAN only or Developer Mode), that's expected. Polyform Slicer reconnects automatically."
}

/// finishTime's formatters, one per template, locale and time zone: allocating
/// one and generating its pattern is costly, and it runs on every print card update.
/// `Locale` equality includes the owner's preferences (e.g. 24-hour time).
private final class StudioFinishTimeFormatters: @unchecked Sendable {
    static let shared = StudioFinishTimeFormatters()
    private struct Key: Hashable { let template: String; let locale: Locale; let timeZone: TimeZone }
    private let lock = NSLock()
    private var formatters: [Key: DateFormatter] = [:]

    func string(_ date: Date, template: String, locale: Locale, timeZone: TimeZone) -> String {
        lock.lock(); defer { lock.unlock() }
        let key = Key(template: template, locale: locale, timeZone: timeZone)
        if let formatter = formatters[key] { return formatter.string(from: date) }
        if formatters.count >= 16 { formatters.removeAll() } // Bounded if callers vary locale/zone.
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        formatters[key] = formatter
        return formatter.string(from: date)
    }
}
