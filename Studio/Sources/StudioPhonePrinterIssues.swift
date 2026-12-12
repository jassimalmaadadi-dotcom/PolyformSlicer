import CoreFoundation
import SwiftUI

enum StudioPhoneIssuePage: String, Identifiable {
    case alerts, hotends
    var id: String { rawValue }
}

/// Recovery never disappears with a folded card. The header button opens the existing
/// guarded error actions; it does not acknowledge or replay any printer command.
@MainActor enum StudioPhonePrinterIssue {
    /// Count the already filtered HMS notices. A standalone print error still needs a
    /// destination, but is not added again when the printer also reports HMS notices.
    static func count(noticeCount: Int, printError: Int?, dictionary: StudioHMSDictionary,
                      isCurrent: Bool) -> Int {
        guard isCurrent else { return 0 }
        if noticeCount > 0 { return noticeCount }
        return StudioPrinterErrorPresentation(printError: printError, dictionary: dictionary) == nil ? 0 : 1
    }

    static func message(device: StudioDeviceStore, noticeCount: Int) -> String? {
        if let snapshot = device.displaySnapshot,
           let error = StudioPrinterErrorPresentation(printError: snapshot.printError,
                dictionary: StudioHMSDictionary.forPrinter(serial: device.endpoint?.serial, model: snapshot.printerModel, product: snapshot.productName)) {
            return error.message
        }
        guard noticeCount > 0 else { return nil }
        return noticeCount == 1 ? "1 printer alert" : "\(noticeCount) printer alerts"
    }
}

/// Only the upstream job-and-error bound replies are eligible. IDs for
/// ignore, accept defects, dismiss, retry, silence and generic task controls
/// have different protocol meanings.
enum StudioPhoneAlertResponse: String, Identifiable {
    case resume, stop
    var id: Self { self }
    var title: String { self == .resume ? "Continue" : "Cancel print" }

    static func supported(by warning: StudioPrinterErrorPresentation, snapshot: StudioPrinterSnapshot) -> [Self] {
        guard case .text = warning.lookup, warning.level == .warning else { return [] }
        let actions = warning.actions
        let resolution: [StudioPrinterErrorAction] = [.resumeProblemSolved, .problemSolvedResume, .filamentLoadedResume]
        var result: [Self] = []
        if snapshot.state == "PAUSE", snapshot.jobAttribute.map({ $0 >= 0 }) == true,
           !snapshot.resumeBlockedOnPrinter, let notices = snapshot.reportTree["hms"]?.array,
           notices.count == snapshot.hms.count,
           snapshot.hms.allSatisfy({ [.common, .info].contains($0.severity) }),
           !snapshot.firmwareUpgradeState.isUpdating, !snapshot.firmwareUpgradeState.forceUpgrade,
           !snapshot.firmwareUpgradeState.consistencyRequest,
           resolution.contains(where: actions.contains) { result.append(.resume) }
        if actions.contains(.stopPrinting) { result.append(.stop) }
        return result
    }

    func acknowledges(_ reply: [String: Any], binding: StudioPhoneAlertBinding) -> Bool {
        guard reply["command"] as? String == rawValue,
              (reply["result"] as? String)?.lowercased() == "success" else { return false }
        // These optional echo fields can be JSON strings or integer numbers.
        // A boolean or floating-point value cannot identify a job or an error.
        func wireInteger(_ raw: Any) -> String? {
            if let text = raw as? String { return text }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
            return number.stringValue
        }
        for key in ["err_code", "errno"] {
            if let raw = reply[key], wireInteger(raw) != "0" { return false }
        }
        if let raw = reply["job_id"], wireInteger(raw) != binding.jobID { return false }
        if let raw = reply["err"], wireInteger(raw) != String(binding.error) { return false }
        return true
    }
}

struct StudioPhoneAlertBinding: Equatable {
    let session: UUID
    let task: String
    let jobID: String
    let error: Int
    let occurrence: UUID
}

struct StudioPhoneAlertEvidence {
    let binding: StudioPhoneAlertBinding
    let receivedUptime: TimeInterval
    let state: String
    let jobAttribute: Int?
    let hms: [StudioPrinterHMS]
}

