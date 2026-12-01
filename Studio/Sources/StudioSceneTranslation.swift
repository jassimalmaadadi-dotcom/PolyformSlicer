import Foundation
import simd

/// A translation changes no triangles or normals. Keep the first immutable
/// display mesh and apply the total Double offset to it on each move, avoiding
/// both a large native JSON transfer and accumulated Float rounding drift.
struct StudioSceneTranslationBase: Sendable {
    let vertices: [Float]
    let offset: SIMD3<Double>
    let baseID: String
    let displayID: String
}

enum StudioSceneTranslation {
    struct Result: Sendable {
        let meshes: [SceneMesh]
        let bases: [String: StudioSceneTranslationBase]
    }
    static func key(_ mesh: SceneMesh) -> String { mesh.objectID + "\u{1}" + mesh.instanceID + "\u{1}" + mesh.volumeID }
    static func apply(meshes: [SceneMesh], bases: [String: StudioSceneTranslationBase], objectID: String,
                      instanceID: String, delta: SIMD3<Double>, revision: UInt64) -> Result? {
        guard delta.x.isFinite, delta.y.isFinite, delta.z.isFinite else { return nil }
        var next: [SceneMesh] = [], updated = bases, found = false
        next.reserveCapacity(meshes.count)
        for mesh in meshes {
            guard mesh.objectID == objectID, mesh.instanceID == instanceID else { next.append(mesh); continue }
            guard !Task.isCancelled, mesh.vertices.count.isMultiple(of: 18) else { return nil }
            let key = key(mesh), previous = bases[key].flatMap { $0.displayID == mesh.id ? $0 : nil }
            let source = previous?.vertices ?? mesh.vertices
            let offset = (previous?.offset ?? .zero) + delta
            let baseID = previous?.baseID ?? mesh.id
            let id = baseID + "-move-" + String(revision)
            var vertices = source
            for position in stride(from: 0, to: vertices.count, by: 6) {
                if position.isMultiple(of: 6144), Task.isCancelled { return nil }
                for axis in 0..<3 {
                    let value = Double(source[position + axis]) + offset[axis]
                    guard value.isFinite, abs(value) <= Double(Float.greatestFiniteMagnitude) else { return nil }
                    vertices[position + axis] = Float(value)
                }
            }
            next.append(SceneMesh(id: id, objectID: mesh.objectID, instanceID: mesh.instanceID, vertices: vertices,
                                  colorIndex: mesh.colorIndex, volumeType: mesh.volumeType, volumeID: mesh.volumeID, isDisplayProxy: mesh.isDisplayProxy))
            updated[key] = .init(vertices: source, offset: offset, baseID: baseID, displayID: id)
            found = true
        }
        return found ? Result(meshes: next, bases: updated) : nil
    }
}

/// Native instance matrices use row-major 3×4 values on the recovery wire.
enum StudioPoseMatrix {
    static func decode(_ values: [Double]) -> simd_double4x4? {
        guard values.count == 12, values.allSatisfy(\.isFinite) else { return nil }
        var m = matrix_identity_double4x4
        for row in 0..<3 { for column in 0..<4 { m[column][row] = values[row * 4 + column] } }
        let determinant = simd_determinant(simd_double3x3(columns: (SIMD3(m[0].x, m[0].y, m[0].z), SIMD3(m[1].x, m[1].y, m[1].z), SIMD3(m[2].x, m[2].y, m[2].z))))
        guard determinant.isFinite, abs(determinant) >= 1e-12 else { return nil }
        return m
    }
    static func encode(_ matrix: simd_double4x4) -> [Double] {
        (0..<3).flatMap { row in (0..<4).map { matrix[$0][row] } }
    }
    static func matrix(_ instance: StudioInstance) -> simd_double4x4? {
        guard let linear = instance.linear, linear.count == 9, instance.offset.count == 3 else { return nil }
        return decode((0..<3).flatMap { row in (0..<3).map { linear[row * 3 + $0] } + [instance.offset[row]] })
    }
}

struct StudioScenePoseBase: Sendable {
    let vertices: [Float]
    let pose: simd_double4x4
    let displayID: String
    let baseID: String
    /// The exact pose which produced vertices. Nil for legacy/unknown bases.
    let placementPose: StudioPlacementPose?
    init(vertices: [Float], pose: simd_double4x4, displayID: String, baseID: String,
         placementPose: StudioPlacementPose? = nil) {
        self.vertices = vertices; self.pose = pose; self.displayID = displayID; self.baseID = baseID
        self.placementPose = placementPose
    }
}

