import Darwin
import Foundation
import Network

/// A choice of carrier only. Pairing, credentials and operation identities
/// stay in their existing stores; selecting a route never edits them.
enum StudioConnectionRoute: Equatable, Sendable { case local, remote }

/// The one path the owner sees for the printer. Status, controls, the Mac's
/// controller and the camera all ride it; nil while none is established.
enum StudioActiveRoute: Equatable, Sendable {
    /// The iPad reaches the printer on the home network.
    case home
    /// Through the paired Mac on the shared direct link: new streams (the
    /// camera and the Mac's controller included) use it.
    case macDirect
    /// Through the paired Mac on the Cloudflare relay (slower; video may lag).
    case macRelay

    var isRemote: Bool { self != .home }
    var title: String {
        switch self {
        case .home: return "Local connection"
        case .macDirect: return "Non-local connection via Companion"
        case .macRelay: return "Non-local connection via Companion relay"
        }
    }
}

/// Happy eyeballs for a saved connection with a paired Mac: the home route
/// starts first and the Mac route `remoteDelay` later, at once when the
/// printer's address is on no subnet of a current interface (away from home).
/// The home route wins as soon as its TLS peer is verified; otherwise the
/// first route to authenticate wins. The loser is closed before anything from
/// the winner is accepted, so there is never more than one command transport,
/// and nothing that was sent is ever sent again on the other route.
struct StudioRouteRace: Sendable {
    /// The home route's head start when the printer's subnet is on an
    /// interface: enough for its TLS to win at home, short when away.
    static let onLinkHeadStart: TimeInterval = 0.3

    /// Seconds after the home attempt before the Mac attempt starts.
    let remoteDelay: @MainActor @Sendable (_ host: String) -> TimeInterval
    /// Whether a network change could have brought the home route back
    /// (an elective switch away from a working Mac route needs this).
    let localRouteLikely: @MainActor @Sendable (_ host: String) -> Bool
    /// Runs `work` on the main actor after `delay` seconds.
    let schedule: @MainActor @Sendable (_ delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) -> Void

    static var production: StudioRouteRace {
        StudioRouteRace(remoteDelay: { StudioRouteRace.isOnLink($0) ? StudioRouteRace.onLinkHeadStart : 0 },
                        localRouteLikely: { StudioRouteRace.isOnLink($0) },
                        schedule: { delay, work in
                            _ = Task { @MainActor in
                                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                                work()
                            }
                        })
    }

    /// Whether an IPv4 literal is inside the subnet of a current interface.
    /// Anything else (IPv6 link-local, a name) counts as on-link: no shortcut.
    static func isOnLink(_ host: String) -> Bool {
        guard let address = IPv4Address(host) else { return true }
        return isOnLink(Array(address.rawValue), subnets: interfaceSubnets())
    }

    static func isOnLink(_ target: [UInt8], subnets: [(address: [UInt8], mask: [UInt8])]) -> Bool {
        guard target.count == 4 else { return true }
        return subnets.contains { subnet in
            subnet.address.count == 4 && subnet.mask.count == 4 && subnet.mask.contains { $0 != 0 } &&
                (0..<4).allSatisfy { subnet.address[$0] & subnet.mask[$0] == target[$0] & subnet.mask[$0] }
        }
    }

    /// IPv4 address and netmask of every interface that is up (loopback excluded).
    static func interfaceSubnets() -> [(address: [UInt8], mask: [UInt8])] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [(address: [UInt8], mask: [UInt8])] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }).map(\.pointee) {
            let flags = Int32(truncatingIfNeeded: entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                  let mask = entry.ifa_netmask else { continue }
            result.append((ipv4Bytes(address), ipv4Bytes(mask)))
        }
        return result
    }

    /// The four address bytes of an AF_INET sockaddr. A netmask may come back
    /// shortened to its last non-zero byte; bytes past `sa_len` are zero.
    private static func ipv4Bytes(_ pointer: UnsafeMutablePointer<sockaddr>) -> [UInt8] {
        let length = Int(pointer.pointee.sa_len)
        let raw = UnsafeRawPointer(pointer)
        return (4..<8).map { $0 < length ? raw.load(fromByteOffset: $0, as: UInt8.self) : 0 }
    }
}

@MainActor enum StudioAutomaticConnectionRouting {
    private static var observationLease: UUID?
    /// Current shared authority inputs, recomputed for every decision; never a lease.
    struct IdleState {
        var deviceCanYield = false
        var controllerCanYield = false
        var sendInFlight = false
        var lanSending = false
        var lanWatching = false
        var lanBlocked = false
        var fileSending = false
        var fileChecking = false
        var fileBlocked = false
        var storageBusy = false
        var storagePrintBlocked = false
        var controllerPrintBlocked = false
        var controllerStorageRunning = false
        var controllerStorageBlocked = false
        var pendingPrintReview = false
        var resetWork: StudioConnectionReset.Work? {
            if lanSending || lanWatching || lanBlocked || storagePrintBlocked || controllerPrintBlocked {
                return .print
            }
            if fileSending || fileChecking || fileBlocked || storageBusy || controllerStorageRunning || controllerStorageBlocked {
                return .files
            }
            return sendInFlight ? .operation : nil
        }
        var allowsPairing: Bool { deviceCanYield && controllerCanYield && resetWork == nil }
        var allowsRouteChange: Bool { allowsPairing && !pendingPrintReview }
    }

