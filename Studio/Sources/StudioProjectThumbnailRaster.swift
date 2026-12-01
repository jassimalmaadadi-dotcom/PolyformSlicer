import Foundation
import CoreGraphics
import ImageIO
import UIKit
import Darwin

/// Bounded orthographic software z-buffer from the actual world-space faces.
/// No archive is opened and no surface is interpolated between input faces.
enum StudioProjectThumbnailRaster {
    static let width = 256, height = 192, maxFaces = 2_000_000, maxPixelTests = 30_000_000
    static func png(_ meshes: [SceneMesh]) -> Data? {
        struct Point { var x: Double; var y: Double; var z: Double }
        func project(_ v: ArraySlice<Float>) -> Point {
            let x = Double(v[v.startIndex]), y = Double(v[v.startIndex+1]), z = Double(v[v.startIndex+2])
            return Point(x: (x-y)*0.70710678, y: (x+y)*0.40824829-z*0.81649658, z: (x+y+z)*0.57735027)
        }
        let parts = meshes.filter { $0.volumeType == 0 }
        guard parts.reduce(0, { $0 + $1.vertices.count / 18 }) <= maxFaces else { return nil }
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        for mesh in parts {
            for i in stride(from: 0, to: mesh.vertices.count - mesh.vertices.count % 6, by: 6) {
                if Task.isCancelled { return nil }
                let xyz = mesh.vertices[i..<(i+3)]; guard xyz.allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }) else { return nil }
                let p = project(xyz); minX = min(minX,p.x); maxX = max(maxX,p.x); minY = min(minY,p.y); maxY = max(maxY,p.y)
            }
        }
        guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return nil }
        let scale = min(Double(width-16)/max(maxX-minX, 0.0001), Double(height-16)/max(maxY-minY, 0.0001))
        let left = (Double(width)-(maxX-minX)*scale)/2, top = (Double(height)-(maxY-minY)*scale)/2
        var rgba = [UInt8](repeating: 0, count: width*height*4), depth = [Double](repeating: -.infinity, count: width*height), work = 0, faces = 0
        for mesh in parts {
            let v = mesh.vertices
            for i in stride(from: 0, to: v.count-v.count%18, by: 18) {
                faces += 1; if faces.isMultiple(of: 1024) && Task.isCancelled { return nil }
                let a0 = project(v[i..<(i+3)]), b0 = project(v[(i+6)..<(i+9)]), c0 = project(v[(i+12)..<(i+15)])
                let a = Point(x:left+(a0.x-minX)*scale,y:top+(a0.y-minY)*scale,z:a0.z)
                let b = Point(x:left+(b0.x-minX)*scale,y:top+(b0.y-minY)*scale,z:b0.z)
                let c = Point(x:left+(c0.x-minX)*scale,y:top+(c0.y-minY)*scale,z:c0.z)
                let area = (b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x)
                if abs(area) < 1e-12 { continue }
                let x0=max(0,Int(floor(min(a.x,b.x,c.x)))), x1=min(width-1,Int(ceil(max(a.x,b.x,c.x))))
                let y0=max(0,Int(floor(min(a.y,b.y,c.y)))), y1=min(height-1,Int(ceil(max(a.y,b.y,c.y))))
                guard x0 <= x1 && y0 <= y1 else { continue }
                work += (x1-x0+1)*(y1-y0+1); guard work <= maxPixelTests else { return nil }
                let ux=Double(v[i+6]-v[i]), uy=Double(v[i+7]-v[i+1]), uz=Double(v[i+8]-v[i+2])
                let vx=Double(v[i+12]-v[i]), vy=Double(v[i+13]-v[i+1]), vz=Double(v[i+14]-v[i+2])
                let nx=uy*vz-uz*vy, ny=uz*vx-ux*vz, nz=ux*vy-uy*vx, norm=sqrt(nx*nx+ny*ny+nz*nz)
                let shade = norm > 0 ? 0.40 + 0.60 * abs((nx*0.35-ny*0.45+nz*0.82)/norm) : 0.4
                let tone = UInt8(max(0,min(255,Int(155*shade+55))))
                for y in y0...y1 { for x in x0...x1 {
                    let px=Double(x)+0.5, py=Double(y)+0.5
                    let w0=((b.x-px)*(c.y-py)-(b.y-py)*(c.x-px))/area
                    let w1=((c.x-px)*(a.y-py)-(c.y-py)*(a.x-px))/area, w2=1-w0-w1
                    if w0 < 0 || w1 < 0 || w2 < 0 { continue }
                    let z=w0*a.z+w1*b.z+w2*c.z, k=y*width+x
                    if z > depth[k] { depth[k]=z; rgba[4*k]=tone; rgba[4*k+1]=tone; rgba[4*k+2]=tone; rgba[4*k+3]=255 }
                } }
            }
        }
        guard rgba.contains(where: { $0 != 0 }), let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width*4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), output.length <= 512*1024 else { return nil }
        return output as Data
    }
}

/// Derived, purgeable, state-keyed assets; no project/recovery file is changed.
actor StudioProjectThumbnailAssets {
    static let shared = StudioProjectThumbnailAssets()
    private let cache = NSCache<NSString, UIImage>()
    init() { cache.countLimit = 64; cache.totalCostLimit = 16 * 1024 * 1024 }
    nonisolated static func location(project: UUID, state: UUID) -> URL? {
        guard let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return root.appendingPathComponent("Studio/ProjectThumbnails", isDirectory: true)
            .appendingPathComponent(project.uuidString + "-" + state.uuidString + ".png")
    }
    func image(project: UUID, state: UUID) -> UIImage? {
        let key = (project.uuidString + state.uuidString) as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let url = Self.location(project: project, state: state),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue > 0, size.intValue <= 512*1024,
              let data = try? Data(contentsOf: url), data.count <= 512*1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 512, height <= 512,
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let image = UIImage(cgImage: cg)
        cache.setObject(image, forKey: key, cost: width*height*4)
        return image
    }
    nonisolated static func publish(_ png: Data, project: UUID, state: UUID, root: URL) -> Bool {
        guard !Task.isCancelled, !png.isEmpty, png.count <= 512*1024,
              let current = try? StudioProjectLibrary.read(project, root: root), current.stateID == state, !current.isEmpty,
              let url = location(project: project, state: state) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temporary = url.deletingLastPathComponent().appendingPathComponent("pending-" + UUID().uuidString)
            let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            defer { _ = Darwin.unlink(temporary.path) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: png); try handle.synchronize()
            guard !Task.isCancelled else { return false }
            // A hard link publishes the complete file exclusively and atomically.
            return Darwin.link(temporary.path, url.path) == 0
        } catch { return false }
    }
}
