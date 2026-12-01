import Foundation

/// Process-local path epoch, not a Wi-Fi/SSID/IP fingerprint or durable trust.
/// Only an authenticated gateway 200 from the exact route and captured epoch
/// can justify a short head start on a later stream. Never grants carrier trust.
struct StudioDirectWaitEvidence: Sendable {
    private(set) var epoch: UUID
    private var provenRoutes: Set<UUID> = []
    init(epoch: UUID = UUID()) { self.epoch = epoch }
    mutating func networkChanged(to next: UUID = UUID()) { epoch = next; provenRoutes.removeAll() }
    mutating func observedGatewayResponse(granted: Bool, route: UUID, capturedEpoch: UUID) {
        guard granted, capturedEpoch == epoch else { return }
        provenRoutes.insert(route)
    }
    func hasProof(route: UUID) -> Bool { provenRoutes.contains(route) }
}
