import UIKit

/// VoiceOver announcements for results that appear away from the focus
/// (docs/specs/accessibility.md 3.1): slicing finished or failed, errors.
/// The same text within a second is said once; nothing is posted unless
/// VoiceOver or Switch Control is running.
@MainActor final class StudioAnnouncer {
    static let shared = StudioAnnouncer()

    /// Replaced in tests to capture what would be said.
    var post: (String, Bool) -> Void = { text, important in
        guard UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning else { return }
        let spoken = NSAttributedString(string: text, attributes: [
            .accessibilitySpeechAnnouncementPriority: important ? UIAccessibilityPriority.high : UIAccessibilityPriority.default,
        ])
        UIAccessibility.post(notification: .announcement, argument: spoken)
    }
    private var last: (text: String, at: Date)?

    func announce(_ text: String, important: Bool = false, now: Date = Date()) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let last, last.text == text, now.timeIntervalSince(last.at) < 1 { return }
        last = (text, now)
        post(text, important)
    }
}