    /// Install the same strict shared idle proof without starting network observation.
    /// UI fixtures use denied transports and still honor every operation blocker.
    static func installIdlePredicate(device: StudioDeviceStore, controller: StudioControllerStore,
                                     lanPrinter: StudioLANPrinter, storage: StudioStorageStore = .shared) {
        let status: () -> IdleState = { [weak device, weak controller, weak lanPrinter, weak storage] in
            guard let device, let controller, let lanPrinter, let storage else { return IdleState() }
            // Keep unresolved records in the print stores. Resetting the pairing never
            // acknowledges them and cannot grant permission to issue another print.
            let hasBlockingLANJob = lanPrinter.blockingJob != nil
            let activeLANJob = hasBlockingLANJob && lanPrinter.jobs.contains { job in
                job.blocks && ![.attention, .uncertain, .unconfirmed].contains(job.state)
            }
            let storagePrint = storage.printJob
            let macPrint = controller.status?.lan_print
            return IdleState(
                deviceCanYield: device.canYieldAutomaticRoute,
                controllerCanYield: controller.canYieldAutomaticRoute,
                sendInFlight: StudioPrintSendActivity.shared.isSending,
                lanSending: lanPrinter.isSending,
                lanWatching: lanPrinter.watchingJob != nil,
                lanBlocked: activeLANJob || !lanPrinter.macBusy.isEmpty,
                fileSending: lanPrinter.fileTransfers.isSending,
                fileChecking: lanPrinter.fileTransfers.checkingID != nil,
                fileBlocked: lanPrinter.fileTransfers.blockingRecord != nil,
                storageBusy: storage.isBusy,
                storagePrintBlocked: storagePrint?.blocks == true && storagePrint?.state != .uncertain,
                controllerPrintBlocked: macPrint?.blocks == true && macPrint?.onlyNeedsPreprintReview != true,
                controllerStorageRunning: controller.status?.printer_storage?.active?.state == .running,
                controllerStorageBlocked: controller.status?.printer_storage?.blocking_operation_id != nil,
                pendingPrintReview: (hasBlockingLANJob && !activeLANJob) || (storagePrint?.blocks == true && storagePrint?.state == .uncertain)
                    || macPrint?.onlyNeedsPreprintReview == true
            )
        }
        device.automaticRouteChangeAllowed = { status().allowsRouteChange }
        controller.automaticRouteChangeAllowed = { status().allowsRouteChange }
        device.connectionResetWork = { status().resetWork }
        controller.canPairWithPendingPrintReview = { [weak device] requester in
            guard let device, !device.isBusy, requester == nil || requester === device else { return false }
            let current = status()
            return current.pendingPrintReview && current.allowsPairing
        }
    }

    /// A secondary's Away setup uses the primary connection. Both the
    /// picked store and the pairing owner must have the same operation fences.
    @discardableResult static func installWorkspacePredicates(device: StudioDeviceStore, controller: StudioControllerStore,
        fleet: StudioPrinterFleet?, lanPrinter: StudioLANPrinter, storage: StudioStorageStore = .shared)
        -> [(StudioDeviceStore, StudioControllerStore)] {
        var connections = [(device, controller)]
        if let fleet {
            for member in fleet.members where member.store !== device {
                guard let other = fleet.controller(for: member) else { continue }
                connections.append((member.store, other))
            }
        }
        for (store, link) in connections {
            installIdlePredicate(device: store, controller: link, lanPrinter: lanPrinter, storage: storage)
        }
        return connections
    }

    /// Main-screen lifetime only. NWPath is an opportunity to re-evaluate,
    /// not evidence that a LAN endpoint is reachable or authenticated.
    static func monitor(device: StudioDeviceStore, controller: StudioControllerStore,
                        fleet: StudioPrinterFleet? = nil, lanPrinter: StudioLANPrinter, storage: StudioStorageStore = .shared) async {
        let lease = UUID(); observationLease = lease
        let guarded = installWorkspacePredicates(device: device, controller: controller, fleet: fleet, lanPrinter: lanPrinter, storage: storage)
        let monitor = NWPathMonitor()
        let events = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            monitor.pathUpdateHandler = { path in
                if path.status == .satisfied { continuation.yield(()) }
            }
            continuation.onTermination = { _ in monitor.cancel() }
        }
        monitor.start(queue: DispatchQueue(label: "org.polyform.studio.route-opportunities"))
        defer {
            monitor.cancel()
            if observationLease == lease {
                observationLease = nil
                for (device, controller) in guarded {
                    device.automaticRouteChangeAllowed = { false }
                    device.connectionResetWork = { nil }
                    controller.canPairWithPendingPrintReview = { _ in false }
                    controller.automaticRouteChangeAllowed = { false }
                }
            }
        }
        for await _ in events {
            guard !Task.isCancelled, observationLease == lease else { return }
            device.networkChanged()
            controller.requestLocalRouteReevaluation()
        }
    }
}

/// A malformed injected/constructed factory must not escape to an unrelated
/// default transport. Production always supplies a local candidate.
final class StudioUnavailableAutomaticTransport: StudioLANTransport {
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        event(.failed("The saved printer connection could not be opened. Check its setup."))
    }
    func disconnect() {}
    func requestFullStatus() {}
}

/// Session fixtures may use an explicitly provisioned pinned loopback server;
/// no ordinary fixture is allowed to open an external controller connection.
enum StudioFixtureConnectionPolicy {
    static func permitsController(host: String?, explicitlyProvisioned: Bool) -> Bool {
        explicitlyProvisioned && ["127.0.0.1", "::1", "localhost"].contains(host?.lowercased() ?? "")
    }
    static func withProvisionedController<T>(host: String?, explicitlyProvisioned: Bool, make: () throws -> T) throws -> T {
        guard permitsController(host: host, explicitlyProvisioned: explicitlyProvisioned) else {
            throw StudioControllerError.unavailable
        }
        return try make()
    }
}
