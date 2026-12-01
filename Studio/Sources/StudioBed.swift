import CoreGraphics
import Foundation
import Metal
import simd
import SwiftUI

/// Desktop's 3D bed for a Bambu printer (Bed3D and PartPlate): the printer's
/// bed model under each plate, its logo on the selected plate, the grid and
/// the exclude area, using desktop's colours for the current appearance.
struct StudioBedLook: Equatable, Sendable {
    /// The machine model's `bed_model` (e.g. bbl-3dp-H2C.stl).
    var model: URL?
    /// The machine model's `bed_texture` (e.g. bbl-3dp-logo.svg).
    var texture: URL?
    /// The printer preset's `bed_exclude_area`, in plate millimetres.
    var excludeArea: [SIMD2<Float>] = []

    /// Pinned desktop source: 3DBed.cpp DEFAULT_MODEL_COLOR[_DARK] and
    /// PartPlate.cpp UNSELECT / LINE_TOP / LINE_TOP_SEL colours.
    struct Palette: Equatable, Sendable {
        let model, unselected, grid, selectedGrid: SIMD4<Float>
    }
    static func palette(light: Bool) -> Palette {
        light
            ? Palette(model: SIMD4(0.3255, 0.337, 0.337, 1),
                      unselected: SIMD4(0.82, 0.82, 0.82, 1),
                      grid: SIMD4(0.89, 0.89, 0.89, 1),
                      selectedGrid: SIMD4(0.5294, 0.5451, 0.5333, 1))
            : Palette(model: SIMD4(0.255, 0.255, 0.283, 1),
                      unselected: SIMD4(0.384, 0.384, 0.412, 1),
                      grid: SIMD4(0.431, 0.431, 0.463, 1),
                      selectedGrid: SIMD4(0.298, 0.298, 0.3333, 1))
    }
    // Desktop's custom-bed fallback is independent of its appearance.
    static let customBedColor = SIMD4<Float>(0.3255, 0.337, 0.337, 1)
    /// The exclude area: the bed model's grey lifted about 9 % toward white
    /// (desktop's flat light tiles were the brightest thing on the canvas),
    /// with a diagonal hatch on top (`excludeHatchColor`, `hatch`).
    static let excludeColor = SIMD4<Float>(0.322, 0.322, 0.348, 1)
    static let excludeHatchColor = SIMD4<Float>(0.47, 0.47, 0.50, 0.75)
    /// Hatch line spacing (mm, measured along X).
    static let excludeHatchSpacing: Float = 3
    /// Desktop's GROUND_Z: the grid, plate fills and logo sit just under 0.
    static let groundZ: Float = -0.04
    /// Bed3D::update_model_offset for "bbl-3dp-" models: down 0.41 below the ground.
    static let modelZ: Float = -0.41 + groundZ

    /// The look for a printer, from the bundled profiles: `printerModel` is
    /// the preset's printer_model ("Bambu Lab H2C"), `excludeArea` its
    /// bed_exclude_area ("0x0,18x0,18x28,0x28").
    static func forPrinter(_ printerModel: String?, excludeArea: String?,
                           profiles: URL = Bundle.main.bundleURL.appendingPathComponent("CoreResources/profiles")) -> StudioBedLook {
        var look = StudioBedLook(excludeArea: points(excludeArea))
        guard let printerModel, !printerModel.isEmpty else { return look }
        (look.model, look.texture) = StudioBedAssets.shared.machineFiles(printerModel, profiles: profiles)
        return look
    }

