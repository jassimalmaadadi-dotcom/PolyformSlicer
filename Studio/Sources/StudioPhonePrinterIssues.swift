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
                dictionary: StudioHMSDictionary.forPrinter(serial: device.endpoint?.serial, model: snapshot.printerModel)) {
            return error.message
        }
        guard noticeCount > 0 else { return nil }
        return noticeCount == 1 ? "1 printer alert" : "\(noticeCount) printer alerts"
    }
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
                if device.statusIsFresh {
                    StudioPrinterErrorBanner(device: device, filamentCardShown: false,
                                             assistantShown: true, open: open).studioErased()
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