struct StudioPhoneAlertAuthorization {
    let binding: StudioPhoneAlertBinding
    let response: StudioPhoneAlertResponse
    let after: TimeInterval
    let isSelected: @MainActor () -> Bool
}

/// Reserve the same header space at zero and across counts. Opening or closing details
/// never marks an alert seen or acknowledges a printer command.
struct StudioPhonePrinterAlertButton: View {
    let count: Int
    let review: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ZStack {
            badge("99+")
                .hidden()
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
        .overlay {
            if count > 0 {
                Button(action: review) {
                    badge(count > 99 ? "99+" : "\(count)")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(count == 1 ? "1 printer alert" : "\(count) printer alerts")
                .accessibilityHint("Review printer alerts")
                .accessibilityIdentifier("phone.printer.issue.review")
            }
        }
        .studioErased()
    }

    private func badge(_ value: String) -> some View {
        HStack(spacing: StudioSpace.x4) {
            Image(systemName: "exclamationmark.triangle.fill")
            ZStack {
                Text("99+").hidden()
                Text(value)
            }
        }
        .studioFont(.footnote, weight: .semibold, monospacedDigits: true)
        .foregroundStyle(StudioColor.modified)
        .padding(.horizontal, StudioSpace.x8).padding(.vertical, StudioSpace.x4)
        .background {
            Capsule().fill(StudioColor.modified.opacity(0.12))
                .overlay { Capsule().strokeBorder(StudioColor.modified.opacity(0.35)) }
                .frame(height: dynamicTypeSize.isAccessibilitySize ? nil : 30)
        }
        .fixedSize()
        .frame(minWidth: 45, minHeight: 45)
    }
}

/// Phone destinations for the printer's recovery buttons. Shared iPad pages keep
/// their original presentation and all command confirmations and admission checks.
struct StudioPhonePrinterIssueSheet: View {
    @ObservedObject var device: StudioDeviceStore
    let page: StudioPhoneIssuePage
    let isSelected: @MainActor () -> Bool
    let open: (StudioPrinterErrorAction.Effect) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                content.padding(StudioSpace.x16)
            }
            .background(StudioColor.window)
            .navigationTitle(page == .hotends ? "Hotends" : "Printer alerts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("phone.printer.issue.close")
                }
            }
        }
        .studioNoticeBar(presented: true)
        .accessibilityIdentifier("phone.printer.issue.sheet")
        .studioErased()
    }

    @ViewBuilder private var content: some View {
        if page == .hotends, let snapshot = device.snapshot, device.statusIsFresh {
            StudioHotendsPage(device: device, snapshot: snapshot).studioErased()
        } else {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                Text(device.endpoint?.displayName ?? "Selected printer").studioFont(.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                if let report = device.displaySnapshot, StudioDevicePresentation.isActiveJob(report) {
                    let reportedName = StudioDevicePresentation.jobDisplayTitle(report, isCurrent: device.statusIsFresh)
                    let filename = report.gcodeFile.map { URL(fileURLWithPath: $0).lastPathComponent }
                    Text((device.statusIsFresh ? "Print · " : "Last reported print · ") +
                         (reportedName == "Print name not reported" ? filename ?? reportedName : reportedName))
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("phone.alert.job")
                }
                if device.statusIsFresh {
                    StudioPhoneWarningCard(device: device, isSelected: isSelected, open: open).studioErased()
                } else if device.displaySnapshot != nil {
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("Last reported").studioFont(.sectionTitle)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("phone.printer.issue.lastReported")
                        Text("Connect to the printer for current alerts.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        if let message = StudioPhonePrinterIssue.message(device: device, noticeCount: 0) {
                            Text(message).studioFont(.body)
                                .accessibilityIdentifier("device.lastReport.alert")
                        }
                    }
                }
                StudioAssistantPage(device: device,
                                    displayOnlySnapshot: device.statusIsFresh ? nil : device.displaySnapshot,
                                    compact: true).studioErased()
            }
            .studioErased()
        }
    }
}

