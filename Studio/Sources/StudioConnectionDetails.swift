import SwiftUI

/// The route the printer rides now and how the direct link to the Mac is doing,
/// as plain words (diagnostics; the Connection page shows only the route). Built from
/// `StudioDirectLinkSnapshot`, so it never shows an address, port or credential.
struct StudioConnectionDetails: Equatable {
    enum Row: String, CaseIterable, Identifiable {
        case route, directLink, lastAttempt, reason
        var id: String { rawValue }
        var title: String {
            switch self {
            case .route: return "Route"
            case .directLink: return "Direct link"
            case .lastAttempt: return "Last attempt"
            case .reason: return "Reason"
            }
        }
        var accessibilityIdentifier: String { "connection.details.\(rawValue)" }
    }

    let route: StudioActiveRoute?
    let snapshot: StudioDirectLinkSnapshot
    /// The owner's switch and the environment (`StudioDirectLink.isEnabled`).
    let enabled: Bool

    /// Whether `row` reads the clock ("for 4 min", "in 12 s"), so it is redrawn every second.
    func ticks(_ row: Row) -> Bool {
        switch row {
        case .route, .reason: return false
        case .directLink: return enabled && (snapshot.phase == .ready || snapshot.phase == .waiting)
        case .lastAttempt: return snapshot.lastAttemptAt != nil
        }
    }

    func value(_ row: Row, now: Date) -> String {
        switch row {
        case .route: return route?.title ?? "Not connected"
        case .directLink: return directLink(now: now)
        case .lastAttempt: return lastAttempt(now: now)
        case .reason: return reason
        }
    }

    private func directLink(now: Date) -> String {
        guard enabled else { return "Off" }
        switch snapshot.phase {
        case .ready:
            var text = "Connected"
            if let family = snapshot.family { text += " over \(Self.name(family))" }
            if let since = snapshot.readySince { text += " for \(Self.span(now.timeIntervalSince(since)))" }
            if snapshot.openStreams > 0 { text += ", \(snapshot.openStreams) \(snapshot.openStreams == 1 ? "stream" : "streams") open" }
            return text
        case .attempting: return "Connecting…"
        case .waiting:
            guard let retryAt = snapshot.retryAt, retryAt.timeIntervalSince(now) >= 1 else {
                return "Not connected. Trying again shortly"
            }
            return "Not connected. Trying again in \(Self.span(retryAt.timeIntervalSince(now)))"
        case .idle:
            return route == .home ? "Not needed for a local connection" : "Not in use"
        }
    }

    private func lastAttempt(now: Date) -> String {
        guard snapshot.attempts > 0, let at = snapshot.lastAttemptAt else { return "None yet" }
        var text = "Attempt \(snapshot.attempts), \(Self.span(now.timeIntervalSince(at))) ago"
        if snapshot.phase == .attempting { return text + ", in progress" }
        switch snapshot.lastResult {
        case .connected:
            if let total = snapshot.lastAttemptMs { text += ", connected in \(Self.milliseconds(total))" }
            if let handshake = snapshot.lastHandshakeMs { text += " (handshake \(Self.milliseconds(handshake)))" }
        case .failed: text += ", didn't connect"
        case nil: break
        }
        return text
    }

    private var reason: String {
        guard enabled else { return route?.isRemote == true ? "Direct connection is off, so the relay is used" : "None" }
        guard let failure = snapshot.lastFailure else { return "None" }
        let words = Self.plainText(failure)
        return snapshot.phase == .waiting ? words : "Earlier: \(words)"
    }

    /// The reason codes in the owner's words.
    static func plainText(_ reason: StudioDirectReason) -> String {
        switch reason {
        case .localPort: return "The " + StudioDeviceWord.name + " couldn't open a network port."
        case .noCandidates: return "The " + StudioDeviceWord.name + " has no network address to offer."
        case .signalNoResponse: return "Your computer didn't answer through the relay."
        case .answerMissing: return "Your computer turned the direct connection down. It may be off or need an update."
        case .answerExpired: return "Your computer's reply was out of date. Check the date and time on both devices."
        case .answerFormat, .answerKeys, .answerVersion, .answerNonce, .answerCertificate, .answerCandidates, .answerTag:
            return "Your computer's reply couldn't be verified."
        case .noUsableCandidate: return "Your computer has no address this network can reach."
        case .quicTimeout: return "Your computer couldn't be reached directly in time. This network may block it."
        case .quicTLS: return "Your computer's identity didn't match. Pair again if this continues."
        case .quicFailed: return "The direct connection failed."
        case .quicClosed: return "The direct connection was closed."
        case .pathChange: return "The " + StudioDeviceWord.name + "'s network changed."
        case .streamFailures: return "Your computer stopped answering on the direct connection."
        }
    }

    static func name(_ family: StudioDirectCandidate.Family) -> String { family == .v6 ? "IPv6" : "IPv4" }

    /// "12 s", "4 min", "1 h 5 min".
    static func span(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        if total < 60 { return "\(total) s" }
        if total < 3600 { return "\(total / 60) min" }
        let minutes = (total % 3600) / 60
        return minutes == 0 ? "\(total / 3600) h" : "\(total / 3600) h \(minutes) min"
    }
    /// "240 ms", "1.4 s".
    static func milliseconds(_ value: Int) -> String {
        value < 1000 ? "\(max(0, value)) ms" : String(format: "%.1f s", Double(value) / 1000)
    }
}
