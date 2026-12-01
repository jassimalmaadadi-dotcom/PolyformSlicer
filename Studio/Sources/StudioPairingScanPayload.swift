import Foundation

/// An in-memory representation of the existing v3 session/code, not a URL or a new protocol.
/// No endpoint or printer/relay credential is accepted. Do not persist or log encoded values.
struct StudioPairingScanPayload: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let prefix = "studio-pair-v3:"
    static let byteCount = 54
    let sessionID: String
    let code: String

    init?(sessionID: String, code: String) {
        guard sessionID.utf8.count == 32, code.utf8.count == 6 else { return nil }
        let session = Array(sessionID.utf8), digits = Array(code.utf8)
        guard session.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        self.sessionID = sessionID; self.code = code
    }

    init?(encoded: String) {
        guard encoded.utf8.count == Self.byteCount else { return nil }
        let bytes = Array(encoded.utf8), tag = Array(Self.prefix.utf8)
        guard bytes.starts(with: tag), bytes[47] == 58 else { return nil }
        self.init(sessionID: String(decoding: bytes[15..<47], as: UTF8.self),
                  code: String(decoding: bytes[48..<54], as: UTF8.self))
    }

    var encoded: String { Self.prefix + sessionID + ":" + code }
    var description: String { "<private Studio pairing scan>" }
    var debugDescription: String { description }
}

/// The scan may only replace manual entry for the selected, still-advertised v3 session.
/// The server remains authoritative for expiry and guessing limits; no local deadline is added.
enum StudioPairingScanAdmission {
    enum Rejection: Error, Equatable, Sendable { case invalid, stale, notReady }

    static func decode(_ encoded: String, selectedSession: String?, liveV3Sessions: [String],
                       ready: Bool) -> Result<StudioPairingScanPayload, Rejection> {
        guard ready else { return .failure(.notReady) }
        guard let payload = StudioPairingScanPayload(encoded: encoded) else { return .failure(.invalid) }
        guard payload.sessionID == selectedSession,
              liveV3Sessions.filter({ $0 == payload.sessionID }).count == 1 else { return .failure(.stale) }
        return .success(payload)
    }
}
