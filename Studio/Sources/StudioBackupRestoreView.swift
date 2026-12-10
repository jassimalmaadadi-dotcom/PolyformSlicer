import SwiftUI
import UniformTypeIdentifiers

struct StudioBackupRestoreView: View {
    @ObservedObject var model: StudioModel
    @State private var choosing = false
    @State private var checking = false
    @State private var restoring = false
    @State private var plan: StudioBackupRestore.Plan?
    @State private var task: Task<Void, Never>?
    @State private var problem: String?
    @State private var completed: StudioBackupRestore.Result?

    var body: some View {
        Form {
            Section {
                Text("Choose the complete Studio Backup folder. Polyform Slicer checks its files before restoring projects and saved versions.")
                    .foregroundStyle(StudioColor.textSecondary)
                Button("Choose backup folder…") { choosing = true }
                    .disabled(checking || restoring)
                    .accessibilityIdentifier("backup.restore.choose")
                if checking {
                    ProgressView("Checking backup…")
                    Button("Cancel", role: .cancel) { task?.cancel() }
                }
            }
            if let plan {
                Section {
                    LabeledContent("Projects", value: String(plan.projects))
                    LabeledContent("Saved versions", value: String(plan.versions))
                    if plan.deletedProjects > 0 {
                        LabeledContent("Recently deleted", value: String(plan.deletedProjects))
                    }
                    ForEach(Array(plan.titles.prefix(5).enumerated()), id: \.offset) { _, title in Text(title) }
                    if plan.titles.count > 5 { Text("And \(plan.titles.count - 5) more projects") }
                    Text("Projects are restored as separate copies. Existing projects and the open project's Undo history are kept. Previously deleted projects remain in Recently deleted.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    Button("Restore copies") { restore(plan) }
                        .disabled(restoring || model.busy)
                        .accessibilityIdentifier("backup.restore.confirm")
                    if restoring { ProgressView("Restoring projects…") }
                } header: { StudioFormHeader("Review backup") }
            }
            if let completed {
                Section {
                    Label("Restore complete", systemImage: "checkmark.circle")
                    Text("\(completed.projects) projects and \(completed.versions) saved versions restored. Find the projects on Home.")
                        .accessibilityIdentifier("backup.restore.complete")
                    if completed.deletedProjects > 0 {
                        Text("\(completed.deletedProjects) projects are in Recently deleted.")
                    }
                }
            }
            if let problem { Section { Text(problem).foregroundStyle(StudioColor.warning).accessibilityIdentifier("backup.restore.error") } }
        }
        .studioFormRow().studioFormSheet()
        .navigationTitle("Restore backup")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(restoring)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): inspect(url)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription }
            }
        }
        .onDisappear {
            guard !restoring else { return }
            task?.cancel()
            if let plan { Task { await model.discardBackupRestore(plan) } }
        }
    }
    private func inspect(_ url: URL) {
        task?.cancel()
        let previous = plan
        plan = nil; completed = nil; problem = nil; checking = true
        task = Task {
            if let previous { await model.discardBackupRestore(previous) }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() }; checking = false }
            let prepared = await model.prepareBackupRestore(from: url)
            guard !Task.isCancelled else {
                if let prepared { await model.discardBackupRestore(prepared) }
                return
            }
            if let prepared { plan = prepared }
            else { problem = model.error ?? "The backup could not be checked. Choose the complete backup folder and try again." }
        }
    }
    private func restore(_ reviewed: StudioBackupRestore.Plan) {
        guard !checking, !restoring else { return }
        restoring = true; problem = nil
        task = Task {
            defer { restoring = false }
            if let result = await model.restoreBackup(reviewed) { completed = result; plan = nil }
            else { problem = model.error ?? "The restore could not finish. Existing projects have been kept." }
        }
    }
}
