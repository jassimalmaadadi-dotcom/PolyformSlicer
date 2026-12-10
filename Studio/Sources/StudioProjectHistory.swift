import SwiftUI
import CryptoKit

struct StudioProjectVersion: Codable, Identifiable, Sendable {
    var id: UUID
    var projectID: UUID?
    var title: String
    var created: Date
    var objectCount: Int
    var checkpoint: Bool
    /// Small geometry thumbnail, never an archive or full mesh copy in memory.
    var triangles: [[Float]]
    /// A pose version's distinct .pose.3mf alias contains its full base ZIP.
    /// Restore must replay this journal rather than opening that ZIP alone.
    var poses: Data? = nil
}

enum StudioProjectHistory {
    static let metadataLimit = 512 * 1024
    static let poseMetadataLimit = 1024 * 1024

    static func versionID(forArchive file: URL) -> UUID? {
        let name = file.lastPathComponent
        let stem: String
        if name.hasSuffix(".pose.3mf") { stem = String(name.dropLast(9)) }
        else if name.hasSuffix(".3mf") { stem = String(name.dropLast(4)) }
        else { return nil }
        return UUID(uuidString: stem)
    }
    static func isPoseArchive(_ file: URL) -> Bool {
        file.lastPathComponent.hasSuffix(".pose.3mf") && versionID(forArchive: file) != nil
    }
    static func directory(_ root: URL) throws -> URL {
        let directory = root.appendingPathComponent("Projects", isDirectory: true)
        guard (try FileManager.default.attributesOfItem(atPath: directory.path))[.type] as? FileAttributeType == .typeDirectory else {
            throw StudioProblem.message("The saved versions folder is unavailable.")
        }
        return directory
    }
    private static func poseExists(_ id: UUID, root: URL) throws -> Bool {
        let file = try directory(root).appendingPathComponent(id.uuidString + ".pose.3mf")
        return (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil
    }
    static func archive(_ id: UUID, root: URL) throws -> URL {
        let folder = try directory(root), full = folder.appendingPathComponent(id.uuidString + ".3mf")
        let pose = folder.appendingPathComponent(id.uuidString + ".pose.3mf")
        let fullType = (try? FileManager.default.attributesOfItem(atPath: full.path))?[.type] as? FileAttributeType
        let poseType = (try? FileManager.default.attributesOfItem(atPath: pose.path))?[.type] as? FileAttributeType
        guard !(fullType != nil && poseType != nil) else {
            throw StudioProblem.message("This saved version matches more than one copy. Its files have been kept.")
        }
        guard (poseType ?? fullType) == .typeRegular else {
            throw StudioProblem.message("This saved version is no longer available.")
        }
        return poseType != nil ? pose : full
    }
    private static func validate(_ version: StudioProjectVersion, pose: Bool) throws {
        guard version.title.count <= 2048, version.objectCount >= 0, version.created.timeIntervalSince1970.isFinite,
              version.triangles.count <= 2048,
              version.triangles.allSatisfy({ $0.count == 9 && $0.allSatisfy(\.isFinite) }) else {
            throw StudioProblem.message("A saved version has invalid details. Its project file has been kept.")
        }
        if pose {
            guard version.projectID != nil, let data = version.poses,
                  let journal = StudioTranslationRecovery.Journal.decode(data), journal.objects.count == version.objectCount else {
                throw StudioProblem.message("A saved version has unreadable position changes. Its checkpoint has been kept.")
            }
        } else if version.poses != nil {
            throw StudioProblem.message("The moved parts couldn't be saved as their own version. Its files have been kept.")
        }
    }
    static func metadata(_ id: UUID, root: URL) throws -> StudioProjectVersion? {
        let file = try directory(root).appendingPathComponent(id.uuidString + ".json")
        let pose = try poseExists(id, root: root)
        if pose { _ = try archive(id, root: root) }
        guard FileManager.default.fileExists(atPath: file.path) else {
            if pose { throw StudioProblem.message("A saved version's position changes are missing. Its checkpoint has been kept.") }
            return nil
        }
        let limit = pose ? poseMetadataLimit : metadataLimit
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= limit else {
            throw StudioProblem.message("A saved version has unreadable details. Its project file has been kept.")
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard data.count <= limit else { throw StudioProblem.message("Saved version details are too large.") }
        let version = try JSONDecoder().decode(StudioProjectVersion.self, from: data)
        guard version.id == id else { throw StudioProblem.message("This saved version can't be read. Its files have been kept.") }
        try validate(version, pose: pose)
        return version
    }
    static func write(_ version: StudioProjectVersion, root: URL) throws {
        let source = try archive(version.id, root: root), pose = isPoseArchive(source)
        try validate(version, pose: pose)
        let file = try directory(root).appendingPathComponent(version.id.uuidString + ".json")
        if FileManager.default.fileExists(atPath: file.path),
           (try FileManager.default.attributesOfItem(atPath: file.path))[.type] as? FileAttributeType != .typeRegular {
            throw StudioProblem.message("Saved version details could not be safely updated.")
        }
        let data = try JSONEncoder().encode(version)
        guard data.count <= (pose ? poseMetadataLimit : metadataLimit) else { throw StudioProblem.message("Saved version details are too large.") }
        try data.write(to: file, options: .atomic)
    }
    /// An independently recoverable version is written before the main pointer.
    /// Hard links share inode timestamps: never touch ZIP bytes or its mtime.
    @discardableResult
    static func writeTranslated(id: UUID, projectID: UUID, title: String, created: Date, objectCount: Int,
                                triangles: [[Float]], baseArchiveID: UUID, poses: Data, root: URL) throws -> StudioProjectVersion {
        guard id != baseArchiveID else { throw StudioProblem.message("This version couldn't be saved on its own. Its files have been kept.") }
        var version = StudioProjectVersion(id: id, projectID: projectID, title: title, created: created,
            objectCount: objectCount, checkpoint: false, triangles: triangles)
        version.poses = poses
        try validate(version, pose: true)
        let folder = try directory(root), target = folder.appendingPathComponent(id.uuidString + ".pose.3mf")
        if try poseExists(id, root: root) {
            guard let previous = try metadata(id, root: root), previous.projectID == projectID,
                  previous.poses == poses, previous.objectCount == objectCount else {
                throw StudioProblem.message("This saved version already exists. Its files have been kept.")
            }
            return previous
        }
        guard (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(id.uuidString + ".3mf").path)) == nil,
              (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(id.uuidString + ".json").path)) == nil else {
            throw StudioProblem.message("This saved version already exists. Its files have been kept.")
        }
        let source = try StudioProjectLibrary.emptyBaseArchive(projectID: projectID, archiveID: baseArchiveID, root: root)
        try FileManager.default.linkItem(at: source, to: target)
        try write(version, root: root)
        return version
    }
    static func list(root: URL, projectID: UUID? = nil, offset: Int = 0, limit: Int = 50) throws -> [StudioProjectVersion] {
        let directory = try directory(root)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { versionID(forArchive: $0) != nil }
        func load(_ file: URL, id: UUID) -> StudioProjectVersion? {
            guard (try? archive(id, root: root)) != nil else { return nil }
            if isPoseArchive(file) {
                // Corrupt/missing pose metadata must NEVER become a bare-base
                // Recovered project. Retain it and show healthy versions.
                guard let version = try? metadata(id, root: root), version.poses != nil else { return nil }
                return version
            }
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (try? metadata(id, root: root)) ?? StudioProjectVersion(id: id, title: "Recovered project", created: date, objectCount: 0, checkpoint: false, triangles: [])
        }
        // Sort lightweight identities, not every retained journal/thumbnail.
        // Only the requested page keeps decoded pose blobs in memory.
        var records: [(file: URL, id: UUID, date: Date)] = []
        for file in files {
            try Task.checkCancellation()
            guard let id = versionID(forArchive: file), let version = load(file, id: id),
                  projectID == nil || version.projectID == projectID else { continue }
            let date = isPoseArchive(file) ? version.created :
                ((try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            records.append((file, id, date))
        }
        records.sort { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
        let start = min(records.count, max(0, offset)), size = min(100, max(1, limit))
        var result: [StudioProjectVersion] = []
        for record in records[start..<min(records.count, start + size)] {
            try Task.checkCancellation()
            if let version = load(record.file, id: record.id) { result.append(version) }
        }
        return result
    }
    static func preserve(_ id: UUID, root: URL) throws {
        var version = try metadata(id, root: root) ?? StudioProjectVersion(id: id, title: "Recovered project", created: Date(), objectCount: 0, checkpoint: true, triangles: [])
        version.checkpoint = true
        try write(version, root: root)
    }
    static func thumbnail(_ meshes: [SceneMesh]) -> [[Float]] {
        let total = meshes.reduce(0) { $0 + $1.vertices.count / 18 }
        let stride = max(1, (total + 1535) / 1536)
        var result: [[Float]] = [], index = 0
        for mesh in meshes {
            // SceneMesh vertices contain position and normal, six floats each.
            let count = mesh.vertices.count / 18
            let start = (stride - index % stride) % stride
            for triangle in Swift.stride(from: start, to: count, by: stride) {
                guard result.count < 1536 else { break }
                let offset = triangle * 18
                let row = [0,1,2,6,7,8,12,13,14].map { mesh.vertices[offset + $0] }
                if row.allSatisfy(\.isFinite) { result.append(row) }
            }
            index += count
        }
        return result
    }
}

struct StudioProjectHistorySheet: View {
    @ObservedObject var model: StudioModel
    let close: () -> Void
    @State private var versions: [StudioProjectVersion] = []
    @State private var selected: StudioProjectVersion?
    @State private var issue: String?
    @State private var working = false
    @State private var showAllProjects = false
    @State private var offset = 0
    @State private var loading = false
    @State private var loadGeneration = UUID()
    private var visible: [StudioProjectVersion] {
        showAllProjects ? versions : versions.filter { $0.projectID == model.historyProjectID }
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button("Save a version", systemImage: "bookmark") {
                        working = true
                        Task { _ = await model.saveProjectVersion(); offset = 0; await reload(); working = false; issue = model.error }
                    }.disabled(!model.hasObjects || model.busy || working)
                        .accessibilityIdentifier("history.save")
                    Toggle("Show other projects", isOn: $showAllProjects)
                } footer: {
                    Text("Polyform Slicer keeps your automatic and saved versions until you decide what to remove.")
                }
                if let issue { Text(issue).foregroundStyle(StudioColor.dangerText) }
                if visible.isEmpty {
                    ContentUnavailableView("No saved versions yet", systemImage: "clock.arrow.circlepath", description: Text("Edit a project to make an automatic copy, or save a version above."))
                }
                if loading { ProgressView("Reading saved versions…") }
                ForEach(visible) { version in
                    Button { selected = version } label: {
                        HStack(spacing: 16) {
                            StudioProjectVersionThumbnail(triangles: version.triangles).frame(width: 100, height: 76)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(version.title).foregroundStyle(StudioColor.textPrimary)
                                Text(version.created, format: .dateTime.day().month().year().hour().minute())
                                    .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                                Text(version.checkpoint ? "Saved version" : "Automatic copy")
                                    .font(.caption).foregroundStyle(StudioColor.textTertiary)
                            }
                            Spacer()
                            Image(systemName: "arrow.uturn.backward").foregroundStyle(StudioColor.textSecondary)
                        }
                    }.disabled(model.busy || working)
                    .accessibilityIdentifier("history.version.\(version.id.uuidString)")
                }
            }
            .accessibilityIdentifier("history.list")
            .studioFormSheet()
            .navigationTitle("Project history").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close).disabled(working).keyboardShortcut(.cancelAction) } }
            .task { await reload() }
            .onChange(of: showAllProjects) { _, _ in offset = 0; Task { await reload() } }
            .safeAreaInset(edge: .bottom) {
                if offset > 0 || versions.count == 50 {
                    HStack {
                        Button("Newer versions") { offset = max(0, offset - 50); Task { await reload() } }.disabled(offset == 0 || loading)
                        Spacer()
                        Button("Older versions") { offset += 50; Task { await reload() } }.disabled(versions.count < 50 || loading)
                    }.padding().background(StudioColor.window)
                }
            }
            .alert("Restore this version?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let version = selected {
                    Button("Save current work & restore") {
                        selected = nil; working = true
                        Task {
                            let restored = await model.restoreProjectVersion(version)
                            working = false
                            if restored { close() } else { issue = model.error; await reload() }
                        }
                    }
                }
                Button("Cancel", role: .cancel) { selected = nil }
            } message: { Text("Your current project will be kept as a saved version before the selected copy is opened.") }
        }
        .interactiveDismissDisabled(working)
    }
    private func reload() async {
        let token = UUID(); loadGeneration = token; loading = true
        defer { if loadGeneration == token { loading = false } }
        do {
            let page = try await model.projectVersions(projectID: showAllProjects ? nil : model.historyProjectID, offset: offset)
            if loadGeneration == token { versions = page }
        } catch { if loadGeneration == token { issue = error.localizedDescription } }
    }
}

