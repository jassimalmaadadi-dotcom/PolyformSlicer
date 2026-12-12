import SwiftUI
import UIKit
import os

// The iPhone app (owner, 15 Nov 2026): one universal app. An iPad keeps the
// whole slicer in landscape; an iPhone is the printer app in portrait (Printer,
// Files, Calibrate, Settings) and never creates the slicer engine. Everything
// here is pure: what launches, which sections fold, and the one line a folded
// section shows. The views are in StudioPhoneRoot.swift and StudioPhoneDevice.swift.

/// What this device launches. Decided once, from the device's idiom.
enum StudioPhoneLaunch {
    enum Kind: Equatable, Sendable {
        /// The iPad: Prepare, Preview and Device, with the slicer engine.
        case slicer
        /// The iPhone: the printer only. No project model, so no engine.
        case printerOnly
    }

    static func kind(idiom: UIUserInterfaceIdiom) -> Kind { idiom == .phone ? .printerOnly : .slicer }

    @MainActor static var current: Kind { kind(idiom: UIDevice.current.userInterfaceIdiom) }
    @MainActor static var isPhone: Bool { current == .printerOnly }

    /// The project model owns the slicer bridge, and the bridge makes the engine on its
    /// first command. Only the slicer app makes the model, so an iPhone has no engine at all.
    static func createsSlicer(_ kind: Kind) -> Bool { kind == .slicer }

    /// The tables decoded off the main thread at launch: the printer's error list on both,
    /// the slicer's settings layout and nozzle rules only where there is a slicer.
    static func warmsSlicerTables(_ kind: Kind) -> Bool { kind == .slicer }

    static let log = Logger(subsystem: "org.polyform.Studio", category: "launch")
}

/// How many slicer bridges this process has made (StudioModel.init makes the only one).
/// The iPhone app keeps it at zero; its screen tests read it from the Printer tab.
@MainActor enum StudioEngineCensus {
    private(set) static var bridges = 0
    static func bridgeCreated() { bridges += 1 }
}

/// "iPhone" or "iPad", for the few sentences that name this device.
enum StudioDeviceWord {
    /// Settled once at launch on the main thread (StudioWorkspaceRuntime), then only read, so
    /// messages made off the main thread can name the device too.
    nonisolated(unsafe) private static var settled: String?

    @MainActor static func settle() { settled = StudioPhoneLaunch.isPhone ? "iPhone" : "iPad" }

    static var name: String {
        if let settled { return settled }
        // Hosted unit tests make no runtime: the device decides, read on the main thread.
        if Thread.isMainThread { return MainActor.assumeIsolated { StudioPhoneLaunch.isPhone ? "iPhone" : "iPad" } }
        return "iPad"
    }
}

// MARK: - Sections

/// The Printer tab's sections. Camera and Print/Status stay open.
enum StudioPhoneSection: String, CaseIterable, Identifiable, Sendable {
    case camera, print, temperatures, filament, move, fanLight
    var id: String { rawValue }
    var canFold: Bool { self != .camera && self != .print }

    /// "Print" while a job runs, "Status" when nothing does.
    func title(printing: Bool) -> String {
        switch self {
        case .camera: return "Camera"
        case .print: return printing ? "Print" : "Status"
        case .temperatures: return "Temperatures"
        case .filament: return "Filament"
        case .move: return "Move"
        case .fanLight: return "Fans"
        }
    }

    /// A new phone starts with the camera and job visible. Saved choices can open the details.
    var foldedByDefault: Bool { canFold }

    /// One saved choice per section (and per isolated screen-test session).
    static func storageKey(_ section: StudioPhoneSection,
                           environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let session = environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return "studio.phone.folded." + section.rawValue + (session.map { "." + $0.uuidString } ?? "")
    }

    static func isFolded(_ section: StudioPhoneSection, defaults: UserDefaults = .standard,
                         environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard section.canFold else { return false }
        return defaults.object(forKey: storageKey(section, environment: environment)) as? Bool ?? section.foldedByDefault
    }

    /// The move step the Move section uses (1 or 10 mm), kept between visits.
    static var jogStepKey: String {
        let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return "studio.phone.jogStep" + (session.map { "." + $0.uuidString } ?? "")
    }
}

// MARK: - Summaries

