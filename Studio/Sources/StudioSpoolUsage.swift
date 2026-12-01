import Foundation
import Combine
import SwiftUI

/// What a print sent from Studio will take from each spool, and the record of taking it.
///
/// Bambu Studio deducts nothing after a print: its manager only copies the printer's own amount
/// (wgtFilaManagerSync.cpp). The H2C measures no third-party spool, so Studio counts those
/// itself: the plan is written when the print is sent (before the upload, like the job record),
/// the printer's reports are followed to FINISH or FAILED, and the spools are charged once.
/// Prints started elsewhere (the printer's screen, Handy, a USB stick, calibration) aren't
/// counted; the owner types the amount when needed.
struct StudioSpoolUsage: Codable, Equatable, Identifiable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        let amsID: Int
        let slotID: Int
        /// The slice statistics' total grams of the project filaments printed from this slot.
        let plannedGrams: Double
        /// Set only when Studio counts the spool in this slot: a slot the printer measured at
        /// the start is never charged by Studio, so nothing is counted twice.
        let spoolID: UUID?

        var slot: StudioFilamentSlot { .init(amsID: amsID, slotID: slotID) }

        init(slot: StudioFilamentSlot, plannedGrams: Double, spoolID: UUID?) {
            amsID = slot.amsID; slotID = slot.slotID; self.plannedGrams = plannedGrams; self.spoolID = spoolID
        }
    }
    enum Outcome: String, Codable, Sendable {
        /// FINISH: the planned grams.
        case finished
        /// FAILED (cancelled or stopped by an error): the planned grams times the progress reached.
        case stopped
        /// Seen printing, then the printer moved on without the end being seen: the planned grams.
        case estimated
        /// No printer evidence the print ran (a failed upload, or never seen): nothing taken.
        case discarded
    }

    let jobID: UUID
    var id: UUID { jobID }
    let printerSHA256: String
    let createdAt: Date
    var lines: [Line]
    /// The stem of the job's uploaded file ("native-<uuid>"), once the upload has named it.
    var marker: String?
    var maxProgress = 0.0
    /// A report showed this job RUNNING or PAUSE.
    var sawOurs = false
    var settled = false
    var outcome: Outcome?
}

/// The pure settlement rule: one printer report in, the usage and what to take out.
enum StudioSpoolSettlement {
    /// What the ledger reads from one report of one printer.
    struct Report: Equatable, Sendable {
        var printerSHA256: String
        var state: String?
        var gcodeFile: String?
        /// mc_percent, 0...100.
        var progress: Double?
        /// The message itself carried gcode_state and gcode_file (a full report). A field merged
        /// from an earlier message can still hold the previous job's value.
        var isFull: Bool
    }
    struct Charge: Equatable, Sendable {
        let slot: StudioFilamentSlot
        let spoolID: UUID
        let grams: Double
    }

    /// Usages kept once settled, newest first; older ones are dropped from the file.
    static let keptSettled = 50
    /// A plan never seen printing is dropped after this long.
    static let unseenLimit: TimeInterval = 48 * 3600

    /// The marker of an uploaded file: its name up to the first dot, as the start watch uses it.
    static func marker(remoteFile: String?) -> String? {
        guard let remoteFile else { return nil }
        let stem = String(remoteFile.prefix { $0 != "." })
        return stem.isEmpty ? nil : stem
    }

    static func reduce(_ usage: StudioSpoolUsage, report: Report) -> (usage: StudioSpoolUsage, charges: [Charge]?) {
        guard !usage.settled, report.printerSHA256 == usage.printerSHA256,
              let marker = usage.marker, !marker.isEmpty else { return (usage, nil) }
        var next = usage
        let state = report.state?.uppercased() ?? ""
        let file = report.gcodeFile ?? ""
        let ours = file.contains(marker)
        let progress = min(max(report.progress ?? 0, 0), 100)
        if ours {
            switch state {
            case "RUNNING", "PAUSE":
                next.sawOurs = true
                next.maxProgress = max(next.maxProgress, progress)
                return (next, nil)
            case "FINISH":
                guard next.sawOurs || report.isFull else { return (next, nil) }
                return settle(next, fraction: 1, outcome: .finished)
            case "FAILED":
                guard next.sawOurs || report.isFull else { return (next, nil) }
                return settle(next, fraction: max(next.maxProgress, progress) / 100, outcome: .stopped)
            case "IDLE":
                guard next.sawOurs, report.isFull else { return (next, nil) }
                return settle(next, fraction: 1, outcome: .estimated)
            default:
                return (next, nil)
            }
        }
        // Not ours. A delta never settles a print: its other fields may be left from earlier.
        guard report.isFull else { return (next, nil) }
        if next.sawOurs {
            // Seen printing, and now another file or nothing: the end wasn't seen (the iPad was away).
            guard state == "IDLE" || !file.isEmpty else { return (next, nil) }
            return settle(next, fraction: 1, outcome: .estimated)
        }
        // Never seen, and another job is printing: no evidence this one ran.
        if ["RUNNING", "PAUSE"].contains(state), !file.isEmpty { return discard(next) }
        return (next, nil)
    }

