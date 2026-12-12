import SwiftUI
import UIKit

enum StudioSupportEmail: String, CaseIterable {
    case feedback = "Polyform Slicer feedback"
    case bug = "Polyform Slicer bug report"

    static let address = "info@polyform.qa"

    var draft: URL { draft(details: nil) }

    func draft(details: StudioSupportDetails?) -> URL {
        var mail = URLComponents()
        mail.scheme = "mailto"
        mail.path = Self.address
        mail.queryItems = [URLQueryItem(name: "subject", value: rawValue)]
        if self == .bug, let details {
            mail.queryItems?.append(URLQueryItem(name: "body", value: details.preview))
        }
        return mail.url!
    }
}

/// A draft can contain only these public choices. No project, file, printer
/// name, serial, network values, account data or logs are accepted.
struct StudioSupportDetails {
    static let models = StudioPrinterIdentityPolicy.products.union(StudioRackPrinter.allCases.map(\.model)).sorted()
    static let routes = ["Offline", "USB", "Direct LAN", "Local Companion", "Non-local Companion"]
    static let steps = ["Setup", "Import", "Prepare", "Slice", "Preview", "Save", "Upload", "Start print", "Monitor", "Camera"]
    let phone: Bool
    var model = ""
    var route = ""
    var step = ""
    var code: Int?

    var preview: String {
        var lines = [phone ? "iPhone" : "iPad", StudioBuildInfo.label]
        if Self.models.contains(model) { lines.append("Printer · " + model) }
        if Self.routes.contains(route) { lines.append("Connection · " + route) }
        if Self.steps.contains(step) { lines.append("Step · " + step) }
        if let code, code <= Int(Int32.max), StudioPrinterErrorCode.isActive(code) {
            lines.append("Printer code · " + StudioPrinterErrorCode.display(code))
        }
        return lines.joined(separator: "\n")
    }
}

struct StudioFeedbackSection: View {
    @Environment(\.openURL) private var openURL
    @State private var mailUnavailable = false
    @State private var copied = false
    @State private var includeDetails = false
    @State private var details = StudioSupportDetails(phone: StudioPhoneLaunch.isPhone)
    var printerCode: Int? = nil

    private func choice(_ title: String, _ options: [String], selection: Binding<String>) -> some View {
        Picker(title, selection: selection) {
            Text("Omit").tag("")
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
        .pickerStyle(.menu)
    }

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
            Toggle("Include details in bug report", isOn: $includeDetails)
                .accessibilityIdentifier("support.includeDetails")
                .onChange(of: includeDetails) { _, include in
                    if !include { details = StudioSupportDetails(phone: StudioPhoneLaunch.isPhone) }
                }
            if includeDetails {
                choice("Printer model", StudioSupportDetails.models, selection: $details.model)
                choice("Connection", StudioSupportDetails.routes, selection: $details.route)
                choice("Step", StudioSupportDetails.steps, selection: $details.step)
                if let code = details.code ?? printerCode, StudioPrinterErrorCode.isActive(code) {
                    Toggle("Include printer code " + StudioPrinterErrorCode.display(code),
                           isOn: Binding(get: { details.code != nil }, set: { details.code = $0 ? code : nil }))
                }
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    Text("Bug report preview").studioFont(.rowLabel)
                    Text(details.preview).studioFont(.footnote).textSelection(.enabled)
                        .accessibilityIdentifier("support.preview")
                    Text("Review these details, then tap Report a Bug to open a draft. No logs or files are attached.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
            }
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
            openURL(email.draft(details: includeDetails ? details : nil)) { opened in mailUnavailable = !opened }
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
