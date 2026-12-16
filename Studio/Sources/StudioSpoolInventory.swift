import Foundation
import CryptoKit
import SwiftUI

/// Studio's own spool inventory (Filament Manager, phase 1).
///
/// Bambu Studio keeps spools in its cloud only: in LAN-only mode its manager is empty and
/// records nothing (wgtFilaManagerStore.cpp, FilamentManagerVM.cpp). This one is local: one
/// file on this iPad, no network, no login, and it never sends a printer command. Bambu's own
/// rules are kept: an RFID spool is known by its tray_uuid (here only as a hash), a tray is
/// matched in Bambu's order, a spool missing from its slot is held for five reports, and one
/// spool sits in one slot. What the printer can't measure (a third-party spool on an H2C),
/// Studio counts itself (StudioSpoolUsage.swift).
struct StudioSpool: Codable, Equatable, Identifiable, Sendable {
    /// Where a spool sits. Printers are known only by the SHA-256 of their serial.
    struct Mount: Codable, Equatable, Sendable {
        var printerSHA256: String
        var amsID: Int
        var slotID: Int
        /// What the slot reported when the spool went in. Binding is local and sends nothing,
        /// so a later change of the slot's filament or colour means another spool is there.
        var filamentID: String
        var color: String
        /// Consecutive reports with the slot empty (Bambu holds a spool for 5). A `lastMount` keeps
        /// the count only when the spool left because its slot stayed empty.
        var missingReports = 0

        var slot: StudioFilamentSlot { .init(amsID: amsID, slotID: slotID) }
        /// The spool left this slot because the slot stayed empty, not by the owner's hand: the
        /// only way a spool is put back by itself.
        var leftEmpty: Bool { missingReports >= StudioSpoolMatching.missingHold }

        init(printerSHA256: String, slot: StudioFilamentSlot, filamentID: String, color: String) {
            self.printerSHA256 = printerSHA256; amsID = slot.amsID; slotID = slot.slotID
            self.filamentID = filamentID; self.color = color
        }

        func isAt(_ slot: StudioFilamentSlot, printer: String) -> Bool {
            printerSHA256 == printer && amsID == slot.amsID && slotID == slot.slotID
        }
    }

    let id: UUID
    /// "Polymaker PolyLite PLA", from the filament list.
    var name: String
    /// tray_info_idx ("GFA00").
    var filamentID: String
    var material: String
    /// RRGGBBAA (SlotColor.normalized).
    var colors: [String]
    /// 0 gradient, 1 multi-colour, 2 single.
    var colorType: Int
    /// Filament on a full spool: tray_weight when the printer reports it, else 1000 g.
    var fullGrams: Double
    var remainingGrams: Double
    /// True only while the value is a copy of the printer's own grams (remain_g).
    var measured: Bool
    /// SHA-256 of the tray_uuid of a Bambu Lab RFID spool; nil for every other spool.
    var tagDigest: String?
    var mount: Mount?
    /// Where it sat last, for putting it back.
    var lastMount: Mount?
    /// Set only by the owner; Studio never decides a spool is used up.
    var usedUp: Bool
    let created: Date
    var updated: Date
    /// Optional for existing local inventories. Both travel with the spool UUID.
    var note: String? = nil
    var remainingUnknown: Bool? = nil

    var isRFID: Bool { tagDigest != nil }
    // Older RFID records used a full spool as a placeholder for unknown.
    var hasAmount: Bool {
        remainingGrams.isFinite && remainingGrams >= 0 &&
            !(remainingUnknown ?? (isRFID && !measured && remainingGrams == fullGrams))
    }
    /// "≈640 g", or "640 g" for the printer's own figure.
    var amount: StudioSpoolAmount {
        StudioSpoolAmount(grams: remainingGrams, exact: measured,
                          fraction: hasAmount && fullGrams > 0 ? min(max(remainingGrams / fullGrams, 0), 1) : nil,
                          known: hasAmount)
    }
}

