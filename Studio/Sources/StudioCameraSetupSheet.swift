import SwiftUI

enum StudioCameraSetupAction: Equatable { case view, check, connection }

/// Whether the camera needs the owner's setup step. The camera rides on the
/// printer connection: once the printer is connected on any route (home
/// network, or away through the paired relay or direct link) and reports its
/// camera, the camera plays over that same route. While that connection is
/// still coming up there is one status line, not a separate setup. Setup is
/// offered only when there is nothing to connect through. Pure.
enum StudioCameraReadiness: Equatable {
    /// A camera route exists (the Mac's shared camera, or the printer's own).
    case ready
    /// The saved printer is connecting (or reconnecting): wait for it.
    case waitingForPrinter
    /// No route: no saved printer, a failed or idle connection, or a connected
    /// printer without a usable camera address (for example LAN live view off).
    case needsSetup

    static func evaluate(route: StudioCameraRoute, printerPhase: StudioDeviceStore.Phase, hasSavedPrinter: Bool) -> Self {
        if route != .unavailable { return .ready }
        guard hasSavedPrinter else { return .needsSetup }
        switch printerPhase {
        case .connecting, .authenticating, .awaitingStatus, .reconnecting, .stale: return .waitingForPrinter
        case .connected, .disconnected, .suspended, .failed: return .needsSetup
        }
    }
}

/// Selecting guidance has no side effects. Only an explicit button tap dispatches an intent.
enum StudioCameraSetupNext: Equatable {
    case view, check, connect, pair

    static func select(cameraReady: Bool, canCheck: Bool, hasSavedConnection: Bool) -> Self {
        if cameraReady { return .view }
        if canCheck { return .check }
        return hasSavedConnection ? .connect : .pair
    }

    func perform(request: (StudioCameraSetupAction) -> Void, connections: () -> Void) {
        switch self {
        case .view: request(.view)
        case .check: request(.check)
        case .connect, .pair: connections()
        }
    }
}

struct StudioCameraSetupSheet: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let request: (StudioCameraSetupAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showsConnections = false

    /// The one-time access check runs on the home network only.
    private var canCheck: Bool { device.localPrintAccess() != nil }
    private var next: StudioCameraSetupNext {
        if device.setupRecoveryRequired || controller.setupRecoveryRequired { return .connect }
        // The printer's own camera is ready on whichever route the printer
        // session uses, home or away (cameraAccess, not the LAN-only access).
        let localReady = StudioDeviceUIFixture.activeName == nil && device.cameraAccess().map {
            StudioCameraAccessCheck.cameraURL(device.snapshot, host: $0.host) != nil
        } == true
        return .select(cameraReady: controller.cameraAvailable || localReady, canCheck: canCheck,
                       hasSavedConnection: device.endpoint != nil || controller.configuration != nil)
    }
    private var copy: (heading: String, detail: String, action: String) {
        switch next {
        case .view: return ("Ready to view", "The camera uses your current printer connection.", "View camera")
        case .check: return ("Check camera access", "Use your saved printer connection for one camera access check.", "Check camera access")
        case .connect:
            return StudioPhoneLaunch.isPhone
                ? ("Connect to your printer", "Open Connection to restore camera access.", "Connection")
                : ("Not ready yet", "Open Connection to see what needs attention.", "Connection")
        case .pair:
            return StudioPhoneLaunch.isPhone
                ? ("Set up camera access", "Set up your printer on Wi-Fi or pair with Polyform Slicer Companion for non-local viewing.", "Connection")
                : ("Connect your computer", "Open Polyform Slicer Companion on your computer. Use its existing six-digit pairing code to connect your iPad.", "Connect a computer")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(alignment: .top, spacing: StudioSpace.x12) {
                        Image(systemName: "video")
                            .studioFont(.sectionTitle)
                            .foregroundStyle(StudioColor.accent)
                            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                            .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.tile))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: StudioSpace.x8) {
                            Text(copy.heading).studioFont(.sectionTitle)
                            Text(copy.detail).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("camera.setup.readiness")
                        }
                    }.padding(.vertical, StudioSpace.x8)
                }.studioFormRow()
                if next != .view {
                    Section {
                        Text("Turn on LAN-only Liveview on the printer and close other camera viewers. For a non-local connection, keep Polyform Slicer Companion running on your computer.")
                            .studioFont(.body).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("camera.setup.beforeViewing")
                    } header: { StudioFormHeader("Before viewing") }.studioFormRow()
                }
                if (next == .view || next == .check) && (StudioPhoneLaunch.isPhone || (canCheck && next != .check)) {
                    Section {
                        DisclosureGroup("Advanced") {
                            if StudioPhoneLaunch.isPhone {
                                Button("Connection") { showsConnections = true }.frame(minHeight: StudioSize.minimumTarget)
                            }
                            if canCheck, next != .check {
                                Button("Check camera access once") { request(.check) }
                                    .frame(minHeight: StudioSize.minimumTarget)
                                    .accessibilityIdentifier("camera.setup.check")
                            }
                        }.accessibilityIdentifier("camera.setup.advanced")
                    }.studioFormRow()
                }
            }
            .studioFormSheet().tint(StudioColor.textPrimary)
            .navigationTitle("Camera").navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("camera.setup.sheet")
            // An information sheet: Done on the right, Esc closes it too.
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityIdentifier("camera.setup.done")
            } }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button { next.perform(request: request, connections: {
                    if StudioPhoneLaunch.isPhone { showsConnections = true } else { request(.connection) }
                }) } label: {
                    Text(copy.action).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true)).accessibilityIdentifier("camera.setup.primary")
                .frame(maxWidth: .infinity)
                .padding(StudioSpace.x16).background(StudioColor.surface)
            }
            .sheet(isPresented: $showsConnections) { StudioConnectionSheet(device: device, controller: controller) }
        }
        .frame(idealWidth: 640, idealHeight: dynamicTypeSize.isAccessibilitySize ? 600 : 430)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
    }
}
