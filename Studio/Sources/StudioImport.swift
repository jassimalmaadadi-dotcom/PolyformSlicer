import Compression
import Foundation
import UniformTypeIdentifiers

/// The model files Studio opens or adds to a project: every format desktop
/// Bambu Studio opens on macOS (GUI_App.cpp FT_MODEL), with the type
/// identifiers declared in Info.plist (UTImportedTypeDeclarations), so the
/// Files picker, Files and Safari offer them.
enum StudioImportFile {
    /// What a file is, by its name (desktop Plater::load_files decides the same way).
    enum Kind: String, CaseIterable, Sendable {
        case threeMF, slicedProject, stl, oltp, obj, amf, step, svg, gltf, glb, fbx, usd, alembic, ply, gcode

        /// Opened or added by the core (`open` / `append`). An SVG becomes a
        /// new object made from the drawing (desktop Plater::load_svg).
        var isModel: Bool { self != .slicedProject && self != .gcode }
        /// Can become a part of an object (desktop's Load… and Replace).
        var isPart: Bool { isModel && self != .svg }
        /// May carry colours the core can paint with (desktop's
        /// TextureImportDialog: OBJ materials, glTF and FBX textures).
        var mayCarryColors: Bool { self == .obj || self == .gltf || self == .glb || self == .fbx }
    }

    /// Bambu Studio's own identifiers (desktop Info.plist).
    static let threeMF = UTType(importedAs: "com.bambulab.3mf", conformingTo: .data)
    static let step = UTType(importedAs: "com.bambulab.step", conformingTo: .threeDContent)
    static let amf = UTType(importedAs: "com.bambulab.amf", conformingTo: .threeDContent)
    static let oltp = UTType(importedAs: "com.bambulab.oltp", conformingTo: .threeDContent)
    /// The system's STL and OBJ types (declared again for older systems).
    static let stl = UTType(importedAs: "public.standard-tesselated-geometry-format", conformingTo: .threeDContent)
    static let obj = UTType(importedAs: "public.geometry-definition-format", conformingTo: .threeDContent)
    /// An OBJ's material library (.mtl), so it can be chosen with its OBJ.
    static let objMaterial = UTType(importedAs: "org.polyform.studio.obj-material", conformingTo: .plainText)
    /// Types iPadOS declares itself: glTF, FBX, USD, Alembic, PLY and SVG.
    static let systemModelTypes: [UTType] = [
        "org.khronos.gltf", "org.khronos.glb", "com.autodesk.mac.fbx",
        "com.pixar.universal-scene-description", "com.pixar.universal-scene-description-utf8",
        "com.pixar.universal-scene-description-binary", "com.pixar.universal-scene-description-mobile",
        "public.alembic", "public.polygon-file-format", "public.svg-image",
    ].compactMap { UTType($0) }

    /// Desktop FT_MODEL on macOS (GUI_App.cpp), in its order: both to open and to add.
    static let extensions = ["3mf", "stl", "oltp", "stp", "step", "svg", "amf", "obj", "gltf", "glb", "fbx",
                             "usd", "usda", "usdc", "usdz", "abc", "ply"]
    /// Files a model names and loads from beside it: an OBJ's material
    /// library and pictures, a glTF's buffers and pictures.
    static let companionExtensions: Set<String> = ["mtl", "bin", "png", "jpg", "jpeg"]
    /// The one sentence for a file Studio can't open.
    static let supportedFormats = "Polyform Slicer opens 3MF, STL, STEP, OBJ, AMF, SVG, glTF, FBX, USD, PLY and Alembic files."

    /// Desktop's preview-only G-code: .gcode files, whoever declared the type.
    static let gcodeTypes: [UTType] = {
        let found = UTType.types(tag: "gcode", tagClass: .filenameExtension, conformingTo: nil)
        return found.isEmpty ? [.data] : found
    }()

