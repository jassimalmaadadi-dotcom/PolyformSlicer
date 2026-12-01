import Foundation

/// What the Device board says (owner's pick, 13 Nov 2026). Pure: every word here comes from the
/// printer's own report, so it can be checked without a screen.
enum StudioBoardPresentation {
    struct Step: Equatable {
        let name: String
        let status: StudioPrinterStageStatus
        var paused = false
    }
    struct Fact: Equatable {
        let label: String
        let value: String
    }
    /// The block beside the hours: what the printer is doing, the steps it reported, a problem
    /// when there is one. It keeps one size; `steps` or `facts` fill its lower part.
    struct Status: Equatable {
        enum Tone: Equatable { case normal, warning }
        var headline: String
        var detail: String?
        var tone: Tone = .normal
        var steps: [Step] = []
        var facts: [Fact] = []
        /// There is more to read or something to do about it ("What to do").
        var hasAction = false
    }

    /// As many rows as the block holds.
    static let visibleRows = 6

    /// Nil when nothing is printing and nothing needs the owner: the tile then shows "Ready".
    /// `error` is the printer's current error in Bambu's words; `remembered` the names of the
    /// steps this job went through before it started printing (the printer stops listing them).
    static func status(_ snapshot: StudioPrinterSnapshot, stopped: Bool, error: String?, noticeCount: Int,
                       rackNeedsReview: Bool, remembered: [String], names: StudioFilamentNames = StudioFilamentNames()) -> Status? {
        let alerts = noticeCount == 1 ? "1 printer alert" : "\(noticeCount) printer alerts"
        guard StudioDevicePresentation.isActiveJob(snapshot), !stopped else {
            // Short headlines: "What to do" shares their line.
            if let error { return Status(headline: "Attention", detail: error, tone: .warning, hasAction: true) }
            if noticeCount > 0 { return Status(headline: "Printer", detail: alerts, tone: .warning, hasAction: true) }
            if rackNeedsReview { return Status(headline: "Hotend rack", detail: "Needs review", tone: .warning, hasAction: true) }
            return nil
        }
        let paused = StudioDevicePresentation.activityIsPause(snapshot)
        let activity = StudioDevicePresentation.activity(snapshot)
        let preparing = StudioDevicePresentation.preparationSteps(snapshot)
        var status = Status(headline: paused ? "Paused" : (activity ?? StudioDevicePresentation.jobState(snapshot.state)))
        status.tone = paused || error != nil ? .warning : .normal
        status.hasAction = error != nil || noticeCount > 0
        if let error {
            status.detail = error
        } else if paused, let reason = activity.flatMap(pauseReason) {
            status.detail = reason
        } else if noticeCount > 0 {
            status.detail = alerts
        } else if !preparing.isEmpty {
            status.detail = "Step " + StudioDevicePresentation.stepProgress(preparing) + " before the print"
        } else {
            status.detail = nozzleLine(snapshot, names: names)
        }
        if !preparing.isEmpty {
            status.steps = window(preparing.map { Step(name: $0.name, status: $0.status, paused: paused && $0.status == .current) })
        } else if !remembered.isEmpty {
            status.steps = window(remembered.map { Step(name: $0, status: .done) }
                                  + [Step(name: StudioDevicePresentation.jobState("RUNNING"), status: .current, paused: paused)])
        }
        // Opened in the middle of a print, the steps before it are not known. The block is then
        // its two lines: the layer stands under the print's name, the nozzle and filament in the
        // line above, the speed on its button. Nothing is said twice.
        return status
    }

    /// The names of a getting-ready job's steps, without "Printing" itself (the board adds it as
    /// the step that follows).
    static func stepNames(_ snapshot: StudioPrinterSnapshot) -> [String] {
        StudioDevicePresentation.preparationSteps(snapshot).filter { $0.code != 0 }.map(\.name)
    }