/// Reposes the original immutable display mesh after native acceptance. Source
/// triangles stay in the engine; repeated turns never accumulate Float drift.
enum StudioScenePose {
    struct Result: Sendable {
        let meshes: [SceneMesh]
        let bases: [String: StudioScenePoseBase]
    }
    /// Seed immutable bases before native acceptance can publish a new pose.
    /// SwiftUI may redraw during the later detached conversion; its old display
    /// arrays must still be interpreted with their original exact pose.
    static func retainingBases(meshes: [SceneMesh], bases: [String: StudioScenePoseBase],
                               objects: [StudioObject]) -> [String: StudioScenePoseBase] {
        let instances = Dictionary(objects.flatMap { object in object.instances.map {
            (object.id + "\u{1}" + $0.id, $0)
        } }, uniquingKeysWith: { first, _ in first })
        var retained: [String: StudioScenePoseBase] = [:]
        for mesh in meshes {
            let key = StudioSceneTranslation.key(mesh)
            if let base = bases[key], base.displayID == mesh.id { retained[key] = base; continue }
            guard let instance = instances[mesh.objectID + "\u{1}" + mesh.instanceID],
                  let matrix = StudioPoseMatrix.matrix(instance) else { continue }
            retained[key] = .init(vertices: mesh.vertices, pose: matrix, displayID: mesh.id, baseID: mesh.id,
                                  placementPose: StudioPlacementPose(instance: instance))
        }
        return retained
    }

    static func apply(meshes: [SceneMesh], bases: [String: StudioScenePoseBase],
                      before: [StudioObject], after: [StudioObject], revision: UInt64) -> Result? {
        guard (!meshes.isEmpty || after.isEmpty), before.count == after.count, zip(before, after).allSatisfy({ a, b in
            a.id == b.id && a.volumes == b.volumes && a.instances.map(\.id) == b.instances.map(\.id)
        }) else { return nil }
        var old: [String: StudioInstance] = [:], new: [String: StudioInstance] = [:]
        for (a, b) in zip(before, after) { for (x, y) in zip(a.instances, b.instances) {
            old[a.id + "\u{1}" + x.id] = x; new[b.id + "\u{1}" + y.id] = y
        }}
        var output: [SceneMesh] = [], updated = bases
        for mesh in meshes {
            guard let a = old[mesh.objectID + "\u{1}" + mesh.instanceID], let b = new[mesh.objectID + "\u{1}" + mesh.instanceID],
                  let oldPose = StudioPoseMatrix.matrix(a), let newPose = StudioPoseMatrix.matrix(b),
                  mesh.vertices.count.isMultiple(of: 18) else { return nil }
            if oldPose == newPose { output.append(mesh); continue }
            let key = StudioSceneTranslation.key(mesh)
            let prior = bases[key].flatMap { $0.displayID == mesh.id ? $0 : nil }
            let source = prior?.vertices ?? mesh.vertices, basePose = prior?.pose ?? oldPose
            let delta = newPose * basePose.inverse
            let linear = simd_double3x3(columns: (SIMD3(delta[0].x, delta[0].y, delta[0].z), SIMD3(delta[1].x, delta[1].y, delta[1].z), SIMD3(delta[2].x, delta[2].y, delta[2].z)))
            let determinant = simd_determinant(linear)
            guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
            let normals = linear.inverse.transpose * (determinant < 0 ? -1.0 : 1.0)
            var vertices = source
            for position in stride(from: 0, to: source.count, by: 6) {
                if position.isMultiple(of: 6144), Task.isCancelled { return nil }
                let p = delta * SIMD4(Double(source[position]), Double(source[position+1]), Double(source[position+2]), 1)
                let n = normals * SIMD3(Double(source[position+3]), Double(source[position+4]), Double(source[position+5]))
                let length = simd_length(n)
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite, length.isFinite, length > 1e-12 else { return nil }
                for axis in 0..<3 {
                    guard abs(p[axis]) <= Double(Float.greatestFiniteMagnitude) else { return nil }
                    vertices[position+axis] = Float(p[axis]); vertices[position+3+axis] = Float(n[axis] / length)
                }
            }
            let id = (prior?.baseID ?? mesh.id) + "-pose-" + String(revision)
            output.append(SceneMesh(id: id, objectID: mesh.objectID, instanceID: mesh.instanceID, vertices: vertices,
                colorIndex: mesh.colorIndex, volumeType: mesh.volumeType, volumeID: mesh.volumeID, isDisplayProxy: mesh.isDisplayProxy))
            let placementPose: StudioPlacementPose?
            if let prior { placementPose = prior.placementPose }
            else { placementPose = StudioPlacementPose(instance: a) }
            updated[key] = .init(vertices: source, pose: basePose, displayID: id, baseID: prior?.baseID ?? mesh.id,
                                 placementPose: placementPose)
        }
        return Result(meshes: output, bases: updated)
    }
}
