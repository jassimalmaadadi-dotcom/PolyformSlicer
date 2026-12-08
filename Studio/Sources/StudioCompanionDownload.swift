import SwiftUI
import UIKit

/// The permanent landing page selects the official installer for the user's computer.
enum StudioCompanionDownload {
    static let url = URL(string: "https://polyform.qa/slicer")!
}

struct StudioCompanionDownloadLink: View {
    var body: some View {
        NavigationLink {
            StudioCompanionDownloadPage()
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Get Polyform Slicer Companion").font(.body.weight(.semibold))
                    Text("For Mac or Windows").font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                }
            } icon: {
                Image(systemName: "arrow.down.circle").foregroundStyle(StudioColor.accentText)
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("companion.download.entry")
    }
}

private struct StudioCompanionDownloadPage: View {
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                Link(destination: StudioCompanionDownload.url) {
                    Label("Open download page", systemImage: "arrow.up.right.square")
                }.accessibilityIdentifier("companion.download.open")
                Text(StudioCompanionDownload.url.absoluteString)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("companion.download.url")
            } header: {
                StudioFormHeader("Install on your computer")
            } footer: {
                Text("Download Companion on the Mac or Windows PC that will stay with your printer.")
            }
            Section {
                ShareLink(item: StudioCompanionDownload.url) {
                    Label("Share download link", systemImage: "square.and.arrow.up")
                }.accessibilityIdentifier("companion.download.share")
                Button {
                    UIPasteboard.general.url = StudioCompanionDownload.url
                    copied = true
                } label: {
                    Label(copied ? "Link copied" : "Copy download link", systemImage: copied ? "checkmark" : "doc.on.doc")
                }.accessibilityIdentifier("companion.download.copy")
            } header: {
                StudioFormHeader("Send to your computer")
            }
        }
        .studioFormRow().studioFormSheet()
        .studioSupportURLFixture("companion.download.testURL")
        .navigationTitle("Get Companion").navigationBarTitleDisplayMode(.inline)
    }
}