    /// "Pause (nozzle clog)" → "Nozzle clog". Nil for a pause that names no cause.
    static func pauseReason(_ activity: String) -> String? {
        guard let open = activity.firstIndex(of: "("), let close = activity.lastIndex(of: ")"), open < close else { return nil }
        let inner = activity[activity.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        guard let first = inner.first else { return nil }
        return first.uppercased() + inner.dropFirst()
    }

    /// At most `visibleRows` steps, the current one always among them.
    static func window(_ steps: [Step]) -> [Step] {
        guard steps.count > visibleRows else { return steps }
        let current = steps.firstIndex { $0.status == .current } ?? steps.lastIndex { $0.status == .done } ?? 0
        let start = max(0, min(current - 2, steps.count - visibleRows))
        return Array(steps[start..<(start + visibleRows)])
    }

    /// "Right nozzle · PLA Matte": the nozzle that is printing and what it holds.
    static func nozzleLine(_ snapshot: StudioPrinterSnapshot, names: StudioFilamentNames = StudioFilamentNames()) -> String? {
        let parts = [activeNozzle(snapshot), activeFilament(snapshot, names: names)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func activeNozzle(_ snapshot: StudioPrinterSnapshot) -> String? {
        guard snapshot.extruders.count >= 2, let id = StudioPrintControlReport(snapshot).currentExtruderID,
              let extruder = snapshot.extruders.first(where: { $0.id == id }) else { return nil }
        return StudioDevicePresentation.extruderName(extruder)
    }

    static func activeFilament(_ snapshot: StudioPrinterSnapshot, names: StudioFilamentNames = StudioFilamentNames()) -> String? {
        guard let id = StudioPrintControlReport(snapshot).currentExtruderID ?? snapshot.extruders.first?.id,
              let slot = snapshot.loadedSlot(extruderID: id), let tray = snapshot.tray(for: slot) else { return nil }
        return StudioDeviceFilamentPresentation.slotReportedName(tray, names: names) ?? StudioDevicePresentation.materialName(tray)
    }

    /// The big numerals: whole hours and minutes left.
    static func timeParts(_ minutes: Double?) -> (hours: Int, minutes: Int)? {
        guard let minutes, minutes.isFinite, minutes >= 0 else { return nil }
        let value = Int(min(minutes, 1_000_000))
        return (value / 60, value % 60)
    }

    /// "Layer 184 of 420"; "420 layers" before the first layer.
    static func layerLine(_ snapshot: StudioPrinterSnapshot) -> String? {
        if let layer = snapshot.currentLayer, layer > 0 {
            return "Layer \(layer)" + (snapshot.totalLayers.map { " of \($0)" } ?? "")
        }
        return snapshot.totalLayers.flatMap { $0 > 0 ? "\($0) layers" : nil }
    }

    // MARK: Hotends

    struct HotendSlot: Equatable, Identifiable {
        let id: String
        /// "L", "R" for the toolhead; "1"… for the rack's positions.
        let label: String
        let size: String
        let flow: String
        let onToolhead: Bool
        var spoken: String {
            (onToolhead ? (label == "L" ? "Left nozzle" : label == "R" ? "Right nozzle" : "Nozzle") : "Rack slot " + label)
                + ", " + (size == "–" ? "size not reported" : size + " millimeters") + (flow.isEmpty ? "" : ", " + flow)
        }
    }

    static func hotendSlots(_ snapshot: StudioPrinterSnapshot) -> [HotendSlot] {
        var slots: [HotendSlot] = []
        for group in StudioDevicePresentation.hotendGroups(snapshot) where group.id != "other" {
            for (index, nozzle) in group.nozzles.enumerated() {
                let onToolhead = group.id == "toolhead"
                let label: String
                if onToolhead {
                    let side = snapshot.extruders.first { $0.id == nozzle.position }?.side
                    label = side == "left" ? "L" : side == "right" ? "R" : (group.nozzles.count > 1 ? String(index + 1) : "N")
                } else {
                    label = nozzle.position.map { String($0 + 1) } ?? String(index + 1)
                }
                slots.append(.init(id: group.id + "." + label + "." + String(index), label: label,
                                   size: nozzle.diameter.map(StudioDevicePresentation.number) ?? "–",
                                   flow: flowShort(nozzle.flowName), onToolhead: onToolhead))
            }
        }
        return slots
    }

    static func flowShort(_ name: String?) -> String {
        switch name {
        case "Standard": return "Std"
        case "High Flow": return "HF"
        case "TPU High Flow", "TPU285": return "TPU"
        case "E3D High Flow": return "E3D"
        default: return ""
        }
    }
}