    static func discard(_ usage: StudioSpoolUsage) -> (usage: StudioSpoolUsage, charges: [Charge]?) {
        var next = usage
        next.settled = true; next.outcome = .discarded
        return (next, [])
    }

    private static func settle(_ usage: StudioSpoolUsage, fraction: Double, outcome: StudioSpoolUsage.Outcome)
        -> (usage: StudioSpoolUsage, charges: [Charge]?) {
        var next = usage
        next.settled = true; next.outcome = outcome
        let share = min(max(fraction, 0), 1)
        let charges = usage.lines.compactMap { line -> Charge? in
            guard let spoolID = line.spoolID, line.plannedGrams > 0, share > 0 else { return nil }
            return Charge(slot: line.slot, spoolID: spoolID, grams: line.plannedGrams * share)
        }
        return (next, charges)
    }

    /// Takes the charges from the spools. A spool stops at 0 g; with auto-refill on, the rest comes
    /// from the spools loaded in its backup group, in the group's bit order. Never marks used up.
    static func deduct(_ spools: [StudioSpool], charges: [Charge], printer: String,
                       refillGroups: [[StudioFilamentSlot]], now: Date) -> [StudioSpool] {
        var result = spools
        for charge in charges {
            guard let index = result.firstIndex(where: { $0.id == charge.spoolID }) else { continue }
            var left = take(charge.grams, from: index, in: &result, now: now)
            guard left > 0, let group = refillGroups.first(where: { $0.contains(charge.slot) }) else { continue }
            for mate in group where mate != charge.slot && left > 0 {
                guard let other = result.firstIndex(where: { $0.mount?.isAt(mate, printer: printer) == true }),
                      other != index else { continue }
                left = take(left, from: other, in: &result, now: now)
            }
        }
        return result
    }

    private static func take(_ grams: Double, from index: Int, in spools: inout [StudioSpool], now: Date) -> Double {
        let taken = min(max(spools[index].remainingGrams, 0), grams)
        if taken > 0 || spools[index].measured {
            spools[index].remainingGrams = max(spools[index].remainingGrams - taken, 0)
            spools[index].measured = false
            spools[index].updated = now
        }
        return grams - taken
    }
}

extension StudioSpoolInventory {
    /// Writes the plan for a print being sent. Called from the job's `created` callback, before
    /// the upload. False when the spools file is unavailable (nothing will be counted).
    @discardableResult func recordUsage(_ usage: StudioSpoolUsage) -> Bool {
        guard canChange, !usages.contains(where: { $0.jobID == usage.jobID }) else { return false }
        return commit(usages: usages + [usage])
    }

    /// The plan for a print: grams per slot from the slice, and the spool Studio counts in each slot
    /// whose amount the printer doesn't report (StudioFilamentRemainCheck.remainingGrams).
    func plan(jobID: UUID, printerSHA256: String, filaments: [StudioBridgePrintFilament], usedGrams: [Int: Double],
              snapshot: StudioPrinterSnapshot?, now: Date = Date()) -> StudioSpoolUsage {
        var grams: [StudioFilamentSlot: Double] = [:]
        var order: [StudioFilamentSlot] = []
        for filament in filaments {
            guard let mapped = filament.slot, let used = usedGrams[filament.index], used > 0 else { continue }
            let slot = StudioFilamentSlot(amsID: mapped.amsID, slotID: mapped.isExternal ? 0 : mapped.slotID)
            if grams[slot] == nil { order.append(slot) }
            grams[slot, default: 0] += used
        }
        let lines = order.map { slot -> StudioSpoolUsage.Line in
            let printerCounts = snapshot?.tray(for: slot).flatMap(StudioFilamentRemainCheck.remainingGrams) != nil
            let counted = printerCounts ? nil : self.spool(on: slot, printerSHA256: printerSHA256)
            return .init(slot: slot, plannedGrams: grams[slot] ?? 0, spoolID: counted?.id)
        }
        return StudioSpoolUsage(jobID: jobID, printerSHA256: printerSHA256, createdAt: now, lines: lines)
    }

