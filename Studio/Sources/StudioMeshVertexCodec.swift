import Foundation
import CoreFoundation

/// Bounded in-process display data. This never changes the engine's source
/// mesh or slicing precision; it replaces arrays of boxed JSON numbers.
enum StudioMeshVertexCodec {
    static let maximumFloatCount = 18 * 1_000_000
    static func decode(_ mesh: [String: Any], cached: [Float]? = nil) throws -> [Float] {
        func invalid() -> StudioProblem { .message("The model display data could not be read. Reopen the project before editing it again.") }
        if let encoded = mesh["vertices_f32le_base64"] as? String {
            guard mesh["vertices"] == nil, let countValue = mesh["vertex_float_count"] as? NSNumber,
                  CFGetTypeID(countValue) != CFBooleanGetTypeID(),
                  countValue.doubleValue.isFinite, countValue.doubleValue == Double(countValue.intValue),
                  countValue.intValue >= 0, countValue.intValue <= maximumFloatCount,
                  countValue.intValue.isMultiple(of: 18) else { throw invalid() }
            let count = countValue.intValue, bytes = count * 4
            guard encoded.utf8.count == ((bytes + 2) / 3) * 4,
                  let data = Data(base64Encoded: encoded), data.count == bytes else { throw invalid() }
            var floats = [Float](repeating: 0, count: count)
            _ = floats.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            // Native wire order is explicit even though supported iPads are LE.
            if UInt32(littleEndian: 0x01020304) != 0x01020304 {
                for i in floats.indices { floats[i] = Float(bitPattern: UInt32(littleEndian: floats[i].bitPattern)) }
            }
            guard floats.allSatisfy(\.isFinite) else { throw invalid() }
            if let cached, cached.count == count, cached.allSatisfy(\.isFinite) { return cached }
            return floats
        }
        guard mesh["vertex_float_count"] == nil, mesh["vertices_f32le_base64"] == nil,
              let numbers = mesh["vertices"] as? [NSNumber], numbers.count <= maximumFloatCount,
              numbers.count.isMultiple(of: 18) else { throw invalid() }
        let floats = cached.flatMap { $0.count == numbers.count ? $0 : nil } ?? numbers.map(\.floatValue)
        guard floats.allSatisfy(\.isFinite) else { throw invalid() }
        return floats
    }
}
