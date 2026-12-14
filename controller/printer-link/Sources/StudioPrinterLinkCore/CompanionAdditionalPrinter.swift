import Darwin
import Foundation

/// Only a current, explicitly supported additional printer may be enrolled.
/// The controller never receives the printer code in a fleet document.
@MainActor struct CompanionAdditionalPrinter {
    typealias Member = CompanionServiceStatus.Fleet.Member

    enum Failure: String, Error, LocalizedError {
        case selection = "Open Slicer on this network and check the printer list, then try again."
        case serial = "The serial number doesn’t match this printer. Check the label on the printer."
        case code = "Enter the LAN access code shown on the printer."
        case refused = "The printer refused access. Check the LAN code and local access settings."
        case unavailable = "The printer didn’t respond. Check its power, address and network."
        case storage = "Couldn’t save this printer. Check access to Keychain and your Companion folder, then try again."
        case conflict = "Another printer is using this address or the list is full. Check the printers in Slicer."
        var errorDescription: String? { rawValue }
    }

    let directory: URL
    let pairingScope: () -> String?

    static func matches(_ member: Member, fleet: CompanionServiceStatus.Fleet?) -> Bool {
        guard let fleet, !fleet.lastKnown, member.printFilesEnabled != nil,
              CompanionSetupContext.isSHA(member.id), StudioPairingV3.privateIPv4(member.host),
              StudioPairingV3.validName(member.name) else { return false }
        let candidates = fleet.printers.filter { $0.id == member.id || $0.host == member.host }
        return candidates.count == 1 && candidates[0].id == member.id && candidates[0].host == member.host
            && candidates[0].name == member.name && candidates[0].printFilesEnabled == member.printFilesEnabled
    }

    struct Grant: Equatable {
        let printer: CompanionPrinter
        let revision: String
        var record: [String: Any] { printer.json.merging(["credential_revision": revision]) { _, new in new } }
    }

    func grants(primary: CompanionPrinter, scope: String) throws -> [Grant] {
        guard CompanionSetupContext.isSHA(scope), pairingScope() == scope else { throw Failure.selection }
        let entries = try Self.read(directory.appendingPathComponent("print-printers.json"), scope: scope)
        try Self.validate([primary] + entries.map(\.printer))
        return entries
    }

    func save(_ target: CompanionPrinter, primary: CompanionPrinter, scope: String,
              saveCode: () -> Bool) throws {
        try update(primary: primary, scope: scope, saveCode: saveCode) { entries in
            entries.removeAll { $0.printer.serial == target.serial }
            // A corrected access code must retire the previous report reader
            // even if the serial, name and address are unchanged.
            entries.append(Grant(printer: target, revision: UUID().uuidString.lowercased()))
        }
    }

    func revoke(_ grant: Grant, primary: CompanionPrinter, scope: String) throws {
        try update(primary: primary, scope: scope, saveCode: { true }) { entries in
            guard let index = entries.firstIndex(of: grant) else { throw Failure.selection }
            entries.remove(at: index)
        }
    }

    /// Serialize updates with the other private directory writers. Stage a
    /// complete, private file before the Keychain write and publish by rename.
    private func update(primary: CompanionPrinter, scope: String, saveCode: () -> Bool,
                        edit: (inout [Grant]) throws -> Void) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.storage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700,
              directory.resolvingSymlinksInPath().path == directory.path,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.storage }
        defer { flock(fd, LOCK_UN) }
        var entries = try grants(primary: primary, scope: scope)
        try edit(&entries)
        guard entries.count <= 7 else { throw Failure.conflict }
        try Self.validate([primary] + entries.map(\.printer))
        let record: [String: Any] = ["schema_version": 1, "scope": scope, "printers": entries.map(\.record)]
        let bytes = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        let file = directory.appendingPathComponent("print-printers.json")
        let temporary = directory.appendingPathComponent(".print-printers-" + UUID().uuidString)
        defer { _ = unlink(temporary.path) }
        try CompanionSetupFiles.writeNew(bytes, to: temporary)
        guard pairingScope() == scope, saveCode(), pairingScope() == scope,
              rename(temporary.path, file.path) == 0 else { throw Failure.storage }
    }

    private static func validate(_ printers: [CompanionPrinter]) throws {
        var serials = Set<String>(), hosts = Set<String>()
        for printer in printers {
            guard StudioPairingV3.validName(printer.name), StudioPairingV3.privateIPv4(printer.host),
                  StudioPairingV3.validSerial(printer.serial),
                  serials.insert(printer.serial).inserted, hosts.insert(printer.host).inserted else {
                throw Failure.conflict
            }
        }
    }

    private static func read(_ url: URL, scope: String) throws -> [Grant] {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw Failure.storage
        }
        let data = try CompanionSetupFiles.read(url.path)
        guard let record = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(record.keys) == ["schema_version", "scope", "printers"],
              StudioPairingV3.integer(record["schema_version"]) == 1,
              let existing = record["scope"] as? String, CompanionSetupContext.isSHA(existing),
              let rows = record["printers"] as? [[String: String]], rows.count <= 7 else { throw Failure.storage }
        // An explicit sign-out or primary change revokes the previous scope.
        guard existing == scope else { return [] }
        return try rows.map { row -> Grant in
            guard row.count == 4, let name = row["name"], let host = row["host"],
                  let serial = row["serial"], let revision = row["credential_revision"],
                  let id = UUID(uuidString: revision), id.uuidString.lowercased() == revision,
                  (id.uuid.6 >> 4) == 4, (id.uuid.8 >> 6) == 2 else { throw Failure.storage }
            return Grant(printer: CompanionPrinter(name: name, host: host, serial: serial), revision: revision)
        }
    }
}

extension CompanionSetupEnvironment {
    /// Preview builds and test doubles have no implicit access to live storage.
    var additionalPrinter: CompanionAdditionalPrinter? { nil }
}
