import Combine
import Foundation
import SwiftUI

/// Several printers, each with its own connection, all connected at once
/// (owner, 13 Nov 2026: "if i have an h2c and an h3c how do i connect to both").
///
/// The first printer keeps everything it had: its saved details, the Mac
/// companion and the away-from-home route. Further printers retain their own
/// saved details and can use an independently authorized Companion context.
/// One printer is picked: Sync, printing, the camera and the Device page act
/// on it. The others stay connected and keep reporting.
@MainActor final class StudioPrinterFleet: ObservableObject {
    struct Member: Identifiable {
        let id: UUID
        let store: StudioDeviceStore
        /// The printer the Mac companion serves; it cannot be removed from the list.
        let first: Bool
    }

    @Published private(set) var members: [Member]
    @Published private(set) var pickedID: UUID {
        willSet {
            if newValue != pickedID { members.first { $0.id == pickedID }?.store.rotateStopConfirmation() }
        }
        didSet { if oldValue != pickedID { syncCompanion() } }
    }
    /// A change in any member's name or connection, for the printer menu.
    @Published private(set) var revision = 0

    /// The first printer owns pairing. New or unavailable members can still
    /// use the local-only placeholder before they have a saved identity.
    var firstController: StudioControllerStore? { didSet { bindCompanion() } }
    var homeController: StudioControllerStore?
    /// The existing application ledger, shared across printer selections.
    weak var recoveryPrinter: StudioLANPrinter?
    private var companionWatch: AnyCancellable?
    private var companionSync: Task<Void, Never>?
    private var companionHeartbeat: Task<Void, Never>?
    private var reportingActive = false
    private var sendAgain = false
    private var legacyConnection: UUID?
    func controller(for member: Member) -> StudioControllerStore? {
        if member.first { return firstController }
        guard members.contains(where: { $0.id == member.id && $0.store === member.store }),
              let endpoint = member.store.endpoint, let printer = StudioMobileFleetInventory.Printer(endpoint),
              !holds(serial: endpoint.serial, besides: member.id) else { return homeController }
        return firstController?.additionalPrinter(printer.id) ?? homeController
    }

    private let roster: any StudioPrinterRosterStore
    private let makeStore: (any StudioPrinterEndpointStore, UUID) -> StudioDeviceStore
    private var watches: [UUID: AnyCancellable] = [:]
    static let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    /// More would be more status sessions than an iPad should hold open.
    static let limit = 8

    init(first: StudioDeviceStore, roster: any StudioPrinterRosterStore,
         makeStore: @escaping (any StudioPrinterEndpointStore, UUID) -> StudioDeviceStore) {
        self.roster = roster; self.makeStore = makeStore
        var all = [Member(id: Self.firstID, store: first, first: true)]
        let saved = (try? roster.read()) ?? .init()
        for slot in saved.slots.prefix(Self.limit - 1) {
            all.append(Member(id: slot.id, store: makeStore(StudioPrinterRosterSlot(id: slot.id, roster: roster), slot.id), first: false))
        }
        members = all
        pickedID = all.contains { $0.id == saved.picked } ? saved.picked ?? Self.firstID : Self.firstID
        for member in all { watch(member) }
    }

    /// The picked printer's store: what every screen shows and acts on.
    var picked: StudioDeviceStore { (members.first { $0.id == pickedID } ?? members[0]).store }
    var pickedMember: Member { members.first { $0.id == pickedID } ?? members[0] }
    /// Every member that has a printer (a new, still empty entry does not count).
    var printers: [Member] { members.filter { $0.store.endpoint != nil } }
    var canAdd: Bool { members.count < Self.limit }

    func pick(_ id: UUID) {
        guard id != pickedID, members.contains(where: { $0.id == id }) else { return }
        dropEmpty(keeping: id)
        pickedID = id
        persistPicked()
    }

