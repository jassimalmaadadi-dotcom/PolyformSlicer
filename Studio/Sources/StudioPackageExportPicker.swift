import Foundation
import Darwin
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Saves an independent copy under Files > On My iPad > Polyform Slicer > Exports.
/// Publish only after the complete copy exists and never replace an older export.
enum StudioLocalFilesExport {
    /// The editor and the final write enforce the same rules.
    nonisolated static func nameProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a file name." }
        if trimmed != name { return "Remove spaces at the start or end of the file name." }
        if name.hasPrefix(".") { return "Start the file name with a character other than a dot." }
        if name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) != nil {
            return "Remove slashes, colons or control characters from the file name."
        }
        if name.decomposedStringWithCanonicalMapping.utf8.count > 228 { return "Use a shorter file name." }
        return nil
    }

    nonisolated static func save(_ source: URL, named name: String, to directory: URL) throws -> URL {
        let required = source.lastPathComponent.lowercased().hasSuffix(".gcode.3mf") ? "gcode.3mf" : source.pathExtension
        guard nameProblem(name) == nil else { throw CocoaError(.fileWriteInvalidFileName) }
        let filename = required.isEmpty || name.lowercased().hasSuffix("." + required.lowercased()) ? name : name + "." + required
        var failure: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: directory, options: .forMerging, error: &failure) { folder in
            result = Result { try publish(source, filename: filename, directory: folder) }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    private nonisolated static func publish(_ source: URL, filename name: String, directory: URL) throws -> URL {
        let files = FileManager.default
        let staging = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: directory, create: true)
        defer { try? files.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("copy")
        try files.copyItem(at: source, to: copy)
        let ext = name.lowercased().hasSuffix(".gcode.3mf") ? "gcode.3mf" : (name as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let stem = String(name.dropLast(suffix.count))
        var number = 1
        while true {
            let candidate = directory.appendingPathComponent(number == 1 ? name : "\(stem) (\(number))\(suffix)")
            if renamex_np(copy.path, candidate.path, UInt32(RENAME_EXCL)) == 0 { return candidate }
            let failure = errno
            guard failure == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure)) }
            number += 1
        }
    }
}