/// A section header's one line. A folded section shows it; an open one shows its content.
struct StudioPhoneSummary: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case plain, hot, live, attention }
    enum Part: Equatable, Sendable {
        case text(String, Tone)
        /// A spool's colour (RRGGBB or RRGGBBAA).
        case swatch(String)
        /// A slot with no spool.
        case emptySwatch
        /// The small red dot before "Live".
        case liveDot
    }
    var parts: [Part]
    /// The same line in words, for VoiceOver and the screen tests.
    var spoken: String

    static let none = StudioPhoneSummary(parts: [], spoken: "")

    static func text(_ value: String, tone: Tone = .plain) -> StudioPhoneSummary {
        StudioPhoneSummary(parts: [.text(value, tone)], spoken: value)
    }

    var isEmpty: Bool { parts.isEmpty }
}

enum StudioPhoneSummaries {
    enum Camera: Equatable, Sendable { case live, connecting, off, unavailable, waiting, unsupported, failed }

    static func camera(_ state: Camera) -> StudioPhoneSummary {
        switch state {
        case .live: return StudioPhoneSummary(parts: [.liveDot, .text("Live", .plain)], spoken: "Live")
        case .connecting: return .text("Connecting…")
        case .waiting: return .text("Waiting")
        case .unsupported: return .text("Unsupported video format")
        case .failed: return .text("Camera unavailable")
        case .off: return .text("Off")
        case .unavailable: return .text("Not set up")
        }
    }

    /// The print in one line: "42% · 1h 26m left", "Paused · 42%", or the idle word.
    static func print(_ snapshot: StudioPrinterSnapshot?, isCurrent: Bool, stopped: Bool, waiting: String) -> StudioPhoneSummary {
        guard let snapshot else { return .text(waiting) }
        if StudioDevicePresentation.isActiveJob(snapshot), !stopped {
            guard isCurrent else { return .text("Status out of date") }
            let percent = snapshot.progress.map { StudioDevicePresentation.number($0) + "%" }
            switch snapshot.state {
            case "PAUSE":
                return .text(["Paused", percent].compactMap { $0 }.joined(separator: " · "), tone: .attention)
            case "PREPARE", "SLICING":
                return .text("Getting ready")
            default:
                let left = snapshot.remainingMinutes.map { StudioDevicePresentation.duration($0) + " left" }
                return .text([percent, left].compactMap { $0 }.joined(separator: " · ").nonEmpty ?? "Printing")
            }
        }
        let idle = StudioDevicePresentation.idle(snapshot, isCurrent: isCurrent, stopped: stopped)
        return .text(idle?.title ?? StudioDevicePresentation.idleHeading(snapshot, isCurrent: isCurrent, stopped: stopped))
    }

    /// Every heater's reading in the printer's order (left, right, bed, chamber); a heater
    /// with a target, or still hot, in orange.
    static func temperatures(_ report: StudioPrintControlReport?, isCurrent: Bool) -> StudioPhoneSummary {
        guard let report else { return .none }
        var parts: [StudioPhoneSummary.Part] = []
        var spoken: [String] = []
        for heater in report.heaters {
            let reading = report.reading(heater)
            guard let current = reading.current else { continue }
            // The same test as the iPad's board: a target, or still hot without one.
            let hot = isCurrent && ((reading.target ?? 0) > 0 || current >= StudioPrintControlPresentation.hotWithoutTarget)
            if !parts.isEmpty { parts.append(.text("·", .plain)) }
            let value = StudioDevicePresentation.number(current.rounded()) + "°"
            parts.append(.text(value, hot ? .hot : .plain))
            spoken.append(report.title(heater) + " " + value)
        }
        return StudioPhoneSummary(parts: parts, spoken: spoken.joined(separator: ", "))
    }