    /// A new, empty entry, picked so the connection form fills it in.
    /// Reuses an entry that was added and never filled in.
    @discardableResult func add() -> Member? {
        if let empty = members.first(where: { !$0.first && $0.store.endpoint == nil }) {
            pickedID = empty.id
            return empty
        }
        guard canAdd else { return nil }
        let id = UUID()
        let member = Member(id: id, store: makeStore(StudioPrinterRosterSlot(id: id, roster: roster), id), first: false)
        members.append(member); watch(member)
        pickedID = id
        return member
    }

    /// A missing reply is still an outstanding operation. Retain its saved
    /// printer so the original Companion context can reconcile after relaunch.
    func removalBlock(for id: UUID) -> String? {
        guard let member = members.first(where: { $0.id == id }), !member.first else { return nil }
        guard let saved = try? roster.read() else { return "Unlock this device and check the saved printer list before removing a printer." }
        let endpoints = [member.store.endpoint, saved.slots.first(where: { $0.id == id })?.endpoint].compactMap { $0 }
        guard !endpoints.isEmpty, let printer = recoveryPrinter else { return nil }
        if printer.recordIssue != nil || printer.fileTransfers.issue != nil {
            return "Print or file history is unavailable. Reopen Slicer and check the history before removing this printer."
        }
        let targets = Set(endpoints.map { StudioRemotePrintPolicy.printerSerialSHA256($0.serial.uppercased()) })
        if printer.jobs.contains(where: { job in
            job.blocks && job.macPrinterScope.map(targets.contains) == true
        }) {
            return "Check the earlier print with Companion in the Print sheet before removing this printer."
        }
        if printer.fileTransfers.records.contains(where: { $0.blocks && targets.contains($0.printerSHA256) }) {
            return "Finish or check the earlier file transfer in the Print sheet before removing this printer."
        }
        return nil
    }

    /// Forgets a printer only after rechecking at confirmation time.
    @discardableResult func remove(_ id: UUID) -> Bool {
        guard let member = members.first(where: { $0.id == id }), !member.first,
              removalBlock(for: id) == nil else { return false }
        member.store.forget()
        guard member.store.endpoint == nil else { return false }
        do { try roster.remove(id) } catch { return false }
        watches[id] = nil
        members.removeAll { $0.id == id }
        if pickedID == id { pickedID = Self.firstID }
        persistPicked()
        refreshFurtherPrinters()
        return true
    }

    /// After the connection form closes: a new entry that never got a working
    /// printer is not kept, and the first printer is shown again.
    func settle() {
        let member = pickedMember
        guard !member.first else { return }
        let saved = ((try? roster.read())?.slots.contains { $0.id == member.id }) == true
        let trying: Set<StudioDeviceStore.Phase> = [.connecting, .authenticating, .awaitingStatus, .connected, .stale, .reconnecting]
        if !saved && !trying.contains(member.store.phase) { remove(member.id) }
    }

    /// Whether another entry already holds this printer.
    func holds(serial: String, besides id: UUID) -> Bool {
        let wanted = serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return !wanted.isEmpty && members.contains { $0.id != id && $0.store.endpoint?.serial.uppercased() == wanted }
    }

    /// An entry that was added but never given a printer is not kept.
    func dropEmpty(keeping kept: UUID? = nil) {
        guard let saved = try? roster.read() else { return }
        let savedIDs = Set(saved.slots.map(\.id))
        let empty = members.filter { !$0.first && $0.id != kept && $0.store.endpoint == nil && !savedIDs.contains($0.id) }
        guard !empty.isEmpty else { return }
        for member in empty { watches[member.id] = nil }
        members.removeAll { member in empty.contains { $0.id == member.id } }
        if !members.contains(where: { $0.id == pickedID }) { pickedID = Self.firstID }
    }

    // MARK: - Away from home for further printers

