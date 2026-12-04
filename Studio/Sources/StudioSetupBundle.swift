import Foundation
import CoreFoundation

/// The Mac exports one private setup file. Decoding is pure: opening a file
/// cannot save credentials, change a connection, or issue a printer command.
struct StudioSetupBundle: Sendable {
    static let maximumBytes = 196_608
    let printer: StudioPrinterEndpoint
    let accessCode: String
    let controller: StudioControllerPairing
    let remote: StudioRemoteAccess

    static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= maximumBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["schema_version", "kind", "printer", "controller", "remote"],
              let version = object["schema_version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: version.objCType)), version.intValue == 1,
              object["kind"] as? String == "studio_setup",
              let printer = object["printer"] as? [String: Any],
              Set(printer.keys) == ["name", "host", "serial", "access_code"],
              let name = printer["name"] as? String, (1...80).contains(name.count),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let host = printer["host"] as? String,
              let serial = printer["serial"] as? String, serial == serial.uppercased(),
              let accessCode = printer["access_code"] as? String,
              let controllerObject = object["controller"] as? [String: Any],
              let remoteObject = object["remote"] as? [String: Any] else { throw StudioSetupError.invalidFile }
        do {
            try StudioLANConnection.validate(host: host, serial: serial, accessCode: accessCode)
            let controller = try StudioControllerPairing.decode(JSONSerialization.data(withJSONObject: controllerObject))
            let remote = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: remoteObject))
            try remote.validate(controller: controller.configuration)
            try remote.validate(printerHost: host, serial: serial)
            return Self(printer: .init(name: name, host: host, serial: serial), accessCode: accessCode,
                        controller: controller, remote: remote)
        } catch { throw StudioSetupError.invalidFile }
    }

    /// An ordinary setup import must not silently retarget an existing printer,
    /// pinned Mac, or its durable operation history. `allowNewMac` is the person's yes to
    /// "Use this Mac instead?" in a v3 pairing; the printer rule still holds.
    func validateDestination(printer existing: StudioPrinterEndpoint?,
                             controller configuration: StudioControllerConfiguration?, allowNewMac: Bool = false) throws {
        if let existing, existing.serial != printer.serial { throw StudioSetupError.differentPrinter }
        if !allowNewMac, let configuration, configuration != controller.configuration { throw StudioSetupError.differentMac }
    }

    /// A v3 pairing: the Mac must send back exactly the printer this iPad handed over (address,
    /// serial number and access code). With no handoff (the shortcut) the Mac's printer is taken.
    func validateHandoff(_ handoff: StudioPrinterHandoff?) throws {
        guard let handoff else { return }
        guard printer.serial == handoff.serial, printer.host == handoff.host, Data(accessCode.utf8) == handoff.accessCode else {
            throw StudioSetupError.invalidFile
        }
    }
}

enum StudioSetupError: LocalizedError, Equatable {
    case invalidFile, differentPrinter, differentMac, busy, saveFailed, recoveryRequired, differentRecoveryTarget, recoveryUnreadable
    var errorDescription: String? {
        switch self {
        case .recoveryUnreadable: return "Polyform Slicer couldn’t read the setup recovery record. Connections are paused. Unlock the iPad and reopen Polyform Slicer. If this continues, the saved record needs support review. Projects and print history are kept."
        case .recoveryRequired: return "Setup wasn’t fully saved. Connections are paused. Reset the connection and set it up again. Your print history is kept."
        case .differentRecoveryTarget: return "Finish the incomplete setup with the same printer and computer. No saved settings were changed."
        case .invalidFile: return "This setup is incomplete or doesn’t match its printer. Open Polyform Slicer Companion and pair again."
        case .differentPrinter: return "This setup is for a different printer. Your current printer has been kept."
        case .differentMac: return "This setup is for a different computer connection. Your current connection has been kept."
        case .busy: return "Finish the current printer operation before changing setup."
        case .saveFailed: return "Polyform Slicer couldn’t save the setup. Unlock the iPad and try again. Your print history has been kept."
        }
    }
}

/// Synchronous, recoverable writes. No asynchronous observation or connection
/// can run between them. Print and control histories are never cleared.
@MainActor struct StudioPreparedSetupChange {
    let write: () throws -> Void
    let restore: () throws -> Void
    let publish: () -> Void
}

