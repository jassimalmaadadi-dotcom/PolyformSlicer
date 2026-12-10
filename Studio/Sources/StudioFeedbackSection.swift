import SwiftUI
import UIKit

enum StudioSupportEmail: String, CaseIterable {
    case feedback = "Polyform Slicer feedback"
    case bug = "Polyform Slicer bug report"

    static let address = "info@polyform.qa"

    var draft: URL {
        var mail = URLComponents()
        mail.scheme = "mailto"
        mail.path = Self.address
        mail.queryItems = [URLQueryItem(name: "subject", value: rawValue)]
        return mail.url!
    }
}

struct StudioFeedbackSection: View {
    @Environment(\.openURL) private var openURL
    @State private var mailUnavailable = false
    @State private var copied = false

    var body: some View {
        Section {
            draftButton("Give Feedback", icon: "bubble.left.and.bubble.right", email: .feedback)
            draftButton("Report a Bug", icon: "ladybug", email: .bug)
            Button {
                UIPasteboard.general.string = StudioSupportEmail.address
                copied = true
            } label: {
                HStack {
                    Text(StudioSupportEmail.address)
                    Spacer()
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
            }
            .accessibilityLabel("Copy support email address")
            .accessibilityValue(copied ? "Copied" : StudioSupportEmail.address)
            .accessibilityIdentifier("support.copyEmail")
        } header: {
            StudioFormHeader("Support")
        } footer: {
            Text(mailUnavailable
                 ? "Email could not open. Copy the address above to use another mail app."
                 : "Opens an email draft. You choose what to include and when to send it.")
        }
    }

    private func draftButton(_ title: String, icon: String, email: StudioSupportEmail) -> some View {
        Button {
            mailUnavailable = false
            openURL(email.draft) { opened in mailUnavailable = !opened }
        } label: {
            Label(title, systemImage: icon)
        }
        .accessibilityIdentifier(email == .feedback ? "support.feedback" : "support.bug")
    }
}

extension View {
    @ViewBuilder
    func studioSupportURLFixture(_ identifier: String) -> some View {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        if case .fixture = StudioUISessionAdmission.decide(environment: environment),
           let mode = environment["STUDIO_UI_TEST_SUPPORT_URL"],
           mode == "handled" || mode == "unavailable" {
            modifier(StudioSupportURLFixture(identifier: identifier, available: mode == "handled"))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if targetEnvironment(simulator)
private struct StudioSupportURLFixture: ViewModifier {
    let identifier: String
    let available: Bool
    @State private var attemptedURL: URL?

    func body(content: Content) -> some View {
        // A Form or a containing accessibility identifier can absorb a safe-area inset.
        // Keep the capture receipt outside the form's accessibility hierarchy.
        VStack(spacing: 0) {
            content.environment(\.openURL, OpenURLAction { url in
                attemptedURL = url
                return available ? .handled : .discarded
            })
            Text("Local URL capture")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Local URL capture")
                .accessibilityValue(attemptedURL?.absoluteString ?? "Ready")
                .accessibilityIdentifier(identifier)
        }
    }
}
#endif
