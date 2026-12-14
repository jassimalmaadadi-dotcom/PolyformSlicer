import Foundation
import Network
import Security

/// Finds Bambu printers on this Wi-Fi, so adding one is a tap and one code
/// (owner, 13 Nov 2026: "the setup and add printer process ... should be so
/// easy my mom can do it").
///
/// Every address of the iPad's own network is asked for a TLS hello on the
/// printer's status port. A printer answers with its certificate, which names
/// its serial number and is signed by the vendor; the same policy that guards
/// every connection (`StudioPrinterTrust.evaluate`) decides whether that is a
/// printer. Nothing is sent after the hello: no access code, no command, and
/// the handshake is ended as soon as the certificate has been read.
@MainActor final class StudioPrinterFinder: ObservableObject {
    struct Found: Identifiable, Equatable, Sendable {
        let host: String
        let serial: String
        var id: String { serial }
        /// "••••1234": enough to tell two printers apart, as the printer's label shows it.
        var serialEnding: String { "••••" + String(serial.suffix(4)) }
    }

    /// What one address said.
    enum Answer: Equatable, Sendable {
        case printer(String)
        case nothing
        /// iOS keeps Studio off the local network (its Local Network switch is off, or the
        /// first-time question is still on screen).
        case blocked
    }

    @Published private(set) var found: [Found] = []
    @Published private(set) var searching = false
    /// No Wi-Fi address to search from.
    @Published private(set) var unavailable = false
    /// The search ended with iOS still keeping Studio off the local network.
    @Published private(set) var blocked = false

    private var search: Task<Void, Never>?
    private let probe: @Sendable (String) async -> Answer
    private let addresses: @Sendable () -> [String]
    private let fixture: [Found]?
    private let pause: TimeInterval
    private let permissionWait: TimeInterval

    init(probe: @escaping @Sendable (String) async -> Answer = { await StudioPrinterFinder.answer(at: $0) },
         addresses: @escaping @Sendable () -> [String] = { StudioPrinterFinder.networkAddresses() },
         fixture: [Found]? = StudioPrinterFinder.testFixture, pause: TimeInterval = StudioPrinterFinder.pause,
         permissionWait: TimeInterval = StudioPrinterFinder.permissionWait) {
        self.probe = probe; self.addresses = addresses; self.fixture = fixture
        self.pause = pause; self.permissionWait = permissionWait
    }

    /// UI tests never touch the network: one synthetic printer, or none.
    nonisolated static var testFixture: [Found]? {
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_UI_TEST_SESSION"] != nil else { return nil }
        if environment["STUDIO_UI_TEST_FOUND_PRINTER"] == "moved" {
            return [Found(host: "192.168.1.33", serial: "OTHERTEST0001"),
                    Found(host: "192.168.1.44", serial: "31BTEST000001")]
        }
        return environment["STUDIO_UI_TEST_FOUND_PRINTER"] == "1" ? [Found(host: "192.168.1.22", serial: "STUDIOTEST0003")] : []
    }

    func start() {
        stop()
        found = []; unavailable = false; blocked = false
        if let fixture { found = fixture; searching = false; return }
        let hosts = addresses()
        guard !hosts.isEmpty else { unavailable = true; return }
        searching = true
        let probe = self.probe, pause = self.pause, permissionWait = self.permissionWait
        let foundPrinter: @Sendable (Found) async -> Void = { [weak self] printer in
            await self?.add(printer)
        }
        search = Task { [weak self] in
            var round = 0, blockedSince: Date?
            while !Task.isCancelled {
                round += 1
                let sawBlocked = await Self.sweep(hosts, probe: probe, found: foundPrinter)
                if Task.isCancelled { return }
                let anything = await MainActor.run { [weak self] in !(self?.found.isEmpty ?? true) }
                if anything { break }
                // Asked once more while iOS's Local Network question may still be on screen,
                // so tapping Allow is all it takes; and one more full look for a printer that
                // was waking up.
                if sawBlocked { blockedSince = blockedSince ?? Date() } else { blockedSince = nil }
                let keepAsking = blockedSince.map { Date().timeIntervalSince($0) < permissionWait } ?? (round < Self.rounds)
                guard keepAsking else {
                    await MainActor.run { [weak self] in self?.blocked = sawBlocked }
                    break
                }
                try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            }
            await MainActor.run { [weak self] in if !Task.isCancelled { self?.searching = false } }
        }
    }

    /// One look at every address, a few dozen at a time. Whether iOS kept any of them off the network.
    nonisolated private static func sweep(_ hosts: [String], probe: @escaping @Sendable (String) async -> Answer,
                                          found: @escaping @Sendable (Found) async -> Void) async -> Bool {
        await withTaskGroup(of: (String, Answer).self) { group in
            var next = hosts.makeIterator(), sawBlocked = false
            // A few dozen hellos at a time: quick on a home network, gentle on it too.
            func add() { if let host = next.next() { group.addTask { (host, await probe(host)) } } }
            for _ in 0..<Self.parallel { add() }
            for await (host, answer) in group {
                if Task.isCancelled { break }
                switch answer {
                case .printer(let serial): await found(Found(host: host, serial: serial))
                case .blocked: sawBlocked = true
                case .nothing: break
                }
                add()
            }
            return sawBlocked
        }
    }

