import SwiftUI

/// Objects always belong to the authenticated current project. The Prepare
/// document is intentionally not an input. Production stays unavailable until
/// a qualified current-project file transport is installed on the DeviceStore.
struct StudioSkipObjectsSheet: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject private var store: StudioSkipObjectsStore
    @Environment(\.dismiss) private var dismiss
    @State private var pending: StudioSkipObjectsReview?
    @State private var confirmationShown = false

    init(device: StudioDeviceStore) {
        self.device = device; self.store = device.skipObjects
    }
    private var current: StudioSkipObjectsContext? { device.skipObjectsContext }
    private var reviewIssue: String? {
        guard device.controlCommandInFlight == nil else { return "Another printer control is still waiting for a reply." }
        do { _ = try store.review(current: current); return nil }
        catch { return error.localizedDescription }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    Text("Skip a failed object and keep the other objects printing. This cannot be undone.")
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    if store.loading { ProgressView("Reading the current print's objects…") }
                    if let catalog = store.catalog {
                        Text("Current print · Plate \(catalog.plate)").studioFont(.sectionHeader)
                        Text("Select by name from the printer's current file. A visual object map is not available yet.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        ForEach(catalog.objects) { object in
                            let skipped = current?.skipped.contains(object.id) == true
                            Toggle(isOn: Binding(get: { skipped || store.selection.contains(object.id) }, set: { selected in
                                if selected { store.selection.insert(object.id) } else { store.selection.remove(object.id) }
                            })) {
                                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                    Text(object.name).studioFont(.bodyStrong)
                                    Text("Object \(object.id)" + (skipped ? " · Skipped" : ""))
                                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                }
                            }
                            .disabled(skipped || store.sending || current?.binding != store.context?.binding)
                            .accessibilityIdentifier("skipObjects.object.\(object.id)")
                        }
                        Button("Skip selected objects…", role: .destructive) {
                            guard let review = try? store.review(current: current) else { return }
                            pending = review; confirmationShown = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(reviewIssue != nil || store.sending)
                        .accessibilityIdentifier("skipObjects.review")
                        if let reviewIssue {
                            Text(reviewIssue).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                .accessibilityIdentifier("skipObjects.reason")
                        }
                    }
                    if let message = store.message {
                        Text(message).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("skipObjects.status")
                    }
                    Button("Refresh current objects") {
                        if let task = device.currentTaskIdentity { device.refreshTaskStatus(after: task) }
                        Task { await load() }
                    }
                    .disabled(store.loading || store.sending)
                    .accessibilityIdentifier("skipObjects.refresh")
                }
                .padding(StudioSpace.x20)
            }
            .navigationTitle("Skip objects")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .confirmationDialog("Skip selected objects?", isPresented: $confirmationShown, titleVisibility: .visible) {
                if let pending {
                    Button("Skip \(pending.ids.count) object\(pending.ids.count == 1 ? "" : "s")", role: .destructive) {
                        Task { @MainActor in
                            await store.send(pending, current: { device.skipObjectsContext }) { fields in
                                _ = try await device.sendControlCommand(fields)
                            }
                            self.pending = nil
                        }
                    }
                }
                Button("Keep printing", role: .cancel) { pending = nil }
            } message: {
                Text(pending?.confirmation ?? "Review the current job before skipping.")
            }
        }
        .presentationBackground(StudioColor.surface)
        .task { await load() }
        .onChange(of: device.skipObjectsObservation) { _, _ in
            if let current = device.skipObjectsContext { store.reconcile(current) }
            if pending?.binding != device.skipObjectsContext?.binding { pending = nil; confirmationShown = false }
        }
        .onChange(of: device.phase) { _, phase in
            if phase != .connected { pending = nil; confirmationShown = false; store.close() }
        }
        .onDisappear { pending = nil; store.close() }
    }
    private func load() async {
        await store.load(current: { device.skipObjectsContext }, factory: device.currentProjectTransportFactory)
    }
}
