import SwiftUI

/// One project in the recent list (desktop's Home page recent projects).
struct StudioRecentProject: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    /// The file's name without its extension (both parts of ".gcode.3mf").
    var name: String
    /// A bookmark to the original file in Files, so reopening reads its latest version.
    var bookmark: Data
    var openedAt: Date
    /// The 3MF's own plate picture (Metadata/plate_1.png), when it has one.
    var thumbnail: Data?
    /// The file's path when it was added, to keep one entry per file.
    var path: String
}

/// The 3MF project file in Files that plain Save writes back to (UX #19): a
/// bookmark made while the file's access was open. Only a project opened from
/// Files has one; a model import, the sample, a new project and Studio's own
/// copies never do, so Save can't overwrite anything else.
struct StudioProjectFileLink: Equatable, Sendable {
    let bookmark: Data

    /// The link for a project opened from `url`, read while its access is
    /// open. Nil for anything but a .3mf project (a sliced .gcode.3mf only
    /// shows its print) and for files inside `unsavable` folders (Studio's
    /// own storage, temporary copies such as Open in Studio's Inbox).
    static func make(for url: URL, unsavable: [URL]) -> StudioProjectFileLink? {
        guard isSavable(url, unsavable: unsavable),
              let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return nil }
        return StudioProjectFileLink(bookmark: bookmark)
    }

    /// Only a project file (.3mf, not .gcode.3mf) outside `unsavable` folders.
    static func isSavable(_ url: URL, unsavable: [URL]) -> Bool {
        guard url.isFileURL, StudioImportFile.kind(of: url) == .threeMF else { return false }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return !unsavable.contains { folder in
            let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
            return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
        }
    }

    /// Writes `project` (a verified 3MF the engine just saved) over the linked
    /// file: coordinated with Files (.forReplacing), replaced in one step where
    /// the file's place allows it, else copied over it in place. Blocking; call
    /// it off the main actor. Returns the file's URL and a fresh bookmark when
    /// the old one was stale.
    func write(_ project: URL) throws -> (url: URL, renewed: StudioProjectFileLink?) {
        var stale = false
        let target: URL
        do {
            target = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            throw StudioProblem.message("The project file can't be found any more. It may have been moved or deleted. Save a copy instead.")
        }
        let granted = target.startAccessingSecurityScopedResource()
        defer { if granted { target.stopAccessingSecurityScopedResource() } }
        guard StudioImportFile.kind(of: target) == .threeMF else {
            throw StudioProblem.message("The project file is no longer a 3MF project. Save a copy instead.")
        }
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: target, options: .forReplacing, error: &coordination) { place in
            do { try Self.replace(place, with: project) } catch { failure = error }
        }
        if let problem = failure ?? coordination {
            throw StudioProblem.message("The project couldn't be saved to \u{201C}\(target.lastPathComponent)\u{201D}. "
                                        + problem.localizedDescription + " Save a copy instead.")
        }
        let renewed = stale ? Self.make(for: target, unsavable: []) : nil
        return (target, renewed)
    }

    /// Atomic replace through a replacement folder on the file's own volume,
    /// else through a complete copy next to the file. The original is never
    /// truncated or written in place: a place that allows neither keeps the
    /// file unchanged and says so.
    static func replace(_ place: URL, with project: URL) throws {
        let manager = FileManager.default
        if let folder = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: place, create: true) {
            defer { try? manager.removeItem(at: folder) }
            let replacement = folder.appendingPathComponent(place.lastPathComponent)
            if (try? manager.copyItem(at: project, to: replacement)) != nil,
               (try? manager.replaceItemAt(place, withItemAt: replacement, backupItemName: nil, options: [])) != nil { return }
        }
        let sibling = place.deletingLastPathComponent()
            .appendingPathComponent("." + place.lastPathComponent + "." + UUID().uuidString + ".studio-save")
        defer { try? manager.removeItem(at: sibling) }
        do {
            try manager.copyItem(at: project, to: sibling)
            let expected = (try manager.attributesOfItem(atPath: project.path)[.size] as? NSNumber)?.uint64Value
            let copied = (try manager.attributesOfItem(atPath: sibling.path)[.size] as? NSNumber)?.uint64Value
            guard expected != nil, copied == expected else { throw StudioProblem.message("The copy was incomplete.") }
            _ = try manager.replaceItemAt(place, withItemAt: sibling, backupItemName: nil, options: [])
        } catch {
            throw StudioProblem.message("This location doesn't allow a safe save, so the file was left unchanged.")
        }
    }
}

/// The projects opened (and project copies saved to Files), newest first, at
/// most 12. Each entry is a bookmark to the file where it lives; one that is
/// gone or unreadable says so when tapped and leaves the list.
@MainActor final class StudioRecentProjects: ObservableObject {
    @Published private(set) var items: [StudioRecentProject] = []
    static let limit = 12
    private let file: URL

    init(root: URL) {
        // A dot-name keeps it out of Files' view of Studio's folder.
        file = root.appendingPathComponent(".recent-projects.json")
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([StudioRecentProject].self, from: data) {
            items = Array(saved.prefix(Self.limit))
        }
    }

    /// What a file contributes to the list, read while its access is open
    /// (nil for files Studio can't bookmark, such as its own temporary copies).
    nonisolated static func entry(for url: URL, localCopy: URL? = nil, at date: Date = Date()) -> StudioRecentProject? {
        guard !url.standardizedFileURL.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path),
              let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return nil }
        var thumbnail: Data?
        if url.pathExtension.lowercased() == "3mf" {
            let source = localCopy ?? url
            thumbnail = (try? StudioImportFile.zipEntry("Metadata/plate_1.png", in: source)).flatMap { $0.count <= 2_000_000 ? $0 : nil }
        }
        return StudioRecentProject(name: StudioImportFile.displayName(url), bookmark: bookmark, openedAt: date,
                                   thumbnail: thumbnail, path: url.standardizedFileURL.path)
    }

    /// Puts the project first (once per file).
    func add(_ entry: StudioRecentProject) {
        var next = items.filter { $0.path != entry.path }
        next.insert(entry, at: 0)
        items = Array(next.prefix(Self.limit))
        save()
    }

    func remove(_ entry: StudioRecentProject) {
        items.removeAll { $0.id == entry.id }
        save()
    }

    func clear() { items = []; save() }

    /// The file behind an entry, or nil when it is gone (then it leaves the list).
    func url(for entry: StudioRecentProject) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: entry.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            remove(entry); return nil
        }
        if stale, let fresh = Self.entry(for: url) {
            var renewed = fresh; renewed.id = entry.id; renewed.openedAt = entry.openedAt; renewed.thumbnail = entry.thumbnail ?? fresh.thumbnail
            items = items.map { $0.id == entry.id ? renewed : $0 }
            save()
        }
        return url
    }

    private func save() {
        // Best effort: the list is a convenience; losing it loses no work.
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