    /// Open G-code… also shows a sliced project's print (.gcode.3mf): ours
    /// and any 3MF type another app on this iPad declared.
    static let slicedProjectTypes: [UTType] = {
        var types = gcodeTypes
        for type in [threeMF] + UTType.types(tag: "3mf", tagClass: .filenameExtension, conformingTo: nil) where !types.contains(type) {
            types.append(type)
        }
        return types
    }()

    /// The picker's types: ours and the system's, plus whatever other apps on
    /// this iPad declared for the same extensions (an app's own 3MF type
    /// would otherwise make 3MF files look unavailable in the picker). Built
    /// once: each lookup asks the system.
    static let contentTypes: [UTType] = {
        var types: [UTType] = [threeMF, stl, obj, step, amf, oltp]
        for type in systemModelTypes where !types.contains(type) { types.append(type) }
        for tag in extensions {
            for type in UTType.types(tag: tag, tagClass: .filenameExtension, conformingTo: nil) where !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    /// Models plus their companions, so an OBJ and its MTL (or a glTF and its
    /// .bin) can be chosen or dropped together.
    static let importTypes: [UTType] = {
        var types = contentTypes
        if !types.contains(objMaterial) { types.append(objMaterial) }
        for type in [UTType.png, .jpeg] where !types.contains(type) { types.append(type) }
        for tag in ["mtl", "bin"] {
            for type in UTType.types(tag: tag, tagClass: .filenameExtension, conformingTo: nil) where !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    /// Add to object › From File…: every model but SVG.
    static let partTypes: [UTType] = contentTypes.filter { !$0.conforms(to: .svg) }

    /// Replace: every part model but 3MF (a project, not one shape).
    static let replaceTypes: [UTType] = partTypes.filter { type in
        type != threeMF && !(type.tags[.filenameExtension] ?? []).contains { $0.lowercased() == "3mf" }
    }

    /// The kind of a file, by its whole name: ".gcode.3mf" is a sliced
    /// project and ".amf.xml" an AMF; otherwise by its extension, any case.
    static func kind(of url: URL) -> Kind? {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".gcode.3mf") { return .slicedProject }
        if name.hasSuffix(".amf.xml") { return .amf }
        switch url.pathExtension.lowercased() {
        case "3mf": return .threeMF
        case "stl": return .stl
        case "oltp": return .oltp
        case "obj": return .obj
        case "amf": return .amf
        case "stp", "step": return .step
        case "svg": return .svg
        case "gltf": return .gltf
        case "glb": return .glb
        case "fbx": return .fbx
        case "usd", "usda", "usdc", "usdz": return .usd
        case "abc": return .alembic
        case "ply": return .ply
        case "gcode": return .gcode
        default: return nil
        }
    }

    static func isSupported(_ url: URL) -> Bool { kind(of: url)?.isModel == true }
    static func isCompanion(_ url: URL) -> Bool { companionExtensions.contains(url.pathExtension.lowercased()) }

    /// The name shown for a file (title, Recent): without its extension, and
    /// without both parts of ".gcode.3mf", ".zip.amf" and ".amf.xml".
    static func displayName(_ url: URL) -> String { displayName(fileName: url.lastPathComponent) }

    static func displayName(fileName: String) -> String {
        let lower = fileName.lowercased()
        for suffix in [".gcode.3mf", ".zip.amf", ".amf.xml"] where lower.hasSuffix(suffix) && lower.count > suffix.count {
            return String(fileName.dropLast(suffix.count))
        }
        return (fileName as NSString).deletingPathExtension
    }

    /// Why a chosen file can't be opened or added, in plain words (nil when
    /// it can; companions such as an MTL are fine beside their model).
    static func problem(with url: URL) -> String? {
        if isCompanion(url) { return nil }
        switch kind(of: url) {
        case .gcode: return "Open G-code files with Open G-code…"
        case nil: return supportedFormats
        default: return nil
        }
    }

    /// Why a file can't become a part (desktop's Load… takes every model but
    /// SVG). Replace takes one shape, so a 3MF project can't replace a part.
    static func partProblem(with url: URL, replacing: Bool = false) -> String? {
        let kind = kind(of: url)
        if replacing && kind == .threeMF {
            return "A 3MF project can't replace a part. Choose an STL, STEP, OBJ, AMF, glTF, FBX, USD, PLY or Alembic file."
        }
        if kind?.isPart == true { return nil }
        return "Choose a model file for a part: 3MF, STL, STEP, OBJ, AMF, glTF, FBX, USD, PLY or Alembic."
    }

    /// A glTF's geometry is in its buffers: without its .bin there is nothing
    /// to import, so it is refused in plain words (nil when it has them).
    static func missingBufferProblem(_ url: URL, missing: [String]) -> String? {
        guard kind(of: url) == .gltf, let buffer = missing.first(where: { $0.lowercased().hasSuffix(".bin") }) else { return nil }
        return "\u{201C}\(displayName(url))\u{201D} needs \(buffer) beside it. Choose both files together."
    }

    /// Files chosen or dropped together: models (with SVGs) in the order
    /// chosen, sliced projects for the G-code viewer, and companions that are
    /// copied beside the model that names them.
    struct Batch: Equatable, Sendable {
        var models: [URL] = []
        var slicedProjects: [URL] = []
        var companions: [URL] = []
        /// Files Studio can't use (G-code, unknown types).
        var skipped: [URL] = []
    }

    static func group(_ urls: [URL]) -> Batch {
        var batch = Batch()
        for url in urls {
            if isCompanion(url) { batch.companions.append(url); continue }
            switch kind(of: url) {
            case .slicedProject: batch.slicedProjects.append(url)
            case let kind? where kind.isModel: batch.models.append(url)
            default: batch.skipped.append(url)
            }
        }
        return batch
    }

    /// The files a model names to load from beside it, as written in it:
    /// an OBJ's `mtllib`, an MTL's `map_Kd` picture, a glTF's buffer and
    /// picture URIs (embedded `data:` ones excluded). Absolute paths, `..`
    /// and URLs are left out: only files beside the model are copied.
    static func references(in file: URL) -> [String] {
        var found: [String] = []
        switch file.pathExtension.lowercased() {
        case "obj":
            // Memory-mapped: an OBJ can be hundreds of MB; only `mtllib` lines are read.
            guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return [] }
            let keyword = Data("mtllib".utf8)
            var start = data.startIndex
            while found.count < 16, let range = data.range(of: keyword, in: start..<data.endIndex) {
                start = range.upperBound
                guard range.lowerBound == data.startIndex || [0x0A, 0x0D].contains(data[range.lowerBound - 1]),
                      range.upperBound < data.endIndex, [0x20, 0x09].contains(data[range.upperBound]) else { continue }
                var end = range.upperBound
                while end < data.endIndex, data[end] != 0x0A, data[end] != 0x0D, end - range.upperBound < 1024 { end += 1 }
                found.append(String(decoding: data[range.upperBound..<end], as: UTF8.self))
            }
        case "mtl":
            guard let data = try? Data(contentsOf: file), data.count <= 16 * 1024 * 1024 else { return [] }
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                // Options (-s 1 1 1) come before the picture's name.
                if words.count >= 2, words[0].lowercased() == "map_kd", let name = words.last { found.append(String(name)) }
            }
        case "gltf":
            guard let data = try? Data(contentsOf: file), data.count <= 64 * 1024 * 1024,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
            for key in ["buffers", "images"] {
                for entry in json[key] as? [[String: Any]] ?? [] {
                    if let uri = entry["uri"] as? String, !uri.hasPrefix("data:") { found.append(uri.removingPercentEncoding ?? uri) }
                }
            }
        default: return []
        }
        var seen = Set<String>()
        return found.compactMap(safeReference).filter { seen.insert($0.lowercased()).inserted }
    }

    /// A named file as a path inside the model's folder, or nil when it
    /// would point elsewhere.
    private static func safeReference(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("./") { path.removeFirst(2) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(":"), path.utf8.count <= 512,
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return path
    }

    /// Copies a chosen model into `folder` with the files it names beside it
    /// (an OBJ's MTL and pictures, a glTF's buffers and pictures), so the
    /// core's loaders find them as desktop's do (load_obj looks beside the
    /// OBJ). A named file comes from `companions` (chosen or dropped with the
    /// model, any case), else from beside the model. Returns the copy and the
    /// names that weren't found.
    static func stage(_ url: URL, companions: [URL], into folder: URL) throws -> (url: URL, missing: [String]) {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinated in
            do { try manager.copyItem(at: coordinated, to: copy) } catch { copyError = error }
        }
        if let error = coordinationError { throw error }
        if let error = copyError { throw error }
        var missing: [String] = []
        var pending = references(in: copy)
        var seen = Set<String>()
        while !pending.isEmpty, seen.count < 64 {
            let reference = pending.removeFirst()
            guard seen.insert(reference.lowercased()).inserted else { continue }
            let target = folder.appendingPathComponent(reference)
            if !manager.fileExists(atPath: target.path) {
                let name = (reference as NSString).lastPathComponent
                let sources = companions.filter { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
                    + [url.deletingLastPathComponent().appendingPathComponent(reference)]
                var copied = false
                for source in sources where !copied {
                    let open = source.startAccessingSecurityScopedResource()
                    defer { if open { source.stopAccessingSecurityScopedResource() } }
                    // Coordinated like the model, so a file in iCloud Drive
                    // that isn't downloaded yet is fetched, not skipped.
                    var sourceError: NSError?
                    NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &sourceError) { coordinated in
                        guard manager.isReadableFile(atPath: coordinated.path) else { return }
                        do {
                            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try manager.copyItem(at: coordinated, to: target)
                            copied = true
                        } catch {}
                    }
                }
                if !copied { missing.append(name); continue }
            }
            // An MTL names its pictures.
            pending += references(in: target)
        }
        return (copy, missing)
    }

    /// True when a 3MF is a Bambu Studio project that carries its own print
    /// settings (Metadata/project_settings.config): desktop then asks whether
    /// to load them. Reads only the ZIP directory, never the models.
    static func carriesProjectSettings(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "3mf" else { return false }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        guard let names = try? zipEntryNames(url) else { return false }
        return names.contains("Metadata/project_settings.config")
    }

    /// A Bambu project's own filaments (Metadata/project_settings.config):
    /// preset names and colours, in order. Nil when the file has none.
    static func projectFilaments(_ url: URL) -> (names: [String], colors: [String])? {
        guard url.pathExtension.lowercased() == "3mf" else { return nil }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? zipEntry("Metadata/project_settings.config", in: url),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = settings["filament_settings_id"] as? [String], !names.isEmpty else { return nil }
        let colors = settings["filament_colour"] as? [String] ?? []
        return (names, colors.count == names.count ? colors : [])
    }

    private struct ZipDirectoryEntry { let name: String; let method: UInt64; let compressed: UInt64; let size: UInt64; let offset: UInt64 }

    /// One stored or deflated entry's bytes (at most 16 MB).
    static func zipEntry(_ name: String, in url: URL) throws -> Data {
        let entries = try zipDirectory(url)
        guard let entry = entries.first(where: { $0.name == name }), entry.size <= 16 * 1024 * 1024,
              entry.compressed <= 16 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: entry.offset)
        let header = [UInt8](try file.read(upToCount: 30) ?? Data())
        guard header.count == 30, header[0] == 0x50, header[1] == 0x4b, header[2] == 0x03, header[3] == 0x04 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let skip = UInt64(header[26]) | UInt64(header[27]) << 8, extra = UInt64(header[28]) | UInt64(header[29]) << 8
        // A crafted offset must fail, not trap on overflow.
        let (start, overflow) = entry.offset.addingReportingOverflow(30 + skip + extra)
        guard !overflow else { throw CocoaError(.fileReadCorruptFile) }
        try file.seek(toOffset: start)
        let compressed = try file.read(upToCount: Int(entry.compressed)) ?? Data()
        guard compressed.count == Int(entry.compressed) else { throw CocoaError(.fileReadCorruptFile) }
        if entry.method == 0 { return compressed }
        guard entry.method == 8 else { throw CocoaError(.fileReadUnsupportedScheme) }
        if entry.size == 0 { return Data() }
        guard !compressed.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        var output = Data(count: Int(entry.size))
        let written = output.withUnsafeMutableBytes { target in
            compressed.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, Int(entry.size),
                                          source.bindMemory(to: UInt8.self).baseAddress!, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == Int(entry.size) else { throw CocoaError(.fileReadCorruptFile) }
        return output
    }

    /// The entry names in a ZIP archive's central directory (ZIP64 aware).
    static func zipEntryNames(_ url: URL) throws -> [String] { try zipDirectory(url).map(\.name) }

    private static func zipDirectory(_ url: URL) throws -> [ZipDirectoryEntry] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        let tailLength = min(size, 65_557)
        try file.seek(toOffset: size - tailLength)
        let tail = [UInt8](try file.read(upToCount: Int(tailLength)) ?? Data())
        func u16(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(b[i]) | UInt64(b[i + 1]) << 8 }
        func u32(_ b: [UInt8], _ i: Int) -> UInt64 { u16(b, i) | u16(b, i + 2) << 16 }
        func u64(_ b: [UInt8], _ i: Int) -> UInt64 { u32(b, i) | u32(b, i + 4) << 32 }
        guard tail.count >= 22,
              let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: { u32(tail, $0) == 0x0605_4b50 })
        else { throw CocoaError(.fileReadCorruptFile) }
        var count = u16(tail, end + 10), length = u32(tail, end + 12), offset = u32(tail, end + 16)
        if offset == 0xFFFF_FFFF || length == 0xFFFF_FFFF || count == 0xFFFF, end >= 20, u32(tail, end - 20) == 0x0706_4b50 {
            // ZIP64: the locator names the ZIP64 end record.
            try file.seek(toOffset: u64(tail, end - 20 + 8))
            let record = [UInt8](try file.read(upToCount: 56) ?? Data())
            guard record.count == 56, u32(record, 0) == 0x0606_4b50 else { throw CocoaError(.fileReadCorruptFile) }
            count = u64(record, 32); length = u64(record, 40); offset = u64(record, 48)
        }
        let (directoryEnd, overflow) = offset.addingReportingOverflow(length)
        guard !overflow, directoryEnd <= size, length <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        try file.seek(toOffset: offset)
        let directory = [UInt8](try file.read(upToCount: Int(length)) ?? Data())
        var entries: [ZipDirectoryEntry] = []
        var index = 0
        while entries.count < Int(min(count, 100_000)), index + 46 <= directory.count, u32(directory, index) == 0x0201_4b50 {
            let nameLength = Int(u16(directory, index + 28)), extra = Int(u16(directory, index + 30)), comment = Int(u16(directory, index + 32))
            guard index + 46 + nameLength + extra <= directory.count else { break }
            var compressed = u32(directory, index + 20), size = u32(directory, index + 24), offset = u32(directory, index + 42)
            // ZIP64 extra field (0x0001): the 0xFFFFFFFF values, in order.
            var field = index + 46 + nameLength
            while field + 4 <= index + 46 + nameLength + extra {
                let tag = u16(directory, field), length = Int(u16(directory, field + 2))
                if tag == 1 {
                    var cursor = field + 4
                    if size == 0xFFFF_FFFF, cursor + 8 <= field + 4 + length { size = u64(directory, cursor); cursor += 8 }
                    if compressed == 0xFFFF_FFFF, cursor + 8 <= field + 4 + length { compressed = u64(directory, cursor); cursor += 8 }
                    if offset == 0xFFFF_FFFF, cursor + 8 <= field + 4 + length { offset = u64(directory, cursor) }
                }
                field += 4 + length
            }
            entries.append(.init(name: String(decoding: directory[(index + 46)..<(index + 46 + nameLength)], as: UTF8.self),
                                 method: u16(directory, index + 10), compressed: compressed, size: size, offset: offset))
            index += 46 + nameLength + extra + comment
        }
        return entries
    }
}

