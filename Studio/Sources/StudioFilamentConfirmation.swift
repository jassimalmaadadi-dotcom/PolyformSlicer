import Foundation

struct StudioFilamentConfirmation {
    enum Kind { case load, unload, readTag }
    let kind: Kind
    let slot: String
    let nozzle: String?
    var title: String {
        switch kind { case .load: return "Load filament?"; case .unload: return "Unload filament?"; case .readTag: return "Read the RFID tag?" }
    }
    var message: String {
        let target = nozzle.map { "the \($0) nozzle" } ?? "the selected nozzle"
        switch kind {
        case .load: return "Load \(slot) into \(target)? The printer heats the nozzle, then feeds and purges filament."
        case .unload: return "Unload \(slot) from \(target)? The printer heats the nozzle, cuts the filament and pulls it back."
        case .readTag: return "The AMS will roll \(slot) to read its RFID tag. Continue?"
        }
    }
    var button: String { switch kind { case .load: return "Load"; case .unload: return "Unload"; case .readTag: return "Read tag" } }
}

/// Staging a request is inert; only consuming a confirmed request permits the caller to send.
struct StudioFilamentConfirmationGate<Payload> {
    private(set) var pending: Payload?
    mutating func request(_ payload: Payload) { pending = payload }
    mutating func cancel() { pending = nil }
    mutating func takeConfirmed() -> Payload? { defer { pending = nil }; return pending }
}

/// The exact printer session and routing that the owner reviewed.
struct StudioFilamentConfirmationScope: Equatable {
    let serial: String
    let session: UUID
    let routing: String
    let extruder: Int?
    let nozzleID: Int?
    let nozzleDiameter: Double?
    let nozzleType: String?
}