    /// The first unit's spools as colour dots, then its name ("AMS 1"), and "+1" for each further unit.
    static func filament(_ snapshot: StudioPrinterSnapshot?) -> StudioPhoneSummary {
        guard let snapshot else { return .none }
        let units = snapshot.ams.filter { $0.isPresent != false && $0.traysReported }
        var parts: [StudioPhoneSummary.Part] = []
        var spoken: [String] = []
        if let unit = units.first {
            for tray in unit.trays {
                if tray.isPresent == false { parts.append(.emptySwatch); continue }
                if let hex = SlotColor.trayColors(tray).first { parts.append(.swatch(hex)) } else { parts.append(.emptySwatch) }
            }
            let name = StudioDevicePresentation.amsName(unit)
            parts.append(.text(name, .plain))
            let loaded = unit.trays.filter { $0.isPresent != false }.count
            spoken.append(name + ", " + (loaded == 1 ? "1 spool" : "\(loaded) spools"))
            if units.count > 1 {
                parts.append(.text("+\(units.count - 1)", .plain))
                spoken.append(units.count == 2 ? "1 more unit" : "\(units.count - 1) more units")
            }
        } else if snapshot.externalSpoolsReported {
            let present = snapshot.externalSpools.filter { $0.isPresent != false && !SlotColor.trayColors($0).isEmpty }
            for tray in present { if let hex = SlotColor.trayColors(tray).first { parts.append(.swatch(hex)) } }
            parts.append(.text(present.count == 1 ? "1 spool" : "\(present.count) spools", .plain))
            spoken.append(present.count == 1 ? "1 spool" : "\(present.count) spools")
        } else {
            return .text("Not reported")
        }
        return StudioPhoneSummary(parts: parts, spoken: spoken.joined(separator: ", "))
    }

    /// "10 mm steps", or that moving waits for the print.
    static func move(_ report: StudioPrintControlReport?, step: Int) -> StudioPhoneSummary {
        if report?.motionLocked == true { return .text("After print") }
        return .text("\(step) mm steps")
    }

    /// Part cooling is the Fans shortcut's readout.
    static func fanLight(_ report: StudioPrintControlReport?) -> StudioPhoneSummary {
        guard let parts = report?.fans.first(where: { $0.id == 1 }) else { return .none }
        switch parts.status {
        case .adjustable: return .text(parts.step > 0 ? "Part cooling \(parts.step * 10)%" : "Fan off")
        case .automatic: return .text("Fan auto")
        case .off: return .text("Fan off")
        }
    }

    /// What an open Filament header says when the printer has one unit: "AMS 1 · 38% humidity".
    static func filamentNote(_ snapshot: StudioPrinterSnapshot?) -> String? {
        guard let snapshot else { return nil }
        let units = snapshot.ams.filter { $0.isPresent != false && $0.traysReported }
        guard units.count == 1, let unit = units.first else { return nil }
        let humidity = unit.humidityPercent.map { StudioDevicePresentation.number($0) + "% humidity" }
        return [StudioDevicePresentation.amsName(unit), humidity].compactMap { $0 }.joined(separator: " · ")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Display-only. The telemetry monitor knows when its own state last changed or
/// was repeated; a temperature delta cannot renew a previous job's state.
struct StudioPhoneJobStatus: Equatable {
    enum Source { case telemetry, companion, unavailable }
    let title: String
    let source: Source

    @MainActor static func read(_ device: StudioDeviceStore, _ controller: StudioControllerStore) -> Self {
        let remote = StudioDevicePresentation.currentPrinterStatus(local: nil, localIsFresh: false,
            controller: controller.status, controllerIsFresh: controller.statusIsFresh,
            monitoringSerialSHA256: device.endpoint.map { StudioControllerConfiguration.sha256(Data($0.serial.utf8)) })
        return make(current: device.activitySnapshotForDisplay, companion: remote,
                    directPhase: device.phase, companionPhase: controller.phase,
                    hasRetainedReport: device.displaySnapshot?.state != nil ||
                        (controller.status?.printer != nil && !controller.statusIsFresh))
    }

    static func make(current: StudioPrinterSnapshot?, companion: StudioDevicePresentation.CurrentPrinterStatus?,
                     directPhase: StudioDeviceStore.Phase, companionPhase: StudioControllerStore.Phase,
                     hasRetainedReport: Bool) -> Self {
        if let current {
            let heading = StudioDevicePresentation.jobState(current.state)
            return Self(title: StudioPrinterActivity.reportedActivity(current)
                        ?? (heading == "Completed" ? "Finished" : heading == "Status not reported" ? "Unknown" : heading),
                        source: .telemetry)
        }
        if let companion {
            return Self(title: companion.heading == "Completed" ? "Finished" : companion.heading, source: .companion)
        }
        if [.disconnected, .failed, .suspended].contains(directPhase),
           [.disconnected, .unavailable].contains(companionPhase) { return Self(title: "Offline", source: .unavailable) }
        if hasRetainedReport { return Self(title: "Status out of date", source: .unavailable) }
        return Self(title: "Unknown", source: .unavailable)
    }
}
