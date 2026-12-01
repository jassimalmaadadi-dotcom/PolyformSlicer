#if targetEnvironment(simulator)
import Darwin
import Foundation

/// Seeds only a brand-new simulator UI-test session with ordinary model files.
/// It never follows a session symlink or replaces a pre-existing file.
enum StudioRecentUIFixture {
    enum Failure: Error { case invalidScope, existingPath, filesystem }
    static func seed(root: URL, session: UUID, environment: [String: String]) throws {
        guard environment["STUDIO_UI_TEST_RECENT_FILES"] == "1",
              environment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] == "cube",
              environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "0",
              environment["STUDIO_UI_TEST_DATA_PROJECTS"] != "1",
              environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) == session else { throw Failure.invalidScope }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL
        let parent = documents.appendingPathComponent("StudioUITests", isDirectory: true)
        let expected = parent.appendingPathComponent(session.uuidString, isDirectory: true)
        guard root.standardizedFileURL == expected else { throw Failure.invalidScope }
        var status = stat()
        if lstat(parent.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFDIR else { throw Failure.invalidScope }
        } else {
            guard errno == ENOENT, mkdir(parent.path, 0o700) == 0 else { throw Failure.filesystem }
        }
        // mkdir is exclusive: a file, directory, or even a dangling symlink is rejected.
        guard mkdir(expected.path, 0o700) == 0 else { throw Failure.existingPath }
        var entries: [StudioRecentProject] = []
        for number in 1...6 {
            let name = "Overflow \(number)"
            let file = expected.appendingPathComponent(name + ".stl")
            try StudioPackageUITestFixture.writeCube(to: file)
            let bookmark = try file.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            entries.append(StudioRecentProject(name: name, bookmark: bookmark,
                openedAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(number)), thumbnail: nil, path: file.path))
        }
        try JSONEncoder().encode(entries).write(to: expected.appendingPathComponent(".recent-projects.json"), options: .withoutOverwriting)
    }
}
#endif