// MARK: - Import questions (desktop StepMeshDialog, TextureImportDialog)

/// Import STEP's choices (desktop StepMeshDialog): how finely curves become
/// triangles, and whether separate bodies become separate objects.
struct StudioSTEPOptions: Equatable, Codable, Sendable {
    enum Detail: String, CaseIterable, Codable, Sendable {
        case draft, standard, fine

        var title: String {
            switch self {
            case .draft: return "Draft"
            case .standard: return "Standard"
            case .fine: return "Fine"
            }
        }
        /// Desktop's linear deflection, mm (Standard is its default, AppConfig).
        var linearDeflection: Double {
            switch self {
            case .draft: return 0.01
            case .standard: return 0.003
            case .fine: return 0.001
            }
        }
        /// Desktop's angle deflection.
        var angleDeflection: Double {
            switch self {
            case .draft: return 0.8
            case .standard: return 0.5
            case .fine: return 0.2
            }
        }
    }

    var detail = Detail.standard
    /// Desktop's "Split compound and compsolid into multiple objects" (off).
    var split = false

    /// The core's `options.step`.
    var wire: [String: Any] {
        ["linear_deflection": detail.linearDeflection, "angle_deflection": detail.angleDeflection, "split_compound": split]
    }

    /// UI test sessions keep their own choice so one test can't change the next.
    static var defaultsKey: String {
        ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].map { "import.step." + $0 } ?? "import.step"
    }

    /// The last choice made (Standard, not split, the first time).
    static func remembered(_ defaults: UserDefaults = .standard) -> StudioSTEPOptions {
        guard let data = defaults.data(forKey: defaultsKey),
              let saved = try? JSONDecoder().decode(StudioSTEPOptions.self, from: data) else { return StudioSTEPOptions() }
        return saved
    }

    func remember(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}

