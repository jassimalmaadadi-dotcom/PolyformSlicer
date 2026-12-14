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

struct StudioCompanionDownloadPage: View {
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
            Section {
                Text("Finish any prints or transfers and use the same computer account to keep your settings and pairings.")
                Text("Mac · Quit the original window and leave the app in place. Open the numbered copy alongside it in Applications and choose Install Update. Cancel if Finder asks to replace the original.")
                    .accessibilityIdentifier("companion.download.mac")
                Text("Windows · Stop and exit Companion, then run Companion Setup without uninstalling. Automatic updates require Setup on Windows x64. Portable copies can switch to Setup under the same account.")
                    .accessibilityIdentifier("companion.download.windows")
            } header: {
                StudioFormHeader("Upgrading Companion")
            }
        }
        .studioFormRow().studioFormSheet()
        .studioSupportURLFixture("companion.download.testURL")
        .navigationTitle("Get Companion").navigationBarTitleDisplayMode(.inline)
    }
}
