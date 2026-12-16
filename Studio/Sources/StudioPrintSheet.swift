import Combine
import CoreFoundation
import SwiftUI

/// Pending print choices only. This code has no command or transport API.
enum StudioPrintHotendChoice {
    /// Required physical properties of the completed toolpath, not authoring seeds.
    struct Requirement: Equatable {
        let key: Int // V0 filament index or V1 logical group ID
        let extruder: Int
        let flow: Int
        let diameter: Double
    }
    struct Slice: Equatable {
        let dynamic: Bool
        let requirements: [Requirement]
    }
    struct Review: Equatable {
        let slice: Slice
        let inventory: StudioPrinterSyncInventory
        let ams: StudioPrinterSyncInventory
        let replacementTarget: Int?
        let package: StudioPrintPackage
        let filaments: [StudioBridgePrintFilament]
        let calibration: Int
        // Sync intentionally omits wear, loaded filament and color. The V0
        // recommendation and the subsequent send must review the query itself.
        var v0Nozzles: [StudioBridgePrintPlan.ReportedNozzle] = []

        static func queryNozzles(_ reports: [StudioBridgePrintPlan.ReportedNozzle]) -> [StudioBridgePrintPlan.ReportedNozzle] {
            reports.filter { $0.id >= 0 && ($0.status >> 1) & 3 == 0 }.sorted { $0.id < $1.id }
        }
    }

    /// H2C capability does not disappear when its rack inventory is empty or
    /// omitted. Other models retain the existing observed-rack behavior.
    static func requiresMapping(isH2C: Bool, twoNozzles: Bool, dynamic: Bool,
                                usedExtruders: [Int], observedRack: Bool) -> Bool {
        twoNozzles && (isH2C || observedRack) && (dynamic || usedExtruders.contains(2))
    }

    static func slice(routing: StudioCompletedRouting, diameters: [Double]) -> Slice? {
        guard diameters.count == 2, diameters.allSatisfy({ $0.isFinite && $0 > 0 }),
              !routing.materials.isEmpty else { return nil }
        var materials = Set<Int>(), groups: [Int: StudioCompletedRouting.Nozzle] = [:]
        var requirements: [Int: Requirement] = [:]
        for material in routing.materials {
            guard (1...32).contains(material.id), materials.insert(material.id).inserted,
                  !material.nozzles.isEmpty, routing.dynamic || material.nozzles.count == 1 else { return nil }
            var usedGroups = Set<Int>()
            for nozzle in material.nozzles {
                guard (1...2).contains(nozzle.extruder), (0...255).contains(nozzle.group),
                      (routing.dynamic ? [0, 1, 3] : [0, 1]).contains(nozzle.flow),
                      usedGroups.insert(nozzle.group).inserted else { return nil }
                if let previous = groups[nozzle.group], previous != nozzle { return nil }
                groups[nozzle.group] = nozzle
                let key = routing.dynamic ? nozzle.group : material.id - 1
                let required = Requirement(key: key, extruder: nozzle.extruder, flow: nozzle.flow,
                                           diameter: diameters[nozzle.extruder - 1])
                if let previous = requirements[key], previous != required { return nil }
                requirements[key] = required
            }
        }
        return Slice(dynamic: routing.dynamic, requirements: requirements.values.sorted { $0.key < $1.key })
    }

    /// Verification only: a static all-left H2C slice uses mounted physical 1.
    /// This is never a printer recommendation or a project_file mapping field.
    static func fixedLeftMapping(_ slice: Slice) -> [Int]? {
        let keys = slice.requirements.map(\.key)
        guard !slice.dynamic, !keys.isEmpty, Set(keys).count == keys.count,
              keys.allSatisfy({ (0..<32).contains($0) }),
              slice.requirements.allSatisfy({ $0.extruder == 1 }), let last = keys.max() else { return nil }
        var mapping = Array(repeating: -1, count: last + 1)
        for key in keys { mapping[key] = 1 }
        return mapping
    }

    static func slotsMatch(_ filaments: [StudioBridgePrintFilament], current: [StudioBridgePrintSlot]) -> Bool {
        guard !filaments.isEmpty, Set(filaments.map(\.index)).count == filaments.count else { return false }
        return filaments.allSatisfy { filament in
            guard let slot = filament.slot, current.contains(slot), slot.extruder == filament.extruder,
                  !slot.material.isEmpty, slot.material.caseInsensitiveCompare(filament.material) == .orderedSame else { return false }
            return true
        }
    }

    /// A support preset can label a PLA report as PLA-S. Verify that alias
    /// against the live slot and system catalog, but freeze the raw material
    /// for the printer-side comparison after transfer.
    static func verifiedAMSFeed(for filament: StudioBridgePrintFilament, source: StudioPrinterSyncSlot,
                                catalog: ProfileCatalogState) -> StudioFeedReview.Feed? {
        guard let selected = filament.slot, !selected.isExternal, !source.material.isEmpty,
              selected == StudioBridgePrintSlot(syncSlot: source, catalog: catalog),
              source.logicalExtruder == filament.extruder,
              let type = StudioPrinterSync.verifiedTrayType(of: source, catalog: catalog),
              type.caseInsensitiveCompare(filament.material) == .orderedSame else { return nil }
        return .init(index: filament.index, ams_id: source.amsID, slot_id: source.trayID,
                     physical: source.physicalExtruderID, material: source.material, color: source.color)
    }

    static func fixedLeftReviewProblem(reviewed: Review?, current: Review?) -> String? {
        guard let reviewed, let mapping = fixedLeftMapping(reviewed.slice),
              reviewProblem(mapping: mapping, reviewed: reviewed, current: current) == nil else {
            return "The mounted left hotend, loaded filaments or print setup need a current compatible report. Read the printer report again."
        }
        return nil
    }

    static func assignmentValid(_ mapping: [Int], slice: Slice, nozzles: [StudioPrinterNozzle],
                                replacementTarget: Int?) -> Bool {
        guard unambiguous(nozzles, replacementTarget: replacementTarget),
              self.mapping(["result": "success", "version": slice.dynamic ? 1 : 0, "mapping": mapping],
                           dynamic: slice.dynamic, requiredKeys: slice.requirements.map(\.key),
                           replacementTarget: replacementTarget) != nil else { return false }
        return slice.requirements.allSatisfy { required in
            guard let physical = nozzles.first(where: {
                $0.id.map { wirePosition($0, replacementTarget: replacementTarget) } == mapping[required.key]
            }), let id = physical.id, valid(physical),
                  (id == 1 ? 1 : 2) == required.extruder,
                  physical.diameter.map({ abs($0 - required.diameter) < 0.001 }) == true,
                  physical.flowName == [0: "Standard", 1: "High Flow", 3: "TPU High Flow"][required.flow] else { return false }
            return true
        }
    }

    /// Called for default recommendations as well as manual overrides. Nil
    /// reviews never authorize a mapping, even if both sides are nil.
    static func reviewProblem(mapping: [Int]?, reviewed: Review?, current: Review?) -> String? {
        guard let reviewed, let current, reviewed == current,
              current.inventory.binding == current.ams.binding else {
            return "The printer or print setup changed. Ask for hotend assignments again."
        }
        guard let mapping, assignmentValid(mapping, slice: current.slice, nozzles: current.inventory.nozzles,
                                            replacementTarget: current.replacementTarget) else {
            return "A hotend assignment is missing or incompatible with this slice. Ask for hotend assignments again."
        }
        return nil
    }

    /// An earlier manual choice can survive a new printer recommendation only for the same
    /// job, printer session, material assignments and compatible physical hotend.
    static func restoring(_ choices: [Int: Int], from previous: Review?, to current: Review,
                          recommendation: [Int]) -> [Int]? {
        guard let previous, !choices.isEmpty, !current.slice.dynamic, previous.slice == current.slice,
              previous.package == current.package, previous.calibration == current.calibration,
              previous.filaments == current.filaments, previous.inventory.binding == current.inventory.binding,
              previous.ams.binding == current.ams.binding, previous.inventory.model == current.inventory.model,
              previous.replacementTarget == current.replacementTarget else { return nil }
        var mapping = recommendation
        for (index, position) in choices {
            guard mapping.indices.contains(index), current.slice.requirements.contains(where: { $0.key == index }),
                  let old = previous.inventory.nozzles.first(where: { $0.id == position }),
                  let candidate = current.inventory.nozzles.first(where: { $0.id == position }),
                  let suggested = current.inventory.nozzles.first(where: {
                      $0.id.map { wirePosition($0, replacementTarget: current.replacementTarget) } == recommendation[index]
                  }), refusal(candidate: candidate, selected: old, dynamic: false) == nil,
                  refusal(candidate: candidate, selected: suggested, dynamic: false) == nil else { return nil }
            mapping[index] = wirePosition(position, replacementTarget: current.replacementTarget)
        }
        return assignmentValid(mapping, slice: current.slice, nozzles: current.inventory.nozzles,
                               replacementTarget: current.replacementTarget) ? mapping : nil
    }

    static func h2cTool(wireID: Int, nozzles: [StudioPrinterNozzle], replacementTarget: Int?) -> StudioFeedReview.Tool? {
        guard unambiguous(nozzles, replacementTarget: replacementTarget),
              let nozzle = nozzles.first(where: { $0.id.map { wirePosition($0, replacementTarget: replacementTarget) } == wireID }),
              let actualID = nozzle.id, valid(nozzle), let diameter = nozzle.diameter, (0.1...1.0).contains(diameter),
              let type = nozzle.type, StudioFeedReview.Tool.supportedType(type) else { return nil }
        return .init(id: wireID, diameter_um: Int((diameter * 1000).rounded()), nozzle_type: type, actual_id: actualID)
    }

    static func name(_ position: Int) -> String {
        switch position {
        case 0: return "Right toolhead"
        case 1: return "Left toolhead"
        case 0x10...0x1f: return "Rack hotend \(position - 0x10 + 1)"
        default: return "Not assigned"
        }
    }

    static func detail(_ nozzle: StudioPrinterNozzle) -> String {
        let diameter = nozzle.diameter.map { String(format: "%g mm", $0) } ?? "Unknown size"
        return [diameter, nozzle.materialName ?? "Unknown material", nozzle.flowName ?? "Unknown flow"].joined(separator: " · ")
    }

    static func wirePosition(_ position: Int, replacementTarget: Int?) -> Int {
        position == 0 ? (replacementTarget ?? 0) : position
    }

    static func unambiguous(_ nozzles: [StudioPrinterNozzle], replacementTarget: Int?) -> Bool {
        if let replacementTarget, !(0x10...0x1f).contains(replacementTarget) { return false }
        var seen = Set<Int>()
        return !nozzles.isEmpty && nozzles.allSatisfy { nozzle in
            guard let id = nozzle.id else { return false }
            return seen.insert(wirePosition(id, replacementTarget: replacementTarget)).inserted
        }
    }

    static func mapping(_ reply: [String: Any], dynamic: Bool, requiredKeys: [Int], replacementTarget: Int?) -> [Int]? {
        func integer(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
                  number.doubleValue >= Double(Int32.min), number.doubleValue <= Double(Int32.max) else { return nil }
            return number.intValue
        }
        guard let result = reply["result"] as? String, !result.isEmpty,
              replacementTarget.map({ (0x10...0x1f).contains($0) }) ?? true,
              !["fail", "failed"].contains(result.lowercased()),
              reply["errno"] == nil || integer(reply["errno"]) == 0,
              (reply["version"] == nil ? 0 : integer(reply["version"])) == (dynamic ? 1 : 0),
              let values = reply["mapping"] as? [Any], !values.isEmpty, values.count <= 256,
              !requiredKeys.isEmpty else { return nil }
        let mapping = values.compactMap { integer($0) }
        guard mapping.count == values.count, requiredKeys.allSatisfy({ key in
            guard mapping.indices.contains(key) else { return false }
            let position = mapping[key]
            return position == 0 || position == 1 || (0x10...0x1f).contains(position)
        }) else { return nil }
        return mapping
    }

    static func refusal(candidate: StudioPrinterNozzle, selected: StudioPrinterNozzle?, dynamic: Bool) -> String? {
        if dynamic { return "Chosen by automatic hotend switching" }
        guard let selected, let selectedID = selected.id,
              valid(selected), let candidateID = candidate.id, valid(candidate) else {
            return "Needs a current, healthy hotend report"
        }
        // Physical 1 is logical left; physical 0 and the rack are logical right.
        guard (candidateID == 1) == (selectedID == 1) else { return "Uses the other nozzle" }
        guard candidate.materialName == selected.materialName else { return "Different nozzle material" }
        guard candidate.diameter == selected.diameter else { return "Different nozzle size" }
        guard candidate.flowName == selected.flowName else { return "Different nozzle flow" }
        return nil
    }

    private static func valid(_ nozzle: StudioPrinterNozzle) -> Bool {
        guard let id = nozzle.id, id == 0 || id == 1 || (0x10...0x1f).contains(id),
              let diameter = nozzle.diameter, diameter.isFinite, diameter > 0,
              let status = nozzle.status, status >= 0, status & 1 == 0, (status >> 1) & 3 == 0,
              nozzle.materialName != nil, nozzle.flowName != nil else { return false }
        return true
    }
}

/// State of the read-only query. A route being ready does not prove a printer
/// model, and an unanswered query must not be mistaken for a missing report.
struct StudioHotendAssignment {
    enum Route: Equatable {
        case direct
        case companion(StudioRemotePrintModelProof)

        @MainActor func query(_ body: [String: Any], api: (any StudioControllerAPI)?,
                              direct: @MainActor ([String: Any]) async throws -> [String: Any]) async throws -> [String: Any] {
            switch self {
            case .companion:
                guard let api else { throw StudioProblem.message("Reconnect to Companion and ask again.") }
                return try await api.lanNozzleMapping(requestID: UUID(), body: body).replyFields
            case .direct:
                var command = body
                command["command"] = "get_auto_nozzle_mapping"
                return try await direct(command)
            }
        }
    }
    struct Request: Equatable {
        let plate: Int
        let route: Route
        let review: StudioPrintHotendChoice.Review

        // A different, unused tray changes the full safety review, but it
        // shouldn't cause the same query to restart on every report.
        func sameQuery(as other: Self) -> Bool {
            plate == other.plate && route == other.route &&
            review.package == other.review.package && review.slice == other.review.slice &&
            review.inventory == other.review.inventory && review.v0Nozzles == other.review.v0Nozzles &&
            review.ams.binding == other.review.ams.binding &&
            review.ams.model == other.review.ams.model && review.filaments == other.review.filaments &&
            review.replacementTarget == other.review.replacementTarget && review.calibration == other.review.calibration
        }
    }
    enum Input: Equatable {
        case inactive
        case blocked(String)
        case eligible(Request)
    }

    static let timeout = Duration.seconds(30)
    static let timeoutMessage = "The printer didn't answer in 30 seconds. Check the connection and ask again."
    private(set) var input: Input = .inactive
    private(set) var token: UUID?
    private(set) var deadline: ContinuousClock.Instant?
    private(set) var recommendation: [Int]?
    private var failure: (request: Request, reason: String)?
    private var interrupted: (request: Request, deadline: ContinuousClock.Instant)?

    var request: Request? {
        guard case .eligible(let request) = input else { return nil }
        return request
    }
    var message: String? {
        switch input {
        case .inactive: return nil
        case .blocked(let reason): return reason
        case .eligible: return token == nil ? failure?.reason : "Asking the printer which hotends to use…"
        }
    }

    /// Returns true when the sheet needs to retire its previous work.
    /// Identical reports never restart a timeout or retry a failed request.
    mutating func update(_ next: Input, retry: Bool = false, now: ContinuousClock.Instant = .now) -> Bool {
        guard next != input || (retry && token == nil && request != nil) else { return false }
        let previous = request
        if case .blocked = next, let previous, let deadline {
            // Retire the transport token, but keep the original budget if
            // this same request becomes eligible again after a transient gap.
            interrupted = (previous, deadline)
        }
        input = next
        token = nil
        deadline = nil
        recommendation = nil
        if next == .inactive { failure = nil; interrupted = nil }
        guard let request else { return true }
        let suspended = interrupted
        interrupted = nil
        var expires = now + Self.timeout
        if !retry {
            if let suspended, suspended.request.sameQuery(as: request) {
                guard now < suspended.deadline else {
                    failure = (request, Self.timeoutMessage)
                    return true
                }
                expires = suspended.deadline
            }
            if failure?.request.sameQuery(as: request) == true { return true }
            if previous?.sameQuery(as: request) == true {
                failure = (request, "The AMS report changed. Check the slots and ask again.")
                return true
            }
        }
        failure = nil
        token = UUID()
        deadline = expires
        return true
    }

    mutating func finish(_ id: UUID, current: Input, result: Result<[Int], StudioProblem>,
                         now: ContinuousClock.Instant = .now) -> Bool {
        guard token == id, input == current, let request, let deadline else { return false }
        token = nil
        self.deadline = nil
        // Even if both tasks resume together after suspension, expiry wins.
        if now >= deadline {
            failure = (request, Self.timeoutMessage)
            return true
        }
        switch result {
        case .success(let mapping): recommendation = mapping
        case .failure(let error): failure = (request, error.localizedDescription)
        }
        return true
    }
}

