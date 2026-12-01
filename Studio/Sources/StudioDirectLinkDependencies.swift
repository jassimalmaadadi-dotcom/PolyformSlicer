import Foundation
import Network

/// Path updates can retire positive waiting evidence; they cannot create it.
protocol StudioDirectPathEvents: AnyObject, Sendable {
    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable () -> Void)
    func cancel()
}
final class StudioDirectNWPathEvents: StudioDirectPathEvents, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    func start(queue: DispatchQueue, onUpdate: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { _ in onUpdate() }
        monitor.start(queue: queue)
    }
    func cancel() { monitor.pathUpdateHandler = nil; monitor.cancel() }
}

/// Optional discovery dependency. Its output is only an offer, never a ready
/// connection or trust grant: signed answer validation and pinned QUIC dialing
/// still run unchanged. Production uses the existing STUN/host discovery path.
protocol StudioDirectOfferSource: AnyObject, Sendable {
    func makeOffer(ports: StudioDirectLocalPorts, queue: DispatchQueue,
                   completion: @escaping @Sendable (StudioDirectOffer?) -> Void) -> () -> Void
}