@MainActor
struct StudioPackageExportDestination: View {
    let request: StudioPackageExportRequest
    let completion: (URL?) -> Void
    @State private var choosingLocation = false
    @State private var name: String
    @State private var folder: URL?
    @State private var saving = false
    @State private var failure: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(request: StudioPackageExportRequest, completion: @escaping (URL?) -> Void) {
        self.request = request; self.completion = completion
        _name = State(initialValue: request.url.lastPathComponent)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                fields
                    .padding(StudioSpace.x24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(saving)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) {
                saveAction
                    .padding(.horizontal, StudioSpace.x24)
                    .padding(.vertical, StudioSpace.x12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
            }
            .navigationTitle("Save a copy").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { completion(nil) }.disabled(saving)
                        .accessibilityIdentifier("export.local.cancel")
                }
            }
            .fileImporter(isPresented: $choosingLocation, allowedContentTypes: [.folder]) { choice in
                switch choice {
                case .success(let destination): folder = destination; failure = nil
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { failure = "Couldn’t open that folder. Choose it again." }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .presentationDetents(request.x2dPlatePreview == nil && !dynamicTypeSize.isAccessibilitySize ? [.medium, .large] : [.large])
    }

    private var fields: some View {
        let previewLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x16))
        return VStack(alignment: .leading, spacing: StudioSpace.x16) {
            if let data = request.x2dPlatePreview, let preview = UIImage(data: data) {
                previewLayout {
                    Image(uiImage: preview).resizable().scaledToFit()
                        .frame(width: 88, height: 88)
                        .accessibilityLabel("Exported plate preview")
                        .accessibilityIdentifier("export.x2d.preview")
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        if let hotendSummary {
                            Text(hotendSummary).studioFont(.value, weight: .semibold)
                                .accessibilityIdentifier("export.x2d.hotends")
                        }
                        if let setup = request.x2dAMS {
                            Text(setup.summary)
                                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                .accessibilityIdentifier("export.x2d.ams")
                            if setup.declaration == .unknown || request.x2dHotends.contains(where: { !setup.hasAMS(on: $0) }) {
                                Text("To change the setup, return to Prepare > AMS for USB printing and slice again.")
                                    .studioFont(.footnote)
                            }
                        }
                        Text("On the X2D, open Print Files from USB. Check the filament source for each nozzle and match the AMS slots before starting.")
                            .studioFont(.body)
                            .accessibilityIdentifier("export.x2d.filament")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            TextField("File name", text: $name)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                .accessibilityLabel("File name").accessibilityIdentifier("export.filename")
            Text(folder?.lastPathComponent ?? "On My iPad › Polyform Slicer › Exports")
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("export.destination")
            Button("Choose USB drive or folder…") { choosingLocation = true }
                .buttonStyle(.studioSecondary).accessibilityIdentifier("export.otherLocation")
            if folder != nil {
                Button("Use this iPad instead") { folder = nil; failure = nil }
                    .buttonStyle(.studioQuiet).accessibilityIdentifier("export.local.reset")
            }
        }
        .onChange(of: name) { _, _ in failure = nil }
    }

    private var saveAction: some View {
        let problem = StudioLocalFilesExport.nameProblem(name)
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if let message = problem ?? failure {
                Text(message).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.local.error")
            }
            Button { saveCopy() } label: {
                if saving { ProgressView("Saving…") } else { Text(folder == nil ? "Save on this iPad" : "Save") }
            }
            .buttonStyle(.studioPrimary).disabled(saving || problem != nil)
            .accessibilityIdentifier("export.local.save")
        }
    }

    private var hotendSummary: String? {
        switch request.x2dHotends {
        case [1]: return "Sliced for the left (main) hotend"
        case [2]: return "Sliced for the right (auxiliary) hotend"
        case [1, 2]: return "Sliced for both hotends"
        default: return nil
        }
    }

    private func saveCopy() {
        guard !saving else { return }
        saving = true; failure = nil
        let source = request.url, chosen = folder, filename = name
        Task {
            do {
                let destination = try await Task.detached(priority: .userInitiated) {
                    let target: URL
                    if let chosen { target = chosen }
                    else {
                        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                               appropriateFor: nil, create: true)
                        target = docs.appendingPathComponent("Exports", isDirectory: true)
                        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    }
                    let access = chosen?.startAccessingSecurityScopedResource() == true
                    defer { if access { chosen?.stopAccessingSecurityScopedResource() } }
                    return try StudioLocalFilesExport.save(source, named: filename, to: target)
                }.value
                saving = false
                completion(destination)
            } catch {
                saving = false
                if (error as? CocoaError)?.code == .fileWriteInvalidFileName {
                    failure = "Enter a shorter file name without slashes or a leading dot."
                } else {
                    failure = "Couldn’t save in this folder. Check available space or choose another folder."
                }
            }
        }
    }
}


/// Adapts an existing in-memory project/G-code export to the same native Copy
/// picker as sliced packages. It never receives the working project's URL.
@MainActor
struct StudioFileCopyExportSheet: View {
    @StateObject private var session: StudioFileCopyExportSession

    init(item: StudioExport?, completion: @escaping (Result<URL, Error>) -> Void) {
        _session = StateObject(wrappedValue: StudioFileCopyExportSession(item: item, completion: completion))
    }