/// Bambu Studio's "Send print job" dialog for iPad: the plate on the left; on
/// the right the printer, which AMS slot each filament prints from, the
/// printer's own hotend assignment (H2C) and the print options, then one Print
/// button. After Print the sheet follows the job step by step.
///
/// Two routes, one record (StudioLANPrinter): on the printer's home network
/// the job goes straight to the printer (its LAN-only + Developer Mode
/// interface, with its access code). Otherwise, when the paired Mac reports
/// its printer link ready, the package goes to the Mac and the Mac sends the
/// same print command on its own network. Either way the job is recorded
/// before anything is sent and sent once.
struct StudioPrintSheet: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var lan: StudioLANPrinter
    /// The paired controller, for the Mac route and the shared print gate.
    /// Without it the sheet offers the direct route only, as before.
    var controller: StudioControllerStore? = nil
    let close: () -> Void
    var showPrinter: () -> Void = {}
    var openSetup: () -> Void = {}
    let saveSlicedFile: (Int) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct ReviewJump: Equatable {
        let section: String
        let id = UUID()
    }
    @State private var reviewJump: ReviewJump?
    /// The spool inventory: its grams fill the remaining check where the printer gives none, and a
    /// sent print's plan is recorded with the job so its spools can be charged when it ends.
    @Environment(\.studioSpools) private var spools
    @ObservedObject private var fileTransfers: StudioFileTransferStore
    @State private var confirmFileOnly = false
    @Environment(\.studioPrinterFleet) private var transferFleet
    @State private var reviewTransfer: StudioFileTransferRecord?
    @State private var fileTransferProblem: String?

    init(model: StudioModel, device: StudioDeviceStore, lan: StudioLANPrinter,
         controller: StudioControllerStore? = nil, close: @escaping () -> Void,
         showPrinter: @escaping () -> Void = {}, openSetup: @escaping () -> Void = {},
         saveSlicedFile: @escaping (Int) -> Void) {
        self.model = model; self.device = device; self.lan = lan; self.controller = controller
        self.close = close; self.showPrinter = showPrinter; self.openSetup = openSetup
        self.saveSlicedFile = saveSlicedFile
        _fileTransfers = ObservedObject(wrappedValue: lan.fileTransfers)
    }

    enum Option: Int, CaseIterable, Identifiable {
        case off = 0, on = 1, auto = 2
        var id: Int { rawValue }
        var title: String { self == .auto ? "Auto" : (self == .on ? "On" : "Off") }
    }

    @State private var package: StudioPrintPackage?
    /// The plate this sheet prints (0-based); the printer is sent
    /// Metadata/plate_<plateIndex + 1>.gcode from the package sliced for it.
    @State private var plateIndex: Int?
    @State private var filaments: [StudioBridgePrintFilament] = []
    @State private var slots: [StudioBridgePrintSlot] = []
    @State private var manualSlotChoices: [Int: StudioBridgePrintFilament] = [:]
    @State private var slotInventoryBinding: StudioH2CObservationBinding?
    @State private var preparing = true
    @State private var problem: String?
    @State private var directCheck: StudioDirectPrintCheck?
    @State private var requestedDirectSession: UUID?
    @State private var observedFullReceipt: StudioDeviceStore.TransportReceipt?
    @State private var reportRefreshNotice: String?
    @State private var reportRefreshID: UUID?
    @State private var reportRefreshStarted: TimeInterval?
    @State private var reportRefreshBinding: StudioH2CObservationBinding?
    @State private var reportRefreshSession: UUID?
    @State private var reportRefreshSerial: String?
    @State private var reportRefreshReceivedFull = false
    @State private var bedLeveling: Option = .auto
    @State private var flowCalibration: Option = .auto
    @State private var nozzleOffset: Option = .auto
    @State private var timelapse = false
    @State private var nozzleMapping: [Int]?
    @State private var assignment = StudioHotendAssignment()
    @State private var assignmentTask: Task<Void, Never>?
    @State private var assignmentTimeout: Task<Void, Never>?
    @State private var lastCompanionQuery: ContinuousClock.Instant?
    @State private var controllerRefresh: Task<Void, Never>?
    @State private var controllerRefreshID: UUID?
    @State private var automaticCheckGeneration: UUID?
    @State private var checkedModelProof: StudioRemotePrintModelProof?
    @State private var controllerCheckFailed = false
    private var mappingRequest: UUID? { assignment.token }
    private var recommendedNozzleMapping: [Int]? { assignment.recommendation }
    private var recommendedHotendReview: StudioPrintHotendChoice.Review? {
        assignment.recommendation == nil ? nil : assignment.request?.review
    }
    private var nozzleMappingDynamic: Bool { recommendedHotendReview?.slice.dynamic == true }
    private var nozzleReplacementTarget: Int? { recommendedHotendReview?.replacementTarget }
    @State private var manualHotends: [Int: Int] = [:]
    @State private var manualHotendReview: StudioPrintHotendChoice.Review?
    /// Static left-only verification, captured without a mapping query.
    @State private var fixedLeftReview: StudioPrintHotendChoice.Review?
    @State private var choosingHotendFor: Int?
    private var nozzleMappingNeeded: Bool {
        guard package != nil, twoNozzles else { return false }
        return StudioPrintHotendChoice.requiresMapping(isH2C: isH2CPrint, twoNozzles: twoNozzles,
            dynamic: completedRouting?.dynamic == true, usedExtruders: filaments.map(\.extruder),
            observedRack: device.snapshot?.nozzles.contains { $0.location == "rack" } == true)
    }
    /// The printer hasn't reported its hotends yet (dual-nozzle printers only).
    private var hotendReportMissing: Bool { package != nil && twoNozzles && device.snapshot?.nozzlesReported != true }
    /// The plate uses a filament the project list doesn't have.
    @State private var unmappedFilament = false
    @State private var jobID: UUID?
    @State private var sending = false
    /// Framed on the plate's objects, not the whole bed (the default view is
    /// already the isometric angle).
    @State private var thumbnailCamera = StudioCameraCommand(action: .fitAll)
    /// Bumped whenever the controller changes, so the route and gate refresh.
    @State private var controllerRevision = 0
    @State private var packageBytes: Int?
    /// The answer to the last check, void or acknowledgement sent to the Mac.
    @State private var macMessage: String?
    /// The printer the AMS slots (and hotends) were read from: the SHA-256 of
    /// its serial, recorded with the inventory. The Mac route only prints to
    /// this same printer.
    @State private var mappedPrinterSerialSHA256: String?
    /// The filament whose AMS slot picker is open.
    @State private var choosingSlotFor: Int?
    @State private var showsConnectHelp = false
    @State private var loadingOptions = false
    @State private var connecting = false
    @State private var confirmsClearMotion = false
    @State private var clearMotionError: String?
    @State private var directAcknowledgement: StudioLANPrintJob?
    @State private var previousMotionReview: StudioControllerMotionReviewContext?
    @State private var reviewingPreviousMotion = false
    @State private var previousMotionMessage: String?
    @State private var externalSpool: ExternalSpoolReview?
    @State private var pendingExternalSpool: ExternalSpoolReview?

    private struct ExternalSpoolReview: Equatable {
        let binding: StudioH2CObservationBinding
        let archive: String
        let filament: Int
        let material: String
        let diameter: Double
        let holder: StudioPrinterSyncObservedInventory.ExternalHolder
    }

    private var singleToolProblem: String? {
        guard !isRackPrint, !twoNozzles, package != nil,
              let preset = model.catalog.printers.first(where: { $0.name == model.selection.printer }),
              preset.nozzleDiameters.count == 1, let expected = preset.nozzleDiameters.first else { return nil }
        guard let hardware = try? device.printerSyncInventory(.printer, catalog: model.catalog),
              let actual = hardware.legacyNozzleDiameter ?? hardware.nozzles.first?.diameter else {
            return "Refresh the printer to verify the mounted nozzle size before printing."
        }
        guard abs(actual - expected) < 0.0001 else {
            return "This plate needs a \(StudioDevicePresentation.number(expected)) mm nozzle. The printer reports \(StudioDevicePresentation.number(actual)) mm. Check the nozzle size in Printers, then slice again once the profile matches."
        }
        return nil
    }

    private var availableExternalSpool: ExternalSpoolReview? {
        let companion = link?.remoteProjectPrintModelProof
        let versionMatch = device.authenticatedVersionA1ProjectModel == preparedPrinterModel &&
            companion?.exactModel == preparedPrinterModel && companion?.printerSerialSHA256 == currentPrinterSerialSHA256
        guard !isRackPrint, !twoNozzles, let prepared = preparedPrinterModel,
              device.projectPrinterModel == prepared || versionMatch,
              let holder = device.verifiedExternalHolder,
              let binding = device.printerSyncObservation()?.binding, let package, packagePlateNumber != nil,
              let routing = completedRouting, !routing.dynamic, routing.materials.count == 1,
              filaments.count == 1, let filament = filaments.first, filament.extruder == 1, !filament.material.isEmpty,
              let preset = model.catalog.printers.first(where: { $0.name == model.selection.printer }),
              preset.nozzleDiameters.count == 1, let diameter = preset.nozzleDiameters.first else { return nil }
        guard holder.material.caseInsensitiveCompare(filament.material) == .orderedSame, singleToolProblem == nil else { return nil }
        return .init(binding: binding, archive: package.archiveSHA256, filament: filament.index,
                     material: filament.material, diameter: diameter, holder: holder)
    }

    private var confirmedExternalSpool: ExternalSpoolReview? {
        guard let externalSpool, externalSpool == availableExternalSpool else { return nil }
        return externalSpool
    }

    /// This sheet's job, or an earlier one that still needs checking.
    private var job: StudioLANPrintJob? {
        if let jobID { return lan.jobs.first { $0.id == jobID } }
        return lan.blockingJob
    }
    private var printerName: String {
        device.snapshot?.printerName ?? device.endpoint?.displayName ?? "Printer"
    }
    private var printerIdle: Bool {
        StudioLANPrinter.idleStates.contains((device.printReviewSnapshot?.state ?? "").uppercased())
    }
    private var reportedPrinterModel: String? {
        inventoryKey?.model ?? device.reportedSetupModel
    }

    private var preparedPrinterModel: String? {
        model.catalog.printers.first { $0.name == model.selection.printer }?.printerModel
    }

    /// A live MQTT connection alone does not prove which model owns its feeds.
    /// Keep the real conflict visible even when inventory parsing also failed.
    private var conflictingPrinter: Bool {
        job == nil && !sending && device.observedPrinterSyncInventory?.modelConflict == true
    }

    private var printerModelMismatch: String? {
        if device.observedPrinterSyncInventory?.modelConflict == true {
            return StudioPrinterSyncError.conflictingModel.localizedDescription
        }
        if model.usesOfflinePrinter {
            return "This project uses an offline printer profile. Save the sliced file to use with that printer."
        }
        return Self.modelMismatch(prepared: preparedPrinterModel, reported: reportedPrinterModel)
    }

    static func modelMismatch(prepared: String?, reported: String?) -> String? {
        guard let prepared, !prepared.isEmpty, let reported, prepared != reported else { return nil }
        return "This plate is set up for \(prepared). The connected printer is \(reported). Choose it in Prepare, then slice again."
    }

    private static let missingModelCode = "Companion can’t verify this model yet. Update Companion if needed, then refresh the printer."
    private static let needsH2CReport = "Refresh the H2C to verify both extruders, its hotends and AMS."

    private func projectPrintModelProblem(for route: StudioLANPrintJob.Route?) -> String? {
        if device.observedPrinterSyncInventory?.modelConflict == true {
            return StudioPrinterSyncError.conflictingModel.localizedDescription
        }
        if let printer = rackPrinter {
            if route == .viaMac {
                guard let proof = link?.remoteRackPrintModelProof(for: printer),
                      proof.printerSerialSHA256 == currentPrinterSerialSHA256 else {
                    return "To print to the \(printer.name) through your computer, update Companion and refresh the printer. You can also connect directly on the same network."
                }
            } else if route != .direct {
                return "Connect to the \(printer.name) to print, or save the sliced file."
            }
            guard (try? device.rackPrintFeeds(for: printer, includeCompanionReports: true)) != nil else {
                return "Refresh the \(printer.name) to review its hotends and \(printer.amsName)."
            }
            return nil
        }
        guard let prepared = preparedPrinterModel, !prepared.isEmpty else {
            return "Waiting to verify the printer model for this plate."
        }
        var reported = device.projectPrinterModel
        if route == .viaMac {
            guard let proof = link?.remoteProjectPrintModelProof,
                  proof.printerSerialSHA256 == currentPrinterSerialSHA256,
                  let companionModel = proof.exactModel else {
                return "Waiting for Companion to verify this printer."
            }
            if let mismatch = Self.modelMismatch(prepared: prepared, reported: companionModel) { return mismatch }
            guard controller?.status?.lan_print?.feed_review == 1 else {
                return "Update Companion to verify filament and nozzle assignments, or connect directly on the printer’s network."
            }
            guard let schema = proof.feedReviewVersion(controller?.status?.lan_print) else { return Self.missingModelCode }
            if schema == 2, device.h2cProductBinding(serial: proof.printerSerialSHA256) == nil {
                return Self.needsH2CReport
            }
            if reported == nil, device.authenticatedVersionA1ProjectModel == companionModel { reported = companionModel }
        }
        guard let reported else { return "Waiting to verify the printer model for this plate." }
        return Self.modelMismatch(prepared: prepared, reported: reported)
    }

    private var rackPrinter: StudioRackPrinter? { StudioRackPrinter(model: preparedPrinterModel) }
    private var isRackPrint: Bool { rackPrinter != nil }

    private func compatibleRackFeed(for slot: StudioBridgePrintSlot, filament: StudioBridgePrintFilament,
                         in feeds: [StudioRackInventory.Feed]) -> StudioRackInventory.Feed? {
        guard !model.selection.severalSizes, let routing = completedRouting, !routing.dynamic,
              let preset = model.catalog.printers.first(where: { $0.name == model.selection.printer }),
              preset.nozzleDiameters.count == 1, let diameter = preset.nozzleDiameters.first,
              let material = routing.materials.first(where: { $0.id == filament.index + 1 }),
              material.nozzles.count == 1, let nozzle = material.nozzles.first, nozzle.extruder == 1 else { return nil }
        return feeds.first {
            $0.spool.id == slot.id && $0.nozzleFlow == nozzle.flow && abs($0.nozzleDiameter - diameter) < 0.0001
        }
    }

    private var rackReview: StudioRackPrintReview? {
        guard let printer = rackPrinter, let package, let plate = packagePlateNumber, let routing = completedRouting,
              routing.materials.count == filaments.count, !filaments.isEmpty,
              let rack = try? device.rackPrintFeeds(for: printer, includeCompanionReports: true), rack.binding == slotInventoryBinding else { return nil }
        var feeds: [StudioRackInventory.Feed] = []
        for filament in filaments {
            guard let selected = filament.slot,
                  let feed = compatibleRackFeed(for: selected, filament: filament, in: rack.feeds) else { return nil }
            feeds.append(feed)
        }
        guard Set(feeds.map(\.spool.id)).count == feeds.count else { return nil }
        let arrays = StudioBridgePrintPlan.mappingArrays(projectFilamentCount: model.selection.filaments.count, used: filaments)
        return .init(printer: printer, binding: rack.binding, archiveSHA256: package.archiveSHA256, plate: plate, feeds: feeds, v0: arrays.v0, v1: arrays.v1)
    }

    private var rackReviewProblem: String? {
        guard let printer = rackPrinter, rackReview == nil else { return nil }
        if model.selection.severalSizes || completedRouting?.dynamic == true {
            return "Send a single-nozzle-size slice to \(printer.name) over the network. For mixed sizes, save the file and open it on the printer."
        }
        if printer == .p3c {
            return "Load each filament into its matching AMS 3P hotend on the printer, then refresh."
        }
        return "Match each filament to its own AMS 3H slot with a compatible, calibrated hotend."
    }

    /// A fixed dual-tool print needs the installed nozzle sizes to agree
    /// with the catalog's physical-to-logical tool mapping.
    private var fixedDualNozzleProblem: String? {
        guard twoNozzles, !isH2CPrint, !nozzleMappingNeeded else { return nil }
        guard let preset = model.catalog.printers.first(where: { $0.name == model.selection.printer }),
              let hardware = try? device.printerSyncInventory(.printer, catalog: model.catalog),
              hardware.model == preset.printerModel,
              preset.physicalExtruderMap.count == 2, preset.nozzleDiameters.count == 2 else {
            return "Waiting for both mounted nozzles. Refresh the printer report."
        }
        for (physical, diameter) in zip(preset.physicalExtruderMap, preset.nozzleDiameters) {
            guard let mountedDiameter = hardware.nozzles.first(where: { $0.id == physical })?.diameter,
                  abs(mountedDiameter - diameter) < 0.0001 else {
                return "The mounted nozzle sizes differ from this plate. Check the nozzle size in Printers, then slice again once the profile matches."
            }
        }
        return nil
    }
    /// gcode_state stays IDLE while the printer loads filament or answers another command.
    static func firmwareBlock(_ upgrade: StudioFirmwareUpgradeState?) -> String? {
        guard let upgrade, upgrade.isUpdating || upgrade.forceUpgrade || upgrade.consistencyRequest else { return nil }
        return StudioLANCommandError.printerUpdating.localizedDescription
    }

    private var printerOperationInFlight: String? {
        if device.printReviewSnapshot?.isChangingFilament == true { return "The printer is changing filament. Wait until it finishes." }
        if device.controlCommandInFlight != nil { return "The printer is still answering another command. Wait a moment." }
        return nil
    }
    private var twoNozzles: Bool { model.selection.nozzleConfiguration.count == 2 }
    private var isH2CPrint: Bool {
        model.catalog.printers.first(where: { $0.name == model.selection.printer })?.printerModel == "Bambu Lab H2C" ||
            (try? device.printerSyncInventory(.printer, catalog: model.catalog))?.model == "Bambu Lab H2C"
    }
    private var fixedLeftReviewNeeded: Bool { twoNozzles && isH2CPrint && !nozzleMappingNeeded }
    private var fixedLeftProblem: String? {
        guard fixedLeftReviewNeeded else { return nil }
        return StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: fixedLeftReview, current: currentHotendReview)
    }
    private var allMapped: Bool { !filaments.isEmpty && filaments.allSatisfy { $0.slot != nil } }
    private func printSlotsAreCurrent(_ reviewed: [StudioBridgePrintFilament], binding: StudioH2CObservationBinding?) -> Bool {
        guard let inventory = inventoryKey, inventory.binding == binding else { return false }
        return StudioPrintHotendChoice.slotsMatch(reviewed, current: reportedSlots(inventory))
    }
    /// Why the AMS slots can't be read again now (nil when they can).
    private var slotsRefreshReason: String? {
        if sending || job != nil { return "Wait for the print to finish sending." }
        if waitingForDirectReport { return "Waiting for the printer’s reply." }
        if package == nil { return preparing || problem == nil ? "Wait for the print file to be prepared." : "Resolve the print-file issue shown above." }
        return nil
    }
    private var chosenPlate: StudioPlate { model.plateLayout.plate(plateIndex ?? model.plateLayout.active) ?? model.plateLayout.activePlate }
    /// The mapped slots whose spool may not last for the chosen plate (Bambu Studio's remaining-filament check).
    private var remainShortfalls: [StudioFilamentRemainCheck.Shortfall] {
        guard let usedGrams = plateUsedGrams else { return [] }
        return StudioFilamentRemainCheck.shortfalls(filaments: filaments, usedGrams: usedGrams, snapshot: device.snapshot,
            spoolGrams: spools?.countedGrams(printerSHA256: currentPrinterSerialSHA256) ?? [:])
    }
    /// Zero-based project filament to the grams the chosen plate's slice uses of it (statistics' Total).
    private var plateUsedGrams: [Int: Double]? {
        let summary = model.slicedPlate == chosenPlate.index ? model.summary : model.plateSummaries[chosenPlate.index]
        guard let used = summary?.statistics?.filaments, !used.isEmpty else { return nil }
        return Dictionary(used.map { ($0.slot, $0.total.grams) }, uniquingKeysWith: +)
    }
    private var completedRouting: StudioCompletedRouting? {
        guard let package else { return nil }
        return model.verifiedPackageRouting(package, plate: chosenPlate.index)
    }
    private func flushReviewProblem(_ package: StudioPrintPackage, plate: Int, usesMapping: Bool,
                                    mapping: [Int]?, replacementTarget: Int?) -> String? {
        guard let routing = model.verifiedPackageRouting(package, plate: plate) else { return StudioFlushCapability.unverified }
        return StudioFlushCapability.current(model: model, device: device).sendProblem(
            routing: routing, usesMapping: usesMapping, mapping: mapping, replacementTarget: replacementTarget,
            legacySettings: model.effectiveSettings, filaments: model.selection.filaments.count)
    }
    /// Only a receipt-bound package for this exact plate has a plate number.
    private var packagePlateNumber: Int? { completedRouting == nil ? nil : chosenPlate.number }
    /// Admission is route-specific: neither route borrows identity from the other.
    private func routeIdentityBlock(_ route: StudioLANPrintJob.Route?, forProject: Bool = false) -> String? {
        if forProject, isRackPrint { return projectPrintModelProblem(for: route) }
        switch route {
        case .direct:
            if forProject, device.directVersionA1ProjectModel != nil { return nil }
            return device.identityChangeBlock
        case .viaMac:
            guard let controller else { return "Waiting to identify this printer before changing it." }
            return forProject ? controller.projectPrintIdentityChangeBlock : controller.modelIdentityChangeBlock
        case nil: return "Waiting to identify this printer before changing it."
        }
    }
    private var fileRoute: StudioLANPrintJob.Route? {
        // The simulator's upload-only test sender stands in for the direct
        // route (StudioFileSender.make picks it first), so the same identity
        // check applies to it. Without this the route was nil and the check
        // refused every test upload.
        if StudioFileSender.usesFixture { return .direct }
        if !device.connectionUsesRemoteAccess, device.localPrintAccess() != nil { return .direct }
        if StudioRemoteStorage.identity(controller: controller, device: device) != nil { return .viaMac }
        return nil
    }
    // The footer and Print both use the same check. The sender rechecks
    // these facts at the upload and command boundaries.
    private var canPrint: Bool { !preparing && blocker == nil }

    /// The Mac route's view of the paired controller.
    private var link: (any StudioRemotePrintLink)? { controller.map { StudioControllerRemotePrintLink($0) } }
    private var currentPrinterSerialSHA256: String? {
        if let endpoint = device.endpoint { return StudioRemotePrintPolicy.printerSerialSHA256(endpoint.serial) }
        guard let controller, controller.statusIsFresh, let identity = controller.status?.printer?.identity,
              identity.isValid else { return nil }
        return identity.serial_sha256
    }
    /// The printer the filaments were matched against, while it is still the
    /// device's printer; nil (unknown) otherwise.
    private var expectedPrinterSerialSHA256: String? {
        guard let mapped = confirmedExternalSpool?.binding.deviceKey ?? mappedPrinterSerialSHA256,
              mapped == currentPrinterSerialSHA256 else { return nil }
        return mapped
    }
    /// Direct when this iPad has its own local session to the printer, else
    /// through the Mac when it is ready and drives the same printer the
    /// filaments were matched against; plus every ledger's blocking job.
    private var gate: StudioPrintRouteGate {
        StudioPrintRouteGate(canSendLocal: device.canSendLocalPrinterCommands,
            mac: link?.remotePrintReadinessForPrinter(expectedPrinterSerialSHA256),
            ledgerBlocking: lan.blockingJob != nil || lan.recordIssue != nil, watching: lan.watchingJob != nil,
            controllerAttemptUnresolved: controller?.attempt != nil,
            macPrintBlocks: controller?.status?.lan_print?.blocks == true,
            bridgePrintBlocks: controller?.bridgePrintBlocks == true, packageBytes: packageBytes,
            maximumMacPackageBytes: controller?.status?.lan_print?.maximumPackageBytes ?? StudioRemotePrintPolicy.packageByteLimit)
    }
    private var controllerChanges: AnyPublisher<Void, Never> {
        guard let controller else { return Empty<Void, Never>().eraseToAnyPublisher() }
        return controller.objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }

    var body: some View {
        let _ = controllerRevision
        NavigationStack {
            GeometryReader { geometry in
                reviewScroll(width: geometry.size.width)
            }
            .background(StudioColor.window)
            .navigationTitle(job == nil ? "Send print job" : "Print job")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // The job lives in StudioLANPrinter, so the sheet can hide while it uploads.
                    Button(job?.finished == false || sending ? "Hide" : (job == nil ? "Cancel" : "Done")) { close() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("print.sheet.close")
                }
                if canSaveSlicedFile {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Save to Files or USB…") { saveSlicedFile(chosenPlate.index) }
                            .accessibilityLabel("Save sliced file to Files or USB")
                            .accessibilityHint("Choose a folder for this plate. No printer connection is needed.")
                            .accessibilityIdentifier("print.sheet.saveSlicedFile")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { footer }
        }
        // Calm design: green is only the Print button. Cancel, menus and
        // disclosure links take the neutral tint.
        .tint(StudioColor.textPrimary)
        .presentationBackground(StudioColor.window)
        .alert("Send file without printing?", isPresented: $confirmFileOnly) {
            Button("Send file only") { Task { await sendFileOnly() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save this plate to \(printerName)'s storage. Start it later from the printer or Storage.")
        }
        .alert("Have you checked storage?", isPresented: Binding(
            get: { reviewTransfer != nil }, set: { if !$0 { reviewTransfer = nil } }), presenting: reviewTransfer) { record in
            Button("I checked storage") {
                guard fileTransfers.blockingRecord?.id == record.id else { return }
                if record.controllerID == nil { fileTransfers.acknowledge(record.id) }
                else { checkTransfer(record, acknowledge: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { record in
            Text("Check storage on " + transferPrinterName(record) + " for a complete or partial file before sending another copy. This doesn’t delete or start anything.")
        }
        .sheet(item: $previousMotionReview) { reviewed in previousMotionReviewSheet(reviewed) }
        .alert("Previous action review", isPresented: Binding(
            get: { previousMotionMessage != nil }, set: { if !$0 { previousMotionMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(previousMotionMessage ?? "") }
        .task { await prepare() }
        .task { await resumeMacFollowing() }
        .onReceive(controllerChanges) { _ in controllerRevision &+= 1 }
        .onReceive(device.jobObservations) { observation in
            recordFullReportForRefresh(observation)
        }
        .onReceive(device.groupingInventoryChanges) { _ in
            // Identical full reports can renew expired slots without any
            // display change. Ignore temperature traffic and other deltas.
            guard observedFullReceipt != device.printFullReceipt, device.directPrintReadSession != nil else { return }
            observedFullReceipt = device.printFullReceipt
            refreshSlotsIfWaiting()
        }
        .task(id: directReviewWindow) { await checkDirectReview() }
        .onChange(of: device.activitySessionID) { directCheck = nil }
        .onChange(of: device.phase) { _, phase in
            if ![.connected, .stale].contains(phase) || device.activitySessionID != reportRefreshSession {
                retireReportRefresh()
            }
        }
        .onDisappear {
            retireReportRefresh()
            controllerRefresh?.cancel()
            controllerRefresh = nil
            controllerRefreshID = nil
            setAssignment(.inactive)
        }
        .onChange(of: automaticProofCheck) { _, generation in
            guard let generation, automaticCheckGeneration != generation else { return }
            automaticCheckGeneration = generation
            refreshCompanion(automatic: true)
        }
        .task(id: controllerRefreshID) {
            guard let id = controllerRefreshID else { return }
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard controllerRefreshID == id else { return }
            controllerRefresh?.cancel()
            controllerRefresh = nil
            controllerRefreshID = nil
            controllerCheckFailed = true
        }
        .alert("Clear this print warning?", isPresented: Binding(
            get: { directAcknowledgement != nil }, set: { if !$0 { directAcknowledgement = nil } }),
               presenting: directAcknowledgement) { pending in
            Button("Keep warning", role: .cancel) { directAcknowledgement = nil }
            Button("I've confirmed — clear warning") { lan.acknowledge(pending.id); directAcknowledgement = nil }
                .accessibilityIdentifier("print.sheet.acknowledge.confirm")
        } message: { pending in
            Text("On the printer that received “\(pending.taskName)”, confirm this job is no longer printing or waiting to start. Cancel it there if needed. An idle screen alone does not confirm cancellation. This only clears Polyform Slicer's warning; it sends no printer command.")
        }
        .alert("Clear the old command?", isPresented: $confirmsClearMotion) {
            Button("Cancel", role: .cancel) {}
            Button("Clear it") {
                do { try controller?.clearCheckedMotion(); clearMotionError = nil }
                catch { clearMotionError = "Nothing was changed. Try again." }
            }
            .accessibilityIdentifier("print.sheet.clearMotion.confirm")
        } message: {
            Text("Only clear it if the printer looks normal and nothing is moving. This doesn't send anything to the printer.")
        }
        .alert("Couldn't clear it", isPresented: Binding(get: { clearMotionError != nil }, set: { if !$0 { clearMotionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(clearMotionError ?? "")
        }
        .alert("Print from the external spool?", isPresented: Binding(
            get: { pendingExternalSpool != nil }, set: { if !$0 { pendingExternalSpool = nil } }),
            presenting: pendingExternalSpool) { review in
                Button("Filament is loaded") {
                    guard review == availableExternalSpool else {
                        problem = "The printer or plate changed. Confirm the external spool again."
                        return
                    }
                    externalSpool = review
                    if problem == Self.needsReportText { problem = nil }
                }
                Button("Cancel", role: .cancel) {}
            } message: { review in
                Text("Load \(review.material) from the external spool and check that a \(StudioDevicePresentation.number(review.diameter)) mm nozzle is installed.")
            }
        .onChange(of: availableExternalSpool) {
            if !sending, let externalSpool, externalSpool != availableExternalSpool {
                self.externalSpool = nil
            }
            if let pendingExternalSpool, pendingExternalSpool != availableExternalSpool {
                self.pendingExternalSpool = nil
                problem = "The printer or plate changed. Confirm the external spool again."
            }
        }
        .onChange(of: flowCalibration) {
            saveOptions()
            if fixedLeftReviewNeeded { refreshFixedLeftReview() }
        }
        // While no job exists, the slots follow the printer's report: a sheet opened
        // before the printer connected fills in once it reports its AMS.
        .onChange(of: inventoryKey) { refreshSlotsIfWaiting() }
        .onChange(of: gate.route) { refreshSlotsIfWaiting() }
        // Includes same-route Companion proof changes even when the printer
        // and AMS inventories did not change at all.
        .onChange(of: assignmentInput) { setAssignment(assignmentInput) }
        .onChange(of: bedLeveling) { saveOptions() }
        .onChange(of: nozzleOffset) { saveOptions() }
        .onChange(of: timelapse) { saveOptions() }
        // Desktop's serious "Conflicts of gcode paths" warning: the package is
        // only made after the owner chooses to print anyway.
        .alert("Toolpaths collide", isPresented: Binding(
            get: { model.packageConflict.map { $0.purpose == .print && $0.plate == chosenPlate.index } ?? false && !preparing },
            set: { if !$0 && model.packageConflict?.purpose == .print { model.packageConflict = nil } })) {
            Button("Print anyway", role: .destructive) {
                guard let conflict = model.packageConflict else { return }
                model.packageConflict = nil; problem = nil
                Task { await prepare(confirmedConflict: conflict) }
            }
            Button("Cancel", role: .cancel) { model.packageConflict = nil }
        } message: {
            Text((model.packageConflict?.message ?? "") + "\n\nObjects whose paths cross can collide with the nozzle. Check the plate before printing.")
        }
    }

    private func reviewScroll(width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Group {
                    if width >= 760 && !dynamicTypeSize.isAccessibilitySize {
                        HStack(alignment: .top, spacing: StudioSpace.x20) {
                            projectOrJobPanel.frame(width: min(320, width * 0.34))
                            details(optionsInline: true)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: StudioSpace.x16) {
                            projectOrJobPanel
                            details(optionsInline: true)
                        }
                    }
                }
                .padding(StudioSpace.x20)
            }
            .onChange(of: reviewJump) { _, jump in
                guard let jump else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
                    proxy.scrollTo(jump.section, anchor: .top)
                }
            }
        }
    }

    /// `optionsInline`: the narrow layout keeps Print options in this column;
    /// the wide one shows them under the plate.
    private func details(optionsInline: Bool) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            fileTransferPanel
            if let job { progress(job) } else { review(optionsInline: optionsInline) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func transferPrinterName(_ record: StudioFileTransferRecord) -> String {
        let candidates = transferFleet?.members.map(\.store) ?? [device]
        for candidate in candidates {
            if let endpoint = candidate.endpoint,
               StudioRemotePrintPolicy.printerSerialSHA256(endpoint.serial) == record.printerSHA256 {
                return endpoint.displayName + " (ending in " + endpoint.serialSuffix + ")"
            }
        }
        return "the original printer"
    }

    private func checkTransfer(_ record: StudioFileTransferRecord, acknowledge: Bool) {
        let owner = transferFleet?.firstController ?? controller
        Task {
            await fileTransfers.checkWithMac(controller: owner, device: device, acknowledge: acknowledge, expectedID: record.id)
        }
    }

    @ViewBuilder private var fileTransferPanel: some View {
        if let record = fileTransfers.blockingRecord ?? fileTransfers.latest {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                Label(record.state == .completed ? "File saved" : "File transfer", systemImage: "doc.badge.arrow.up")
                    .studioFont(.body, weight: .semibold)
                Text(record.title).studioFont(.footnote)
                if record.blocks {
                    Text("Destination: " + transferPrinterName(record)).studioFont(.footnote)
                        .accessibilityIdentifier("print.fileTransfer.destination")
                }
                if fileTransfers.isSending {
                    ProgressView(value: Double(fileTransfers.sentBytes), total: Double(max(1, record.byteCount)))
                    Button(record.controllerID == nil ? "Stop transfer" : "Stop waiting") { fileTransfers.cancel() }
                        .buttonStyle(.studioSecondary)
                    if record.controllerID != nil {
                        Text("Your computer can finish saving the file after you leave this screen.")
                            .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    }
                } else {
                    Text(record.reason ?? "").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    if record.controllerID != nil && record.blocks {
                        Button(fileTransfers.checkingID == nil ? "Check with Companion" : "Checking…") {
                            checkTransfer(record, acknowledge: false)
                        }
                        .buttonStyle(.studioSecondary).disabled(fileTransfers.checkingID != nil)
                        .accessibilityIdentifier("print.fileTransfer.check")
                    }
                    if record.blocks {
                        Button("Check storage…") { reviewTransfer = record }.buttonStyle(.studioSecondary)
                            .disabled(fileTransfers.checkingID != nil)
                    }
                }
            }
            .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.panel, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("print.fileTransfer.status")
        }
        if let text = fileTransferProblem ?? fileTransfers.issue {
            Text(text).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
        }
    }

    private var canSendFileOnly: Bool {
        guard let package, model.printPreparationProblem(package, plate: chosenPlate.index) == nil else { return false }
        return routeIdentityBlock(fileRoute) == nil && !preparing && !sending && job == nil && fileOnlyModelProblem == nil &&
        fileTransfers.blockingRecord == nil && fileTransfers.issue == nil &&
        lan.blockingJob == nil && lan.watchingJob == nil && !lan.isSending &&
        StudioStorageStore.printFromStorageBlocker == nil && !StudioStorageStore.shared.isBusy &&
        (StudioFileSender.usesFixture || (!device.connectionUsesRemoteAccess && device.localPrintAccess() != nil) ||
         StudioRemoteStorage.identity(controller: controller, device: device) != nil)
    }

    private var fileOnlyModelProblem: String? {
        if let mismatch = printerModelMismatch { return mismatch }
        let prepared = model.catalog.printers.first { $0.name == model.selection.printer }?.printerModel
        let reported: String?
        switch fileRoute {
        case .direct: reported = device.reportedSetupModel
        case .viaMac: reported = link?.remotePrintModelProof?.exactModel
        case nil: reported = nil
        }
        guard let prepared, !prepared.isEmpty, let reported else {
            return "Waiting to verify the printer model for this file."
        }
        return Self.modelMismatch(prepared: prepared, reported: reported)
    }

    @MainActor private func sendFileOnly() async {
        guard canSendFileOnly, let package else { return }
        let submittedPlate = chosenPlate.index
        fileTransferProblem = nil
        do {
            let transport = try StudioFileSender.make(device: device, controller: controller)
            try await fileTransfers.send(package: package, title: Self.displayName(model.title), using: transport,
                blocked: {
                    if let issue = model.printPreparationProblem(package, plate: submittedPlate) { return issue }
                    if !transport.isCurrent() { return "The printer connection changed. Try again." }
                    if lan.blockingJob != nil || lan.watchingJob != nil || lan.isSending { return "A print is being sent." }
                    if let mismatch = fileOnlyModelProblem { return mismatch }
                    return StudioStorageStore.printFromStorageBlocker
                })
        } catch { fileTransferProblem = (error as? LocalizedError)?.errorDescription ?? "The file couldn't be sent." }
    }

    /// The project name as a title: no file extension, no hyphens or
    /// underscores ("painted-two-material-bridge.3mf" → "Painted two material bridge").
    static func displayName(_ title: String) -> String {
        var name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = name.lowercased()
        for suffix in [".gcode.3mf", ".3mf", ".stl", ".step", ".stp", ".obj", ".amf", ".svg", ".gcode"] where lower.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count)); break
        }
        let words = name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
        let joined = words.joined(separator: " ")
        guard let first = joined.first else { return title }
        // Only a lowercase start is raised; names that are already cased stay as they are.
        return first.isLowercase ? first.uppercased() + joined.dropFirst() : joined
    }

    // MARK: Plate

    @ViewBuilder private var projectOrJobPanel: some View {
        if let job {
            // The ledger owns the job's name, but no thumbnail or slice stats.
            // Never attach the current project to a previously submitted job.
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Image(systemName: "doc.text")
                    .font(.largeTitle).foregroundStyle(StudioColor.textSecondary)
                Text(job.taskName).studioFont(.sectionTitle)
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityIdentifier("print.sheet.recordedJob.title")
                Text("Saved print job").studioFont(.body)
                    .foregroundStyle(StudioColor.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(StudioSpace.x16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("print.sheet.recordedJob")
        } else {
            platePanel
        }
    }

    /// The plate picture. It has none of the canvas's floating chrome, so the
    /// framing uses the whole tile instead of the canvas's toolbar insets.
    private func thumbnail(_ meshes: [SceneMesh], plate: StudioPlate) -> StudioViewport {
        var viewport = StudioViewport(meshes: meshes, preview: nil, layer: 0, selectedObjectID: nil, showPreview: false,
                                      bedSize: model.plateBedSize, onSelect: { _ in }, cameraCommand: thumbnailCamera,
                                      materialColors: StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"]),
                                      plates: [StudioViewportPlate(index: plate.index, origin: SIMD2(Float(plate.origin.x), Float(plate.origin.y)),
                                                                   size: SIMD2(Float(plate.size.x), Float(plate.size.y)), active: true)])
        viewport.chromeInsets = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        return viewport
    }

    private var platePanel: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            ZStack {
                StudioColor.canvas
                let plate = chosenPlate
                let plateMeshes = model.plateLayout.count > 1
                    ? model.meshes.filter { mesh in plate.members.contains { $0.objectID == mesh.objectID && $0.instanceID == mesh.instanceID } }
                    : model.meshes
                if !plateMeshes.isEmpty {
                    thumbnail(plateMeshes, plate: plate)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .aspectRatio(1.15, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
            // Title, then the plate, then its bed: one fact per line.
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                Text(Self.displayName(model.title)).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(2)
                    .accessibilityIdentifier("print.sheet.title")
                Text(chosenPlate.displayName).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(1)
                    .accessibilityIdentifier("print.sheet.plate")
                Text(StudioPlateTypes.label(chosenPlate.effectiveBedType.isEmpty ? model.selection.bedType
                                            : chosenPlate.effectiveBedType, model))
                    .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                    .lineLimit(1)
                    .accessibilityIdentifier("print.sheet.bed")
            }
            if model.plateLayout.nonEmptyPlates.count > 1 && job == nil {
                // Desktop's print dialog prints the chosen plate (plate_<N>.gcode).
                StudioMenuValue("Plate", selection: Binding(get: { chosenPlate.index }, set: { choosePlate($0) }),
                                options: model.plateLayout.nonEmptyPlates.map { (value: $0.index, label: $0.displayName) },
                                identifier: "print.sheet.plate.picker")
                    .disabled(preparing || sending)
            }
            // Only the chosen plate's own estimate, never the last plate sliced.
            if let summary = model.slicedPlate == chosenPlate.index ? model.summary : model.plateSummaries[chosenPlate.index] {
                // Side by side; stacked when the text is too large for three across.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x8) { facts(summary) }
                    VStack(spacing: StudioSpace.x8) { facts(summary) }
                }
            }
        }
    }

    @ViewBuilder private func facts(_ summary: SliceSummary) -> some View {
        fact(duration(summary.estimatedSeconds), "Print time")
        fact("\(summary.layers)", "Layers")
        fact("\(max(summary.toolCount, filaments.count))", "Filaments")
    }

    /// Preview's stat style: a 12 pt muted label over a 20 pt semibold tabular value.
    /// Fixed width so the row only fits when nothing would be cut off.
    private func fact(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x2) {
            Text(title).studioFont(.caption).foregroundStyle(StudioColor.textTertiary).lineLimit(1).fixedSize()
            Text(value).studioFont(.tileValue).foregroundStyle(StudioColor.textValue)
                .lineLimit(1).fixedSize()
        }
        .padding(StudioSpace.x12).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    // MARK: Review

    /// Each card ends its own type (studioErased): spelled as one type the
    /// review was close to what an iPad's main-thread stack can resolve.
    @ViewBuilder private func review(optionsInline: Bool) -> some View {
        printerCard.studioErased()
        if preparing {
            card("Preparing") {
                let slicing = model.slicing, status = model.status
                StudioActivityProgressReader(progress: model.activityProgress) { fraction, line in
                    HStack(spacing: StudioSpace.x12) {
                        ProgressView()
                        Text(slicing ? line ?? status : "Preparing the print file…")
                            .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    }
                    if slicing { ProgressView(value: fraction).tint(StudioColor.accent) }
                }
            }
            .studioErased()
        }
        if conflictingPrinter && !preparing {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Label(StudioPrinterSyncError.conflictingModel.localizedDescription,
                      systemImage: "exclamationmark.triangle.fill")
                    .studioFont(.body).foregroundStyle(StudioColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("print.sheet.identity.conflict")
                Button("Refresh printer") { refreshSlots() }
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier("print.sheet.identity.refresh")
                    .studioDisabledReason(slotsRefreshReason)
            }
            .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .studioErased()
        }
        if showsDirectCheck {
            StudioDirectPrintCheckNotice(device: device, check: $directCheck, prefix: "print", retry: refreshSlots)
        } else if let reportRefreshNotice, !conflictingPrinter {
            Label(reportRefreshNotice, systemImage: "clock")
                .studioFont(.footnote).foregroundStyle(StudioColor.warning)
                .accessibilityIdentifier("print.report-refresh-notice")
        }
        if let problem, !((gate.route == nil || conflictingPrinter || showsDirectCheck) && problem == Self.needsReportText) {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Label(problem, systemImage: "exclamationmark.triangle.fill").studioFont(.body)
                    .foregroundStyle(StudioColor.warning).fixedSize(horizontal: false, vertical: true)
                // The slice moved a filament to the other nozzle: one tap keeps those
                // nozzles (Custom grouping) and slices again; nothing is sent.
                if problem.contains("choose Custom"), model.canKeepSlicedNozzles {
                    Button("Keep these nozzles and slice again") {
                        Task {
                            self.problem = nil
                            if await model.keepSlicedNozzlesAndSlice() { await prepare() }
                            else { self.problem = model.error ?? "The nozzles couldn't be kept. Choose them under Nozzles." }
                        }
                    }
                    .buttonStyle(.studioSecondary)
                    .disabled(model.busy)
                    .accessibilityIdentifier("print.sheet.keepNozzles")
                }
            }
            .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .studioErased()
        }
        if !conflictingPrinter && !filaments.isEmpty { filamentCard.id("print.review.filaments").studioErased() }
        if !conflictingPrinter && nozzleMappingNeeded && filaments.isEmpty {
            card("Hotends") { hotendReview }.id("print.review.hotends").studioErased()
        }
        if optionsInline { optionsCard.studioErased() }
    }

    /// A card in the sheet: 17 pt title, 15 pt rows, `surface` on the window ground.
    private func card<Content: View>(_ title: String, trailing: String? = nil, reviewCheck: Bool? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            HStack {
                Text(title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let trailing { Text(trailing).studioFont(.caption).foregroundStyle(StudioColor.textTertiary) }
                if let reviewCheck { reviewCheckSymbol(base: "exclamationmark.circle", checked: reviewCheck) }
            }
            content()
        }
        .padding(StudioSpace.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
    }

    /// The status pill: neutral text on a neutral capsule; only the dot carries state.
    /// It shows the printer's own state only (Idle, Busy, Not connected, or
    /// Connected before it reports one). What stops this print is said once,
    /// in the card it concerns, with the footer's one line.
    private var printerState: (text: String, color: Color) {
        if conflictingPrinter { return ("Check model", StudioColor.warning) }
        let connected = device.statusIsFresh || link?.remotePrintModelProof != nil
        let reported = device.statusIsFresh && !(device.snapshot?.state ?? "").isEmpty
        let text = connected && !reported ? "Connected"
            : StudioRemotePrintText.printerStatus(connected: connected, needsAttention: false, printerIdle: printerIdle)
        let color = text == "Busy" ? StudioColor.warning : StudioColor.textTertiary
        return (text, color)
    }

    /// How a job travels: the job's own route once it exists, else the route
    /// a new print would take now.
    private func routeTitle(_ route: StudioLANPrintJob.Route?) -> String {
        if route == nil, device.statusIsFresh {
            return device.connectionUsesRemoteAccess ? "Printer status via Companion" : "Printer connected directly"
        }
        if route == nil, link?.remotePrintStatusIsFresh == true { return "Needs attention" }
        if route == nil, device.endpoint == nil, controller?.configuration == nil { return "Set up your printer connection" }
        if route == .viaMac, let controller, controller.statusIsFresh, job == nil {
            return controller.connectionUsesRemoteAccess ? "Companion · Away" : "Companion · Local network"
        }
        return StudioRemotePrintText.routeTitle(route, latencyMilliseconds: route == .viaMac ? controller?.latencyMilliseconds : nil,
                                         hasMac: controller?.configuration != nil)
    }

    private var printerCard: some View {
        // One card: the printer and, while it isn't connected, the way to connect it.
        VStack(alignment: .leading, spacing: 0) {
            routeCard(gate.route, background: false)
            if gate.route == nil, !device.statusIsFresh, link?.remotePrintStatusIsFresh != true, job == nil {
                Rectangle().fill(StudioColor.divider).frame(height: 0.5).padding(.horizontal, StudioSpace.x16)
                connectRow
            }
        }
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
    }

    /// Not connected: the pill above says so once; this row says what connecting
    /// gives and has the one action, in place. The sheet stays open and fills in
    /// as soon as the printer reports.
    private var connectRow: some View {
        let busy = connecting || device.isBusy
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(spacing: StudioSpace.x12) {
                if busy { ProgressView().controlSize(.small) }
                // One word while it connects; the steps inside are the app's business.
                Text(busy ? "Connecting…" : "Connect to check the filament source and print.")
                    .studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("print.sheet.connectStatus")
                Spacer(minLength: StudioSpace.x8)
                // Neutral: green is kept for Print, the sheet's one primary action.
                if device.endpoint != nil {
                    Button("Connect printer", action: connectInPlace)
                        .buttonStyle(.studioSecondary)
                        .disabled(busy)
                        .accessibilityIdentifier("print.sheet.connect")
                } else {
                    // The parent presents setup once this review has dismissed.
                    Button("Connect printer…") { openSetup(); close() }
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier("print.sheet.openPrinter")
                }
            }
            if canSaveSlicedFile {
                Label("Printing offline? Choose Save to Files or USB above. Select the filament source on the printer.", systemImage: "externaldrive")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("print.sheet.offlineHelp")
            }
            DisclosureGroup("How to connect", isExpanded: $showsConnectHelp) {
                Text("On the same network, connect directly to the printer. For access away from home, set up Companion on a Mac or Windows PC on the printer’s network.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, StudioSpace.x4)
            }
            .studioFont(.footnote)
            .tint(StudioColor.textSecondary)
            .foregroundStyle(StudioColor.textSecondary)
            .accessibilityIdentifier("print.sheet.connectHelp")
        }
        .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x12)
    }

    private func connectInPlace() {
        guard !connecting else { return }
        connecting = true
        Task {
            defer { connecting = false }
            if let controller {
                if await StudioPrinterConnectionAction.reconnect(device: device, controller: controller) == .needsPrinterSetup {
                    openSetup(); close()
                }
            } else if !device.reconnectSavedConnection() {
                openSetup(); close()
            }
        }
    }

    private func routeCard(_ route: StudioLANPrintJob.Route?, background: Bool = true) -> some View {
        HStack(spacing: StudioSpace.x12) {
            StudioSymbol(route == .viaMac || (route == nil && link?.remotePrintStatusIsFresh == true) ? "desktopcomputer" : "printer.fill", size: 20, relativeTo: .title3,
                         color: StudioColor.textSecondary)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                Text(printerName).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                Text(routeTitle(route)).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("print.sheet.route")
            }
            Spacer()
            HStack(spacing: StudioSpace.x8) {
                Circle().fill(printerState.color).frame(width: 8, height: 8)
                Text(printerState.text).studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
            }
            .padding(.horizontal, StudioSpace.x12).frame(minHeight: 32)
            .background(StudioColor.raised, in: Capsule())
            .accessibilityElement(children: .combine)
        }
        .padding(StudioSpace.x16)
        .background(background ? StudioColor.surface : .clear, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
    }

    /// Bambu's mapping view: each project filament, an arrow, and the AMS slot it prints from.
    private var filamentCard: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            HStack {
                Text("Filament mapping").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                reviewCheckSymbol(base: "shippingbox", checked: (confirmedExternalSpool != nil ||
                    (allMapped && printSlotsAreCurrent(filaments, binding: slotInventoryBinding) && (!isRackPrint || rackReview != nil))) &&
                    !unmappedFilament && gate.route != nil &&
                    (!nozzleMappingNeeded || (hotendsAssigned && !hotendReportMissing && mappingRequest == nil &&
                                              manualHotendProblem == nil && currentHotendReview != nil)))
                if !showsDirectCheck {
                    Button { refreshSlots() } label: {
                        StudioSymbol("arrow.clockwise", size: 15, relativeTo: .subheadline, weight: .medium)
                            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(StudioColor.textSecondary)
                    .help(slotsRefreshReason ?? "Read the AMS slots again")
                    .accessibilityLabel("Read the AMS slots again")
                    .accessibilityIdentifier("print.sheet.slots.refresh")
                    .studioDisabledReason(slotsRefreshReason)
                }
            }
            // With no printer the Printer card already says to connect; only a
            // connected printer's missing report is worth a line here.
            if !showsDirectCheck && !isRackPrint && availableExternalSpool == nil && slots.isEmpty && gate.route != nil {
                HStack(spacing: StudioSpace.x12) {
                    Label(inventoryKey == nil ? "Waiting for the printer's AMS report…" : "No AMS spools reported.",
                          systemImage: inventoryKey == nil ? "hourglass" : "tray")
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("print.sheet.slots.waiting")
                    Spacer(minLength: StudioSpace.x8)
                    // The step sits with the reason (it reads the printer's last report again).
                    Button("Read again") { refreshSlots() }
                        .buttonStyle(.studioSecondary).fixedSize()
                        .accessibilityIdentifier("print.sheet.slots.readAgain")
                        .studioDisabledReason(slotsRefreshReason)
                }
            }
            if let review = confirmedExternalSpool {
                HStack(spacing: StudioSpace.x12) {
                    Label("External spool · " + review.material, systemImage: "checkmark.circle")
                        .studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                        .accessibilityIdentifier("print.sheet.externalSpool.selected")
                    Spacer()
                    Button("Change source") { externalSpool = nil }.buttonStyle(.studioSecondary)
                        .disabled(sending || job != nil)
                }
            }
            ForEach(confirmedExternalSpool == nil ? filaments : []) { filament in
                HStack(spacing: StudioSpace.x12) {
                    chip(filament.color, number: filament.index + 1, materialName: filament.material)
                    VStack(alignment: .leading, spacing: StudioSpace.x2) {
                        Text(filament.presetName).studioFont(.body).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                        Text(filament.material + (twoNozzles ? " · " + (filament.extruder == 1 ? "Left nozzle" : "Right nozzle") : ""))
                            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        if let slot = filament.slot, !StudioProjectSpoolMatcher.coloursMatch(filament.color, slot.color) {
                            Label("Different loaded color", systemImage: "exclamationmark.circle")
                                .studioFont(.caption).foregroundStyle(StudioColor.warning)
                                .accessibilityIdentifier("print.sheet.filament.substitution.\(filament.index + 1)")
                        }
                        // Desktop's send dialog marks a slot whose spool may run out (a note, not a stop).
                        if let short = remainShortfalls.first(where: { $0.filaments.contains(filament.index) }) {
                            Text(StudioFilamentRemainCheck.caption(short))
                                .studioFont(.caption).foregroundStyle(StudioColor.warning)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("print.sheet.filament.short.\(filament.index)")
                        }
                    }
                    Spacer(minLength: StudioSpace.x8)
                    StudioSymbol("arrow.right", size: 12, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
                        .accessibilityHidden(true)
                    Button { choosingSlotFor = filament.index } label: {
                        HStack(spacing: StudioSpace.x8) {
                            if let slot = filament.slot {
                                chip(slot.color, number: nil)
                                VStack(alignment: .leading, spacing: StudioSpace.x2) {
                                    Text(slot.isExternal ? slotSourceName(slot) : slot.label)
                                        .studioFont(.value).foregroundStyle(StudioColor.textValue).fixedSize(horizontal: false, vertical: true)
                                    Text(slotUnitName(slot) ?? slot.material)
                                        .studioFont(.caption).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                                }
                            } else {
                                let placeholder = slots.isEmpty && (gate.route == nil || showsDirectCheck)
                                let tone = placeholder ? StudioColor.textTertiary : StudioColor.warning
                                Image(systemName: placeholder ? "minus.circle" : "exclamationmark.circle.fill")
                                    .foregroundStyle(tone)
                                Text(placeholder ? "AMS slot" : slots.isEmpty && inventoryKey == nil ? "Waiting…" : "Choose slot")
                                    .studioFont(.body)
                                    .foregroundStyle(placeholder ? StudioColor.textTertiary : StudioColor.textPrimary)
                            }
                            Spacer(minLength: 0)
                            StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                                         color: StudioColor.textTertiary)
                        }
                        .padding(.horizontal, StudioSpace.x12)
                        .frame(minWidth: 122, minHeight: StudioSize.minimumTarget, alignment: .leading)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(sending || slots.isEmpty)
                    .accessibilityLabel("Slot for filament \(filament.index + 1)")
                    .accessibilityValue(filament.slot.map { slotSourceName($0) + ", " + $0.material } ?? "No slot chosen")
                    .accessibilityIdentifier("print.sheet.slot.\(filament.index + 1)")
                    .popover(isPresented: Binding(get: { choosingSlotFor == filament.index },
                                                  set: { if !$0, choosingSlotFor == filament.index { choosingSlotFor = nil } })) {
                        slotPicker(for: filament)
                    }
                    StudioSymbol("arrow.right", size: 12, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
                        .accessibilityHidden(true)
                    filamentNozzleLabel(filament)
                }
            }
            if let review = availableExternalSpool, confirmedExternalSpool == nil {
                Button("Use external spool") { pendingExternalSpool = review }
                    .buttonStyle(.studioSecondary)
                    .disabled(preparing || sending || job != nil)
                    .accessibilityIdentifier("print.sheet.externalSpool")
            }
            if nozzleMappingNeeded {
                divider
                hotendReview.id("print.review.hotends")
            }
        }
        .padding(StudioSpace.x16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
    }

    private func slotSourceName(_ slot: StudioBridgePrintSlot) -> String {
        if slot.isExternal {
            return twoNozzles ? (slot.extruder == 1 ? "Left external spool" : "Right external spool") : "External spool"
        }
        return slotUnitName(slot).map { $0 + " · " + slot.label } ?? slot.label
    }

    private func slotUnitName(_ slot: StudioBridgePrintSlot) -> String? {
        guard !slot.isExternal else { return nil }
        if slot.legacyTrayID != nil { return nil } // The rack slot label already names the feeder.
        if let unit = device.snapshot?.ams.first(where: { $0.id.flatMap(Int.init) == slot.amsID }) {
            return StudioDevicePresentation.amsName(unit)
        }
        if (128...152).contains(slot.amsID) { return "AMS HT \(slot.amsID - 127)" }
        return slot.label.hasPrefix("AMS") ? nil : "AMS \(slot.amsID + 1)"
    }

    private func filamentNozzleLabel(_ filament: StudioBridgePrintFilament) -> some View {
        let positions = nozzleMapping.map { mappedPositions(for: filament, in: $0) } ?? []
        let planned = !twoNozzles ? "Nozzle" : filament.extruder == 1 ? "Left nozzle" : "Right nozzle"
        let reported = positions.map(hotendName).joined(separator: ", ")
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            if nozzleMappingNeeded, !nozzleMappingDynamic, let position = positions.first, positions.count == 1 {
                Button { choosingHotendFor = filament.index } label: {
                    HStack(spacing: StudioSpace.x4) {
                        Text(reported).studioFont(.value)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                    .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(sending || mappingRequest != nil || currentHotendReview == nil ||
                          recommendedHotendReview != currentHotendReview || (!manualHotends.isEmpty && manualHotendReview != currentHotendReview))
                .accessibilityLabel("Choose hotend for filament \(filament.index + 1)")
                .accessibilityValue(reported)
                .accessibilityIdentifier("print.sheet.hotend.\(filament.index + 1).choose")
                .popover(isPresented: Binding(get: { choosingHotendFor == filament.index },
                    set: { if !$0, choosingHotendFor == filament.index { choosingHotendFor = nil } })) {
                        hotendPicker(for: filament, selected: position)
                    }
            } else {
                Text(reported.isEmpty ? planned : reported).studioFont(.value).foregroundStyle(StudioColor.textValue)
                if nozzleMappingNeeded && reported.isEmpty {
                    Text("Needs review").studioFont(.caption).foregroundStyle(StudioColor.warning)
                }
            }
        }
        .lineLimit(2).frame(width: twoNozzles ? 110 : 62, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("print.sheet.filament.nozzle.\(filament.index + 1)")
    }

    private func reviewCheckSymbol(base: String, checked: Bool) -> some View {
        Image(systemName: checked ? "checkmark.circle.fill" : base)
            .foregroundStyle(checked ? StudioColor.success : StudioColor.textSecondary)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: checked)
            .frame(width: 26, height: 26)
            .accessibilityLabel(checked ? "Ready" : "Needs review")
    }

    /// Coloured slot tiles grouped by where they feed; a slot that can't take
    /// this filament says why.
    private func slotPicker(for filament: StudioBridgePrintFilament) -> some View {
        let groups: [(title: String, slots: [StudioBridgePrintSlot])] = [
            (rackPrinter?.amsName ?? (twoNozzles ? "Left AMS" : "AMS"), slots.filter { !$0.isExternal && $0.extruder == 1 }),
            ("Right AMS", slots.filter { !$0.isExternal && $0.extruder != 1 }),
            ("External", slots.filter(\.isExternal)),
        ].filter { !$0.slots.isEmpty }
        // Every tile refused: say why and what to do, not only grey tiles.
        let noneFit = !slots.isEmpty && slots.allSatisfy { slotRefusal($0, for: filament) != nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Text("Slot for " + filament.presetName).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                if noneFit {
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        Text(isRackPrint ? "Check the loaded material and nozzle size for this filament on the printer." :
                            Self.noSlotFitsText(filament, twoNozzles: twoNozzles))
                            .studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("print.sheet.slot.\(filament.index + 1).noneFit")
                        Button("Back to Prepare", action: backToPrepare)
                            .buttonStyle(.studioSecondary)
                            .disabled(sending)
                            .accessibilityIdentifier("print.sheet.slot.\(filament.index + 1).backToPrepare")
                    }
                }
                ForEach(groups, id: \.title) { group in
                    Text(group.title).studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: StudioSpace.tileGap)], spacing: StudioSpace.tileGap) {
                        ForEach(group.slots) { slot in slotTile(slot, for: filament) }
                    }
                }
                if isRackPrint, filament.slot != nil {
                    Button("Clear assignment") {
                        guard let index = filaments.firstIndex(of: filament) else { return }
                        filaments[index].slot = nil
                        manualSlotChoices[filament.index] = filaments[index]
                        choosingSlotFor = nil
                    }
                    .buttonStyle(.studioSecondary)
                    .disabled(sending || job != nil)
                    .accessibilityIdentifier("print.sheet.slot.\(filament.index + 1).clear")
                }
            }
            .padding(StudioSpace.x16)
        }
        .frame(width: 440).frame(maxHeight: 520)
        .presentationBackground(StudioColor.surface)
        .presentationCompactAdaptation(.popover)
    }

    /// "Bambu PLA Basic" for a slot whose filament ID the profiles know, else its type ("PLA").
    static func slotFilamentName(_ slot: StudioBridgePrintSlot, names: StudioFilamentNames) -> String {
        if let name = names.entries[slot.filamentID]?.name, !name.isEmpty { return name }
        return slot.material.isEmpty ? "Material not set" : slot.material
    }

    private func slotRefusal(_ slot: StudioBridgePrintSlot, for filament: StudioBridgePrintFilament) -> String? {
        if let reason = Self.slotRefusal(slot, for: filament, twoNozzles: twoNozzles) { return reason }
        if let printer = rackPrinter {
            let feeds = (try? device.rackPrintFeeds(for: printer, includeCompanionReports: true).feeds) ?? []
            if compatibleRackFeed(for: slot, filament: filament, in: feeds) == nil { return "Hotend doesn't match this slice" }
            if filaments.contains(where: { $0.index != filament.index && $0.slot?.id == slot.id }) {
                return "Already assigned to another filament"
            }
        }
        return nil
    }

    private func slotTile(_ slot: StudioBridgePrintSlot, for filament: StudioBridgePrintFilament) -> some View {
        let reason = slotRefusal(slot, for: filament)
        let chosen = filament.slot == slot
        return Button {
            guard !sending, job == nil, slotRefusal(slot, for: filament) == nil,
                  let inventory = inventoryKey, inventory.binding == slotInventoryBinding, reportedSlots(inventory).contains(slot),
                  let index = filaments.firstIndex(of: filament) else { return }
            filaments[index].slot = slot
            manualSlotChoices[filament.index] = filaments[index]
            choosingSlotFor = nil
            if fixedLeftReviewNeeded { refreshFixedLeftReview() }
        } label: {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                HStack(spacing: StudioSpace.x8) {
                    chip(slot.color, number: nil)
                    Text(slot.label).studioFont(.value).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    if chosen { Image(systemName: "checkmark").foregroundStyle(StudioColor.textPrimary) }
                }
                // What the printer says is in the slot: the filament it names, else only its type.
                Text(Self.slotFilamentName(slot, names: model.filamentNames)).studioFont(.bodyStrong)
                    .foregroundStyle(StudioColor.textPrimary).fixedSize(horizontal: false, vertical: true)
                if let reason {
                    Text(reason).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(StudioSpace.x12)
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            // A chosen slot is a selection, not an action: neutral, never green.
            .background(chosen ? StudioColor.selectedRow : StudioColor.raised,
                        in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .overlay {
                if chosen {
                    RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
                        .strokeBorder(StudioColor.textSecondary, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
        .opacity(reason == nil ? 1 : 0.6)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("print.sheet.slot.\(filament.index + 1).option.\(slot.label)")
    }

    /// The slot picker's line when no loaded spool can print this filament.
    static func noSlotFitsText(_ filament: StudioBridgePrintFilament, twoNozzles: Bool) -> String {
        let material = filament.material.isEmpty ? "this filament" : filament.material
        let nozzle = twoNozzles ? " on the " + (filament.extruder == 1 ? "left" : "right") + " nozzle" : ""
        return "No loaded spool fits \(material)\(nozzle). Load one, or "
            + (twoNozzles ? "change grouping in Prepare." : "change this filament in Prepare.")
    }

    /// Back to Prepare to change the plate's setup, as the Mac panel's project
    /// setup step does: the sheet closes; nothing is sent.
    private func backToPrepare() {
        choosingSlotFor = nil
        close()
        model.workspace = .prepare
    }

    /// Why a slot can't print this filament, or nil when it can.
    static func slotRefusal(_ slot: StudioBridgePrintSlot, for filament: StudioBridgePrintFilament, twoNozzles: Bool) -> String? {
        if slot.extruder != filament.extruder {
            return twoNozzles ? "Feeds the " + (slot.extruder == 1 ? "left" : "right") + " nozzle" : "Feeds another nozzle"
        }
        if slot.material.isEmpty { return "No filament type set" }
        if filament.material.isEmpty { return "The plate's filament type is unknown" }
        if slot.material.caseInsensitiveCompare(filament.material) != .orderedSame {
            return slot.material + " loaded, plate needs " + filament.material
        }
        return nil
    }

    @ViewBuilder private var hotendReview: some View {
        if let mapping = nozzleMapping {
            if nozzleMappingDynamic {
                Text("The printer switches hotends automatically for this slice.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("print.sheet.hotends.chosen")
            }
            if !manualHotends.isEmpty {
                Button("Use printer's recommendation") {
                    guard canUseRecommendedHotends else { return }
                    nozzleMapping = recommendedNozzleMapping; manualHotends = [:]; manualHotendReview = nil
                }
                .buttonStyle(.studioSecondary).disabled(!canUseRecommendedHotends)
                .accessibilityIdentifier("print.sheet.hotends.reset")
                if let estimate = remapFlushEstimate {
                    Text(estimate.text).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("print.sheet.hotend.flushEstimate")
                    Text("This excludes material already left in the hotend.")
                        .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                } else {
                    Text("The flushing change can't be estimated from this slice. A different hotend may need extra material.")
                        .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                }
            }
            DisclosureGroup("Technical details") {
                Text("Raw nozzle mapping (−1 means unassigned): " + mapping.map(String.init).joined(separator: ", "))
                    .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, StudioSpace.x4)
                    .accessibilityIdentifier("print.sheet.hotend.raw")
            }
            .studioFont(.footnote)
            .tint(StudioColor.textSecondary)
            .foregroundStyle(StudioColor.textSecondary)
        } else if let message = assignmentMessage {
            HStack(spacing: StudioSpace.x12) {
                if mappingRequest != nil { ProgressView() }
                Text(message)
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("print.sheet.hotends.status")
                if let action = assignmentAction {
                    Spacer(minLength: StudioSpace.x8)
                    Button(action.title, action: action.run)
                        .buttonStyle(.studioSecondary).fixedSize()
                        .accessibilityIdentifier("print.sheet.hotends.askAgain")
                }
            }
        }
    }

    private var optionsCard: some View {
        card("Print options") {
            VStack(alignment: .leading, spacing: 0) {
                optionRow("Bed leveling", "Probe the plate before printing.", value: $bedLeveling,
                          identifier: "print.sheet.option.bedLeveling")
                if rackPrinter != .h3c {
                    divider
                    optionRow("Flow dynamics calibration", "The printer tunes how these filaments flow before it starts.",
                              value: $flowCalibration, identifier: "print.sheet.option.flowCalibration")
                }
                if twoNozzles {
                    divider
                    optionRow("Nozzle offset calibration", "Align the two nozzles.", value: $nozzleOffset,
                              identifier: "print.sheet.option.nozzleOffset")
                }
                divider
                Toggle(isOn: $timelapse) {
                    VStack(alignment: .leading, spacing: StudioSpace.x2) {
                        Text("Timelapse").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                        Text("Record a video of the print.").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    }
                }
                .tint(StudioColor.accent)
                .frame(minHeight: StudioSize.minimumTarget)
                .padding(.vertical, StudioSpace.x8)
                .accessibilityIdentifier("print.sheet.option.timelapse")
            }
        }
        .disabled(sending)
    }

    private var divider: some View {
        Rectangle().fill(StudioColor.divider).frame(height: 0.5)
    }

    /// Label left, value and chevron flush right, the one-line reason beneath.
    private func optionRow(_ title: String, _ detail: String, value: Binding<Option>, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            StudioMenuValue(title, selection: value, options: [Option.auto, .on, .off].map { (value: $0, label: $0.title) },
                            identifier: identifier)
            Text(detail).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, StudioSpace.x8)
        }
    }

    /// A project filament (numbered) or an AMS slot (colour only, its label beside it).
    private func chip(_ color: String, number: Int?, materialName: String? = nil) -> some View {
        let value = StudioMaterialColors.Value(hex: StudioPrinterSync.normalizedColor(color) ?? "#808080")
            ?? StudioMaterialColors.Value(hex: "#808080")!
        return StudioFilamentChip(number: number ?? 0, color: value, size: StudioSize.swatchLarge,
                                  materialName: materialName, showsNumber: number != nil)
            .accessibilityHidden(number == nil)
    }

    // MARK: Footer

    private var canSaveSlicedFile: Bool {
        model.canExportSlicedPackage && !sending && !preparing && job == nil
    }

    /// What still stands between this plate and Print, each with its fix.
    private var blocker: (text: String, action: (title: String, run: () -> Void)?)? {
        if preparing { return nil }
        if sending || lan.isSending { return ("Sending the print file…", nil) }
        if job != nil { return ("Check the existing print before starting another.", nil) }
        if reviewingPreviousMotion { return ("Checking the previous action…", nil) }
        if let issue = lan.recordIssue { return (issue, nil) }
        if fileTransfers.blockingRecord != nil { return ("Finish or check the file transfer above before printing.", nil) }
        guard let package else { return ("Prepare this plate before printing.", ("Back to Prepare", { backToPrepare() })) }
        if let issue = model.printPreparationProblem(package, plate: chosenPlate.index) {
            return (issue, ("Back to Prepare", { backToPrepare() }))
        }
        guard packagePlateNumber == chosenPlate.number else {
            return ("The print file belongs to another plate. Prepare this plate again.", ("Back to Prepare", { backToPrepare() }))
        }
        if conflictingPrinter {
            return ("Verify the printer model before sending. You can still save the sliced file.", nil)
        }
        let routeGate = gate
        if let admission = controller?.status?.lan_print?.admission_blocker {
            if let reviewed = link?.remoteMotionReviewForPrinter(currentPrinterSerialSHA256) {
                return (StudioRemotePrintText.admissionIssue(admission), ("Review previous action", {
                    previousMotionReview = reviewed
                }))
            }
            return (StudioRemotePrintText.admissionIssue(admission), ("Check again", { Task { await controller?.refresh() } }))
        }
        if routeGate.route == nil, directReviewSession != nil {
            return ("The printer’s status is out of date.", showsDirectCheck ? nil : printerRefreshAction)
        }
        if routeGate.route == nil, let reason = controller?.additionalPrinterGuidance {
            return (controllerRefresh == nil ? reason : "Checking Companion and printer status…", printerRefreshAction)
        }
        if routeGate.route == nil, let reason = routeGate.mac?.reason,
           link?.remotePrintStatusIsFresh == true { return (reason, printerRefreshAction) }
        // The Printer card says "Not connected" once, with Connect printer; the
        // footer only gives the step.
        if routeGate.route == nil {
            return (device.statusIsFresh ? "Live printer status is available. Set up a print connection to send this job." : "Connect the printer to print.", nil)
        }
        if let mismatch = printerModelMismatch { return (mismatch, ("Back to Prepare", { backToPrepare() })) }
        if let identity = routeIdentityBlock(routeGate.route, forProject: true) ?? projectPrintModelProblem(for: routeGate.route) {
            return (controllerRefresh == nil ? identity : "Checking Companion and printer status…", printerRefreshAction)
        }
        if let firmware = Self.firmwareBlock(device.printReviewSnapshot?.firmwareUpgradeState) {
            return (firmware, ("Open printer", { close(); showPrinter() }))
        }
        if let nozzles = fixedDualNozzleProblem ?? rackReviewProblem {
            return (nozzles, printerRefreshAction)
        }
        if let operation = printerOperationInFlight { return (operation, ("Open printer", { close(); showPrinter() })) }
        if lan.watchingJob != nil {
            return ("The last print is still starting on the printer.", ("Open printer", { close(); showPrinter() }))
        }
        if lan.blockingJob != nil { return ("A previous print needs checking first.", nil) }
        if let storage = StudioStorageStore.printFromStorageBlocker { return (storage, ("Open printer", { close(); showPrinter() })) }
        if let controller, let motion = controller.attempt, [.jog, .home].contains(motion.request.kind) {
            let name = motion.request.kind == .home ? "Home" : "move"
            // An uncertain Home/move: the owner checks the printer and clears it here.
            if controller.ownerCheckableMotion != nil {
                return ("An old \(name) command sent through your computer never confirmed. Check the printer looks normal, then clear it.",
                        ("Clear it…", { confirmsClearMotion = true }))
            }
            return ("A \(name) command sent through your computer needs checking first.",
                    ("Check again", { Task { await controller.reconcile() } }))
        }
        if let other = routeGate.otherLedgerBlocker { return (other, ("Open printer", { close(); showPrinter() })) }
        if routeGate.packageTooLargeForMac {
            let size = Int((Double(packageBytes ?? 0) / 1_048_576).rounded(.up))
            let limit = gate.maximumMacPackageBytes / 1_048_576
            return ("This print file is \(size) MB. Printing through your computer is limited to \(limit) MB for now; print on the printer’s local network instead.", nil)
        }
        guard routeGate.allowsPrint else { return ("Check the printer connection and previous print.", printerRefreshAction) }
        if showsDirectCheck { return ("Print requires a verified nozzle and filament.", nil) }
        if let singleToolProblem { return (singleToolProblem, ("Read again", { refreshSlots() })) }
        if let fixedLeftProblem {
            return (fixedLeftProblem, ("Read again", { refreshSlots() }))
        }
        if let manualHotendProblem {
            if canUseRecommendedHotends {
                return (manualHotendProblem, ("Review hotends", { reviewJump = .init(section: "print.review.hotends") }))
            }
            return (manualHotendProblem, ("Ask again", { setAssignment(assignmentInput, retry: true) }))
        }
        if unmappedFilament { return ("This plate uses a filament that isn't in the project's list. Slice the plate again.", nil) }
        if hotendReportMissing { return ("Waiting for the printer to report its hotends.", ("Refresh printer", { refreshSlots() })) }
        if !device.statusIsFresh || (device.snapshot?.state ?? "").isEmpty {
            return ("Refresh the printer to check that it’s idle.", printerRefreshAction)
        }
        if !printerIdle { return ("The printer is busy. Wait until it finishes.", ("Open printer", { close(); showPrinter() })) }
        if confirmedExternalSpool == nil && !allMapped {
            if !slots.isEmpty {
                return ("Choose a slot for each filament.", ("Review filaments", { reviewJump = .init(section: "print.review.filaments") }))
            }
            // Read again sits on the Filaments card's waiting line; the footer
            // offers it only when there is no card to show it.
            if availableExternalSpool != nil {
                return ("Choose how to feed this filament.", ("Review filaments", { reviewJump = .init(section: "print.review.filaments") }))
            }
            if !isRackPrint, !twoNozzles, filaments.count == 1, let filament = filaments.first {
                if let holder = device.verifiedExternalHolder,
                   holder.material.caseInsensitiveCompare(filament.material) != .orderedSame {
                    return ("This plate uses \(filament.material). The external spool reports \(holder.material). Check the loaded material, then refresh.",
                            ("Read again", { refreshSlots() }))
                }
                if device.verifiedExternalHolder == nil, inventoryKey != nil {
                    return ("No verified feed for \(filament.material). Set the external spool material on the printer or load an AMS slot, then refresh.",
                            ("Read again", { refreshSlots() }))
                }
            }
            if inventoryKey != nil {
                return ("Load the filaments in the AMS, then refresh.", ("Read again", { refreshSlots() }))
            }
            if !isRackPrint {
                do { _ = try readPrintInventory() }
                catch let error as StudioPrinterSyncError {
                    switch error {
                    case .incomplete, .incompatible:
                        return (error.localizedDescription, ("Read again", { refreshSlots() }))
                    default: break
                    }
                } catch {}
            }
            if filaments.isEmpty { return ("Waiting for the printer's AMS report.", ("Read again", { refreshSlots() })) }
            return ("Waiting for the printer's AMS report.", nil)
        }
        if confirmedExternalSpool == nil && !printSlotsAreCurrent(filaments, binding: slotInventoryBinding) {
            return ("Waiting for the printer's AMS report.", ("Read again", { refreshSlots() }))
        }
        if nozzleMappingNeeded, mappingRequest != nil || nozzleMapping == nil {
            return (assignment.message ?? "Check the hotend assignment.", assignmentAction)
        }
        if nozzleMappingNeeded && !hotendsAssigned {
            return ("The printer didn't assign a hotend to every filament.", ("Ask again", { setAssignment(assignmentInput, retry: true) }))
        }
        if let issue = flushReviewProblem(package, plate: chosenPlate.index, usesMapping: nozzleMappingNeeded,
                                          mapping: nozzleMapping, replacementTarget: nozzleReplacementTarget) {
            if issue == StudioFlushCapability.needsRefresh { return (issue, printerRefreshAction) }
            return (issue, ("Back to Prepare", { backToPrepare() }))
        }
        if !isRackPrint {
            guard let evidence = feedEvidence(for: reviewedFilaments, mapping: nozzleMappingNeeded ? nozzleMapping : nil) else {
                return ("Refresh the printer and check the loaded filament and nozzle size before printing.", printerRefreshAction)
            }
            if routeGate.route == .viaMac, isH2CPrint, let proof = link?.remoteProjectPrintModelProof,
               evidence.handoffTools(proof: proof, lan: controller?.status?.lan_print) == nil {
                return ("Update Companion to verify the H2C hotend positions and flow, then refresh the printer.", printerRefreshAction)
            }
        }
        return nil
    }

    @ViewBuilder private var footer: some View {
        if let job {
            HStack(spacing: 12) {
                Spacer()
                if job.finished {
                    Button("Show printer") { close(); showPrinter() }
                        .buttonStyle(.studioPrimary)
                        .accessibilityIdentifier("print.sheet.showPrinter")
                }
            }
            .padding(.horizontal, StudioSpace.x20).padding(.vertical, StudioSpace.x12)
            .background { footerGround }
        } else {
            let currentBlocker = blocker
            HStack(spacing: StudioSpace.x16) {
                if let blocker = currentBlocker {
                    Label(blocker.text, systemImage: "info.circle").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let action = blocker.action {
                        Button(action.title, action: action.run).buttonStyle(.studioSecondary).fixedSize()
                            .accessibilityIdentifier(action.title == "Review previous action" ? "print.sheet.motionReview.open" : "print.sheet.blocker.action")
                    }
                } else if !preparing {
                    // A status, not an action: neutral text, the success glyph only.
                    Label {
                        Text("Ready to print").foregroundStyle(StudioColor.textPrimary)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.success)
                    }
                    .studioFont(.footnote, weight: .semibold)
                }
                Spacer(minLength: StudioSpace.x8)
                Button("Save on printer…") { confirmFileOnly = true }
                    .buttonStyle(.studioSecondary).disabled(!canSendFileOnly)
                    .accessibilityIdentifier("print.sheet.sendFileOnly")
                    .accessibilityHint(fileOnlyModelProblem ?? "Sends the file to printer storage without starting a print.")
                // The sheet's one primary action, and the only green on it.
                Button { Task { await send() } } label: {
                    HStack(spacing: StudioSpace.x8) {
                        if sending { ProgressView().tint(StudioColor.textDisabled) } else { Image(systemName: "printer.fill") }
                        Text(sending ? "Sending…" : "Print")
                    }
                    .frame(minWidth: 110)
                }
                .buttonStyle(.studioPrimary)
                .disabled(preparing || currentBlocker != nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("print.sheet.send")
            }
            .padding(.horizontal, StudioSpace.x20).padding(.vertical, StudioSpace.x12)
            .background { footerGround }
        }
    }

    /// The footer sits on the sheet's ground with a hairline above it.
    private var footerGround: some View {
        StudioColor.window
            .overlay(alignment: .top) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
            .ignoresSafeArea(edges: .bottom)
    }

    // MARK: Hotend mapping

    /// Bambu's reading of the reply (DevNozzleMappingCtrl::GetMappedNozzlePosVecByFilaId):
    /// V0 is indexed by project filament, V1 by logical nozzle group. The
    /// printer's replacement target stands for the right toolhead.
    private func mappedPositions(for filament: StudioBridgePrintFilament, in mapping: [Int]) -> [Int] {
        let keys: [Int]
        if nozzleMappingDynamic {
            keys = completedRouting?.materials.first { $0.id == filament.index + 1 }?.nozzles.map(\.group) ?? []
        } else {
            keys = [filament.index]
        }
        return keys.compactMap { key in
            guard mapping.indices.contains(key) else { return nil }
            let value = mapping[key]
            if let target = nozzleReplacementTarget, value == target { return 0 }
            return (value == 0 || value == 1 || (0x10...0x1f).contains(value)) ? value : nil
        }
    }

    private var hotendsAssigned: Bool {
        guard let mapping = nozzleMapping else { return false }
        return filaments.allSatisfy { filament in
            let expected = nozzleMappingDynamic ?
                (completedRouting?.materials.first { $0.id == filament.index + 1 }?.nozzles.count ?? 0) : 1
            return expected > 0 && mappedPositions(for: filament, in: mapping).count == expected
        }
    }

    private var remapFlushEstimate: StudioHotendFlushEstimate.Change? {
        guard !nozzleMappingDynamic, manualHotendProblem == nil,
              package?.revision == model.profileRevision,
              let sequence = completedRouting?.filamentSequence,
              let recommendedNozzleMapping, let nozzleMapping else { return nil }
        return StudioHotendFlushEstimate.compare(sequence: sequence, recommended: recommendedNozzleMapping,
            selected: nozzleMapping, filaments: model.selection.filaments.count,
            settings: model.effectiveSettings, replacementTarget: nozzleReplacementTarget)
    }

    private func hotendName(_ position: Int) -> String {
        StudioPrintHotendChoice.name(position)
    }

    private var currentHotendReview: StudioPrintHotendChoice.Review? {
        guard let package, package.revision == model.documentRevision,
              let routing = completedRouting,
              let diameters = model.catalog.printers.first(where: { $0.name == model.selection.printer })?.nozzleDiameters,
              let slice = StudioPrintHotendChoice.slice(routing: routing, diameters: diameters),
              Set(routing.materials.map { $0.id - 1 }) == Set(filaments.map(\.index)),
              let inventory = try? device.printerSyncInventory(.printer, catalog: model.catalog),
              let ams = inventoryKey,
              let reported = try? device.reportedNozzlesForMapping() else { return nil }
        guard inventory.binding == ams.binding,
              StudioPrintHotendChoice.slotsMatch(filaments, current: reportedSlots(ams)),
              StudioPrintHotendChoice.unambiguous(inventory.nozzles, replacementTarget: reported.replacementTarget) else { return nil }
        return .init(slice: slice, inventory: inventory, ams: ams, replacementTarget: reported.replacementTarget,
                     package: package, filaments: filaments, calibration: flowCalibration.rawValue,
                     v0Nozzles: !slice.dynamic && nozzleMappingNeeded
                        ? StudioPrintHotendChoice.Review.queryNozzles(reported.nozzles) : [])
    }

    @MainActor private func refreshFixedLeftReview() {
        fixedLeftReview = nil
        guard fixedLeftReviewNeeded, allMapped, let current = currentHotendReview,
              StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: current, current: current) == nil else { return }
        fixedLeftReview = current
    }

    private var canUseRecommendedHotends: Bool {
        !sending && mappingRequest == nil && StudioPrintHotendChoice.reviewProblem(
            mapping: recommendedNozzleMapping, reviewed: recommendedHotendReview, current: currentHotendReview) == nil
    }

    private var manualHotendProblem: String? {
        // A printer recommendation needs the same current semantic validation
        // as an override. While no reply exists, the existing waiting UI applies.
        guard nozzleMappingNeeded, let mapping = nozzleMapping else { return nil }
        guard assignment.input == assignmentInput else {
            return "The printer or print setup changed. Ask for hotend assignments again."
        }
        let current = currentHotendReview
        if let problem = StudioPrintHotendChoice.reviewProblem(mapping: mapping, reviewed: recommendedHotendReview, current: current) {
            return problem
        }
        guard !manualHotends.isEmpty else { return nil }
        guard let reviewed = manualHotendReview, reviewed == current else {
            return "Your hotend choice needs review. Check the assignment for this print."
        }
        return nil
    }

    private func hotendPicker(for filament: StudioBridgePrintFilament, selected: Int) -> some View {
        let review = currentHotendReview
        let nozzles = review?.inventory.nozzles ?? []
        let original = nozzles.first { $0.id == selected }
        return ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Text("Hotend for filament \(filament.index + 1)").studioFont(.sectionTitle)
                Text("Changing size, flow or left/right nozzle requires a new slice.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                ForEach(nozzles, id: \.id) { nozzle in
                    let reason = StudioPrintHotendChoice.refusal(candidate: nozzle, selected: original, dynamic: nozzleMappingDynamic)
                    Button {
                        guard let review, review == currentHotendReview, review == recommendedHotendReview,
                              manualHotends.isEmpty || manualHotendReview == review, reason == nil, let position = nozzle.id, var mapping = nozzleMapping,
                              mapping.indices.contains(filament.index) else { return }
                        mapping[filament.index] = StudioPrintHotendChoice.wirePosition(position, replacementTarget: review.replacementTarget)
                        nozzleMapping = mapping
                        manualHotendReview = review; manualHotends[filament.index] = position
                        choosingHotendFor = nil
                    } label: {
                        HStack(spacing: StudioSpace.x12) {
                            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                Text(hotendName(nozzle.id ?? -1)).studioFont(.bodyStrong)
                                Text(StudioPrintHotendChoice.detail(nozzle)).studioFont(.caption)
                                if let reason { Text(reason).studioFont(.caption).foregroundStyle(StudioColor.textSecondary) }
                            }
                            Spacer()
                            if nozzle.id == selected { Image(systemName: "checkmark") }
                        }
                        .foregroundStyle(StudioColor.textPrimary)
                        .padding(StudioSpace.x12).frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                        .background(nozzle.id == selected ? StudioColor.selectedRow : StudioColor.raised,
                                    in: RoundedRectangle(cornerRadius: StudioRadius.field))
                    }
                    .buttonStyle(.plain).disabled(reason != nil).opacity(reason == nil ? 1 : 0.55)
                    .accessibilityIdentifier("print.sheet.hotend.\(filament.index + 1).option.\(nozzle.id ?? -1)")
                }
            }.padding(StudioSpace.x16)
        }
        .frame(width: 380).frame(maxHeight: 520)
        .presentationBackground(StudioColor.surface).presentationCompactAdaptation(.popover)
    }

    /// The same wording as Preview ("22m15s").
    private func duration(_ seconds: Double) -> String {
        StudioSliceStatistics.shortTime(Float(max(0, seconds)))
    }

    // MARK: Progress

    private enum StepState { case done, active, waiting, failed }

    @ViewBuilder private func progress(_ job: StudioLANPrintJob) -> some View {
        if job.route == .viaMac { macProgress(job) } else { directProgress(job) }
    }

    private func directProgress(_ job: StudioLANPrintJob) -> some View {
        let uploaded = job.remoteFile != nil
        let accepted = job.commandAccepted || [.sent, .printing, .completed, .attention].contains(job.state)
        let failedAt: Int? = job.state == .failed ? (job.state == .failed && accepted ? 2 : (uploaded ? 1 : 0))
            : (job.state == .uncertain ? (accepted ? 2 : 1) : (job.state == .attention ? 2 : nil))
        func state(_ index: Int, done: Bool, active: Bool) -> StepState {
            if let failedAt, failedAt == index { return .failed }
            return done ? .done : (active ? .active : .waiting)
        }
        let upload = job.totalBytes > 0 ? Double(job.uploadedBytes) / Double(job.totalBytes) : 0
        return VStack(alignment: .leading, spacing: StudioSpace.x16) {
            routeCard(.direct)
            card(job.headline) {
                step(state(0, done: uploaded, active: job.state == .uploading), "Upload to the printer",
                     detail: job.state == .uploading ? "\(Int((upload * 100).rounded()))%" : nil,
                     progress: job.state == .uploading ? upload : nil)
                step(state(1, done: accepted, active: job.state == .sending), "Printer accepts the job", detail: nil, progress: nil)
                step(state(2, done: job.state == .printing || job.state == .completed, active: job.state == .sent), job.state == .completed ? "Printer completed the job" : "Printer starts printing",
                     detail: job.state == .sent ? "Getting ready…" : nil, progress: nil)
                if let detail = job.detail {
                    Text(detail).studioFont(.body).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if lan.canCancelUpload(job.id) {
                    // Only before the print command: after Cancel it is never sent.
                    Button("Cancel upload", role: .destructive) { lan.cancelUpload(job.id) }
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier("print.sheet.cancelUpload")
                }
                if job.state == .uncertain && !job.acknowledged {
                    Button("I've checked the printer") { directAcknowledgement = job }
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier("print.sheet.acknowledge")
                }
            }
        }
        .accessibilityIdentifier("print.sheet.progress")
    }

    /// A job sent through the Mac: to the Mac, accepted by it, the Mac's
    /// upload to the printer, the printer's answer, then the start.
    private func macProgress(_ job: StudioLANPrintJob) -> some View {
        let atMac = job.macState != nil
        let uploadedToMac = job.totalBytes > 0 && job.uploadedBytes >= job.totalBytes
        let accepted = [.sent, .printing, .completed, .attention, .unconfirmed].contains(job.state)
        let onPrinter = accepted || job.state == .sending
        let failedAt: Int?
        switch job.state {
        case .failed: failedAt = atMac ? (job.macStage == "command" ? 3 : 2) : (uploadedToMac ? 1 : 0)
        case .uncertain: failedAt = atMac || job.macRecordMissing ? 3 : 1
        case .attention, .unconfirmed: failedAt = 4
        default: failedAt = nil
        }
        func state(_ index: Int, done: Bool, active: Bool) -> StepState {
            if let failedAt, failedAt == index { return .failed }
            return done ? .done : (active ? .active : .waiting)
        }
        var printerUpload: Double?
        if job.state == .uploading, let total = job.macTotalBytes, total > 0 {
            printerUpload = min(1, Double(max(0, job.macUploadedBytes ?? 0)) / Double(total))
        }
        return VStack(alignment: .leading, spacing: StudioSpace.x16) {
            routeCard(.viaMac)
            card(job.headline) {
                step(state(0, done: uploadedToMac, active: job.state == .uploadingToMac), "Upload to your computer",
                     detail: nil, progress: nil)
                step(state(1, done: atMac, active: job.state == .submitting), "Your computer takes the job", detail: nil, progress: nil)
                step(state(2, done: onPrinter, active: job.state == .uploading), "Your computer uploads to the printer",
                     detail: printerUpload.map { "\(Int(($0 * 100).rounded()))%" }, progress: printerUpload)
                step(state(3, done: accepted, active: job.state == .sending), "Printer accepts the job", detail: nil, progress: nil)
                step(state(4, done: job.state == .printing || job.state == .completed, active: job.state == .sent), job.state == .completed ? "Printer completed the job" : "Printer starts printing",
                     detail: job.state == .sent ? "Getting ready…" : nil, progress: nil)
                if let detail = job.detail {
                    Text(detail).studioFont(.body).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                macActions(job)
            }
        }
        .accessibilityIdentifier("print.sheet.progress")
    }

    /// Settling a Mac-route job: read the Mac's record, void a job the Mac
    /// never took (after the owner checked), or acknowledge on the Mac. When
    /// the Mac that took it can't settle it any more, the owner checks the
    /// printer and dismisses it here (kept in the history, never resent).
    @ViewBuilder private func macActions(_ job: StudioLANPrintJob) -> some View {
        let busy = link == nil || lan.macBusy.contains(job.id)
        let settleHere = lan.macSettlesHereReason(job, link: link)
        if let settleHere {
            let inFlight = [.uploading, .sending, .sent].contains(job.state)
            Text(settleHere + (inFlight ? " If that Mac is still running, it may still start this print." : "") +
                 " Check the printer's screen; if this print isn't running there, dismiss it here. It stays in the history and is never sent again.")
                .studioFont(.body).foregroundStyle(StudioColor.textPrimary).fixedSize(horizontal: false, vertical: true)
            Button("Checked, dismiss") { macMessage = nil; lan.acknowledge(job.id, link: link) }
                .buttonStyle(.studioSecondary).disabled(lan.macBusy.contains(job.id))
                .accessibilityIdentifier("print.sheet.dismissChecked")
        } else if job.state == .uncertain && job.macState == nil && !job.macRecordMissing {
            if lan.missingOnMac.contains(job.id) {
                Text("Probably not sent. Check the printer's screen; if nothing is printing, mark it as not sent.")
                    .studioFont(.body).foregroundStyle(StudioColor.textPrimary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: StudioSpace.x12) {
                    Button("I've checked, mark not sent") { markNotSentViaMac(job.id) }
                        .buttonStyle(.studioSecondary).disabled(busy)
                        .accessibilityIdentifier("print.sheet.markNotSent")
                    Button("Check again") { checkWithMac(job.id) }
                        .buttonStyle(.studioSecondary).disabled(busy)
                }
            } else {
                Button("Check with your computer") { checkWithMac(job.id) }
                    .buttonStyle(.studioSecondary).disabled(busy)
                    .accessibilityIdentifier("print.sheet.checkMac")
            }
        } else if job.wantsMacLookup {
            // Still in flight on the Mac, but Studio has stopped reading its
            // record (past the follow window, or after a long suspension).
            if lan.macFollowingJob != job.id {
                Text("Progress paused. Check again to read it; nothing is sent again.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                Button("Check again") { checkWithMac(job.id) }
                    .buttonStyle(.studioSecondary).disabled(busy)
                    .accessibilityIdentifier("print.sheet.checkMacAgain")
            }
        } else if job.needsMacAcknowledgement {
            Button("I've checked the printer") { acknowledgeViaMac(job.id) }
                .buttonStyle(.studioSecondary).disabled(busy)
                .accessibilityIdentifier("print.sheet.acknowledge")
        }
        if let macMessage {
            Text(macMessage).studioFont(.footnote).foregroundStyle(StudioColor.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func step(_ state: StepState, _ title: String, detail: String?, progress: Double?) -> some View {
        HStack(alignment: .top, spacing: StudioSpace.x12) {
            ZStack {
                switch state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.textSecondary)
                case .active: ProgressView().controlSize(.small)
                case .waiting: Image(systemName: "circle").foregroundStyle(StudioColor.textDisabled)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(StudioColor.warning)
                }
            }
            .font(.title3).frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                HStack {
                    Text(title).studioFont(.body, weight: state == .active ? .semibold : .regular)
                        .foregroundStyle(state == .waiting ? StudioColor.textTertiary : StudioColor.textPrimary)
                    Spacer()
                    if let detail { Text(detail).studioFont(.value).foregroundStyle(StudioColor.textValue) }
                }
                // Live progress keeps the accent (a control part, not an action).
                if let progress { ProgressView(value: progress).tint(StudioColor.accent) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Actions

    /// Re-prepares the package for another plate (its own G-code and filaments).
    private func choosePlate(_ index: Int) {
        guard index != chosenPlate.index, !preparing, !sending, job == nil else { return }
        setAssignment(.inactive)
        controllerRefresh?.cancel(); controllerRefresh = nil; controllerRefreshID = nil
        checkedModelProof = nil; controllerCheckFailed = false
        plateIndex = index; package = nil; problem = nil; filaments = []; nozzleMapping = nil
        manualSlotChoices = [:]; manualHotends = [:]; manualHotendReview = nil
        Task { await prepare() }
    }

    @MainActor private func retireReportRefresh() {
        reportRefreshID = nil; reportRefreshNotice = nil; reportRefreshStarted = nil
        reportRefreshBinding = nil; reportRefreshSession = nil; reportRefreshSerial = nil
        reportRefreshReceivedFull = false
    }

    @MainActor private func recordFullReportForRefresh(_ observation: StudioDeviceStore.JobObservation?) {
        guard let observation, observation.report.messageKind == .full,
              let started = reportRefreshStarted, let session = reportRefreshSession,
              let serial = reportRefreshSerial, device.endpoint?.serial == serial,
              device.activitySessionID == session, observation.transportSessionID == session,
              observation.receipt.receivedUptime >= started else { return }
        if let binding = reportRefreshBinding {
            guard device.printerSyncObservation()?.binding == binding,
                  observation.printerSerialSHA256 == binding.deviceKey else { return }
        }
        reportRefreshReceivedFull = true
        reportRefreshNotice = nil
    }

    private var directReviewSession: UUID? {
        guard gate.route == .direct || (gate.route == nil && device.phase == .stale) else { return nil }
        return device.directPrintReadSession
    }

    /// The report notice owns recovery until a new full report arrives.
    /// A timeout enables Retry only, never Print.
    private var showsDirectCheck: Bool {
        guard let directCheck, !sending, job == nil, !conflictingPrinter else { return false }
        return directReviewSession == directCheck.session
    }

    private var waitingForDirectReport: Bool { showsDirectCheck && directCheck?.timedOut == false }

    private struct DirectReviewWindow: Equatable {
        let session: UUID
        let received: TimeInterval?
    }

    private var directReviewWindow: DirectReviewWindow? {
        guard !preparing, !sending, package != nil, job == nil,
              let session = directReviewSession, printerModelMismatch == nil else { return nil }
        let report = device.printerSyncObservation()
        let hardware = try? device.printerSyncInventory(.printer, catalog: model.catalog)
        let source = inventoryKey != nil ? report?.amsReceipt?.receivedUptime :
            (availableExternalSpool != nil ? device.printFullReceipt?.receivedUptime : nil)
        guard hardware != nil, let nozzle = report?.nozzleReceipt?.receivedUptime, let source else {
            return .init(session: session, received: nil)
        }
        return .init(session: session, received: min(nozzle, source))
    }

    /// One recovery on opening a review with missing evidence, or when the
    /// current evidence expires during review. Further reads require a tap.
    @MainActor private func checkDirectReview() async {
        guard let window = directReviewWindow else { return }
        if let received = window.received {
            let remaining = received + 30.05 - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
        }
        guard !Task.isCancelled, let current = directReviewWindow,
              current.session == window.session, current.received == nil else { return }
        refreshSlotsIfWaiting()
        if requestedDirectSession != window.session { requestPrinterReport() }
    }

    @MainActor private func requestPrinterReport() {
        if let session = directReviewSession {
            guard !waitingForDirectReport else { return }
            retireReportRefresh()
            requestedDirectSession = session
            directCheck = StudioDirectPrintCheck(device: device, session: session)
            return
        }
        let refreshID = UUID(), started = ProcessInfo.processInfo.systemUptime
        reportRefreshID = refreshID
        reportRefreshNotice = nil
        reportRefreshStarted = started
        reportRefreshBinding = device.printerSyncObservation()?.binding
        reportRefreshSession = device.activitySessionID
        reportRefreshSerial = device.endpoint?.serial
        reportRefreshReceivedFull = false
        device.refreshInventoryForSync { decision in
            Task { @MainActor in
                guard reportRefreshID == refreshID else { return }
                guard let session = reportRefreshSession, let serial = reportRefreshSerial,
                      device.activitySessionID == session, device.endpoint?.serial == serial,
                      [.connected, .stale].contains(device.phase) else {
                    retireReportRefresh(); return
                }
                if let binding = reportRefreshBinding,
                   device.printerSyncObservation()?.binding != binding { retireReportRefresh(); return }
                if case .deferred = decision, !reportRefreshReceivedFull {
                    reportRefreshNotice = "A fresh printer report is scheduled. Current printer information may be out of date."
                }
            }
        }
    }

    @MainActor private func prepare(confirmedConflict: StudioPackageConflict? = nil) async {
        preparing = true
        defer { preparing = false }
        if package == nil { loadPrintOptions() }
        // Direct P-series review checks the assembled plate before requesting
        // anything. A current report needs no extra pushall.
        if directReviewSession == nil { requestPrinterReport() }
        if plateIndex == nil { plateIndex = model.plateLayout.active }
        let target = plateIndex ?? model.plateLayout.active
        guard let built = await model.prepareControllerPackage(plate: target, confirmedConflict: confirmedConflict),
              model.verifiedPackageRouting(built, plate: target) != nil else {
            if model.packageConflict?.purpose == .print, model.packageConflict?.plate == target {
                problem = nil
                return
            }
            problem = model.error.map { StudioPrintPackageFailurePresentation($0).message }
                ?? "The print file could not be prepared. Slice the plate again."
            return
        }
        if package != built { manualSlotChoices = [:] }
        package = built
        packageBytes = ((try? FileManager.default.attributesOfItem(atPath: built.url.path))?[.size] as? NSNumber)?.intValue
        thumbnailCamera = StudioCameraCommand(action: .fitAll)
        let colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
        let routing = completedRouting
        let usedIndices = routing.map { $0.materials.map { $0.id - 1 } } ?? Array(model.selection.filaments.indices)
        unmappedFilament = usedIndices.contains { !model.selection.filaments.indices.contains($0) }
        filaments = usedIndices.sorted().compactMap { index in
            guard model.selection.filaments.indices.contains(index) else { return nil }
            let name = model.selection.filaments[index]
            let preset = model.catalog.filaments.first { $0.name == name }
            let extruder = routing?.materials.first { $0.id == index + 1 }?.nozzles.first?.extruder
                ?? (model.selection.filamentMap.indices.contains(index) ? model.selection.filamentMap[index] : 1)
            // The tray type the printer uses for this preset (Support for PLA is PLA-S).
            return StudioBridgePrintFilament(index: index, presetName: preset?.displayName ?? name,
                material: preset?.matchTrayType ?? "", filamentID: preset?.filamentID ?? "",
                color: colors.indices.contains(index) ? colors[index] : "#808080", extruder: extruder, slot: nil,
                settingID: preset?.settingID ?? "")
        }
        readSlots()
    }

    static let needsReportText = "Waiting for the printer's report to match filaments to AMS slots."

    /// The printer's inventory for the open/refresh check (nil without a live report).
    private var inventoryKey: StudioPrinterSyncInventory? { try? readPrintInventory() }

    private func readPrintInventory() throws -> StudioPrinterSyncInventory {
        if let printer = rackPrinter {
            let rack = try device.rackPrintFeeds(for: printer, includeCompanionReports: true)
            return .init(kind: .filaments, binding: rack.binding, model: printer.model, slots: rack.feeds.map(\.spool))
        }
        return try device.printerSyncInventory(.filaments, catalog: model.catalog)
    }

    private func refreshSlotsIfWaiting() {
        guard job == nil, !sending, !preparing, package != nil else { return }
        if let inventory = inventoryKey, inventory.binding == slotInventoryBinding,
           printSlotsAreCurrent(filaments, binding: slotInventoryBinding) {
            // An unrelated tray changed. Show it in the picker and retain the reviewed choices.
            slots = reportedSlots(inventory)
            return
        }
        readSlots()
    }

    // MARK: Remembered print options (per printer model, as on desktop)

    private var optionsKey: String {
        "print.options." + (device.snapshot?.printerModel ?? model.selection.printer)
    }

    private func loadPrintOptions() {
        guard let saved = UserDefaults.standard.dictionary(forKey: optionsKey) as? [String: Int] else { return }
        loadingOptions = true
        defer { loadingOptions = false }
        bedLeveling = saved["bedLeveling"].flatMap(Option.init(rawValue:)) ?? bedLeveling
        flowCalibration = saved["flowCalibration"].flatMap(Option.init(rawValue:)) ?? flowCalibration
        nozzleOffset = saved["nozzleOffset"].flatMap(Option.init(rawValue:)) ?? nozzleOffset
        timelapse = (saved["timelapse"] ?? (timelapse ? 1 : 0)) == 1
    }

    private func saveOptions() {
        guard !loadingOptions else { return }
        UserDefaults.standard.set(["bedLeveling": bedLeveling.rawValue, "flowCalibration": flowCalibration.rawValue,
                                   "nozzleOffset": nozzleOffset.rawValue, "timelapse": timelapse ? 1 : 0], forKey: optionsKey)
    }

    private func refreshSlots() {
        guard job == nil, !sending, package != nil else { return }
        requestPrinterReport()
        refreshCompanion(automatic: false)
        readSlots()
    }

    /// A single read on an incomplete connection can recover proof that
    /// arrived during preparation. Never loop on unsupported firmware or hosts.
    private var automaticProofCheck: UUID? {
        guard !preparing, !sending, job == nil, package != nil, gate.route == .viaMac,
              printerModelMismatch == nil, let controller,
              routeIdentityBlock(.viaMac, forProject: true) != nil || projectPrintModelProblem(for: .viaMac) != nil
        else { return nil }
        return controller.recoveryConnectionGeneration
    }

    private func refreshCompanion(automatic: Bool) {
        guard gate.route != .direct, let controller, controllerRefresh == nil else { return }
        let id = UUID(), proof = link?.remoteProjectPrintModelProof
        controllerRefreshID = id
        checkedModelProof = nil
        controllerCheckFailed = false
        controllerRefresh = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let refreshed = await controller.refreshPrintStatus()
            guard !Task.isCancelled, controllerRefreshID == id else { return }
            controllerRefresh = nil
            controllerRefreshID = nil
            controllerCheckFailed = !refreshed
            if !automatic, refreshed, proof == link?.remoteProjectPrintModelProof {
                checkedModelProof = proof
            }
        }
    }

    private var printerRefreshAction: (title: String, run: () -> Void)? {
        guard !showsDirectCheck, controllerRefresh == nil, slotsRefreshReason == nil else { return nil }
        return ("Refresh printer", { refreshSlots() })
    }

    private func reportedSlots(_ inventory: StudioPrinterSyncInventory) -> [StudioBridgePrintSlot] {
        inventory.slots.map { StudioBridgePrintSlot(syncSlot: $0, catalog: model.catalog) }
    }

    /// Reads the AMS slots (and hotend needs) from the printer's report and
    /// maps each filament; a slot the owner already chose is kept while it is
    /// still loaded with the same filament.
    @MainActor private func readSlots() {
        fixedLeftReview = nil
        var syncedSlots: [Int: StudioBridgePrintSlot] = [:]
        var remaining: [String: Int] = [:]
        mappedPrinterSerialSHA256 = nil
        if problem == Self.needsReportText { problem = nil }
        do {
            let inventory = try readPrintInventory()
            // The slots (and the hotend query below) are this printer's.
            mappedPrinterSerialSHA256 = currentPrinterSerialSHA256
            if slotInventoryBinding != inventory.binding { manualSlotChoices = [:] }
            slotInventoryBinding = inventory.binding
            // A known system filament ID decides the spool's type, as on desktop.
            slots = reportedSlots(inventory)
            remaining = StudioAMSPairing.remainingBySlotID(device: device, slots: inventory.slots)
            syncedSlots = model.currentSyncedFilamentSlots(in: inventory, device: device).mapValues {
                StudioBridgePrintSlot(syncSlot: $0, catalog: model.catalog)
            }
        } catch {
            slots = []
            // Keep choices while a report is unavailable. The next report
            // must still match their binding and contents to restore them.
            if !conflictingPrinter && confirmedExternalSpool == nil && !isRackPrint { problem = Self.needsReportText }
        }
        let rackFeeds = rackPrinter.flatMap { try? device.rackPrintFeeds(for: $0, includeCompanionReports: true).feeds } ?? []
        filaments = StudioBridgePrintPlan.autoMap(filaments, slots: slots, syncedSlots: syncedSlots,
                                                 manualChoices: manualSlotChoices, uniqueSlots: isRackPrint,
                                                 remainingBySlotID: remaining) {
            !isRackPrint || compatibleRackFeed(for: $1, filament: $0, in: rackFeeds) != nil
        }
        if !slots.isEmpty { manualSlotChoices = manualSlotChoices.filter { filaments.contains($0.value) } }
        refreshFixedLeftReview()
    }

    private var assignmentInput: StudioHotendAssignment.Input {
        guard !preparing, !sending, job == nil, nozzleMappingNeeded, let package else { return .inactive }
        if let issue = model.printPreparationProblem(package, plate: chosenPlate.index) { return .blocked(issue) }
        guard let route = gate.route else {
            return .blocked(controller?.additionalPrinterGuidance ?? gate.mac?.reason ?? "Connect the printer to print.")
        }
        if let reason = printerModelMismatch ?? routeIdentityBlock(route, forProject: true) ?? projectPrintModelProblem(for: route) {
            return .blocked(reason)
        }
        guard !hotendReportMissing else { return .blocked("Waiting for the printer to report its hotends.") }
        guard allMapped else {
            return .blocked(slots.isEmpty ? "Waiting for the printer's AMS report." : "Choose a slot for each filament.")
        }
        guard let review = currentHotendReview else {
            return .blocked("A current hotend and AMS report is needed to review this slice.")
        }
        let transport: StudioHotendAssignment.Route
        switch route {
        case .direct: transport = .direct
        case .viaMac:
            guard let proof = link?.remoteProjectPrintModelProof, link?.remotePrintAPI != nil else {
                return .blocked("Waiting for Companion to verify this printer.")
            }
            transport = .companion(proof)
        }
        return .eligible(.init(plate: chosenPlate.index, route: transport, review: review))
    }

    private var assignmentMessage: String? {
        guard assignment.input == .blocked(Self.missingModelCode), let proof = link?.remoteProjectPrintModelProof else {
            return assignment.message
        }
        if controllerRefresh != nil { return "Refreshing Companion and printer status…" }
        if controllerCheckFailed { return "Couldn’t check Companion. Check the connection and refresh the printer." }
        guard checkedModelProof == proof else {
            return "Companion has the printer name but no model code. Hotend assignments haven’t been requested."
        }
        return "Companion still has no printer model code. No hotend request was sent. Save to Files or connect directly on the printer’s network."
    }

    private var assignmentAction: (title: String, run: () -> Void)? {
        guard !sending, job == nil, mappingRequest == nil, nozzleMapping == nil else { return nil }
        switch assignment.input {
        case .inactive: return nil
        case .blocked: return printerRefreshAction
        case .eligible: return ("Ask again", { setAssignment(assignmentInput, retry: true) })
        }
    }

    @MainActor private func cancelAssignmentTasks() {
        assignmentTask?.cancel()
        assignmentTask = nil
        assignmentTimeout?.cancel()
        assignmentTimeout = nil
    }

    @MainActor private func setAssignment(_ input: StudioHotendAssignment.Input, retry: Bool = false) {
        guard assignment.update(input, retry: retry) else { return }
        cancelAssignmentTasks()
        nozzleMapping = nil
        choosingHotendFor = nil
        guard let token = assignment.token, let request = assignment.request, let deadline = assignment.deadline else { return }
        // A transport may not resume its waiter on cancellation. Retire the
        // token independently so a late reply can never undo the timeout.
        assignmentTimeout = Task { @MainActor in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            finishAssignment(token, result: .failure(.message(StudioHotendAssignment.timeoutMessage)))
        }
        assignmentTask = Task { @MainActor in
            do {
                if case .companion = request.route, let previous = lastCompanionQuery {
                    // Companion accepts at most one mapping request every three seconds.
                    try await Task.sleep(until: previous + .seconds(3), clock: .continuous)
                }
                guard !Task.isCancelled, mappingRequest == token else { return }
                guard ContinuousClock.now < deadline else {
                    finishAssignment(token, result: .failure(.message(StudioHotendAssignment.timeoutMessage)))
                    return
                }
                guard assignmentInput == .eligible(request) else { setAssignment(assignmentInput); return }
                let mapping = try await queryAssignment(request)
                finishAssignment(token, result: .success(mapping))
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? "The printer didn't answer."
                finishAssignment(token, result: .failure(.message("Couldn't get the hotend assignment. " + reason)))
            }
        }
    }

    @MainActor private func finishAssignment(_ token: UUID, result: Result<[Int], StudioProblem>) {
        guard mappingRequest == token else { return }
        let current = assignmentInput
        guard assignment.finish(token, current: current, result: result) else {
            setAssignment(current)
            return
        }
        cancelAssignmentTasks()
        guard let review = recommendedHotendReview, let mapping = recommendedNozzleMapping else { return }
        if let restored = StudioPrintHotendChoice.restoring(manualHotends, from: manualHotendReview,
                                                            to: review, recommendation: mapping) {
            manualHotendReview = review
            nozzleMapping = restored
        } else {
            // Unrestorable overrides must still be explicitly reviewed before Print.
            manualHotendReview = nil
            nozzleMapping = mapping
        }
    }

    /// Read-only V1 (dynamic) or V0 query, sent only via the reviewed route.
    @MainActor private func queryAssignment(_ request: StudioHotendAssignment.Request) async throws -> [Int] {
        guard let routing = completedRouting else {
            throw StudioProblem.message("The project or plate changed. Prepare the print file again.")
        }
        let review = request.review
        let diameters = model.catalog.printers.first { $0.name == model.selection.printer }?.nozzleDiameters ?? []
        let body: [String: Any]
        if routing.dynamic {
            body = try StudioBridgePrintPlan.nozzleQueryV1(routing: routing, diameters: diameters)
        } else {
            body = try StudioBridgePrintPlan.nozzleQueryV0(filaments: review.filaments, routing: routing, diameters: diameters,
                changeSequence: try changeSequence(), nozzles: review.v0Nozzles, replacementTarget: review.replacementTarget,
                calibration: review.calibration, manualMode: 0)
        }
        if case .companion = request.route { lastCompanionQuery = .now }
        let reply = try await request.route.query(body, api: link?.remotePrintAPI) { command in
            try await device.sendPrinterCommand(command, timeout: 15)
        }
        guard let mapping = StudioPrintHotendChoice.mapping(reply, dynamic: routing.dynamic,
            requiredKeys: review.slice.requirements.map(\.key), replacementTarget: review.replacementTarget) else {
            throw StudioProblem.message("The printer couldn't assign hotends" +
                ((reply["reason"] as? String).map { " (\($0))" } ?? "") + ". Check the hotends on the printer, then ask again.")
        }
        if let issue = StudioPrintHotendChoice.reviewProblem(mapping: mapping, reviewed: review, current: currentHotendReview) {
            throw StudioProblem.message(issue)
        }
        return mapping
    }

    /// First-use order of each filament along the toolpath, the order Bambu
    /// sends as filament_seq.
    private func changeSequence() throws -> [Int] {
        guard let sequence = completedRouting?.filamentSequence else {
            throw StudioProblem.message("Slice this plate again to read its filament order.")
        }
        return sequence
    }

    /// Freeze the source and actual tool sizes alongside the package. This
    /// is independently rebuilt after transfer, including for a direct send.
    private func feedEvidence(for submitted: [StudioBridgePrintFilament], mapping: [Int]?) -> StudioLANPrinter.FeedEvidence? {
        guard !isRackPrint, !submitted.isEmpty, singleToolProblem == nil,
              let hw = try? device.printerSyncInventory(.printer, catalog: model.catalog),
              let preset = model.catalog.printers.first(where: { $0.name == model.selection.printer }) else { return nil }
        var feeds: [StudioFeedReview.Feed] = []
        let inventory = inventoryKey
        var required = Set((mapping ?? []).filter { $0 >= 0 })
        for filament in submitted {
            guard let selected = filament.slot else { return nil }
            let feed: StudioFeedReview.Feed
            if selected.isExternal {
                guard let holder = device.verifiedExternalHolder, holder.id == selected.amsID, !twoNozzles,
                      holder.material.caseInsensitiveCompare(filament.material) == .orderedSame else { return nil }
                feed = .init(index: filament.index, ams_id: selected.amsID, slot_id: selected.slotID,
                             physical: preset.physicalExtruderMap.first ?? 0, material: holder.material, color: "")
            } else {
                guard let inventory, inventory.binding == hw.binding, inventory.model == hw.model,
                      let source = inventory.slots.first(where: { $0.id == selected.id }),
                      let verified = StudioPrintHotendChoice.verifiedAMSFeed(for: filament, source: source,
                                                                           catalog: model.catalog) else { return nil }
                feed = verified
            }
            feeds.append(feed)
            if mapping == nil { required.insert(feed.physical) }
        }
        var tools: [StudioFeedReview.Tool] = []
        for id in required.sorted() {
            if hw.model == StudioRemotePrintModelProof.h2cProduct {
                guard let reported = try? device.reportedNozzlesForMapping(),
                      let tool = StudioPrintHotendChoice.h2cTool(wireID: id, nozzles: hw.nozzles,
                                                               replacementTarget: reported.replacementTarget) else { return nil }
                tools.append(tool)
                continue
            }
            guard let diameter = hw.nozzles.first(where: { $0.id == id })?.diameter ?? hw.legacyNozzleDiameter,
                  (0.1...1.0).contains(diameter) else { return nil }
            tools.append(.init(id: id, diameter_um: Int((diameter * 1000).rounded())))
        }
        guard !tools.isEmpty else { return nil }
        return .init(feeds: feeds, tools: tools)
    }

    private var reviewedFilaments: [StudioBridgePrintFilament] {
        guard let spool = confirmedExternalSpool else { return filaments }
        return filaments.map { filament in
            guard spool.filament == filament.index else { return filament }
            var external = filament
            external.slot = .init(amsID: spool.holder.id, slotID: 0, material: spool.holder.material, color: filament.color,
                                  filamentID: filament.filamentID, extruder: 1)
            return external
        }
    }

    @MainActor private func send() async {
        guard canPrint, let package else { return }
        let route = gate.route, macLink = link
        let submittedPlate = chosenPlate.index
        let submittedEndpoint = device.endpoint
        let submittedLocalSession = device.localPrintAccess()?.session
        let submittedControllerGeneration = controller?.recoveryConnectionGeneration
        let submittedControllerID = controller?.status?.controller_id
        let submittedControllerSession = controller?.status?.session_id
        let submittedPrinterSerialSHA = controller?.status?.printer?.identity?.serial_sha256
        let submittedPrinterSubscription = controller?.status?.printer_model_subscription?.session_id
        let submittedExternal = confirmedExternalSpool
        let submittedFilaments = reviewedFilaments
        let submittedSlotBinding = slotInventoryBinding
        let submittedRack = rackReview
        // Freeze the exact mapping/review carried by this request. Both sender
        // paths call the guard before upload and again before the sole start.
        let usesPrinterMapping = nozzleMappingNeeded
        let needsHotendReview = usesPrinterMapping || fixedLeftReviewNeeded
        // A fixed-left verification map stays inside fixedLeftReviewProblem;
        // it never becomes a query or the request's nozzle_mapping field.
        let submittedMapping = usesPrinterMapping ? nozzleMapping : nil
        let submittedReview = usesPrinterMapping ? recommendedHotendReview : fixedLeftReview
        let submittedManualReview = manualHotendReview, hasManualChoice = usesPrinterMapping && !manualHotends.isEmpty
        let submittedFeeds = feedEvidence(for: submittedFilaments, mapping: submittedMapping)
        guard submittedRack != nil || submittedFeeds != nil else {
            problem = "Refresh the printer and check the loaded filament and nozzle size before printing."
            return
        }
        func submissionReviewProblem() -> String? {
            if let firmware = Self.firmwareBlock(device.printReviewSnapshot?.firmwareUpgradeState) { return firmware }
            if route == .viaMac {
                if let operation = printerOperationInFlight { return operation }
                if let storage = StudioStorageStore.printFromStorageBlocker { return storage }
                guard device.statusIsFresh, printerIdle else { return "The printer is no longer confirmed idle. Refresh the printer." }
            }
            if let issue = model.printPreparationProblem(package, plate: submittedPlate) { return issue }
            guard device.endpoint?.host == submittedEndpoint?.host, device.endpoint?.serial == submittedEndpoint?.serial else { return "The printer changed. Review the print again." }
            if let block = routeIdentityBlock(route, forProject: true) { return block }
            switch route {
            case .direct:
                guard submittedLocalSession != nil, device.existingLocalPrintSession() == submittedLocalSession else { return "The printer connection changed. Review the print again." }
            case .viaMac:
                guard let controller, submittedControllerGeneration != nil,
                      let submittedPrinterSerialSHA, let submittedPrinterSubscription,
                      submittedPrinterSerialSHA == currentPrinterSerialSHA256,
                      submittedControllerID != nil, submittedControllerSession != nil,
                      controller.recoveryConnectionGeneration == submittedControllerGeneration,
                      controller.status?.controller_id == submittedControllerID,
                      controller.status?.session_id == submittedControllerSession,
                      controller.status?.printer?.identity?.serial_sha256 == submittedPrinterSerialSHA,
                      controller.status?.printer_model_subscription?.session_id == submittedPrinterSubscription,
                      controller.status?.printer_model_subscription?.printer_serial_sha256 == submittedPrinterSerialSHA else { return "The computer connection changed. Review the print again." }
            case nil: return "The printer connection changed. Review the print again."
            }
            if let mismatch = printerModelMismatch { return mismatch }
            if let issue = projectPrintModelProblem(for: route) { return issue }
            if let issue = flushReviewProblem(package, plate: submittedPlate, usesMapping: usesPrinterMapping,
                                              mapping: submittedMapping, replacementTarget: submittedReview?.replacementTarget) {
                return issue
            }
            if let issue = singleToolProblem ?? fixedDualNozzleProblem ?? rackReviewProblem { return issue }
            if submittedFeeds != feedEvidence(for: submittedFilaments, mapping: submittedMapping) {
                return "The loaded filament or nozzle changed. Refresh the printer and review the plate."
            }
            if isRackPrint, rackReview != submittedRack {
                return "The hotend or filament assignment changed. Review the print again."
            }
            if let submittedExternal {
                guard confirmedExternalSpool == submittedExternal else {
                    return "The printer or plate changed. Confirm the external spool again."
                }
            } else if !printSlotsAreCurrent(submittedFilaments, binding: submittedSlotBinding) {
                return Self.needsReportText
            }
            guard needsHotendReview else { return nil }
            let current = currentHotendReview
            if !usesPrinterMapping {
                return StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: submittedReview, current: current)
            }
            if hasManualChoice && (submittedManualReview == nil || submittedManualReview != current) {
                return "The printer or print setup changed. Ask for hotend assignments again."
            }
            return StudioPrintHotendChoice.reviewProblem(mapping: submittedMapping, reviewed: submittedReview, current: current)
        }
        sending = true; problem = nil
        defer { sending = false }
        let arrays = StudioBridgePrintPlan.mappingArrays(projectFilamentCount: model.selection.filaments.count, used: submittedFilaments)
        let name = String(model.title.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }.prefix(100))
        // project_file param "Metadata/plate_<N>.gcode": N is the packaged plate.
        guard let plateNumber = packagePlateNumber, plateNumber == chosenPlate.number else {
            problem = "The print file belongs to another plate. Prepare this plate again."; return
        }
        let request = StudioLANPrinter.Request(package: package, taskName: name.isEmpty ? "Studio print" : name, plateIndex: plateNumber,
            amsMapping: arrays.v0, amsMapping2: arrays.v1, nozzleMapping: submittedMapping,
            useAMS: submittedFilaments.contains { $0.slot.map { !$0.isExternal } ?? false },
            bedLeveling: bedLeveling.rawValue, flowCalibration: rackPrinter == .h3c ? Option.off.rawValue : flowCalibration.rawValue,
            nozzleOffsetCalibration: twoNozzles ? nozzleOffset.rawValue : 0, timelapse: timelapse,
            printerSerialSHA256: expectedPrinterSerialSHA256, printerModel: preparedPrinterModel, rackPrintReview: submittedRack, feedEvidence: submittedFeeds)
        let paired = controller
        // The spools' plan, frozen with the request: written in `created`, before the upload, like the job record.
        let spoolPlan = (spools: spools, printer: currentPrinterSerialSHA256, filaments: submittedFilaments,
                         used: plateUsedGrams ?? [:], snapshot: device.snapshot)
        func created(_ id: UUID) {
            jobID = id
            guard let inventory = spoolPlan.spools, let printer = spoolPlan.printer else { return }
            inventory.recordUsage(inventory.plan(jobID: id, printerSHA256: printer, filaments: spoolPlan.filaments,
                                                 usedGrams: spoolPlan.used, snapshot: spoolPlan.snapshot))
        }
        do {
            if route == .viaMac, let macLink {
                // The printer's own report (when this iPad sees it) still gates the Mac route.
                if let upgrade = device.snapshot?.firmwareUpgradeState,
                   upgrade.isUpdating || upgrade.forceUpgrade || upgrade.consistencyRequest {
                    throw StudioLANCommandError.printerUpdating
                }
                try await lan.startViaMac(request, link: macLink, usageDevice: device,
                                         h2cProductBinding: {
                                             guard let serial = submittedPrinterSerialSHA else { return nil }
                                             return device.h2cProductBinding(serial: serial)
                                         },
                                         reviewProblem: { submissionReviewProblem() }, created: { id in created(id) })
            } else {
                // The other ledgers are read again right before the print command.
                try await lan.start(request, device: device,
                                    blockedElsewhere: {
                                        if let issue = submissionReviewProblem() { return issue }
                                        if let operation = printerOperationInFlight { return operation }
                                        if let storage = StudioStorageStore.printFromStorageBlocker { return storage }
                                        // Checked before the upload, so nothing lands on the stick for nothing.
                                        if let upgrade = device.snapshot?.firmwareUpgradeState,
                                           upgrade.isUpdating || upgrade.forceUpgrade || upgrade.consistencyRequest {
                                            return StudioLANCommandError.printerUpdating.errorDescription
                                        }
                                        guard let paired else { return nil }
                                        return StudioPrintRouteGate.controllerLedgerBlocker(of: paired)
                                    },
                                    flushReviewBeforeUpload: {
                                        guard device.existingLocalPrintSession() == submittedLocalSession else {
                                            return "The printer connection changed. Review the print again."
                                        }
                                        return flushReviewProblem(package, plate: submittedPlate, usesMapping: usesPrinterMapping,
                                                                  mapping: submittedMapping, replacementTarget: submittedReview?.replacementTarget)
                                    },
                                    created: { id in created(id) })
            }
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? "The print couldn't be sent."
        }
    }

    private func previousMotionReviewSheet(_ reviewed: StudioControllerMotionReviewContext) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x20) {
                    Text("Previous \(reviewed.review.actionName) action").studioFont(.sectionTitle)
                    Text(reviewed.review.created_at.formatted(date: .abbreviated, time: .shortened))
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    Text("Your computer couldn't confirm how this action finished. Check that \(printerName) is idle, the movement has finished, and no movement is waiting to start.")
                        .studioFont(.body).fixedSize(horizontal: false, vertical: true)
                    Text("Confirming saves your review. It never repeats the action or starts a print.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        guard let controller, let expected = currentPrinterSerialSHA256 else { return }
                        reviewingPreviousMotion = true
                        Task {
                            previousMotionMessage = await controller.acknowledgePreviousMotion(reviewed, expectedPrinterSerialSHA256: expected)
                            reviewingPreviousMotion = false; previousMotionReview = nil
                        }
                    } label: {
                        HStack { if reviewingPreviousMotion { ProgressView() }; Text("I've checked — resolve warning") }
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.studioSecondary)
                    .disabled(reviewingPreviousMotion || link?.remoteMotionReviewForPrinter(currentPrinterSerialSHA256) != reviewed)
                    .accessibilityIdentifier("print.sheet.motionReview.confirm")
                    #if targetEnvironment(simulator)
                    StudioSavedConnectionUITestFixture.diagnostics
                    #endif
                }
                .padding(StudioSpace.x20)
            }
            .background(StudioColor.window)
            .navigationTitle("Review previous action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { previousMotionReview = nil }
                        .disabled(reviewingPreviousMotion)
                        .accessibilityIdentifier("print.sheet.motionReview.cancel")
                }
            }
        }
        .frame(idealWidth: 560, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760 : 440)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .tint(StudioColor.textPrimary)
        .interactiveDismissDisabled(reviewingPreviousMotion)
    }

    // MARK: Mac-route checks (read, void, acknowledge; never a resend)

    /// Reads the Mac's record again for a Mac-route job still in flight or
    /// whose answer was lost (e.g. after a relaunch). Read-only.
    @MainActor private func resumeMacFollowing() async {
        if let link { lan.resumeMacFollowing(link: link) }
    }

    private func checkWithMac(_ id: UUID) {
        guard let link else { return }
        macMessage = nil
        Task { macMessage = await lan.checkWithMac(id, link: link) }
    }

    private func markNotSentViaMac(_ id: UUID) {
        guard let link else { return }
        macMessage = nil
        Task { macMessage = await lan.markNotSentViaMac(id, link: link) }
    }

    private func acknowledgeViaMac(_ id: UUID) {
        guard let link else { return }
        macMessage = nil
        Task { macMessage = await lan.acknowledgeViaMac(id, link: link) }
    }
}

/// "Sending to printer 45%" while a direct print uploads or is being sent, for
/// when the Print sheet is hidden. Tapping it reopens the sheet.
struct StudioPrintSendingChip: View {
    @ObservedObject var lan: StudioLANPrinter
    let open: () -> Void

    var body: some View {
        if let job = lan.startingJob {
            let percent = job.totalBytes > 0 ? Int((Double(job.uploadedBytes) / Double(job.totalBytes) * 100).rounded()) : 0
            Button(action: open) {
                HStack(spacing: StudioSpace.x8) {
                    ProgressView().controlSize(.small)
                    Text(job.state == .uploading ? "Sending to printer \(percent)%" : "Starting the print…")
                        .studioFont(.footnote, weight: .semibold).monospacedDigit()
                }
                .foregroundStyle(StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x16)
                .frame(minHeight: StudioSize.minimumTarget)
                .studioChrome()
            }
            .buttonStyle(.plain)
            .help("Show the print job")
            .accessibilityIdentifier("print.sendingChip")
        }
    }
}
