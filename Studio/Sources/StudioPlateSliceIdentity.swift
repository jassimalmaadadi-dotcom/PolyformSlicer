import Foundation
import CoreFoundation

/// The source artifact remains immutable and revision-bound. A native input
/// fingerprint proves whether that same toolpath also describes a later
/// document. A retained native token can rebuild package metadata separately.
struct StudioPlateSliceIdentity: Equatable, Sendable {
    let inputID: String
    let token: String
    let artifactRevision: UInt64

    init?(response: [String: Any], report: [String: Any], expectedRevision: UInt64) {
        guard let inputID = Self.fingerprint(response["slice_input_id"]),
              inputID == Self.fingerprint(report["slice_input_id"]),
              let token = response["retained_slice_token"] as? String,
              token == report["retained_slice_token"] as? String,
              !token.isEmpty, token.utf8.count <= 128,
              token.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }),
              let artifactRevision = Self.revision(response["artifact_revision"]),
              artifactRevision == Self.revision(report["artifact_revision"]),
              artifactRevision <= expectedRevision else { return nil }
        self.inputID = inputID; self.token = token; self.artifactRevision = artifactRevision
    }

    /// Only an explicit successful cache miss may request a fresh slice.
    /// Corruption, cancellation, stale revisions and malformed replies retain
    /// their error boundary instead of silently starting expensive new work.
    static func safeCacheMiss(_ response: [String: Any], expectedRevision: UInt64, plate: Int) -> Bool {
        guard let expectedPlate = UInt64(exactly: plate), expectedPlate < 36 else { return false }
        func flag(_ key: String, equals expected: Bool) -> Bool {
            guard let number = response[key] as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            return number.boolValue == expected
        }
        return flag("success", equals: true) && flag("reused", equals: false) &&
            flag("canceled", equals: false) && flag("stale", equals: false) &&
            revision(response["revision"]) == expectedRevision &&
            revision(response["plate"]) == expectedPlate &&
            response["error"] as? String == ""
    }

    static func hasIdentityFields(_ value: [String: Any]) -> Bool {
        ["slice_input_id", "retained_slice_token", "artifact_revision"].contains { value[$0] != nil }
    }

    static func fingerprint(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count == 64,
              text.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        return text.lowercased()
    }

    static func revision(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let result = UInt64(number.stringValue), result != UInt64.max else { return nil }
        return result
    }

    /// Missing/unusable producer identities never authorize cross-revision
    /// reuse. Repeated or malformed plate identities fail the whole proof.
    static func dependencies(_ document: [String: Any]) -> [Int: String] {
        guard let view = document["plate_view"] as? [String: Any],
              let plates = view["plates"] as? [[String: Any]], plates.count <= 36 else { return [:] }
        var seen = Set<Int>(), result: [Int: String] = [:]
        for plate in plates {
            guard let raw = revision(plate["index"]), raw < 36,
                  seen.insert(Int(raw)).inserted else { return [:] }
            guard let value = plate["slice_input_id"], !(value is NSNull) else { continue }
            guard let input = fingerprint(value) else { return [:] }
            result[Int(raw)] = input
        }
        return result
    }
}