/// What one colour of an imported file prints with.
enum StudioImportColorChoice: Hashable, Sendable {
    /// A project filament, 1-based.
    case filament(Int)
    /// A new filament with this colour (added before the import).
    case new
}

/// Desktop TextureImportDialog's automatic matching (match_clusters_to_filaments):
/// each colour takes the closest project filament by CIEDE2000 colour
/// difference, when it is within desktop's default threshold (20); otherwise
/// a new filament. One filament may print several close colours.
enum StudioImportColorMatch {
    static let threshold = 20.0

    static func suggest(colors: [String], filaments: [String]) -> [StudioImportColorChoice] {
        let labs = filaments.map(lab)
        return colors.map { color in
            guard let first = lab(color) else { return .new }
            var best: (filament: Int, delta: Double)?
            for (index, second) in labs.enumerated() {
                guard let second else { continue }
                let delta = deltaE(first, second)
                if delta <= threshold, delta < best?.delta ?? .infinity { best = (index, delta) }
            }
            return best.map { .filament($0.filament + 1) } ?? .new
        }
    }

    /// The 1-based filament for each colour, numbering new filaments after
    /// the project's `existing` ones, and the new filaments' colours in order.
    static func resolve(_ choices: [StudioImportColorChoice], palette: [String], existing: Int) -> (filaments: [Int], newColors: [String]) {
        var filaments: [Int] = [], newColors: [String] = []
        for (index, choice) in choices.enumerated() {
            switch choice {
            case .filament(let number): filaments.append(number)
            case .new:
                newColors.append(palette.indices.contains(index) ? palette[index] : "#808080")
                filaments.append(existing + newColors.count)
            }
        }
        return (filaments, newColors)
    }