    func stop() { search?.cancel(); search = nil; searching = false }

    private func add(_ printer: Found) {
        guard !found.contains(where: { $0.serial == printer.serial }) else { return }
        found.append(printer)
        found.sort { $0.host.compare($1.host, options: .numeric) == .orderedAscending }
    }

    nonisolated static let parallel = 32
    nonisolated static let helloTimeout: TimeInterval = 1.5
    /// Full looks when nothing answers, and the wait between them.
    nonisolated static let rounds = 2
    nonisolated static let pause: TimeInterval = 2
    /// How long a blocked search keeps asking (iOS's question on screen, or Settings open).
    nonisolated static let permissionWait: TimeInterval = 30

    // MARK: - Which addresses

    /// The other addresses of the iPad's own Wi-Fi network (at most the 254 around it).
    nonisolated static func networkAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var result: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  (interface.ifa_flags & UInt32(IFF_UP)) != 0, (interface.ifa_flags & UInt32(IFF_LOOPBACK)) == 0,
                  String(cString: interface.ifa_name).hasPrefix("en") else { continue }
            let own = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard let mask = interface.ifa_netmask, mask.pointee.sa_family == UInt8(AF_INET) else { continue }
            let subnet = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            result += neighbours(of: own, subnet: subnet)
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    /// Keep the existing local search budget. Respect smaller networks and
    /// exclude their network and broadcast addresses. Manual covers wider LANs.
    nonisolated static func neighbours(of own: UInt32, subnet: UInt32 = 0xFFFF_FF00) -> [String] {
        let text = { (value: UInt32) in "\(value >> 24 & 255).\(value >> 16 & 255).\(value >> 8 & 255).\(value & 255)" }
        guard StudioFurtherPrinterRegistry.isHomeAddress(text(own)) else { return [] }
        let hostBits = ~subnet
        guard subnet != 0, hostBits >= 3, hostBits & (hostBits &+ 1) == 0 else { return [] }
        let network = own & subnet, broadcast = network | hostBits
        let base = own & 0xFFFF_FF00
        return (1...254).map { base | UInt32($0) }.filter { $0 != own && $0 > network && $0 < broadcast }.map(text)
    }

    // MARK: - Is it a printer

    /// The serial number of the printer at this address, nothing, or iOS keeping Studio off the network.
    nonisolated static func answer(at host: String) async -> Answer {
        guard let anchors = try? StudioPrinterTrust.bundledAnchors() else { return .nothing }
        let result = Hello()
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, peerTrust, complete in
            let trust = sec_trust_copy_ref(peerTrust).takeRetainedValue()
            result.finish(Self.identity(of: trust, anchors: anchors).map(Answer.printer) ?? .nothing)
            // The certificate is all this wants: the handshake ends here.
            complete(false)
        }, queue)
        let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = Int(helloTimeout.rounded(.up))
        let parameters = NWParameters(tls: options, tcp: tcp)
        parameters.prohibitedInterfaceTypes = [.cellular]
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 8883, using: parameters)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
                result.onFinish = { answer in connection.cancel(); continuation.resume(returning: answer) }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .waiting, .failed:
                        // The same test the printer connection uses (StudioLANConnection).
                        result.finish(connection.currentPath?.unsatisfiedReason == .localNetworkDenied ? .blocked : .nothing)
                    case .cancelled: result.finish(.nothing)
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + helloTimeout) { result.finish(.nothing) }
            }
        } onCancel: { result.finish(.nothing) }
    }

    /// The serial a vendor-signed printer certificate names; nil for anything else.
    nonisolated static func identity(of trust: SecTrust, anchors: [SecCertificate], verificationDate: Date? = nil) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        var name: CFString?
        guard SecCertificateCopyCommonName(leaf, &name) == errSecSuccess, let serial = name as String?,
              StudioPrinterTrust.validSerial(serial),
              // The one policy every printer connection passes, with this name as the expected identity.
              StudioPrinterTrust.evaluate(trust, serial: serial, anchors: anchors, verificationDate: verificationDate) else { return nil }
        return serial
    }

    private nonisolated static let queue = DispatchQueue(label: "org.polyform.studio.printer.finder", attributes: .concurrent)

    /// One answer per hello, whichever of certificate, failure and timeout comes first.
    private final class Hello: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var pending: Answer?
        var onFinish: ((Answer) -> Void)? {
            didSet {
                lock.lock(); let waiting = pending; lock.unlock()
                if let waiting { onFinish?(waiting) }
            }
        }
        func finish(_ answer: Answer) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            let handler = onFinish
            if handler == nil { pending = answer }
            lock.unlock()
            handler?(answer)
        }
    }
}