/// Separate from the desktop-style error dialog: dismissing the phone sheet
/// is local UI only. HMS-only notices have no response correlation.
private struct StudioPhoneWarningCard: View {
    @ObservedObject var device: StudioDeviceStore
    let isSelected: @MainActor () -> Bool
    let open: (StudioPrinterErrorAction.Effect) -> Void
    struct Choice: Identifiable {
        let binding: StudioPhoneAlertBinding
        let response: StudioPhoneAlertResponse
        let message: String
        var id: UUID { binding.occurrence }
    }
    @State private var choice: Choice?
    @State private var operation: Task<Void, Never>?
    @State private var feedback: String?
    @State private var feedbackBinding: StudioPhoneAlertBinding?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let snapshot = device.snapshot,
               let model = StudioPrinterErrorPresentation(printError: snapshot.printError,
                    dictionary: StudioHMSDictionary.forPrinter(serial: device.endpoint?.serial, model: snapshot.printerModel, product: snapshot.productName)) {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    Label(model.level.title + " · " + model.display, systemImage: "exclamationmark.triangle")
                        .studioFont(.sectionTitle).accessibilityIdentifier("errors.code")
                    Text(model.message).studioFont(.body)
                    if let hint = model.hint {
                        Text(hint).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        StudioCopyPrinterCode(code: model.display)
                    }
                    if model.actions.contains(.viewLiveview) {
                        Button("Show camera") { open(.liveView) }.buttonStyle(.bordered)
                            .accessibilityIdentifier("errors.showCamera")
                    }
                    if model.actions.contains(.okRack), snapshot.nozzlesReported {
                        Button("Show hotends") { open(.hotendRack) }.buttonStyle(.bordered)
                    }
                    if case .text = model.lookup, let evidence = device.currentPhoneAlert, evidence.binding.error == model.code,
                       !device.phoneAlertResponses.isEmpty {
                        ForEach(device.phoneAlertResponses) { response in
                            Button(response.title, role: response == .stop ? .destructive : nil) {
                                choice = Choice(binding: evidence.binding, response: response, message: model.message)
                            }
                            .buttonStyle(.bordered)
                            .frame(minHeight: 44)
                            .disabled(operation != nil || device.lastPhoneAlertAttempt == evidence.binding.occurrence)
                            .accessibilityIdentifier("phone.alert." + response.rawValue)
                        }
                        if operation == nil, feedback == nil, device.lastPhoneAlertAttempt == evidence.binding.occurrence {
                            Text("A response was already submitted. Check the printer’s screen.").studioFont(.footnote)
                        }
                    } else {
                        Text("Check the printer’s screen to respond.").studioFont(.footnote)
                            .foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("phone.alert.readOnly")
                    }
                }
                .accessibilityElement(children: .contain).accessibilityIdentifier("errors.banner")
            }
            if let feedback, let binding = feedbackBinding, device.activitySessionID == binding.session,
               device.currentPhoneAlert.map({ $0.binding == binding }) ?? true,
               device.currentTaskIdentity.map({ $0.fingerprint == binding.task }) ?? true {
                Text(feedback).studioFont(.footnote).accessibilityIdentifier("phone.alert.result")
            }
        }
        .onAppear { device.refreshInventoryForSync() }
        .onDisappear { choice = nil; operation?.cancel() }
        .alert(item: $choice) { selected in
            Alert(title: Text(selected.response == .resume ? "Continue this print?" : "Cancel this print?"),
                  message: Text(selected.message + "\n\n" + (selected.response == .resume ?
                    "Confirm you checked the printer and resolved this warning." : "The printer will stop this job.")),
                  primaryButton: selected.response == .stop ?
                    .destructive(Text("Cancel print")) { respond(selected) } :
                    .default(Text("Problem resolved. Continue")) { respond(selected) },
                  secondaryButton: .cancel(Text("Go back")))
        }
    }

    private func respond(_ choice: Choice) {
        guard operation == nil else { return }
        feedbackBinding = choice.binding
        feedback = "Checking the current print and waiting for the printer’s reply…"
        operation = Task {
            defer { operation = nil }
            do {
                try await device.respondToPhoneAlert(choice.response, for: choice.binding, isSelected: isSelected)
                guard !Task.isCancelled, isSelected() else { return }
                feedback = "Printer acknowledged the response. Check the reported print status."
            } catch {
                guard !Task.isCancelled, isSelected() else { return }
                if let command = error as? StudioFilamentCommandError, case .refused = command {
                    feedback = "The printer rejected this response. Check its screen for the current warning."
                } else {
                    feedback = error.localizedDescription
                }
            }
        }
    }
}