@MainActor enum StudioSetupTransaction {
    static func isIdle(device: StudioDeviceStore, controller: StudioControllerStore) -> Bool {
        !device.isBusy && !controller.isBusy && device.canYieldAutomaticRoute && controller.canYieldAutomaticRoute &&
            device.automaticRouteChangeAllowed() && controller.automaticRouteChangeAllowed()
    }
    private static func quarantine(_ error: Error, device: StudioDeviceStore, controller: StudioControllerStore) -> StudioSetupError {
        let unreadable = (error as? StudioSetupError) == .recoveryUnreadable
        device.quarantineIncompleteSetup(unreadable: unreadable); controller.quarantineIncompleteSetup(unreadable: unreadable)
        return unreadable ? .recoveryUnreadable : .recoveryRequired
    }
    /// Every independent restore is attempted, even when Keychain is locked.
    static func restoreAll(_ steps: [() throws -> Void]) throws {
        var complete = true
        for step in steps { do { try step() } catch { complete = false } }
        if !complete { throw StudioSetupError.recoveryRequired }
    }
    private static func writeAll(_ changes: [StudioPreparedSetupChange]) throws {
        var attempted: [StudioPreparedSetupChange] = []
        do {
            for change in changes { attempted.append(change); try change.write() }
        } catch {
            do { try restoreAll(attempted.reversed().map { $0.restore }) }
            catch { throw StudioSetupError.recoveryRequired }
            throw StudioSetupError.saveFailed
        }
    }
    /// In-memory transaction primitive for isolated tests. Production setup
    /// uses save(), whose durable marker surrounds these same writes.
    static func commit(_ changes: [StudioPreparedSetupChange]) throws {
        try writeAll(changes)
        changes.forEach { $0.publish() }
    }

    static func save(_ setup: StudioSetupBundle, device: StudioDeviceStore, controller: StudioControllerStore,
                     routeStore suppliedRouteStore: (any StudioSetupRoutePersistence)? = nil,
                     recordStore suppliedRecordStore: (any StudioConnectionRecoveryPersistence)? = nil,
                     allowNewMac: Bool = false) throws {
        try setup.validateDestination(printer: device.endpoint, controller: controller.configuration, allowNewMac: allowNewMac)
        let firstPairing = controller.configuration == nil && (device.endpoint == nil || device.endpoint?.serial == setup.printer.serial)
        guard isIdle(device: device, controller: controller) || (firstPairing && controller.canPairWithPendingPrintReview(device)) else {
            throw StudioSetupError.busy
        }
        guard device.setupRecovery === controller.setupRecovery else { throw StudioSetupError.saveFailed }
        let replacesMac = allowNewMac && controller.configuration.map { $0 != setup.controller.configuration } == true
        let recovery = device.setupRecovery, target = StudioSetupRecoveryTarget(setup)
        let existing: StudioSetupRecoveryMarker?
        do { existing = try recovery.read() }
        catch {
            device.quarantineIncompleteSetup(unreadable: true); controller.quarantineIncompleteSetup(unreadable: true)
            throw StudioSetupError.recoveryUnreadable
        }
        guard existing == nil || existing?.target == target else { throw StudioSetupError.differentRecoveryTarget }
        let routeStore = suppliedRouteStore ?? StudioSetupKeychainRoutePersistence()
        let oldRoute = try routeStore.read()
        let printer = try device.prepareSetup(setup.printer, code: setup.accessCode)
        // A confirmed replacement is prepared without forgetting the current Mac.
        // Its credentials and pairing binding participate in the same marked rollback.
        let mac = try controller.prepareSetup(setup.controller.configuration, token: setup.controller.token,
                                              allowNewMac: allowNewMac)
        let remote = StudioPreparedSetupChange(write: { try routeStore.save(setup.remote) }, restore: {
            if let oldRoute { try routeStore.save(oldRoute) }
            else { try routeStore.remove() }
        }, publish: {})
        let recordStore = suppliedRecordStore ?? StudioConnectionRecoveryKeychain()
        let previousRecord = try recordStore.read()
        let record = try StudioConnectionRecoveryRecord(setup: setup)
        let recoveryRecord = StudioPreparedSetupChange(write: { try recordStore.save(record) }, restore: {
            if let previousRecord { try recordStore.save(previousRecord) }
            else { try recordStore.remove() }
        }, publish: {})
        let changes = [printer, mac, remote, recoveryRecord]
        // A crash anywhere after this point leaves both stores blocked at the
        // next launch. The marker contains only the expected target identity.
        do { try recovery.begin(target) }
        catch {
            throw quarantine(error, device: device, controller: controller)
        }
        do { try writeAll(changes) }
        catch {
            // A recovery attempt's old values may themselves be partial. Only
            // a complete new commit can retire a pre-existing marker.
            if existing != nil || (error as? StudioSetupError) == .recoveryRequired {
                throw quarantine(error, device: device, controller: controller)
            }
            do { try recovery.clear() }
            catch {
                throw quarantine(error, device: device, controller: controller)
            }
            throw StudioSetupError.saveFailed
        }
        do { try recovery.clear() }
        catch {
            if replacesMac {
                // clear() may have deleted its marker before throwing. Never roll
                // back into a partial old setup without first restoring the fence.
                do { try recovery.begin(target) }
                catch { throw quarantine(error, device: device, controller: controller) }
                do { try restoreAll(changes.reversed().map { $0.restore }) }
                catch { throw quarantine(error, device: device, controller: controller) }
                // Keep the marker even after a full restore: publication did not
                // finish, so an explicit recovery remains necessary.
            }
            throw quarantine(error, device: device, controller: controller)
        }
        changes.forEach { $0.publish() }
        StudioPairAgain.shared.paired()
    }
}