    /// The job record's news: the uploaded file names the marker; a failed job drops its plan.
    func followJobs(_ jobs: [StudioLANPrintJob]) {
        guard canChange else { return }
        var next = usages
        for index in next.indices where !next[index].settled {
            guard let job = jobs.first(where: { $0.id == next[index].jobID }) else { continue }
            if job.state == .failed, !next[index].sawOurs {
                next[index] = StudioSpoolSettlement.discard(next[index]).usage
            } else if next[index].marker == nil, let marker = StudioSpoolSettlement.marker(remoteFile: job.remoteFile) {
                next[index].marker = marker
            }
        }
        if next != usages { commit(usages: Self.trimmed(next)) }
    }

    /// One report of one printer: progress is recorded, and a print that ended is charged, with
    /// the deduction and the settled record in one write so it happens once, even across a relaunch.
    func follow(_ report: StudioSpoolSettlement.Report, refillGroups: [[StudioFilamentSlot]], now: Date = Date()) {
        guard canChange else { return }
        var nextUsages = usages, nextSpools = spools
        for index in nextUsages.indices where !nextUsages[index].settled && nextUsages[index].printerSHA256 == report.printerSHA256 {
            var (usage, charges) = StudioSpoolSettlement.reduce(nextUsages[index], report: report)
            if charges == nil, !usage.sawOurs, now.timeIntervalSince(usage.createdAt) > StudioSpoolSettlement.unseenLimit {
                (usage, charges) = StudioSpoolSettlement.discard(usage)
            }
            nextUsages[index] = usage
            if let charges, !charges.isEmpty {
                nextSpools = StudioSpoolSettlement.deduct(nextSpools, charges: charges, printer: report.printerSHA256,
                                                          refillGroups: refillGroups, now: now)
            }
        }
        if nextUsages != usages || nextSpools != spools { commit(spools: nextSpools, usages: Self.trimmed(nextUsages)) }
    }

    private static func trimmed(_ usages: [StudioSpoolUsage]) -> [StudioSpoolUsage] {
        let settled = usages.filter(\.settled)
        guard settled.count > StudioSpoolSettlement.keptSettled else { return usages }
        let keep = Set(settled.sorted { $0.createdAt > $1.createdAt }.prefix(StudioSpoolSettlement.keptSettled).map(\.jobID))
        return usages.filter { !$0.settled || keep.contains($0.jobID) }
    }
}

/// Follows every printer's reports for the spool inventory: recognising and mounting spools, and
/// settling the plans of prints sent from Studio. App-owned, one for all windows. It reads reports
/// and the job record only; it never sends anything.
@MainActor final class StudioSpoolLedger {
    let inventory: StudioSpoolInventory
    /// The loaded profiles' filament names, for naming a newly seen RFID spool.
    var names: () -> StudioFilamentNames = { StudioFilamentNames() }
    /// Kept with the object it follows (weakly), so a new store or job record that happens to get
    /// a freed one's address is still followed.
    private struct Followed<Object: AnyObject> {
        weak var object: Object?
        let sinks: [AnyCancellable]
    }
    private var reports: [ObjectIdentifier: Followed<StudioDeviceStore>] = [:]
    /// Each window's print job record (every window owns one; they read the same file).
    private var jobs: [ObjectIdentifier: Followed<StudioLANPrinter>] = [:]
    /// The report each printer was last counted at (its status date), so a report seen twice,
    /// once as a report and once as a display change, counts once towards the empty hold.
    private var lastReport: [String: Date] = [:]
    /// Each store's full job reports (gcode_state and gcode_file in the message itself) heard since
    /// its reports were last read, in arrival order. Heard while each message is handled: the store
    /// keeps only its latest message's job fields, and a delta handled in the same main-queue turn
    /// replaces them before the deferred read.
    private var fullJobReports: [ObjectIdentifier: [(state: String, gcodeFile: String)]] = [:]

    init(inventory: StudioSpoolInventory) { self.inventory = inventory }