    /// "#RRGGBB" (or RRGGBBAA, with or without #) as CIELAB (D65).
    static func lab(_ text: String) -> (l: Double, a: Double, b: Double)? {
        let hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard hex.utf8.count == 6 || hex.utf8.count == 8, let value = UInt32(hex.prefix(6), radix: 16) else { return nil }
        func linear(_ channel: UInt32) -> Double {
            let c = Double(channel & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let r = linear(value >> 16), g = linear(value >> 8), b = linear(value)
        let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
    }

    /// CIEDE2000 (Sharma, Wu and Dalal), as desktop's compute_delta_e.
    static func deltaE(_ first: (l: Double, a: Double, b: Double), _ second: (l: Double, a: Double, b: Double)) -> Double {
        let radians = Double.pi / 180
        let c1 = (first.a * first.a + first.b * first.b).squareRoot(), c2 = (second.a * second.a + second.b * second.b).squareRoot()
        let cMean7 = pow((c1 + c2) / 2, 7)
        let g = 0.5 * (1 - (cMean7 / (cMean7 + pow(25, 7))).squareRoot())
        let a1 = (1 + g) * first.a, a2 = (1 + g) * second.a
        let c1p = (a1 * a1 + first.b * first.b).squareRoot(), c2p = (a2 * a2 + second.b * second.b).squareRoot()
        func hue(_ b: Double, _ a: Double) -> Double {
            if a == 0 && b == 0 { return 0 }
            let h = atan2(b, a) / radians
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(first.b, a1), h2 = hue(second.b, a2)
        let dL = second.l - first.l, dC = c2p - c1p
        var dh = 0.0
        if c1p * c2p != 0 {
            dh = h2 - h1
            if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 }
        }
        let dH = 2 * (c1p * c2p).squareRoot() * sin(dh / 2 * radians)
        let lMean = (first.l + second.l) / 2, cMean = (c1p + c2p) / 2
        var hMean = h1 + h2
        if c1p * c2p != 0 {
            if abs(h1 - h2) > 180 { hMean = h1 + h2 < 360 ? (h1 + h2 + 360) / 2 : (h1 + h2 - 360) / 2 } else { hMean = (h1 + h2) / 2 }
        }
        let t = 1 - 0.17 * cos((hMean - 30) * radians) + 0.24 * cos(2 * hMean * radians)
            + 0.32 * cos((3 * hMean + 6) * radians) - 0.20 * cos((4 * hMean - 63) * radians)
        let theta = 30 * exp(-pow((hMean - 275) / 25, 2))
        let cMeanP7 = pow(cMean, 7)
        let rc = 2 * (cMeanP7 / (cMeanP7 + pow(25, 7))).squareRoot()
        let sl = 1 + 0.015 * pow(lMean - 50, 2) / (20 + pow(lMean - 50, 2)).squareRoot()
        let sc = 1 + 0.045 * cMean, sh = 1 + 0.015 * cMean * t
        let rt = -sin(2 * theta * radians) * rc
        let terms = pow(dL / sl, 2) + pow(dC / sc, 2) + pow(dH / sh, 2) + rt * (dC / sc) * (dH / sh)
        return max(0, terms).squareRoot()
    }
}

/// A question an import asks before it changes anything. It is asked
/// between project actions, never inside one, so the action lane is free
/// while the sheet is up; Cancel leaves the project as it was.
struct StudioImportPlate: Identifiable, Equatable {
    let id: Int
    let name: String
    let available: Bool
}

struct StudioImportSettingsError: Error {}

struct StudioImportQuestion: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Import STEP: detail and split (desktop StepMeshDialog).
        case step
        /// The file's colours, "#RRGGBB" in the core's cluster order
        /// (desktop TextureImportDialog, one page).
        case colors(palette: [String])
        case plate([StudioImportPlate])
        case recoverGeometry(append: Bool)
    }

    let id = UUID()
    /// The file's name as shown ("Bracket").
    let file: String
    let kind: Kind
}

enum StudioImportAnswer: Equatable {
    case cancel
    case step(StudioSTEPOptions)
    case plate(StudioImportPlate)
    case geometryOnly
    /// One choice per palette colour, in order.
    case colors([StudioImportColorChoice])
    /// Desktop's Skip: the shape only, on one filament.
    case oneColor
}


/// A cancelled secondary prompt leaves the previous workspace intact. A partial
/// batch has already opened content and must let the user see it and any error.
enum StudioImportResult: Equatable, Sendable {
    case success, partial, cancelled, failed
    var didOpen: Bool { self == .success || self == .partial }
}