    var body: some View {
        ZStack {
            if let request = session.request {
                StudioPackageExportDestination(request: request) { session.pickerCompleted(destination: $0) }
                    .id(request.id)
            } else {
                VStack(spacing: StudioSpace.x20) {
                    ProgressView {
                        Text("Preparing copy…").studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    }
                    .tint(StudioColor.textSecondary)
                    Button("Cancel", role: .cancel) { session.cancel() }
                        .buttonStyle(.studioSecondary)
                }
                .padding(StudioSpace.x24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(StudioColor.surface)
            }
        }
        .task { await session.prepare() }
        .onDisappear { session.cancel() }
    }
}

struct StudioFileCopyExportStaging: Sendable {
    let directory: URL
    let url: URL

    static func create(data: Data, name: String, preferredExtension: String?, root: URL) throws -> Self {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(filename(name, preferredExtension: preferredExtension))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return Self(directory: directory, url: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func create(copying source: URL, name: String, preferredExtension: String?, root: URL) throws -> Self {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(filename(name, preferredExtension: preferredExtension))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: url)
            return Self(directory: directory, url: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func filename(_ name: String, preferredExtension: String?) -> String {
        var base = name.unicodeScalars.map { scalar -> String in
            CharacterSet.controlCharacters.contains(scalar) || "/\\:".unicodeScalars.contains(scalar) ? "-" : String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = preferredExtension.map { "." + $0 } ?? ""
        if !suffix.isEmpty, base.lowercased().hasSuffix(suffix.lowercased()) { base.removeLast(suffix.count) }
        while base.hasPrefix(".") { base.removeFirst() }
        var limited = "", bytes = 0
        for character in base {
            let next = String(character)
            let count = max(next.utf8.count, next.decomposedStringWithCanonicalMapping.utf8.count)
            guard bytes + count <= 200 else { break }
            limited += next; bytes += count
        }
        return (limited.isEmpty ? "Project" : limited) + suffix
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
final class StudioFileCopyExportSession: ObservableObject {
    typealias Stage = @Sendable (Data, String, String?, URL) async throws -> StudioFileCopyExportStaging
    @Published private(set) var request: StudioPackageExportRequest?
    private let item: StudioExport?
    private let completion: (Result<URL, Error>) -> Void
    private let root: URL
    private let stage: Stage
    private var started = false
    private var finished = false
    private var staged: StudioFileCopyExportStaging?

    init(item: StudioExport?, root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("StudioFileCopyExports", isDirectory: true),
         stage: @escaping Stage = { data, name, preferredExtension, root in
             try await Task.detached(priority: .userInitiated) {
                 try StudioFileCopyExportStaging.create(data: data, name: name, preferredExtension: preferredExtension, root: root)
             }.value
         }, completion: @escaping (Result<URL, Error>) -> Void) {
        self.item = item; self.root = root; self.stage = stage; self.completion = completion
    }

    func prepare() async {
        guard !started, !finished else { return }
        started = true
        guard !Task.isCancelled else { cancel(); return }
        guard let item else { finish(.failure(CocoaError(.fileNoSuchFile))); return }
        do {
            let copy: StudioFileCopyExportStaging
            if let source = item.document.url {
                // A finished file: copied (an APFS clone), never read into memory.
                let name = item.name, preferred = item.type.preferredFilenameExtension, root = root
                copy = try await Task.detached(priority: .userInitiated) {
                    try StudioFileCopyExportStaging.create(copying: source, name: name, preferredExtension: preferred, root: root)
                }.value
            } else {
                copy = try await stage(item.document.data, item.name, item.type.preferredFilenameExtension, root)
            }
            guard !finished, !Task.isCancelled else {
                copy.remove()
                if !finished { cancel() }
                return
            }
            staged = copy
            request = StudioPackageExportRequest(url: copy.url)
        } catch {
            if Task.isCancelled { cancel() }
            else { finish(.failure(error)) }
        }
    }

    func pickerCompleted(destination: URL?) {
        if let destination { finish(.success(destination)) }
        else { cancel() }
    }
    func cancel() { finish(.failure(CocoaError(.userCancelled))) }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        staged?.remove(); staged = nil; request = nil
        completion(result)
    }
}