    /// Every printer's store; a printer added later is bound when the list changes.
    func bind(_ stores: [StudioDeviceStore]) {
        let wanted = Set(stores.map { ObjectIdentifier($0) })
        reports = reports.filter { wanted.contains($0.key) && $0.value.object != nil }
        fullJobReports = fullJobReports.filter { reports[$0.key] != nil }
        for store in stores where reports[ObjectIdentifier(store)]?.object !== store {
            let key = ObjectIdentifier(store)
            fullJobReports[key] = nil
            // Each accepted report ticks statusReports; a display change publishes the snapshot. A
            // printer whose report clock stands still (the offline fixtures) is followed by the second.
            reports[key] = .init(object: store, sinks: [follow(store.statusReports, of: store),
                                                        follow(store.$snapshot.dropFirst(), of: store),
                                                        hearFullJobReports(of: store)])
        }
    }

    /// Synchronous, as each message is handled (the store is main-actor, and so is its subject).
    private func hearFullJobReports(of store: StudioDeviceStore) -> AnyCancellable {
        let key = ObjectIdentifier(store)
        return store.jobObservations.sink { [weak self, weak store] observation in
            MainActor.assumeIsolated {
                guard let self, let store, let observation, observation.report.messageKind == .full,
                      observation.report.presentFields.isSuperset(of: [.gcodeFile, .state]),
                      let serial = store.endpoint?.serial, !serial.isEmpty,
                      observation.printerSerialSHA256 == StudioRemotePrintPolicy.printerSerialSHA256(serial) else { return }
                // An empty or unreadable value has no text: it reads as empty, as the message said.
                var heard = self.fullJobReports[key] ?? []
                heard.append((state: observation.report[.state] ?? "", gcodeFile: observation.report[.gcodeFile] ?? ""))
                // Read at the end of every main-queue turn that published; bounded all the same.
                self.fullJobReports[key] = Array(heard.suffix(16))
            }
        }
    }

    private func follow<P: Publisher>(_ publisher: P, of store: StudioDeviceStore) -> AnyCancellable where P.Failure == Never {
        publisher.receive(on: DispatchQueue.main).sink { [weak self, weak store] _ in
            MainActor.assumeIsolated {
                guard let self, let store else { return }
                self.reportArrived(store)
            }
        }
    }

    /// A window's print job record, for the uploaded file's name and a failed send.
    func follow(_ printer: StudioLANPrinter) {
        jobs = jobs.filter { $0.value.object != nil }
        let key = ObjectIdentifier(printer)
        guard jobs[key]?.object !== printer else { return }
        inventory.followJobs(printer.jobs)
        jobs[key] = .init(object: printer, sinks: [printer.$jobs.receive(on: DispatchQueue.main).sink { [weak self] list in
            MainActor.assumeIsolated { self?.inventory.followJobs(list) }
        }])
    }

    func reportArrived(_ store: StudioDeviceStore) {
        let heard = fullJobReports.removeValue(forKey: ObjectIdentifier(store)) ?? []
        guard let serial = store.endpoint?.serial, !serial.isEmpty, let snapshot = store.snapshot else { return }
        let printer = StudioRemotePrintPolicy.printerSerialSHA256(serial)
        let date = store.lastStatusDate
        let newReport = date == nil || date != lastReport[printer]
        if let date { lastReport[printer] = date }
        inventory.observe(snapshot, printerSHA256: printer, names: names(), newReport: newReport)
        let groups = StudioFilamentRemainCheck.refillGroups(snapshot)
        // Each full report with its own state and file, in order; then the merged snapshot, which
        // may hold fields from earlier messages, as a delta.
        for full in heard {
            inventory.follow(.init(printerSHA256: printer, state: full.state, gcodeFile: full.gcodeFile,
                                   progress: snapshot.progress, isFull: true), refillGroups: groups)
        }
        inventory.follow(.init(printerSHA256: printer, state: snapshot.state, gcodeFile: snapshot.gcodeFile,
                               progress: snapshot.progress, isFull: false), refillGroups: groups)
    }
}

private struct StudioSpoolLedgerKey: EnvironmentKey {
    static let defaultValue: StudioSpoolLedger? = nil
}

extension EnvironmentValues {
    /// The app's spool ledger, so the window that owns the print job record can hand it over.
    var studioSpoolLedger: StudioSpoolLedger? {
        get { self[StudioSpoolLedgerKey.self] }
        set { self[StudioSpoolLedgerKey.self] = newValue }
    }
}
