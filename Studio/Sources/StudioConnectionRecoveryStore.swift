import Foundation

/// Production adapter. The flow invokes restore or removal only after an
/// explicit tap; discovery is read-only and never opens a transport.
@MainActor final class StudioConnectionRecoveryStore: StudioConnectionRecoveryFlowStore, StudioConnectionCleanupAccess {
    private enum Saved {
        case complete(StudioConnectionRecoveryRecord, StudioRemoteAccess)
        case legacy(StudioPrinterEndpoint, StudioRemoteAccess)
        case manual(StudioPrinterEndpoint, StudioControllerConfiguration?)
        case computerOnly(StudioControllerConfiguration)
    }
    private let device: StudioDeviceStore
    private let controller: StudioControllerStore
    private let printer: any StudioPrinterCredentialStore
    private let mac: any StudioControllerCredentials
    private let route: any StudioSetupRoutePersistence
    private let record: any StudioConnectionRecoveryPersistence
    private let scheduleMacReconnect: (@escaping @MainActor @Sendable () async -> Void) -> Void
    private var saved: Saved?
    private var cleanupPlan: StudioConnectionCleanupPlan?
    init(device: StudioDeviceStore, controller: StudioControllerStore,
         printer: any StudioPrinterCredentialStore = StudioPrinterKeychain(),
         mac: any StudioControllerCredentials = StudioControllerKeychain(),
         route: any StudioSetupRoutePersistence = StudioSetupKeychainRoutePersistence(),
         record: any StudioConnectionRecoveryPersistence = StudioConnectionRecoveryKeychain(),
         scheduleMacReconnect: @escaping (@escaping @MainActor @Sendable () async -> Void) -> Void = { work in Task { @MainActor in await work() } }) {
        self.device = device; self.controller = controller
        self.printer = printer; self.mac = mac; self.route = route; self.record = record
        self.scheduleMacReconnect = scheduleMacReconnect
    }
    func discover() throws -> StudioConnectionRecoveryFlow.Candidate? {
        saved = nil; cleanupPlan = nil
        guard device.endpoint == nil, controller.configuration == nil else { return nil }
        guard let route = try self.route.read() else {
            let serials = try printer.savedSerials()
            let accounts = try mac.savedAccounts()
            var endpoints: [StudioPrinterEndpoint] = []
            for serial in serials {
                if let endpoint = try printer.savedEndpoint(serial: serial) { endpoints.append(endpoint) }
            }
            var computers: [StudioControllerConfiguration] = []
            for account in accounts {
                if let configuration = try mac.savedConfiguration(account: account) { computers.append(configuration) }
            }
            let computer = computers.count == 1 ? computers.first : nil
            // Never guess when multiple saved printers need a selection.
            if endpoints.isEmpty, serials.isEmpty, accounts.count == 1, let computer {
                saved = .computerOnly(computer)
                return try prepareOffer(.computerOnly)
            }
            guard endpoints.count == 1, let endpoint = endpoints.first else {
                return serials.isEmpty && accounts.isEmpty ? nil : .repairRequired
            }
            guard serials.count == 1, accounts.count == computers.count, accounts.count <= 1 else { return .repairRequired }
            saved = .manual(endpoint, computer)
            return try prepareOffer(.manual(printerName: endpoint.displayName, serialSuffix: endpoint.serialSuffix, hasMac: computer != nil))
        }
        if let value = try record.read() {
            try value.validate(route: route)
            saved = .complete(value, route)
            let hasPrinter = try printer.read(serial: value.printer.serial) != nil
            let hasComputer = try mac.read(account: value.controller.credentialAccount) != nil
            if !hasPrinter || !hasComputer {
                return try prepareOffer(.surviving(printerName: hasPrinter ? value.printer.displayName : nil, serialSuffix: hasPrinter ? value.printer.serialSuffix : nil, hasMac: hasComputer))
            }
            return try prepareOffer(.complete(printerName: value.printer.displayName, serialSuffix: value.printer.serialSuffix))
        }
        let serials = try printer.savedSerials().filter {
            StudioControllerConfiguration.sha256(Data($0.utf8)) == route.printerSerialSHA256
        }
        guard serials.count == 1, let serial = serials.first else { return .repairRequired }
        let endpoint = StudioPrinterEndpoint(name: "", host: route.printerHost, serial: serial)
        saved = .legacy(endpoint, route)
        return try prepareOffer(.legacy(printerName: endpoint.displayName, serialSuffix: endpoint.serialSuffix))
    }
    private func verified() throws -> Saved {
        guard let saved else { throw StudioRemoteAccessError.unavailable }
        switch saved {
        case let .complete(value, route):
            guard let current = try self.route.read(), current == route else { throw StudioRemoteAccessError.differentPrinter }
            try value.validate(route: current)
            guard try record.read() == value else { throw StudioRemoteAccessError.differentPrinter }
        case let .legacy(endpoint, route):
            guard let current = try self.route.read(), current == route else { throw StudioRemoteAccessError.differentPrinter }
            try current.validate(printerHost: endpoint.host, serial: endpoint.serial)
        case let .manual(endpoint, computer):
            guard try self.route.read() == nil,
                  try printer.savedEndpoint(serial: endpoint.serial) == endpoint else { throw StudioRemoteAccessError.differentPrinter }
            if let computer {
                guard try mac.savedConfiguration(account: computer.credentialAccount) == computer else { throw StudioRemoteAccessError.differentPrinter }
            }
        case let .computerOnly(computer):
            guard try self.route.read() == nil,
                  try mac.savedConfiguration(account: computer.credentialAccount) == computer else { throw StudioRemoteAccessError.differentPrinter }
        }
        return saved
    }
    /// Only called after Restore. This gate validates the saved identity and
    /// requires the existing code before requesting a connection.
    static func requestPrinterConnection(endpoint: StudioPrinterEndpoint, route: StudioRemoteAccess?,
                                         accessCode: String?, start: (StudioPrinterEndpoint, String) -> Bool) throws {
        guard let code = accessCode, !code.isEmpty else { throw StudioControllerError.credentialsUnavailable }
        if let route { try route.validate(printerHost: endpoint.host, serial: endpoint.serial) }
        try StudioLANConnection.validate(host: endpoint.host, serial: endpoint.serial, accessCode: code)
        guard start(endpoint, code) else { throw StudioControllerError.credentialsUnavailable }
    }
    func restore(_ candidate: StudioConnectionRecoveryFlow.Candidate) async throws {
        switch (candidate, try verified()) {
        case let (.complete(_, suffix), .complete(value, route)) where suffix == value.printer.serialSuffix:
            guard let code = try printer.read(serial: value.printer.serial),
                  let token = try mac.read(account: value.controller.credentialAccount) else { throw StudioControllerError.credentialsUnavailable }
            let bundle = StudioSetupBundle(printer: value.printer, accessCode: code,
                controller: StudioControllerPairing(configuration: value.controller, token: token), remote: route)
            try StudioSetupTransaction.save(bundle, device: device, controller: controller, routeStore: self.route, recordStore: record)
            try Self.requestPrinterConnection(endpoint: value.printer, route: route, accessCode: code) { endpoint, accessCode in
                device.connect(name: endpoint.name, host: endpoint.host, serial: endpoint.serial, accessCode: accessCode, remember: true)
            }
            reconnectSavedMacIfUnchanged(value.controller)
        case let (.legacy(_, suffix), .legacy(endpoint, route)) where suffix == endpoint.serialSuffix:
            guard let code = try printer.read(serial: endpoint.serial) else { throw StudioControllerError.credentialsUnavailable }
            // Restore local printer settings only; the missing Mac certificate
            // cannot be reconstructed from its fingerprint.
            let prepared = try device.prepareSetup(endpoint, code: code)
            try StudioSetupTransaction.commit([prepared])
            try Self.requestPrinterConnection(endpoint: endpoint, route: route, accessCode: code) { endpoint, accessCode in
                device.connect(name: endpoint.name, host: endpoint.host, serial: endpoint.serial, accessCode: accessCode, remember: true)
            }
        case let (.manual(_, suffix, _), .manual(endpoint, computer)) where suffix == endpoint.serialSuffix:
            guard let code = try printer.read(serial: endpoint.serial), !code.isEmpty else { throw StudioControllerError.credentialsUnavailable }
            try StudioLANConnection.validate(host: endpoint.host, serial: endpoint.serial, accessCode: code)
            var changes = [try device.prepareSetup(endpoint, code: code)]
            if let computer {
                guard let token = try mac.read(account: computer.credentialAccount), !token.isEmpty else { throw StudioControllerError.credentialsUnavailable }
                changes.append(try controller.prepareSetup(computer, token: token))
            }
            try StudioSetupTransaction.commit(changes)
            try Self.requestPrinterConnection(endpoint: endpoint, route: nil, accessCode: code) { endpoint, accessCode in
                device.connect(name: endpoint.name, host: endpoint.host, serial: endpoint.serial, accessCode: accessCode, remember: true)
            }
            if let computer { reconnectSavedMacIfUnchanged(computer) }
        case let (.computerOnly, .computerOnly(computer)):
            guard let token = try mac.read(account: computer.credentialAccount), !token.isEmpty else { throw StudioControllerError.credentialsUnavailable }
            try StudioSetupTransaction.commit([try controller.prepareSetup(computer, token: token)])
            reconnectSavedMacIfUnchanged(computer)
        default: throw StudioRemoteAccessError.differentPrinter
        }
    }
    /// A restored printer is independent of the Mac's availability. The existing
    /// reconnect path performs its pinned, read-only handshake and guards busy or
    /// unresolved work. Do not replace a connection selected since the tap.
    private func reconnectSavedMacIfUnchanged(_ expected: StudioControllerConfiguration) {
        let generation = controller.recoveryConnectionGeneration
        scheduleMacReconnect { @MainActor [weak controller] in
            guard let controller, controller.configuration == expected,
                  controller.recoveryConnectionGeneration == generation,
                  controller.phase == .disconnected, controller.canYieldAutomaticRoute,
                  controller.automaticRouteChangeAllowed() else { return }
            await controller.reconnectSavedConnection()
        }
    }
    private struct CredentialSnapshot<Metadata: Encodable>: Encodable {
        let value: String
        let metadata: Metadata?
    }
    private func fingerprint<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return StudioControllerConfiguration.sha256(try encoder.encode(value))
    }
    /// The values hashed here stay in memory and are never displayed or logged.
    func fingerprint(for step: StudioConnectionCleanupPlan.Step) throws -> String? {
        switch step {
        case let .printer(serial):
            guard let value = try printer.read(serial: serial) else { return nil }
            return try fingerprint(CredentialSnapshot(value: value, metadata: printer.savedEndpoint(serial: serial)))
        case let .computer(account):
            guard let value = try mac.read(account: account) else { return nil }
            return try fingerprint(CredentialSnapshot(value: value, metadata: mac.savedConfiguration(account: account)))
        case .route:
            guard let value = try self.route.read() else { return nil }
            return try fingerprint(value)
        case .record:
            guard let value = try record.read() else { return nil }
            return try fingerprint(value)
        }
    }
    /// Every existing API below targets its own service and exact account.
    func remove(_ step: StudioConnectionCleanupPlan.Step) throws {
        switch step {
        case let .printer(serial): try printer.remove(serial: serial)
        case let .computer(account): try mac.remove(account: account)
        case .route: try self.route.remove()
        case .record: try record.remove()
        }
    }
    /// Capture the exact currently displayed items at discovery, not after
    /// the confirmation. A new flow starts with no previous consent or plan.
    private func prepareOffer(_ candidate: StudioConnectionRecoveryFlow.Candidate) throws -> StudioConnectionRecoveryFlow.Candidate {
        let steps: [StudioConnectionCleanupPlan.Step]
        switch try verified() {
        case let .complete(value, _):
            steps = [.printer(value.printer.serial), .computer(value.controller.credentialAccount), .route, .record]
        case let .legacy(endpoint, route):
            steps = [.printer(endpoint.serial), .computer(route.controllerAddress + "#" + route.controllerCertificateSHA256), .route, .record]
        case let .manual(endpoint, computer):
            steps = [.printer(endpoint.serial)] + (computer.map { [.computer($0.credentialAccount)] } ?? [])
        case let .computerOnly(computer):
            steps = [.computer(computer.credentialAccount)]
        }
        var items: [StudioConnectionCleanupPlan.Item] = []
        for step in steps {
            if let expected = try fingerprint(for: step) { items.append(.init(step: step, fingerprint: expected)) }
        }
        cleanupPlan = StudioConnectionCleanupPlan(items: items)
        return candidate
    }
    func clearSavedConnections() throws {
        guard let cleanupPlan else { throw StudioRemoteAccessError.unavailable }
        try cleanupPlan.execute(using: self)
        self.cleanupPlan = nil; saved = nil
    }
}
