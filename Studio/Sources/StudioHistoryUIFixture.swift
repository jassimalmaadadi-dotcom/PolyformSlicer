#if targetEnvironment(simulator)
import Darwin
import Foundation

/// Test-only real project/history files in an exclusive, isolated session.
enum StudioHistoryUIFixture {
    enum Failure: Error { case invalidScope, existingPath, filesystem }
    static func seed(root: URL, session: UUID, environment: [String: String]) throws {
        guard environment["STUDIO_UI_TEST_HISTORY_PROJECTS"] == "1",
              environment["STUDIO_UI_TEST_HOME"] == "1",
              environment["STUDIO_UI_TEST_DATA_PROJECTS"] != "1",
              environment["STUDIO_UI_TEST_RECENT_FILES"] != "1",
              environment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] == nil,
              environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "0",
              environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) == session else { throw Failure.invalidScope }
        let rawIDs = (environment["STUDIO_UI_TEST_HISTORY_VERSION_IDS"] ?? "").split(separator: ",", omittingEmptySubsequences: false)
        let versionIDs = rawIDs.compactMap { UUID(uuidString: String($0)) }
        guard rawIDs.count == 22, versionIDs.count == 22, Set(versionIDs).count == 22 else { throw Failure.invalidScope }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL
        let parent = documents.appendingPathComponent("StudioUITests", isDirectory: true)
        let expected = parent.appendingPathComponent(session.uuidString, isDirectory: true)
        guard root.standardizedFileURL == expected else { throw Failure.invalidScope }
        var metadata = stat()
        if lstat(parent.path, &metadata) == 0 {
            guard (metadata.st_mode & S_IFMT) == S_IFDIR else { throw Failure.invalidScope }
        } else { guard errno == ENOENT, mkdir(parent.path, 0o700) == 0 else { throw Failure.filesystem } }
        guard mkdir(expected.path, 0o700) == 0 else { throw Failure.existingPath }
        let projects = expected.appendingPathComponent("Projects", isDirectory: true)
        guard mkdir(projects.path, 0o700) == 0 else { throw Failure.filesystem }
        for (name, offset, count) in [("History A", 0, 10), ("History B", 10, 12)] {
            let project = UUID()
            for index in 1...count {
                let archive = versionIDs[offset + index - 1], target = projects.appendingPathComponent(archive.uuidString + ".3mf")
                try FileManager.default.copyItem(at: StudioModel.sampleFixture, to: target)
                let version = StudioProjectVersion(id: archive, projectID: project, title: name,
                    created: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)), objectCount: 1,
                    checkpoint: false, triangles: [])
                try StudioProjectHistory.write(version, root: expected)
                if index == count { try StudioProjectLibrary.publish(version, root: expected) }
            }
        }
    }
}
#endif