    private func savedPrinters() throws -> [(UUID, StudioPrinterEndpoint)] {
        var entries: [(UUID, StudioPrinterEndpoint)] = []
        if let primary = try members[0].store.savedFleetEndpoint() { entries.append((Self.firstID, primary)) }
        entries += try roster.read().slots.prefix(Self.limit - 1).map { ($0.id, $0.endpoint) }
        var serials = Set<String>(), hosts = Set<String>()
        return entries.filter { _, endpoint in
            let serial = endpoint.serial.uppercased()
            guard StudioFurtherPrinterRegistry.isHomeAddress(endpoint.host), StudioMQTTCodec.validSerial(serial),
                  !serials.contains(serial), !hosts.contains(endpoint.host) else { return false }
            serials.insert(serial); hosts.insert(endpoint.host)
            return true
        }
    }

    private func bindCompanion() {
        refreshFurtherPrinters()
        companionWatch = firstController?.$phase.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncCompanion() }
        }
    }

    private func refreshFurtherPrinters() {
        let saved = (try? savedPrinters()) ?? []
        let additional = Set(saved.compactMap { id, endpoint in
            id == Self.firstID ? nil : StudioMobileFleetInventory.Printer(endpoint)?.id
        })
        firstController?.retainAdditionalPrinters(additional)
        for digest in additional { _ = firstController?.additionalPrinter(digest) }
        StudioFurtherPrinterRegistry.shared.set(saved.compactMap { id, endpoint in
            guard id != Self.firstID else { return nil }
            return (host: endpoint.host, serial: endpoint.serial)
        })
        syncCompanion()
    }

    /// A foreground heartbeat renews this installation's selected-printer lease. The Mac expires
    /// disconnected/backgrounded clients independently. The saved roster survives expiry.
    func setReportingActive(_ active: Bool) {
        guard reportingActive != active else { return }
        reportingActive = active
        companionHeartbeat?.cancel(); companionHeartbeat = nil
        if !active {
            companionSync?.cancel()
            return
        }
        syncCompanion()
        companionHeartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard let self else { return }
                self.syncCompanion()
            }
        }
    }

    /// Keep one writer even across rapid picker changes and background/foreground transitions.
    /// A Companion which only implements the global replacement API keeps its existing routes.
    func syncCompanion() {
        guard reportingActive, let controller = firstController, controller.phase == .connected,
              controller.clientInstanceID != nil, let presence = StudioMobilePresence.current,
              legacyConnection != controller.recoveryConnectionGeneration else { return }
        if companionSync != nil { sendAgain = true; return }
        sendAgain = false
        companionSync = Task { @MainActor [weak self, weak controller] in
            guard let self, let controller else { return }
            defer {
                self.companionSync = nil
                if self.sendAgain { self.syncCompanion() }
            }
            guard !Task.isCancelled, self.reportingActive, controller === self.firstController,
                  controller.phase == .connected else { return }
            // Build after Published's willSet notifications so the final pick and the saved endpoints agree.
            self.sendAgain = false
            let connection = controller.recoveryConnectionGeneration
            do {
                try await controller.reportFleet(try self.mobileInventory(), presence: presence)
            } catch StudioControllerError.notFound {
                self.legacyConnection = connection
            } catch {
                // The next change or heartbeat retries a fresh snapshot, with a new revision.
            }
        }
    }

    func mobileInventory() throws -> StudioMobileFleetInventory {
        var inventory = StudioMobileFleetInventory()
        for (id, endpoint) in try savedPrinters() {
            guard let printer = StudioMobileFleetInventory.Printer(endpoint) else { continue }
            inventory.printers.append(printer)
            guard let store = members.first(where: { $0.id == id })?.store,
                  let current = store.endpoint, printer.matches(current) else { continue }
            if id == pickedID { inventory.selected = printer.id }
            if let observation = store.fleetObservation(for: printer) { inventory.observations.append(observation) }
        }
        return inventory
    }

    /// Every printer follows the app's life (front, background, unlock) the same way.
    func each(_ body: (StudioDeviceStore) -> Void) { members.forEach { body($0.store) } }

    private func watch(_ member: Member) {
        let store = member.store
        // Menu progress changes need a redraw. Only endpoint, connection or job-state changes
        // need a new dashboard report before the next heartbeat.
        struct Connection: Equatable { let endpoint: StudioPrinterEndpoint?; let phase: StudioDeviceStore.Phase; let state: String? }
        struct Menu: Equatable { let connection: Connection; let activity: String }
        var previous = Connection(endpoint: store.endpoint, phase: store.phase, state: store.snapshot?.state)
        watches[member.id] = store.$endpoint.combineLatest(store.$phase, store.$snapshot)
            .map { Menu(connection: Connection(endpoint: $0, phase: $1, state: $2?.state), activity: Self.activity($2)) }
            .removeDuplicates().dropFirst()
            .sink { [weak self] change in
                guard let self else { return }
                self.revision &+= 1
                guard previous != change.connection else { return }
                previous = change.connection
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if member.id == self.pickedID, store.endpoint != nil { self.persistPicked() }
                    self.refreshFurtherPrinters()
                }
            }
    }

    private func persistPicked() {
        // Only a printer that exists is remembered as picked.
        try? roster.setPicked(pickedMember.store.endpoint == nil ? nil : pickedID)
    }

    /// "Printing 43%", "Paused", "Idle": what the printer menu says under a name.
    static func activity(_ snapshot: StudioPrinterSnapshot?) -> String {
        guard let snapshot, let state = snapshot.state?.uppercased() else { return "" }
        switch state {
        case "RUNNING": return snapshot.progress.map { "Printing \(Int($0.rounded()))%" } ?? "Printing"
        case "PREPARE", "SLICING": return "Preparing"
        case "PAUSE": return "Paused"
        case "FINISH": return "Finished"
        case "FAILED": return "Stopped"
        default: return "Idle"
        }
    }

    /// The line under a printer's name in the menu.
    static func status(phase: StudioDeviceStore.Phase, snapshot: StudioPrinterSnapshot?) -> String {
        switch phase {
        case .connected:
            let activity = Self.activity(snapshot)
            return activity.isEmpty ? "Connected" : activity
        case .stale: return "Connected"
        case .connecting, .authenticating, .awaitingStatus, .reconnecting: return "Connecting"
        case .disconnected, .suspended, .failed: return "Not connected"
        }
    }
}

