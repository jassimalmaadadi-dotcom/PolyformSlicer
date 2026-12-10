import Foundation
import Network
import Combine
import dnssd

/// Discovery is an untrusted hint. Only the code exchange authenticates a computer.
/// Two exact TXT shapes exist: v2 `{v:"2", id, name}` (Macs that have not updated yet) and
/// v3 `{v:"3", id, name, mac, state}` (design §2.2). Anything else is ignored.
struct StudioDiscoveredComputer: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
    /// The pairing protocol the advert claims: 2 or 3. The authenticated offer confirms 3.
    let version: Int
    /// v3: the first 16 hex characters of the Mac's controller certificate hash. A hint for
    /// following one Mac across its new codes; never trusted.
    let macHint: String?
    /// v3: the Mac says it is already set up for a printer (state "ready"). A hint only.
    let isReady: Bool
    static let serviceType = "_studio-pair._tcp"

    init(id: String, name: String, endpoint: NWEndpoint, version: Int = 2, macHint: String? = nil, isReady: Bool = false) {
        self.id = id; self.name = name; self.endpoint = endpoint; self.version = version; self.macHint = macHint; self.isReady = isReady
    }

    static func decode(endpoint: NWEndpoint, record: NWTXTRecord) -> Self? {
        guard case let .service(serviceName, type, domain, _) = endpoint,
              [serviceType, serviceType + "."].contains(type), ["local.", "local"].contains(domain), record.data.count <= 512,
              let id = record["id"], id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              serviceName == id, let name = record["name"], (1...80).contains(name.utf8.count),
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let keys = Set(record.map { $0.key })
        if keys == ["v", "id", "name"], record["v"] == "2" { return Self(id: id, name: name, endpoint: endpoint) }
        guard keys == ["v", "id", "name", "mac", "state"], record["v"] == "3",
              let mac = record["mac"], mac.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil,
              let state = record["state"], ["new", "ready"].contains(state) else { return nil }
        return Self(id: id, name: name, endpoint: endpoint, version: 3, macHint: mac, isReady: state == "ready")
    }
}

/// Once this iPad has paired over v3 it never runs the v2 flow again and ignores v2 adverts,
/// so a faked `v:"2"` cannot steer it (review F6). Not a secret: a plain preference.
enum StudioPairingVersionMemory {
    private static let key = "StudioPairingV3OrLater"
    static var v3Only: Bool {
        if StudioPairingVersionMemory.isolated { return isolatedValue }
        return UserDefaults.standard.bool(forKey: key)
    }
    static func rememberV3() {
        if isolated { isolatedValue = true; return }
        UserDefaults.standard.set(true, forKey: key)
    }
    /// Screen tests and unit tests never touch the real preference.
    nonisolated(unsafe) private static var isolatedValue = false
    private static var isolated: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["STUDIO_UI_TEST_SESSION"] != nil || environment["XCTestConfigurationFilePath"] != nil
    }
}

/// Presentation only: this observation cannot approve a route or authenticate a Mac.
enum StudioComputerLocalAvailability: Equatable, Sendable {
    case unknown, available, unavailable, denied

    init(status: NWPath.Status, localNetworkDenied: Bool) {
        if localNetworkDenied { self = .denied; return }
        switch status {
        case .satisfied: self = .available
        case .unsatisfied: self = .unavailable
        default: self = .unknown
        }
    }
}

protocol StudioComputerPathEvents: AnyObject, Sendable {
    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable (StudioComputerLocalAvailability) -> Void)
    func cancel()
}

final class StudioComputerNWPathEvents: StudioComputerPathEvents, @unchecked Sendable {
    // Matches discovery's existing transport policy, including wired and IPv6 paths.
    private let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.cellular])
    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable (StudioComputerLocalAvailability) -> Void) {
        monitor.pathUpdateHandler = { path in
            onUpdate(.init(status: path.status, localNetworkDenied: path.unsatisfiedReason == .localNetworkDenied))
        }
        monitor.start(queue: queue)
    }
    func cancel() { monitor.pathUpdateHandler = nil; monitor.cancel() }
}

@MainActor final class StudioComputerDiscovery: ObservableObject {
    @Published private(set) var computers: [StudioDiscoveredComputer] = []
    #if targetEnvironment(simulator)
    private var simulatedDeparture = false
    func loseFixtureSession(after digits: Int) {
        let environment = ProcessInfo.processInfo.environment
        guard !simulatedDeparture, digits == 3,
              environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
              environment["STUDIO_UI_TEST_PAIRING_DEPARTURE"] == "1" else { return }
        simulatedDeparture = true
        computers = []
    }
    #endif
    @Published private(set) var message: String?
    private var browser: NWBrowser?
    private var generation = UUID()
    @Published private(set) var localAvailability: StudioComputerLocalAvailability = .unknown
    @Published private(set) var permissionDenied = false
    private let makePathEvents: () -> any StudioComputerPathEvents
    private var pathEvents: (any StudioComputerPathEvents)?
    private var pathGeneration = UUID()

