import Foundation
import simd

/// A full immutable 3MF plus a small cumulative translation journal. Callers
/// invalidate the checkpoint on every mutation other than instance translation.
enum StudioTranslationRecovery {
    static let byteLimit = 384 * 1024
    static let objectLimit = 4096
    static let axisLimit: Double = 1_000_000

    static func validSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func vector(_ value: [Double], bounded: Bool = false) -> Bool {
        value.count == 3 && value.allSatisfy { $0.isFinite && (!bounded || abs($0) <= axisLimit) }
    }

    struct Journal: Codable, Equatable, Sendable {
        struct Instance: Codable, Equatable, Sendable {
            let deltaMM: [Double]
            let deltaAffine: [Double]?
            let plateIndex: Int?
            enum CodingKeys: String, CodingKey { case deltaMM = "delta_mm", deltaAffine = "delta_affine", plateIndex = "plate_index" }
            init(deltaMM: [Double]) { self.deltaMM = deltaMM; deltaAffine = nil; plateIndex = nil }
            init(deltaAffine: [Double], plateIndex: Int) { deltaMM = []; self.deltaAffine = deltaAffine; self.plateIndex = plateIndex }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                deltaMM = try c.decodeIfPresent([Double].self, forKey: .deltaMM) ?? []
                deltaAffine = try c.decodeIfPresent([Double].self, forKey: .deltaAffine)
                plateIndex = try c.decodeIfPresent(Int.self, forKey: .plateIndex)
            }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                if let deltaAffine { try c.encode(deltaAffine, forKey: .deltaAffine); try c.encodeIfPresent(plateIndex, forKey: .plateIndex) }
                else { try c.encode(deltaMM, forKey: .deltaMM) }
            }
        }
        struct Object: Codable, Equatable, Sendable {
            let name: String
            let volumeCount: Int
            let instances: [Instance]
            enum CodingKeys: String, CodingKey { case name, volumeCount = "volume_count", instances }
        }
        let schemaVersion: Int
        let baseSHA256: String
        let objects: [Object]
        let plateCount: Int?
        let settings: [String: String]?
        enum CodingKeys: String, CodingKey { case schemaVersion = "schema_version", baseSHA256 = "base_sha256", objects, plateCount = "plate_count", settings }

        init(baseSHA256: String, objects: [Object]) {
            schemaVersion = 1; self.baseSHA256 = baseSHA256; self.objects = objects; plateCount = nil; settings = nil
        }
        init(baseSHA256: String, objects: [Object], plateCount: Int, settings: [String: String] = [:]) {
            schemaVersion = 2; self.baseSHA256 = baseSHA256; self.objects = objects; self.plateCount = plateCount; self.settings = settings.isEmpty ? nil : settings
        }
        private var isValid: Bool {
            guard settings == nil || (schemaVersion == 2 && settings?.count == 1 && settings?["layer_height"].map { !$0.isEmpty && $0.utf8.count <= 128 && Double($0).map { $0.isFinite && $0 > 0 } == true } == true),
                  (schemaVersion == 1 && plateCount == nil) || (schemaVersion == 2 && (1...36).contains(plateCount ?? 0)),
                  validSHA256(baseSHA256), !objects.isEmpty, objects.count <= objectLimit,
                  Set(objects.map(\.name)).count == objects.count else { return false }
            return objects.allSatisfy { object in
                guard !object.name.isEmpty, object.name.utf8.count <= 2048, (1...4096).contains(object.volumeCount),
                      object.instances.count == 1 else { return false }
                let pose = object.instances[0]
                if schemaVersion == 1 { return pose.deltaAffine == nil && pose.plateIndex == nil && vector(pose.deltaMM, bounded: true) }
                guard pose.deltaMM.isEmpty, let matrix = pose.deltaAffine, StudioPoseMatrix.decode(matrix) != nil,
                      let plate = pose.plateIndex, plate >= -1, plate < (plateCount ?? 0) else { return false }
                return matrix.enumerated().allSatisfy { abs($0.element) <= ($0.offset % 4 == 3 ? axisLimit : 1000) }
            }
        }
        func encoded() -> Data? {
            guard isValid else { return nil }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self), data.count <= byteLimit else { return nil }
            return data
        }
        static func decode(_ data: Data) -> Journal? {
            guard data.count <= byteLimit,
                  let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let schema = raw["schema_version"] as? Int, schema == 1 || schema == 2,
                  Set(raw.keys) == (schema == 1 ? Set(["schema_version", "base_sha256", "objects"]) : Set(["schema_version", "base_sha256", "objects", "plate_count"] + (raw["settings"] == nil ? [] : ["settings"]))),
                  let objects = raw["objects"] as? [[String: Any]], objects.count <= objectLimit,
                  objects.allSatisfy({ object in
                      guard Set(object.keys) == ["name", "volume_count", "instances"],
                            let instances = object["instances"] as? [[String: Any]], instances.count == 1 else { return false }
                      return Set(instances[0].keys) == (schema == 1 ? ["delta_mm"] : ["delta_affine", "plate_index"])
                  }),
                  let journal = try? JSONDecoder().decode(Journal.self, from: data), journal.isValid else { return nil }
            return journal
        }
    }

    private struct VolumePose: Equatable, Sendable {
        let id: String
        let offset: [Double]
        let rotation: [Double]
        let scale: [Double]
    }
    private struct LinearPose: Equatable, Sendable {
        let id: String
        let rotation: [Double]
        let scale: [Double]
        let mirror: [Double]
        let linear: [Double]?
        let printable: Bool
    }
    private struct ObjectPose: Sendable {
        let id: String
        let name: String
        let volumes: [VolumePose]
        let instance: LinearPose
        let offset: [Double]
        func compatible(with other: ObjectPose) -> Bool {
            id == other.id && name == other.name && volumes == other.volumes && instance == other.instance
        }
    }
    private static func poses(_ objects: [StudioObject]) -> [ObjectPose]? {
        guard !objects.isEmpty, objects.count <= objectLimit,
              Set(objects.map(\.id)).count == objects.count,
              Set(objects.map(\.name)).count == objects.count else { return nil }
        var result: [ObjectPose] = []
        for object in objects {
            guard !object.id.isEmpty, !object.name.isEmpty, object.name.utf8.count <= 2048,
                  (1...4096).contains(object.volumes.count),
                  Set(object.volumes.map(\.id)).count == object.volumes.count,
                  object.instances.count == 1, let instance = object.instances.first,
                  !instance.id.isEmpty, vector(instance.offset, bounded: true),
                  vector(instance.rotation), vector(instance.scale), vector(instance.mirror),
                  instance.linear.map({ $0.count == 9 && $0.allSatisfy(\.isFinite) }) ?? true else { return nil }
            var volumes: [VolumePose] = []
            for volume in object.volumes {
                guard !volume.id.isEmpty, vector(volume.offset), vector(volume.rotation), vector(volume.scale) else { return nil }
                volumes.append(VolumePose(id: volume.id, offset: volume.offset, rotation: volume.rotation, scale: volume.scale))
            }
            result.append(ObjectPose(id: object.id, name: object.name, volumes: volumes,
                instance: LinearPose(id: instance.id, rotation: instance.rotation, scale: instance.scale,
                    mirror: instance.mirror, linear: instance.linear, printable: instance.printable), offset: instance.offset))
        }
        return result
    }

    struct Checkpoint: Sendable {
        let baseSHA256: String
        private let objects: [ObjectPose]
        private let baseOffsets: [[Double]]
        private var poseBases: [simd_double4x4]? = nil
        private var layout: StudioPlateLayout? = nil
        private var translationEligible = true

        /// On native replay, baseOffsets follows restored document.objects /
        /// instances order, before deltas. Never infer these from world bounds.
        static func capture(objects: [StudioObject], baseSHA256: String, plateCount: Int,
                            baseOffsets: [[[Double]]]? = nil) -> Checkpoint? {
            guard plateCount == 1, validSHA256(baseSHA256), let captured = poses(objects) else { return nil }
            if let baseOffsets {
                guard baseOffsets.count == captured.count,
                      baseOffsets.allSatisfy({ $0.count == 1 && vector($0[0], bounded: true) }) else { return nil }
            }
            return Checkpoint(baseSHA256: baseSHA256, objects: captured,
                baseOffsets: baseOffsets?.map { $0[0] } ?? captured.map(\.offset))
        }

        /// Affine edits retain the full checkpoint, including all plate data.
        /// Native replay composes this world-space delta with its imported base,
        /// so 3MF's local mesh normalization never changes the intended pose.
        static func capturePoses(objects: [StudioObject], baseSHA256: String, layout: StudioPlateLayout,
                                 baseMatrices: [[[Double]]]? = nil) -> Checkpoint? {
            guard validSHA256(baseSHA256), (1...36).contains(layout.count), let captured = poses(objects) else { return nil }
            var matrices: [simd_double4x4] = []
            if let baseMatrices {
                guard baseMatrices.count == captured.count else { return nil }
                for value in baseMatrices {
                    guard value.count == 1, let matrix = StudioPoseMatrix.decode(value[0]) else { return nil }
                    matrices.append(matrix)
                }
            } else {
                for object in objects {
                    guard let instance = object.instances.first, let matrix = StudioPoseMatrix.matrix(instance) else { return nil }
                    matrices.append(matrix)
                }
            }
            var checkpoint = Checkpoint(baseSHA256: baseSHA256, objects: captured, baseOffsets: captured.map(\.offset))
            checkpoint.poseBases = matrices; checkpoint.layout = layout; checkpoint.translationEligible = baseMatrices == nil
            return checkpoint
        }
        func journal(objects: [StudioObject], layout: StudioPlateLayout, settings: [String: String] = [:]) -> Data? {
            if settings.isEmpty, poseBases != nil, self.layout?.count == 1, let translation = journal(objects: objects, plateCount: layout.count) { return translation }
            guard let bases = poseBases, let original = self.layout, original.count == layout.count,
                  let current = poses(objects), current.count == self.objects.count else { return nil }
            // A pose journal cannot change plate configuration or identity.
            for (a, b) in zip(original.plates, layout.plates) {
                guard a.index == b.index, a.name == b.name, a.locked == b.locked, a.origin == b.origin,
                      a.size == b.size, a.settings == b.settings, a.effectiveBedType == b.effectiveBedType,
                      a.effectivePrintSequence == b.effectivePrintSequence, a.effectiveSpiral == b.effectiveSpiral else { return nil }
            }
            var rows: [Journal.Object] = []
            for index in current.indices {
                let a = self.objects[index], b = current[index]
                guard a.id == b.id, a.name == b.name, a.volumes == b.volumes,
                      a.instance.id == b.instance.id, a.instance.printable == b.instance.printable,
                      let instance = objects[index].instances.first, let matrix = StudioPoseMatrix.matrix(instance) else { return nil }
                let memberships = layout.plates.filter { $0.members.contains { $0.objectID == b.id && $0.instanceID == b.instance.id } }
                guard memberships.count <= 1 else { return nil }
                let delta = StudioPoseMatrix.encode(matrix * bases[index].inverse)
                rows.append(.init(name: b.name, volumeCount: b.volumes.count,
                    instances: [.init(deltaAffine: delta, plateIndex: memberships.first?.index ?? -1)]))
            }
            return Journal(baseSHA256: baseSHA256, objects: rows, plateCount: layout.count, settings: settings).encoded()
        }

        /// Deltas are cumulative from the full checkpoint, never from the last
        /// journal. Exact identity/linear comparisons decline to a full save.
        func journal(objects: [StudioObject], plateCount: Int = 1) -> Data? {
            guard translationEligible, plateCount == 1, let current = poses(objects), current.count == self.objects.count else { return nil }
            var rows: [Journal.Object] = []
            for index in current.indices {
                guard self.objects[index].compatible(with: current[index]) else { return nil }
                let delta = zip(current[index].offset, baseOffsets[index]).map { $0.0 - $0.1 }
                guard vector(delta, bounded: true) else { return nil }
                rows.append(Journal.Object(name: current[index].name, volumeCount: current[index].volumes.count,
                    instances: [Journal.Instance(deltaMM: delta)]))
            }
            return Journal(baseSHA256: baseSHA256, objects: rows).encoded()
        }
    }
}