/// A small projection of the stored triangles. It never reads an archive or
/// generates a mesh; missing triangles remain missing.
struct StudioProjectThumbnailProjection: Sendable {
    struct Point: Sendable { let x: Double; let y: Double }
    struct Face: Sendable {
        let points: [Point]
        let depth: Double
        let shade: Double
        let ordinal: Int
    }
    let faces: [Face]
    let minX: Double, maxX: Double, minY: Double, maxY: Double

    static func make(_ triangles: [[Float]]) -> Self? {
        var faces: [Face] = []
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for (ordinal, row) in triangles.prefix(2048).enumerated() {
            guard row.count == 9, row.allSatisfy(\.isFinite) else { continue }
            let p = (0..<3).map { i in (Double(row[i*3]), Double(row[i*3+1]), Double(row[i*3+2])) }
            let points = p.map { v in Point(x: (v.0-v.1)*0.7071, y: (v.0+v.1)*0.4082-v.2*0.8165) }
            for point in points { minX = min(minX, point.x); maxX = max(maxX, point.x); minY = min(minY, point.y); maxY = max(maxY, point.y) }
            let u = (p[1].0-p[0].0, p[1].1-p[0].1, p[1].2-p[0].2)
            let v = (p[2].0-p[0].0, p[2].1-p[0].1, p[2].2-p[0].2)
            let n = (u.1*v.2-u.2*v.1, u.2*v.0-u.0*v.2, u.0*v.1-u.1*v.0)
            let length = sqrt(n.0*n.0+n.1*n.1+n.2*n.2)
            let light = length > 0 ? abs((n.0*0.35-n.1*0.45+n.2*0.82)/length) : 0.45
            let shade = 0.52 + 0.46*min(1, max(0, light))
            let depth = p.reduce(0.0) { $0 + $1.0 + $1.1 + $1.2 } / 3
            faces.append(Face(points: points, depth: depth, shade: shade, ordinal: ordinal))
        }
        guard !faces.isEmpty else { return nil }
        faces.sort { $0.depth == $1.depth ? $0.ordinal < $1.ordinal : $0.depth < $1.depth }
        return Self(faces: faces, minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    /// A tiny triangle would otherwise vanish at tile scale; draw a small
    /// point at its real projected centroid, not an invented surface.
    static func needsPoint(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
        abs((b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x)) < 1.2
    }
}

/// Bounded, off-main-actor cache shared by Home and History. Hashes exactly
/// the finite metadata input used by the projection; no disk reads occur.
actor StudioProjectThumbnailCache {
    static let shared = StudioProjectThumbnailCache()
    private final class Box: NSObject { let value: StudioProjectThumbnailProjection?; init(_ value: StudioProjectThumbnailProjection?) { self.value = value } }
    private let cache = NSCache<NSString, Box>()
    init() { cache.countLimit = 64; cache.totalCostLimit = 8 * 1024 * 1024 }

    func projection(_ triangles: [[Float]]) -> StudioProjectThumbnailProjection? {
        var bytes = Data()
        for row in triangles.prefix(2048) {
            var count = UInt64(row.count).littleEndian
            withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
            for value in row.prefix(9) {
                var bits = value.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
            }
        }
        let key = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() as NSString
        if let existing = cache.object(forKey: key) { return existing.value }
        let value = StudioProjectThumbnailProjection.make(triangles)
        cache.setObject(Box(value), forKey: key, cost: (value?.faces.count ?? 0) * 160 + 64)
        return value
    }
}

struct StudioProjectVersionThumbnail: View {
    let triangles: [[Float]]
    @State private var projection: StudioProjectThumbnailProjection?
    var body: some View {
        Canvas { context, size in
            guard let geometry = projection, size.width > 12, size.height > 12 else { return }
            let scale = min((size.width-12)/max(1, geometry.maxX-geometry.minX),
                            (size.height-12)/max(1, geometry.maxY-geometry.minY))
            for face in geometry.faces {
                let points = face.points.map { p in CGPoint(
                    x: (size.width-(geometry.maxX-geometry.minX)*scale)/2+(p.x-geometry.minX)*scale,
                    y: (size.height-(geometry.maxY-geometry.minY)*scale)/2+(p.y-geometry.minY)*scale) }
                var path = Path()
                if StudioProjectThumbnailProjection.needsPoint(points[0], points[1], points[2]) {
                    let center = CGPoint(x: (points[0].x+points[1].x+points[2].x)/3,
                                         y: (points[0].y+points[1].y+points[2].y)/3)
                    path.addEllipse(in: CGRect(x: center.x-0.7, y: center.y-0.7, width: 1.4, height: 1.4))
                } else {
                    path.move(to: points[0]); path.addLine(to: points[1]); path.addLine(to: points[2]); path.closeSubpath()
                }
                context.fill(path, with: .color(StudioColor.accentText.opacity(face.shade)))
            }
        }
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: 10))
        .overlay { if triangles.isEmpty { Image(systemName: "cube").foregroundStyle(StudioColor.textSecondary) } }
        .task(id: triangles) {
            projection = nil
            let result = await StudioProjectThumbnailCache.shared.projection(triangles)
            guard !Task.isCancelled else { return }
            projection = result
        }
        .accessibilityHidden(true)
    }
}