    /// "0x0,18x0,18x28" as points; a value without three points is no area.
    static func points(_ value: String?) -> [SIMD2<Float>] {
        let points = (value ?? "").split(separator: ",").compactMap { pair -> SIMD2<Float>? in
            let parts = pair.split(separator: "x")
            guard parts.count == 2, let x = Float(parts[0].trimmingCharacters(in: .whitespaces)),
                  let y = Float(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            return SIMD2(x, y)
        }
        return points.count >= 3 ? points : []
    }

    /// The exclude area's hatch: 45° lines (x − y constant) every `spacing`
    /// mm, cut to the polygon (any simple polygon, by even-odd crossings).
    static func hatch(_ area: [SIMD2<Float>], spacing: Float = excludeHatchSpacing) -> [(SIMD2<Float>, SIMD2<Float>)] {
        guard area.count >= 3, spacing > 0, area.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return [] }
        // In (u, v) = (x − y, y) a hatch line is u = constant.
        let us = area.map { $0.x - $0.y }
        guard let low = us.min(), let high = us.max(), (high - low) / spacing < 10_000 else { return [] }
        var lines: [(SIMD2<Float>, SIMD2<Float>)] = []
        var u = (low / spacing).rounded(.up) * spacing
        while u <= high {
            // Where the line crosses each edge, in v, half-open so a shared corner counts once.
            var crossings: [Float] = []
            for index in area.indices {
                let a = area[index], b = area[(index + 1) % area.count]
                let ua = us[index], ub = us[(index + 1) % area.count]
                guard (ua <= u && u < ub) || (ub <= u && u < ua) else { continue }
                let t = (u - ua) / (ub - ua)
                crossings.append(a.y + (b.y - a.y) * t)
            }
            crossings.sort()
            var index = 0
            while index + 1 < crossings.count {
                let v0 = crossings[index], v1 = crossings[index + 1]
                if v1 - v0 > 0.0001 { lines.append((SIMD2(u + v0, v0), SIMD2(u + v1, v1))) }
                index += 2
            }
            u += spacing
        }
        return lines
    }
}

/// A bed model's triangles, ready for the mesh pipeline (position, normal).
struct StudioBedModel: Sendable {
    var vertices: [Float]
    var minimum: SIMD3<Float>
    var maximum: SIMD3<Float>

    /// Binary or ASCII STL. Face normals come from the corners (the file's own
    /// are often zero).
    static func load(_ url: URL) -> StudioBedModel? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 84 else { return nil }
        var triangles: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = []
        let count = data.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 80, as: UInt32.self).littleEndian) }
        if data.count == 84 + count * 50 {
            triangles.reserveCapacity(count)
            data.withUnsafeBytes { bytes in
                func vector(_ offset: Int) -> SIMD3<Float> {
                    SIMD3((0..<3).map { Float(bitPattern: bytes.loadUnaligned(fromByteOffset: offset + $0 * 4, as: UInt32.self).littleEndian) })
                }
                for index in 0..<count {
                    let base = 84 + index * 50 + 12
                    triangles.append((vector(base), vector(base + 12), vector(base + 24)))
                }
            }
        } else if let text = String(data: data, encoding: .ascii) {
            var corners: [SIMD3<Float>] = []
            for line in text.split(whereSeparator: \.isNewline) {
                let words = line.split(separator: " ", omittingEmptySubsequences: true)
                guard words.count == 4, words[0] == "vertex", let x = Float(words[1]), let y = Float(words[2]), let z = Float(words[3]) else { continue }
                corners.append(SIMD3(x, y, z))
                if corners.count == 3 { triangles.append((corners[0], corners[1], corners[2])); corners = [] }
            }
        }
        guard !triangles.isEmpty else { return nil }
        var vertices: [Float] = []
        vertices.reserveCapacity(triangles.count * 18)
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for (a, b, c) in triangles {
            let cross = simd_cross(b - a, c - a)
            let normal = simd_length(cross) > 1e-12 ? simd_normalize(cross) : SIMD3<Float>(0, 0, 1)
            for corner in [a, b, c] {
                vertices += [corner.x, corner.y, corner.z, normal.x, normal.y, normal.z]
                low = simd_min(low, corner); high = simd_max(high, corner)
            }
        }
        guard low.x.isFinite, high.x.isFinite else { return nil }
        return StudioBedModel(vertices: vertices, minimum: low, maximum: high)
    }
}

