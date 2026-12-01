import SwiftUI

// Technical XCTest host only. Product presentation awaits the selected design.
@main struct StudioCoreTestHost: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                ProgressView()
                Text("Native engine verification")
                Text("This is the integration test container.").foregroundStyle(.secondary)
            }
        }
    }
}