/// A spool's filament left as Device shows it.
struct StudioSpoolAmount: Equatable, Sendable {
    let grams: Double
    /// The printer's own grams; otherwise the figure is an estimate and reads "≈".
    let exact: Bool
    /// Left of a full spool (0...1), for the spool glyph.
    let fraction: Double?

    var known = true
    var text: String {
        guard known, grams.isFinite, grams >= 0 else { return "Unknown" }
        return (exact ? "" : "≈") + Self.grams(grams)
    }
    static func grams(_ value: Double) -> String { String(whole(value)) + " g" }
    /// Whole grams for display, 0...100 kg: a value from a malformed report or file never traps.
    static func whole(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(value, 0), StudioSpoolInventory.maximumGrams).rounded())
    }
}

/// The mounted spools of the printer on screen, by slot, for views that show what it reports.
struct StudioSpoolAmounts: Equatable, Sendable {
    var bySlot: [StudioFilamentSlot: StudioSpoolAmount] = [:]
    subscript(slot: StudioFilamentSlot?) -> StudioSpoolAmount? { slot.flatMap { bySlot[$0] } }
}

/// What the owner types for a new spool, or the fields of an existing one.
struct StudioSpoolDraft: Equatable, Sendable {
    var name: String
    var filamentID: String
    var material: String
    var colors: [String]
    var colorType = 2
    var fullGrams = StudioSpoolMatching.defaultFullGrams
    var remainingGrams = StudioSpoolMatching.defaultFullGrams

    /// Prefilled from what a slot reports.
    init(tray: StudioPrinterTray?, names: StudioFilamentNames = StudioFilamentNames()) {
        let material = tray?.material ?? ""
        name = tray.flatMap { StudioDeviceFilamentPresentation.slotBrandedName($0, names: names) } ?? material
        filamentID = tray?.filamentID ?? ""
        self.material = material
        colors = SlotColor.trayColors(tray)
        colorType = colors.count > 1 ? (tray?.colorType == 0 ? 0 : 1) : 2
        if let weight = tray?.weight { fullGrams = weight; remainingGrams = weight }
    }

    init(name: String, filamentID: String, material: String, colors: [String], colorType: Int = 2,
         fullGrams: Double = StudioSpoolMatching.defaultFullGrams, remainingGrams: Double = StudioSpoolMatching.defaultFullGrams) {
        self.name = name; self.filamentID = filamentID; self.material = material; self.colors = colors
        self.colorType = colorType; self.fullGrams = fullGrams; self.remainingGrams = remainingGrams
    }
}

/// Bambu's matching and mount rules (wgtFilaManagerSync.cpp, wgtFilaManagerStore.cpp), applied
/// to a printer report. Pure: the store saves what this returns.
enum StudioSpoolMatching {
    /// wgtFilaManagerStore.cpp: a spool gone from its slot is held for 5 reports.
    static let missingHold = 5
    static let defaultFullGrams = 1000.0

