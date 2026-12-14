import Darwin
import Foundation
#if targetEnvironment(simulator)
import UIKit
#endif

/// Local migration and a denial-only safeguard. Neither value grants sharing.
/// Remove the retired on-device report without decoding it or opening a queue.
struct StudioUsagePreferences {
    let defaults: UserDefaults
    let legacyFile: URL

    @MainActor static var application: Self {
        let files = FileManager.default
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if case .fixture(let id) = StudioUISessionAdmission.decide(environment: env) {
            let directory = files.temporaryDirectory.appendingPathComponent("Usage-\(id.uuidString)")
            let prefs = Self(defaults: UserDefaults(suiteName: "StudioUsage-\(id.uuidString)")!,
                             legacyFile: directory.appendingPathComponent("window.json"))
            if env["STUDIO_UI_TEST_USAGE_LEGACY"] == "1" {
                let pad = UIDevice.current.userInterfaceIdiom != .phone
                let now = Date()
                let summary: [String: Any] = [
                    "schema": 2, "receipt": UUID().uuidString, "platform": pad ? "ipad" : "iphone",
                    "cohortDay": Int(now.timeIntervalSince1970 / 86_400), "sliceAttempt": pad, "slice": pad,
                    "localConnection": true, "computerConnection": false, "companionConnection": false,
                    "printAttempt": true, "printStarted": true, "repeatUse": false, "active7": false, "active30": false
                ]
                do {
                    try files.createDirectory(at: directory, withIntermediateDirectories: true)
                    try JSONSerialization.data(withJSONObject: [
                        "consentedAt": now.timeIntervalSinceReferenceDate, "summary": summary
                    ]).write(to: prefs.legacyFile)
                    prefs.defaults.set(true, forKey: "studio.usageMilestones.consent")
                } catch { fatalError("Cannot create the isolated legacy usage fixture") }
            }
            return prefs
        }
        #endif
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(defaults: .standard, legacyFile: support.appendingPathComponent("UsageMilestones/window.json"))
    }

    func eraseLegacyUsage() throws {
        defaults.removeObject(forKey: "studio.usageMilestones.consent")
        try Self.eraseFile(legacyFile)
    }

    // If storage is temporarily unavailable, an old consent marker must never
    // resume delivery after the user turned the switch off.
    var revocationPending: Bool {
        get { defaults.bool(forKey: "studio.usageSharing.revocationPending") }
        nonmutating set {
            if newValue { defaults.set(true, forKey: "studio.usageSharing.revocationPending") }
            else { defaults.removeObject(forKey: "studio.usageSharing.revocationPending") }
        }
    }

    /// Delete only this file. Missing data is already clean. A directory or
    /// inaccessible path is a retryable failure, never a recursive deletion.
    static func eraseFile(_ file: URL) throws {
        guard unlink(file.path) != 0, errno != ENOENT else { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
