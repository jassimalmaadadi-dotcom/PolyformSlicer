import SwiftUI
import Combine

/// A target owns its original draft, including invalid raw text and per-nozzle
/// edits. It survives selection changes until accepted, reset or discarded.
@MainActor final class StudioScopedSettingsSession: ObservableObject {
    let target: StudioOwnSettingsTarget
    let generation: Int
    let projectID: UUID
    let draft = StudioSettingsDraft()
    var observation: AnyCancellable?
    var allowedKeys: Set<String> = []
    @Published var issue: String?

    init(target: StudioOwnSettingsTarget, generation: Int, projectID: UUID) {
        self.target = target; self.generation = generation; self.projectID = projectID
    }

    var identity: String { projectID.uuidString + "/\(generation)/" + target.id }
}

/// Reuses the actual Process form, not a second set of object-only controls.
/// The model retains its draft so Slice/Save can flush even an offscreen edit.
struct StudioScopedSettingsEditor: View {
    @ObservedObject var model: StudioModel
    let target: StudioOwnSettingsTarget
    @ObservedObject var presentation: StudioSettingsPresentation
    let onPageSelected: () -> Void
    @State private var session: StudioScopedSettingsSession?

    var body: some View {
        // An initially empty Group has no mounted child to run its task.
        // Keep a concrete host until the retained target draft is attached.
        VStack(alignment: .leading, spacing: 0) {
            if let session {
                StudioScopedSettingsForm(model: model, session: session, presentation: presentation,
                    onPageSelected: onPageSelected)
            } else {
                Color.clear.frame(height: 1).accessibilityHidden(true)
            }
        }
        .task(id: model.historyProjectID.uuidString + "/\(model.lane.generation)/" + target.id) {
            session = model.scopedSettingsSession(for: target)
        }
    }
}

private struct StudioScopedSettingsForm: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var session: StudioScopedSettingsSession
    @ObservedObject var presentation: StudioSettingsPresentation
    let onPageSelected: () -> Void

    var body: some View {
        if let issue = session.issue {
            Label(issue, systemImage: "exclamationmark.triangle")
                .studioFont(.footnote).foregroundStyle(StudioColor.warning)
                .padding(.horizontal, StudioSpace.sidebarInset)
                .accessibilityIdentifier("object.own.issue")
        } else {
            StudioSettingsPanel(model: model, draft: session.draft, presentation: presentation,
                embedded: true, scopedSession: session, onPageSelected: onPageSelected, close: {})
        }
    }
}