/// Saved printer identity, picker selection and fresh monitoring observations have independent lifetimes.
struct StudioMobileFleetInventory: Equatable, Sendable {
    struct Printer: Equatable, Encodable, Sendable {
        let id: String
        let host: String
        let name: String

        init?(_ endpoint: StudioPrinterEndpoint) {
            guard StudioFurtherPrinterRegistry.isHomeAddress(endpoint.host), StudioMQTTCodec.validSerial(endpoint.serial) else { return nil }
            id = StudioRemotePrintPolicy.printerSerialSHA256(endpoint.serial.uppercased())
            host = endpoint.host
            var cleaned = String.UnicodeScalarView()
            for scalar in endpoint.displayName.unicodeScalars {
                switch scalar.properties.generalCategory {
                case .control, .format, .surrogate, .lineSeparator, .paragraphSeparator: cleaned.append(" ")
                default: cleaned.append(scalar)
                }
            }
            let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
            name = trimmed.isEmpty ? "Bambu printer" : String(trimmed.unicodeScalars.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func matches(_ endpoint: StudioPrinterEndpoint) -> Bool {
            endpoint.host == host && StudioRemotePrintPolicy.printerSerialSHA256(endpoint.serial.uppercased()) == id
        }
    }
    struct Observation: Equatable, Encodable, Sendable {
        let id: String
        let state: String
        let age_seconds: Int
    }
    static let states = ["IDLE": "idle", "PREPARE": "preparing", "SLICING": "preparing", "RUNNING": "printing",
                         "PAUSE": "paused", "FINISH": "finished", "FAILED": "failed"]
    var printers: [Printer] = []
    var selected: String?
    var observations: [Observation] = []
}

struct StudioMobileFleetReport: Encodable, Sendable {
    let inventory: StudioMobileFleetInventory
    let presence: StudioMobilePresence
    let installation: UUID
    let controllerSession: UUID
    let revision: Int

