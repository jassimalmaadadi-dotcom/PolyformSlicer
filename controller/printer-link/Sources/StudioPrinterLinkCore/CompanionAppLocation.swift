import Darwin
import Foundation

/// Where the app may run from (§3.6). The app path is written into the
/// LaunchAgents and the seals, so a copy run from Downloads or a disk image
/// would leave services that fail after a restart.
enum CompanionAppLocation {
    enum Verdict: Equatable {
        case ok
        /// M0: not in /Applications or ~/Applications (or translocated, on a disk image, read-only, through a link).
        case wrongPlace
        /// M0b: another copy is the one set up on this Mac.
        case anotherCopy
    }

    struct Probe {
        /// True when the path component is a symbolic link.
        var isLink: (String) -> Bool
        /// True when the volume holding the path is mounted read-only.
        var readOnly: (String) -> Bool

        static let system = Probe(isLink: { path in
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
        }, readOnly: { path in
            var info = statfs()
            return statfs(path, &info) != 0 || info.f_flags & UInt32(MNT_RDONLY) != 0
        })
    }

    /// `installedApp` is the `app` of an existing installation.json, if any.
    static func check(bundle: URL, home: URL, installedApp: String?, probe: Probe = .system) -> Verdict {
        let path = bundle.standardizedFileURL.path
        guard bundle.isFileURL, path.hasPrefix("/"), path.hasSuffix(".app"), !path.contains("/AppTranslocation/"),
              !path.hasPrefix("/Volumes/"), !path.hasPrefix("/private/var/folders/") else { return .wrongPlace }
        let parent = (path as NSString).deletingLastPathComponent
        let homeApplications = home.standardizedFileURL.path + "/Applications"
        guard parent == "/Applications" || parent == homeApplications else { return .wrongPlace }
        // No link anywhere on the way (the home folder itself included).
        var prefix = ""
        for component in path.split(separator: "/") {
            prefix += "/" + component
            if probe.isLink(prefix) { return .wrongPlace }
        }
        if probe.readOnly(path) { return .wrongPlace }
        if let installedApp, installedApp != path { return .anotherCopy }
        return .ok
    }
}

/// Keep the Mac awake on AC power while away-from-home relaying runs (§3.8, owner decision Q5).
enum CompanionPowerPolicy {
    static let defaultsKey = "KeepAwakeOnPower"
    static let reason = "Polyform Slicer Companion keeps your printer reachable while you're away"
    static let pollSeconds: TimeInterval = 60

    /// On by default; the window's checkbox turns it off.
    static func enabled(stored: Any?) -> Bool { (stored as? Bool) ?? true }

    /// Hold the assertion only on AC power and only when enabled. Never on battery.
    static func shouldHold(onACPower: Bool, enabled: Bool) -> Bool { onACPower && enabled }
}
