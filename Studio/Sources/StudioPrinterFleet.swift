import Combine
import Foundation
import SwiftUI

/// Several printers, each with its own connection, all connected at once
/// (owner, 13 Nov 2026: "if i have an h2c and an h3c how do i connect to both").
///
/// The first printer keeps everything it had: its saved details, the Mac
/// companion and the away-from-home route. Every further printer is reached
/// on the home network and has its own saved details in `printers.json`.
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
    @Published private(set) var pickedID: UUID
    /// A change in any member's name or connection, for the printer menu.
    @Published private(set) var revision = 0

    /// The Mac companion's store (the first printer's) and the one a further
    /// printer's screens get instead: no computer.
    var firstController: StudioControllerStore? { didSet { bindCompanion() } }
    var homeController: StudioControllerStore?
    private var companionWatch: AnyCancellable?
    private var companionSync: Task<Void, Never>?
    /// The list the Mac last confirmed; nil until it has answered once.
    private(set) var companionHosts: [String]?
    func controller(for member: Member) -> StudioControllerStore? { member.first ? firstController : homeController }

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

    /// Forgets a printer: its saved details and access code go, its connection closes.
    func remove(_ id: UUID) {
        guard let member = members.first(where: { $0.id == id }), !member.first else { return }
        member.store.forget()
        try? roster.remove(id)
        watches[id] = nil
        members.removeAll { $0.id == id }
        if pickedID == id { pickedID = Self.firstID }
        persistPicked()
        refreshFurtherPrinters()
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
        let empty = members.filter { !$0.first && $0.id != kept && $0.store.endpoint == nil }
        guard !empty.isEmpty else { return }
        for member in empty { watches[member.id] = nil; try? roster.remove(member.id) }
        members.removeAll { member in empty.contains { $0.id == member.id } }
        if !members.contains(where: { $0.id == pickedID }) { pickedID = Self.firstID }
    }

    // MARK: - Away from home for further printers

    /// The saved further printers: what the paired route may carry and what the Mac pipes.
    private var furtherPrinters: [StudioPrinterEndpoint] {
        members.filter { !$0.first }.compactMap { $0.store.endpoint }
            .filter { endpoint in ((try? roster.read())?.slots.contains { $0.serial == endpoint.serial }) == true }
    }
    private var furtherHosts: [String] {
        Array(Set(furtherPrinters.map(\.host).filter(StudioFurtherPrinterRegistry.isHomeAddress))).sorted()
            .prefix(StudioFurtherPrinterRegistry.limit).map { $0 }
    }

    private func bindCompanion() {
        refreshFurtherPrinters()
        companionWatch = firstController?.$phase.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncCompanion() }
        }
    }

    /// The route check's list, then the Mac's (when it is connected and its list differs).
    private func refreshFurtherPrinters() {
        StudioFurtherPrinterRegistry.shared.set(furtherPrinters.map { (host: $0.host, serial: $0.serial) })
        syncCompanion()
    }

    /// Addresses only, over the Mac's authenticated API. An older Companion answers
    /// "not found": nothing is registered and the further printers stay home-only.
    func syncCompanion() {
        guard let controller = firstController, controller.phase == .connected, companionSync == nil else { return }
        let hosts = furtherHosts
        guard hosts != companionHosts else { return }
        companionSync = Task { @MainActor [weak self] in
            let confirmed = try? await controller.registerFurtherPrinters(hosts: hosts)
            guard let self else { return }
            self.companionSync = nil
            guard let confirmed else { return }
            self.companionHosts = confirmed
            // The list changed while the Mac was answering.
            if confirmed != self.furtherHosts { self.syncCompanion() }
        }
    }

    /// Every printer follows the app's life (front, background, unlock) the same way.
    func each(_ body: (StudioDeviceStore) -> Void) { members.forEach { body($0.store) } }

    private func watch(_ member: Member) {
        let store = member.store
        // Name, connection state and the printer's activity line, nothing per report.
        watches[member.id] = store.$endpoint.map { $0?.displayName ?? "" }
            .combineLatest(store.$phase.map { "\($0)" }, store.$snapshot.map { StudioPrinterFleet.activity($0) })
            .map { "\($0)|\($1)|\($2)" }
            .removeDuplicates().dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.revision &+= 1
                // A new entry that now has a printer is saved as picked.
                if member.id == self.pickedID, store.endpoint != nil { self.persistPicked() }
                // A printer was saved, moved to another address or went: the route check and the Mac follow.
                if !member.first { Task { @MainActor [weak self] in self?.refreshFurtherPrinters() } }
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