    /// A full device restore may copy the regular client record to another iPhone or iPad.
    /// Keep this dashboard identity in its own non-backed-up directory so the two installations diverge.
    static func installationID(for client: UUID, root: URL? = nil) throws -> UUID {
        let base = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var directory = base.appendingPathComponent("StudioFleetIdentity", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        let file = directory.appendingPathComponent(client.uuidString.lowercased() + ".json")
        return try StudioControllerLocalClientIdentity.loadOrCreate(at: file).id
    }

    /// Persist before transport so a late request from a previous foreground or launch loses.
    @MainActor static func nextRevision(for installation: UUID, defaults: UserDefaults = .standard) throws -> Int {
        let key = "StudioMobileFleetRevision." + installation.uuidString.lowercased()
        let previous = defaults.integer(forKey: key)
        guard (0..<9_007_199_254_740_991).contains(previous) else { throw StudioControllerError.invalidResponse }
        let value = max(previous + 1, Int(Date().timeIntervalSince1970 * 1_000))
        defaults.set(value, forKey: key)
        return value
    }

    private enum Key: String, CodingKey {
        case schema_version, installation_id, device_class, session_id, controller_session_id, revision
        case printers, selected_printer_id, observations
    }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encode(1, forKey: .schema_version)
        try fields.encode(installation.uuidString.lowercased(), forKey: .installation_id)
        try fields.encode(presence.device.rawValue, forKey: .device_class)
        try fields.encode(presence.session.uuidString.lowercased(), forKey: .session_id)
        try fields.encode(controllerSession.uuidString.lowercased(), forKey: .controller_session_id)
        try fields.encode(revision, forKey: .revision)
        try fields.encode(inventory.printers, forKey: .printers)
        try fields.encode(inventory.selected, forKey: .selected_printer_id)
        try fields.encode(inventory.observations, forKey: .observations)
    }
}

// MARK: - Saved details of the further printers

struct StudioPrinterRoster: Codable, Equatable {
    struct Slot: Codable, Equatable {
        var id: UUID
        var name: String
        var host: String
        var serial: String
        var reconnectAutomatically: Bool?
        var endpoint: StudioPrinterEndpoint { .init(name: name, host: host, serial: serial) }
    }
    /// Slots with a printer; an entry without one is never written.
    var slots: [Slot] = []
    var picked: UUID?
}

@MainActor protocol StudioPrinterRosterStore: AnyObject {
    func read() throws -> StudioPrinterRoster
    func write(_ roster: StudioPrinterRoster) throws
}
extension StudioPrinterRosterStore {
    func remove(_ id: UUID) throws {
        var roster = try read()
        roster.slots.removeAll { $0.id == id }
        if roster.picked == id { roster.picked = nil }
        try write(roster)
    }
    func setPicked(_ id: UUID?) throws {
        var roster = try read()
        guard roster.picked != id else { return }
        roster.picked = id
        try write(roster)
    }
}

/// Nonsecret details only (name, address, serial); access codes stay in the Keychain.
@MainActor final class StudioPrinterRosterFile: StudioPrinterRosterStore {
    private let url: URL
    init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioPrinter", isDirectory: true).appendingPathComponent("printers.json")
    }
    func read() throws -> StudioPrinterRoster {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        return try JSONDecoder().decode(StudioPrinterRoster.self, from: Data(contentsOf: url))
    }
    func write(_ roster: StudioPrinterRoster) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(roster).write(to: url, options: [.atomic, .completeFileProtection])
    }
}

