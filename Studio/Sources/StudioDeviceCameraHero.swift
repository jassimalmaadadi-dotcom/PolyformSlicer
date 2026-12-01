import Combine
import SwiftUI

enum StudioDeviceCameraLifetime {
    /// Presenting an existing camera stream is not leaving Device. A real
    /// workspace exit still stops it, including an exit behind that cover.
    static func shouldStopOnDisappear(presentingFullScreen: Bool, workspaceActive: Bool) -> Bool {
        !presentingFullScreen || !workspaceActive
    }
}

/// The controller does not forward its nested camera's objectWillChange.
/// Keep the surface's phase observation beside the players that publish it.
/// Only live/not live is observed: each frame (`image`) would otherwise
/// rebuild the hero and its print card. The camera views observe their own players.
struct StudioDeviceCameraPhase<Content: View>: View {
    let companion: StudioCameraStore
    let direct: StudioLANCameraPlayer
    @ViewBuilder var content: (Bool) -> Content
    @State private var companionLive: Bool
    @State private var directLive: Bool

    init(companion: StudioCameraStore, direct: StudioLANCameraPlayer, @ViewBuilder content: @escaping (Bool) -> Content) {
        self.companion = companion; self.direct = direct; self.content = content
        _companionLive = State(initialValue: companion.phase == .live)
        _directLive = State(initialValue: direct.phase == .live)
    }

    var body: some View {
        content(companionLive || directLive)
            .onReceive(companion.$phase.map { $0 == .live }.removeDuplicates()) { companionLive = $0 }
            .onReceive(direct.$phase.map { $0 == .live }.removeDuplicates()) { directLive = $0 }
    }
}

/// A single camera surface. Camera views retain ownership of their lifecycle;
/// this container only places the reported job above their image.
struct StudioDeviceCameraHero<Camera: View, Summary: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    /// True while a picture is showing. The dark scrim and dark text only
    /// belong over video; without it the card follows light/dark mode.
    var showsVideo = true
    @ViewBuilder var camera: () -> Camera
    @ViewBuilder var summary: () -> Summary

    var body: some View {
        VStack(spacing: 0) {
            // Keep the live picture clear; its job summary has its own surface.
            camera()
            summarySurface()
        }
        .background(StudioColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.camera.hero")
    }

    private func summarySurface() -> some View {
        summary().padding(StudioSpace.x16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.surface)
            .overlay(alignment: .top) {
                Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
            }
            .environment(\.colorScheme, colorScheme)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.camera.summary")
            .accessibilityValue(showsVideo ? "Live camera" : "Camera off")
    }
}