    init(makePathEvents: @escaping () -> any StudioComputerPathEvents = { StudioComputerNWPathEvents() }) {
        self.makePathEvents = makePathEvents
    }

    /// Separate from browsing so offline tests can exercise the real observation lifecycle.
    func startAvailabilityMonitoring() {
        pathEvents?.cancel(); pathGeneration = UUID(); localAvailability = .unknown
        let token = pathGeneration, events = makePathEvents()
        pathEvents = events
        events.start(queue: DispatchQueue(label: "org.polyform.studio.computer-availability")) { [weak self] availability in
            Task { @MainActor [weak self] in
                guard let self, self.pathGeneration == token else { return }
                self.localAvailability = availability
            }
        }
    }

    func receiveBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .ready: permissionDenied = false; message = nil
        case .waiting(let error), .failed(let error):
            computers = []
            if case let .dns(code) = error { permissionDenied = code == kDNSServiceErr_PolicyDenied }
            else { permissionDenied = false }
            message = permissionDenied ? StudioMacPairingWords.localNetworkPermission : StudioMacPairingWords.searchFailed
        default: break
        }
    }

    func start() {
        stop(); message = nil; permissionDenied = false; computers = []
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            computers = Self.fixture(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_COMPUTER_DISCOVERY"])
            switch ProcessInfo.processInfo.environment["STUDIO_UI_TEST_COMPUTER_NETWORK"] {
            case "unavailable": localAvailability = .unavailable
            case "denied":
                localAvailability = .available
                receiveBrowserState(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
            case "available": localAvailability = .available
            default: break
            }
            return // UI fixtures never browse the real network.
        }
        #endif
        startAvailabilityMonitoring()
        let token = generation
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false; parameters.prohibitedInterfaceTypes = [.cellular]
        // Identity/version/name live in TXT; plain .bonjour omits that metadata.
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: StudioDiscoveredComputer.serviceType, domain: "local."), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> StudioDiscoveredComputer? in
                guard case let .bonjour(record) = result.metadata else { return nil }
                return StudioDiscoveredComputer.decode(endpoint: result.endpoint, record: record)
            }.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                // One stable row per session, even if Bonjour finds several interfaces.
                var ids = Set<String>()
                // After a v3 pairing a v2 advert is never offered again.
                let v3Only = StudioPairingVersionMemory.v3Only
                let unique = Array(found.filter { (!v3Only || $0.version >= 3) && ids.insert($0.id).inserted }.prefix(16))
                if self.computers != unique { self.computers = unique }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.receiveBrowserState(state)
            }
        }
        browser.start(queue: DispatchQueue(label: "org.polyform.studio.computer-discovery"))
    }
    #if targetEnvironment(simulator)
    /// Synthetic adverts for screen tests: "found" (a Mac on the old protocol), "found-v3" (a new
    /// Mac), "found-v3-ready" (a Mac that is set up), "found-lookalike" (two adverts, same name and hint).
    static func fixture(_ name: String?) -> [StudioDiscoveredComputer] {
        func service(_ id: String) -> NWEndpoint { .service(name: id, type: StudioDiscoveredComputer.serviceType, domain: "local.", interface: nil) }
        let a = String(repeating: "a", count: 32), b = String(repeating: "b", count: 32), hint = "0123456789abcdef"
        switch name {
        case "found": return [.init(id: a, name: "Workshop computer", endpoint: service(a))]
        case "found-v3": return [.init(id: a, name: "Workshop Mac", endpoint: service(a), version: 3, macHint: hint)]
        case "found-v3-ready": return [.init(id: a, name: "Workshop Mac", endpoint: service(a), version: 3, macHint: hint, isReady: true)]
        case "found-lookalike":
            return [.init(id: a, name: "Workshop Mac", endpoint: service(a), version: 3, macHint: hint),
                    .init(id: b, name: "Workshop Mac", endpoint: service(b), version: 3, macHint: hint)]
        default: return []
        }
    }
    #endif

    func stop() {
        generation = UUID(); pathGeneration = UUID(); localAvailability = .unknown
        pathEvents?.cancel(); pathEvents = nil
        browser?.stateUpdateHandler = nil; browser?.browseResultsChangedHandler = nil
        browser?.cancel(); browser = nil
    }
    deinit { browser?.cancel(); pathEvents?.cancel() }
}