@MainActor final class StudioPrinterRosterMemory: StudioPrinterRosterStore {
    private var roster = StudioPrinterRoster()
    init(_ roster: StudioPrinterRoster = .init()) { self.roster = roster }
    func read() throws -> StudioPrinterRoster { roster }
    func write(_ roster: StudioPrinterRoster) throws { self.roster = roster }
}

/// One further printer's saved details, as its own device store reads and writes them.
@MainActor final class StudioPrinterRosterSlot: StudioPrinterEndpointStore {
    let id: UUID
    private let roster: any StudioPrinterRosterStore
    init(id: UUID, roster: any StudioPrinterRosterStore) { self.id = id; self.roster = roster }

    private func slot() throws -> StudioPrinterRoster.Slot? { try roster.read().slots.first { $0.id == id } }
    private func put(_ slot: StudioPrinterRoster.Slot) throws {
        var all = try roster.read()
        if let index = all.slots.firstIndex(where: { $0.id == id }) { all.slots[index] = slot } else { all.slots.append(slot) }
        try roster.write(all)
    }
    func read() throws -> StudioPrinterEndpoint? { try slot()?.endpoint }
    func save(_ endpoint: StudioPrinterEndpoint) throws {
        let previous = try slot()
        try put(.init(id: id, name: endpoint.name, host: endpoint.host, serial: endpoint.serial,
                      reconnectAutomatically: previous?.serial == endpoint.serial ? previous?.reconnectAutomatically : nil))
    }
    func saveSetup(_ endpoint: StudioPrinterEndpoint, reconnect: Bool?) throws {
        try put(.init(id: id, name: endpoint.name, host: endpoint.host, serial: endpoint.serial, reconnectAutomatically: reconnect))
    }
    func remove() throws { try roster.remove(id) }
    func automaticReconnectPreference(serial: String) throws -> Bool? {
        let saved = try slot()
        return saved?.serial == serial ? saved?.reconnectAutomatically : nil
    }
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws {
        guard var saved = try slot(), saved.serial == serial else { throw CocoaError(.fileNoSuchFile) }
        saved.reconnectAutomatically = enabled
        try put(saved)
    }
}

/// The one dropdown (owner, 13 Nov 2026: "Device has an arrow next to it where
/// if i press it it expands to select which printer i want then the prepare and
/// device sections update accordingly"). Shown only when there is a choice.
struct StudioPrinterArrow: View {
    @ObservedObject var fleet: StudioPrinterFleet

    var body: some View {
        if fleet.printers.count > 1 {
            Menu {
                ForEach(fleet.printers) { member in
                    Button { fleet.pick(member.id) } label: {
                        Text(member.store.endpoint?.displayName ?? "Printer")
                        Text(StudioPrinterFleet.status(phase: member.store.phase, snapshot: member.store.snapshot))
                        if member.id == fleet.pickedID { Image(systemName: "checkmark") }
                    }
                }
            } label: {
                StudioSymbol("chevron.down", size: 12, weight: .semibold, color: StudioColor.textSecondary)
                    .frame(width: 36, height: StudioSize.minimumTarget).contentShape(Rectangle())
            }
            .accessibilityLabel("Choose printer")
            .accessibilityValue(fleet.picked.endpoint?.displayName ?? "")
            .accessibilityIdentifier("workspace.printers")
        }
    }
}

private struct StudioPrinterFleetKey: EnvironmentKey {
    static let defaultValue: StudioPrinterFleet? = nil
}
extension EnvironmentValues {
    /// The app's printers, for the printer menu. Nil in previews and galleries: one printer, no menu.
    var studioPrinterFleet: StudioPrinterFleet? {
        get { self[StudioPrinterFleetKey.self] }
        set { self[StudioPrinterFleetKey.self] = newValue }
    }
}