    /// The privacy hash of a tray_uuid: SHA-256 of a fixed prefix and the uppercased value.
    /// Only for a Bambu tag (16 characters, "01" at 12...13, wgtFilaManagerSync.cpp:106) and a
    /// tray_uuid that isn't all zeros. The raw tag_uid and tray_uuid are never kept.
    static func tagDigest(tagUID: String?, trayUUID: String?) -> String? {
        guard let tag = tagUID, tag.count == 16, tag.dropFirst(12).prefix(2) == "01",
              let uuid = trayUUID?.trimmingCharacters(in: .whitespaces), !uuid.isEmpty,
              uuid.contains(where: { $0 != "0" }) else { return nil }
        return SHA256.hash(data: Data(("studio.spool.v1|" + uuid.uppercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The slot's filament and first colour, as a mount remembers them.
    static func signature(_ tray: StudioPrinterTray) -> (filamentID: String, color: String) {
        (tray.filamentID ?? "", SlotColor.trayColors(tray).first ?? "")
    }

    /// The printer's own figure for a tray, in the design's precedence: its grams (remain_g),
    /// else, for a tagged spool, its weight times the qualified percentage. Nil: Studio counts.
    /// A figure beyond any spool (over 100 kg: a malformed report) is no figure.
    static func printerAmount(_ tray: StudioPrinterTray) -> (grams: Double, exact: Bool)? {
        if let grams = tray.remainingGrams, grams > 0 { return StudioSpoolInventory.grams(grams).map { ($0, true) } }
        guard tray.isBrandFilament == true, let weight = printerWeight(tray),
              let percent = tray.remainingPercent, (0...100).contains(percent) else { return nil }
        return StudioSpoolInventory.grams((weight * percent / 100).rounded(.down)).map { ($0, false) }
    }

    /// The tray's full-spool weight when it is a plausible one.
    static func printerWeight(_ tray: StudioPrinterTray) -> Double? {
        tray.weight.flatMap(StudioSpoolInventory.grams).flatMap { $0 > 0 ? $0 : nil }
    }

    struct Reading {
        let slot: StudioFilamentSlot
        let tray: StudioPrinterTray
        let isExternal: Bool
    }

    static func readings(_ snapshot: StudioPrinterSnapshot) -> [Reading] {
        var result: [Reading] = []
        if snapshot.amsReported {
            for unit in snapshot.ams where unit.traysReported {
                for tray in unit.trays {
                    if let slot = StudioFilamentSlot(unit: unit, tray: tray) { result.append(.init(slot: slot, tray: tray, isExternal: false)) }
                }
            }
        }
        if snapshot.externalSpoolsReported {
            for tray in snapshot.externalSpools {
                if let slot = StudioFilamentSlot(external: tray) { result.append(.init(slot: slot, tray: tray, isExternal: true)) }
            }
        }
        return result
    }

    /// One report of one printer. Nothing changes for another printer's spools. `newReport` false:
    /// the same report seen again (a display update), which never counts towards the empty hold.
    static func reconcile(_ spools: [StudioSpool], snapshot: StudioPrinterSnapshot, printer: String,
                          names: StudioFilamentNames, now: Date, newReport: Bool = true) -> [StudioSpool] {
        var result = spools
        for reading in readings(snapshot) {
            apply(reading, to: &result, printer: printer, names: names, now: now, newReport: newReport)
        }
        return result
    }

    private static func apply(_ reading: Reading, to spools: inout [StudioSpool], printer: String,
                              names: StudioFilamentNames, now: Date, newReport: Bool) {
        let slot = reading.slot, tray = reading.tray
        let here = spools.firstIndex { $0.mount?.isAt(slot, printer: printer) == true }
        let signature = Self.signature(tray)
        func changed(_ mount: StudioSpool.Mount) -> Bool { mount.filamentID != signature.filamentID || mount.color != signature.color }
        if reading.isExternal {
            // An external holder has no sensor: only a change of its filament (or the owner) unbinds.
            if let here, let mount = spools[here].mount, changed(mount) { Self.unmount(&spools, here, now: now) }
            return
        }
        switch tray.isPresent {
        case false?:
            guard let here, newReport else { return }
            spools[here].mount?.missingReports += 1
            if (spools[here].mount?.missingReports ?? 0) >= missingHold { Self.unmount(&spools, here, now: now, leftEmpty: true) }
        case true?:
            // While the AMS reads the tag or fetches the amount, Bambu changes nothing.
            if tray.isReading == true || [1, 4].contains(tray.remainFetchStatus ?? 0) { return }
            if let digest = tray.tagDigest {
                let index: Int
                if let known = spools.firstIndex(where: { $0.tagDigest == digest }) { index = known } else {
                    let amount = printerAmount(tray)
                    let full = printerWeight(tray) ?? defaultFullGrams
                    spools.append(StudioSpool(id: UUID(),
                        name: StudioDeviceFilamentPresentation.slotBrandedName(tray, names: names) ?? tray.material ?? "Bambu Lab spool",
                        filamentID: tray.filamentID ?? "", material: tray.material ?? "", colors: SlotColor.trayColors(tray),
                        colorType: tray.colorType ?? 2, fullGrams: full, remainingGrams: amount?.grams ?? full,
                        measured: amount?.exact ?? false, tagDigest: digest, mount: nil, lastMount: nil, usedUp: false,
                        created: now, updated: now))
                    index = spools.count - 1
                }
                Self.mount(&spools, index, at: .init(printerSHA256: printer, slot: slot, filamentID: signature.filamentID, color: signature.color), now: now)
                copyPrinterAmount(tray, into: &spools[index], now: now)
                return
            }
            if let here, let mount = spools[here].mount {
                if changed(mount) { Self.unmount(&spools, here, now: now) } else {
                    if mount.missingReports != 0 { spools[here].mount?.missingReports = 0 }
                    copyPrinterAmount(tray, into: &spools[here], now: now)
                    return
                }
            }
            // Putting a spool back: the one untagged spool that left this slot because the slot
            // stayed empty, now that the slot reports its filament and colour again. A spool the
            // owner took out ("Don't track this slot"), moved, or never had here is never bound by itself.
            guard !signature.filamentID.isEmpty, !signature.color.isEmpty else { return }
            let matches = spools.indices.filter { index in
                guard spools[index].mount == nil, !spools[index].isRFID, !spools[index].usedUp,
                      let last = spools[index].lastMount, last.leftEmpty, last.isAt(slot, printer: printer) else { return false }
                return last.filamentID == signature.filamentID && last.color == signature.color
            }
            guard matches.count == 1, let index = matches.first else { return }
            Self.mount(&spools, index, at: .init(printerSHA256: printer, slot: slot, filamentID: signature.filamentID, color: signature.color), now: now)
            copyPrinterAmount(tray, into: &spools[index], now: now)
        case nil:
            return
        }
    }

    /// Bambu's force_mount: the spool leaves its old slot, and whatever sat in the new one is released.
    static func mount(_ spools: inout [StudioSpool], _ index: Int, at mount: StudioSpool.Mount, now: Date) {
        for other in spools.indices where other != index && spools[other].mount?.isAt(mount.slot, printer: mount.printerSHA256) == true {
            unmount(&spools, other, now: now)
        }
        // Another spool sits here now: one that left the slot empty is no longer coming back to it.
        forgetReturns(&spools, to: mount.slot, printer: mount.printerSHA256, except: index)
        if let current = spools[index].mount, current.isAt(mount.slot, printer: mount.printerSHA256),
           current.filamentID == mount.filamentID, current.color == mount.color {
            if current.missingReports != 0 { spools[index].mount?.missingReports = 0 }
            return
        }
        if let current = spools[index].mount { spools[index].lastMount = current }
        spools[index].mount = mount
        spools[index].updated = now
    }

    /// `leftEmpty`: the slot stayed empty, so the spool may be put back when the slot reports it again.
    static func unmount(_ spools: inout [StudioSpool], _ index: Int, now: Date, leftEmpty: Bool = false) {
        guard var current = spools[index].mount else { return }
        if !leftEmpty { current.missingReports = 0 }
        spools[index].lastMount = current
        spools[index].mount = nil
        spools[index].updated = now
    }

    /// No spool waits to go back into this slot any more.
    static func forgetReturns(_ spools: inout [StudioSpool], to slot: StudioFilamentSlot, printer: String, except: Int? = nil) {
        for index in spools.indices where index != except {
            if let last = spools[index].lastMount, last.leftEmpty, last.isAt(slot, printer: printer) {
                spools[index].lastMount?.missingReports = 0
            }
        }
    }

    /// Copies the printer's figure when it gives one; otherwise Studio's own count stays.
    static func copyPrinterAmount(_ tray: StudioPrinterTray, into spool: inout StudioSpool, now: Date) {
        if spool.isRFID, let weight = printerWeight(tray), weight != spool.fullGrams { spool.fullGrams = weight; spool.updated = now }
        let reported = printerAmount(tray)
        if spool.isRFID { spool.remainingUnknown = reported == nil }
        guard let amount = reported else { return }
        if spool.remainingGrams != amount.grams || spool.measured != amount.exact {
            spool.remainingGrams = amount.grams; spool.measured = amount.exact; spool.updated = now
        }
    }
}

/// The spools file and every change to it. Owned by the app; observed by the screens that show
/// spools. A file that can't be read is left exactly as it is: spools are then read-only and
/// nothing is deducted, and the thin bar says so once.
@MainActor final class StudioSpoolInventory: ObservableObject {
    @Published private(set) var spools: [StudioSpool] = []
    @Published private(set) var usages: [StudioSpoolUsage] = []
    @Published private(set) var issue: String?
    private let url: URL?
    private let now: () -> Date
    nonisolated static let unreadable = "Polyform Slicer couldn't read your spools. Nothing was changed."
    nonisolated static let unsaved = "Polyform Slicer couldn't save your spools. Nothing was changed."
    /// Atomic, readable after the first unlock (the print history's protection, StudioStoragePrintHistory).
    nonisolated static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    private struct File: Codable {
        let schema: Int
        let spools: [StudioSpool]
        let usages: [StudioSpoolUsage]
    }

    static func applicationURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let root: URL
        if let session = environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) {
            root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StudioUITests").appendingPathComponent(session.uuidString)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        return root.appendingPathComponent("StudioSpools/spools.json")
    }

    /// nil is an in-memory inventory (tests, previews). The app uses applicationURL.
    init(url: URL?, now: @escaping () -> Date = Date.init) {
        self.url = url; self.now = now
        guard let url else { return }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return }
        catch { issue = Self.unreadable; return }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.schema == 1,
              Set(file.spools.map(\.id)).count == file.spools.count else {
            issue = Self.unreadable
            return // Keep the unreadable bytes; never replace them with an empty inventory.
        }
        spools = file.spools; usages = file.usages
    }

    static func application() -> StudioSpoolInventory { StudioSpoolInventory(url: applicationURL()) }

    var canChange: Bool { issue == nil }

    /// Writes first, then publishes: a change that can't be saved never shows. Usage settlement
    /// passes the deduction and the settled record together, so they land in one atomic write.
    @discardableResult func commit(spools newSpools: [StudioSpool]? = nil, usages newUsages: [StudioSpoolUsage]? = nil) -> Bool {
        guard issue == nil else { return false }
        let nextSpools = newSpools ?? spools, nextUsages = newUsages ?? usages
        guard nextSpools != spools || nextUsages != usages else { return true }
        if let url {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(File(schema: 1, spools: nextSpools, usages: nextUsages)).write(to: url, options: Self.writeOptions)
            } catch { issue = Self.unsaved; return false }
        }
        if nextSpools != spools { spools = nextSpools }
        if nextUsages != usages { usages = nextUsages }
        return true
    }

    // MARK: Lookups

    func spool(_ id: UUID?) -> StudioSpool? { id.flatMap { id in spools.first { $0.id == id } } }

    func spool(on slot: StudioFilamentSlot, printerSHA256: String?) -> StudioSpool? {
        guard let printerSHA256 else { return nil }
        return spools.first { $0.mount?.isAt(slot, printer: printerSHA256) == true }
    }

    /// The five-report empty hold protects an existing mount. It is not
    /// evidence that an old spool's note belongs on a replacement.
    func noteSpool(on slot: StudioFilamentSlot, printerSHA256: String?, tray: StudioPrinterTray) -> StudioSpool? {
        guard let spool = spool(on: slot, printerSHA256: printerSHA256), let mount = spool.mount,
              tray.isPresent == true || (slot.isExternal && tray.isPresent == nil),
              tray.isReading != true, mount.missingReports == 0 else { return nil }
        if spool.isRFID || tray.isBrandFilament == true || tray.tagDigest != nil {
            guard let digest = tray.tagDigest, spool.tagDigest == digest else { return nil }
        } else {
            let signature = StudioSpoolMatching.signature(tray)
            guard mount.filamentID == signature.filamentID, mount.color == signature.color else { return nil }
        }
        return spool
    }

    func amounts(printerSHA256: String?) -> StudioSpoolAmounts {
        guard let printerSHA256 else { return .init() }
        var result = StudioSpoolAmounts()
        for spool in spools where spool.hasAmount {
            if let mount = spool.mount, mount.printerSHA256 == printerSHA256 { result.bySlot[mount.slot] = spool.amount }
        }
        return result
    }

    /// Studio's own count for each loaded spool of this printer, for the print sheet's remaining
    /// check. A spool whose figure is a copy of the printer's (a Bambu Lab tag, or the printer's
    /// grams) is left out: the printer's figures count there only when its accuracy gate passes.
    func countedGrams(printerSHA256: String?) -> [StudioFilamentSlot: Double] {
        guard let printerSHA256 else { return [:] }
        var result: [StudioFilamentSlot: Double] = [:]
        for spool in spools where !spool.isRFID && !spool.measured {
            if let mount = spool.mount, mount.printerSHA256 == printerSHA256 { result[mount.slot] = spool.remainingGrams }
        }
        return result
    }

    // MARK: Printer reports

    /// One report of one printer: RFID spools are recognised and mounted, a spool missing for five
    /// reports is unmounted, a returned spool is put back, and the printer's figures are copied.
    func observe(_ snapshot: StudioPrinterSnapshot, printerSHA256: String, names: StudioFilamentNames = StudioFilamentNames(),
                 newReport: Bool = true) {
        guard issue == nil else { return }
        let next = StudioSpoolMatching.reconcile(spools, snapshot: snapshot, printer: printerSHA256, names: names, now: now(),
                                                 newReport: newReport)
        if next != spools { commit(spools: next) }
    }

    // MARK: The owner's changes (local only; nothing is sent to a printer)

    /// A new spool, mounted on `slot` when one is given.
    @discardableResult func add(_ draft: StudioSpoolDraft, mountOn slot: StudioFilamentSlot? = nil, printerSHA256: String? = nil,
                                tray: StudioPrinterTray? = nil) -> StudioSpool? {
        guard issue == nil else { return nil }
        let date = now()
        let full = Self.grams(draft.fullGrams) ?? StudioSpoolMatching.defaultFullGrams
        let spool = StudioSpool(id: UUID(), name: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
            filamentID: draft.filamentID, material: draft.material, colors: draft.colors.compactMap(SlotColor.normalized),
            colorType: draft.colorType, fullGrams: full, remainingGrams: Self.grams(draft.remainingGrams) ?? full,
            measured: false, tagDigest: nil, mount: nil, lastMount: nil, usedUp: false, created: date, updated: date)
        var next = spools + [spool]
        if let slot, let printerSHA256 {
            let signature = tray.map(StudioSpoolMatching.signature) ?? (filamentID: draft.filamentID, color: spool.colors.first ?? "")
            StudioSpoolMatching.mount(&next, next.count - 1,
                at: .init(printerSHA256: printerSHA256, slot: slot, filamentID: signature.filamentID, color: signature.color), now: date)
        }
        return commit(spools: next) ? next.last : nil
    }

    /// The owner's edit of name, filament, colours, weights or used up. Typing an amount replaces
    /// Studio's count; RFID spools keep the tag's filament and colour.
    @discardableResult func update(_ id: UUID, _ edit: (inout StudioSpool) -> Void) -> Bool {
        guard issue == nil, let index = spools.firstIndex(where: { $0.id == id }) else { return false }
        var next = spools
        let before = next[index]
        edit(&next[index])
        next[index].fullGrams = Self.grams(next[index].fullGrams) ?? before.fullGrams
        next[index].remainingGrams = Self.grams(next[index].remainingGrams) ?? before.remainingGrams
        if next[index].remainingGrams != before.remainingGrams {
            next[index].measured = false
            next[index].remainingUnknown = false
        }
        if before.isRFID {
            next[index].filamentID = before.filamentID; next[index].material = before.material
            next[index].colors = before.colors; next[index].colorType = before.colorType; next[index].tagDigest = before.tagDigest
        }
        guard next[index] != before else { return true }
        next[index].updated = now()
        return commit(spools: next)
    }

    @discardableResult func setRemaining(_ id: UUID, grams: Double) -> Bool {
        update(id) { $0.remainingGrams = grams }
    }

    @discardableResult func remove(_ id: UUID) -> Bool {
        guard issue == nil, spools.contains(where: { $0.id == id }) else { return false }
        return commit(spools: spools.filter { $0.id != id })
    }

    /// Binds a spool to a slot the owner tapped (Bambu's force_mount). Local only.
    @discardableResult func mount(_ id: UUID, on slot: StudioFilamentSlot, printerSHA256: String, tray: StudioPrinterTray?) -> Bool {
        guard issue == nil, let index = spools.firstIndex(where: { $0.id == id }) else { return false }
        var next = spools
        let signature = tray.map(StudioSpoolMatching.signature) ?? (filamentID: next[index].filamentID, color: next[index].colors.first ?? "")
        StudioSpoolMatching.mount(&next, index,
            at: .init(printerSHA256: printerSHA256, slot: slot, filamentID: signature.filamentID, color: signature.color), now: now())
        return commit(spools: next)
    }

    /// "Don't track this slot": the spool in it goes back on the shelf.
    @discardableResult func untrack(_ slot: StudioFilamentSlot, printerSHA256: String) -> Bool {
        guard issue == nil else { return false }
        guard let index = spools.firstIndex(where: { $0.mount?.isAt(slot, printer: printerSHA256) == true }) else { return true }
        var next = spools
        StudioSpoolMatching.unmount(&next, index, now: now())
        // Nothing goes back into this slot by itself; the owner binds a spool again when they want one.
        StudioSpoolMatching.forgetReturns(&next, to: slot, printer: printerSHA256)
        return commit(spools: next)
    }

    nonisolated static let maximumGrams = 100_000.0
    /// A typed or reported weight: finite, not negative, at most 100 kg; else nil (the old value stays).
    nonisolated static func grams(_ value: Double) -> Double? {
        guard value.isFinite, value >= 0, value <= maximumGrams else { return nil }
        return value.rounded()
    }
}

private struct StudioSpoolsKey: EnvironmentKey {
    static let defaultValue: StudioSpoolInventory? = nil
}
private struct StudioSpoolAmountsKey: EnvironmentKey {
    static let defaultValue = StudioSpoolAmounts()
}

extension EnvironmentValues {
    /// The app's spool inventory. Nil in previews and galleries: no Spool card, no Spools page.
    var studioSpools: StudioSpoolInventory? {
        get { self[StudioSpoolsKey.self] }
        set { self[StudioSpoolsKey.self] = newValue }
    }
    /// The picked printer's loaded spools, for the Device cells (StudioSpoolAmountsProvider).
    var studioSpoolAmounts: StudioSpoolAmounts {
        get { self[StudioSpoolAmountsKey.self] }
        set { self[StudioSpoolAmountsKey.self] = newValue }
    }
}

/// Puts the picked printer's spool amounts into the environment of the Device screen. Only this
/// small view observes the inventory, so a spool change redraws Device, not the whole window.
struct StudioSpoolAmountsProvider<Content: View>: View {
    @ObservedObject var inventory: StudioSpoolInventory
    let printerSHA256: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        content().environment(\.studioSpoolAmounts, inventory.amounts(printerSHA256: printerSHA256))
    }
}