/// Draws a bed logo SVG the way desktop's plates use it: the simple shapes
/// Bambu's logos are made of (rect, and paths of absolute M, L, H, V, C and
/// Z), filled with their colours on a clear background.
enum StudioBedLogo {
    /// RGBA, premultiplied, row 0 at the SVG's top; nil when it can't be read.
    static func render(_ url: URL, longestSide: Int = 2048) -> (pixels: [UInt8], width: Int, height: Int)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return render(svg: text, longestSide: longestSide)
    }

    static func render(svg text: String, longestSide: Int) -> (pixels: [UInt8], width: Int, height: Int)? {
        guard let box = viewBox(text), box.width > 0, box.height > 0 else { return nil }
        let scale = Double(longestSide) / max(box.width, box.height)
        let width = max(1, Int((box.width * scale).rounded())), height = max(1, Int((box.height * scale).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // SVG's y runs down: flip so its top lands in the first row.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            context.translateBy(x: -box.minX, y: -box.minY)
            for element in elements(text) {
                guard let fill = element.attributes["fill"].flatMap(color) else { continue }
                let path = CGMutablePath()
                if element.name == "rect" {
                    let value = { (key: String) in Double(element.attributes[key] ?? "") ?? 0 }
                    path.addRect(CGRect(x: value("x"), y: value("y"), width: value("width"), height: value("height")))
                } else if element.name == "path", let d = element.attributes["d"] {
                    addPath(d, to: path)
                } else {
                    continue
                }
                context.addPath(path)
                context.setFillColor(fill)
                context.fillPath(using: element.attributes["fill-rule"] == "evenodd" ? .evenOdd : .winding)
            }
            return true
        }
        return drawn ? (pixels, width, height) : nil
    }

    private static func viewBox(_ text: String) -> CGRect? {
        guard let svg = elements(text).first(where: { $0.name == "svg" }) else { return nil }
        if let box = svg.attributes["viewBox"] {
            let values = box.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
            if values.count == 4 { return CGRect(x: values[0], y: values[1], width: values[2], height: values[3]) }
        }
        guard let width = Double(svg.attributes["width"] ?? ""), let height = Double(svg.attributes["height"] ?? "") else { return nil }
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    /// Each tag's name and attributes, in order.
    private static func elements(_ text: String) -> [(name: String, attributes: [String: String])] {
        var result: [(String, [String: String])] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "<") {
            guard let close = rest[open...].firstIndex(of: ">") else { break }
            let tag = rest[rest.index(after: open)..<close]
            rest = rest[rest.index(after: close)...]
            guard let first = tag.first, first.isLetter else { continue }
            let name = String(tag.prefix { !$0.isWhitespace && $0 != "/" })
            var attributes: [String: String] = [:]
            var scan = tag.dropFirst(name.count)
            while let equals = scan.firstIndex(of: "=") {
                let key = scan[..<equals].trimmingCharacters(in: .whitespacesAndNewlines)
                let afterEquals = scan[scan.index(after: equals)...].drop { $0.isWhitespace }
                guard let quote = afterEquals.first, quote == "\"" || quote == "'" else { break }
                let valueStart = afterEquals.index(after: afterEquals.startIndex)
                guard let valueEnd = afterEquals[valueStart...].firstIndex(of: quote) else { break }
                attributes[key] = String(afterEquals[valueStart..<valueEnd])
                scan = afterEquals[afterEquals.index(after: valueEnd)...]
            }
            result.append((name, attributes))
        }
        return result
    }

    /// "#CFD2D3", "#444" or "none".
    private static func color(_ value: String) -> CGColor? {
        var hex = value.trimmingCharacters(in: .whitespaces)
        guard hex.hasPrefix("#") else { return nil }
        hex.removeFirst()
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { return nil }
        return CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                       blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    /// Absolute M, L, H, V, C and Z (and their relative forms), as a path.
    static func addPath(_ d: String, to path: CGMutablePath) {
        var tokens: [String] = []
        var number = ""
        func flush() { if !number.isEmpty { tokens.append(number); number = "" } }
        for character in d {
            if character.isLetter && character != "e" && character != "E" {
                flush(); tokens.append(String(character))
            } else if character == "-" && !(number.last == "e" || number.last == "E") {
                flush(); number.append(character)
            } else if character == "," || character.isWhitespace {
                flush()
            } else if character == "." && number.contains(".") && !number.contains("e") {
                flush(); number = "."
            } else {
                number.append(character)
            }
        }
        flush()
        var index = 0, command: Character = "M"
        var current = CGPoint.zero, start = CGPoint.zero
        func next() -> CGFloat? {
            guard index < tokens.count, let value = Double(tokens[index]) else { return nil }
            index += 1
            return CGFloat(value)
        }
        while index < tokens.count {
            if let letter = tokens[index].first, letter.isLetter {
                command = letter; index += 1
                if command == "Z" || command == "z" { path.closeSubpath(); current = start; continue }
            }
            let relative = command.isLowercase
            let origin = relative ? current : .zero
            switch command.uppercased() {
            case "M":
                guard let x = next(), let y = next() else { return }
                current = CGPoint(x: origin.x + x, y: origin.y + y); start = current
                path.move(to: current)
                command = relative ? "l" : "L"
            case "L":
                guard let x = next(), let y = next() else { return }
                current = CGPoint(x: origin.x + x, y: origin.y + y)
                path.addLine(to: current)
            case "H":
                guard let x = next() else { return }
                current.x = origin.x + x
                path.addLine(to: current)
            case "V":
                guard let y = next() else { return }
                current.y = (relative ? current.y : 0) + y
                path.addLine(to: current)
            case "C":
                guard let x1 = next(), let y1 = next(), let x2 = next(), let y2 = next(), let x = next(), let y = next() else { return }
                let control1 = CGPoint(x: origin.x + x1, y: origin.y + y1), control2 = CGPoint(x: origin.x + x2, y: origin.y + y2)
                current = CGPoint(x: origin.x + x, y: origin.y + y)
                path.addCurve(to: current, control1: control1, control2: control2)
            default:
                // A command these logos don't use: stop rather than draw it wrong.
                return
            }
        }
    }
}

/// Bed models and logo textures, read once and shared by every canvas.
final class StudioBedAssets: @unchecked Sendable {
    static let shared = StudioBedAssets()
    private let lock = NSLock()
    private var models: [URL: StudioBedModel?] = [:]
    private var textures: [String: MTLTexture] = [:]
    private var machines: [String: (model: URL?, texture: URL?)] = [:]

    func model(_ url: URL) -> StudioBedModel? {
        lock.lock(); defer { lock.unlock() }
        if let cached = models[url] { return cached }
        let loaded = StudioBedModel.load(url)
        models[url] = .some(loaded)
        return loaded
    }

    /// The logo as a mipmapped texture for `device` (desktop draws it at up to 2048 px).
    func logo(_ url: URL, device: MTLDevice, queue: MTLCommandQueue?) -> MTLTexture? {
        let key = "\(device.registryID)|\(url.path)"
        lock.lock(); defer { lock.unlock() }
        if let cached = textures[key] { return cached }
        guard let image = StudioBedLogo.render(url) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width, height: image.height,
                                                                  mipmapped: true)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        image.pixels.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0, withBytes: base,
                            bytesPerRow: image.width * 4)
        }
        if let command = queue?.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            command.commit()
        }
        textures[key] = texture
        return texture
    }

    /// A machine model's bed files (its profile JSON's bed_model and bed_texture).
    func machineFiles(_ printerModel: String, profiles: URL) -> (model: URL?, texture: URL?) {
        lock.lock(); defer { lock.unlock() }
        let key = profiles.path + "|" + printerModel
        if let cached = machines[key] { return cached }
        var found: (model: URL?, texture: URL?) = (nil, nil)
        let machine = profiles.appendingPathComponent("BBL/machine/\(printerModel).json")
        if !printerModel.contains("/"), let data = try? Data(contentsOf: machine),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            func file(_ key: String) -> URL? {
                guard let name = json[key] as? String, !name.isEmpty, !name.contains("/") else { return nil }
                let url = profiles.appendingPathComponent("BBL/" + name)
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
            found = (file("bed_model"), file("bed_texture"))
        }
        machines[key] = found
        return found
    }
}

private struct StudioBedLookKey: EnvironmentKey {
    static let defaultValue = StudioBedLook()
}

extension EnvironmentValues {
    /// The printer's bed for every canvas below (the main canvas, the print
    /// sheet's and the print panel's plate pictures).
    var studioBedLook: StudioBedLook {
        get { self[StudioBedLookKey.self] }
        set { self[StudioBedLookKey.self] = newValue }
    }
}
