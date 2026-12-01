import Foundation
import CryptoKit

/// Generated local geometry for the explicit isolated UI test session. This is
/// ordinary STL input to the real core; no preview or package is fabricated.
enum StudioPackageUITestFixture {
    static func writeCube(to url: URL, size: Int = 5) throws {
        let points: [[Int]] = [[0,0,0], [size,0,0], [size,size,0], [0,size,0], [0,0,size], [size,0,size], [size,size,size], [0,size,size]]
        let faces = [[0,2,1], [0,3,2], [4,5,6], [4,6,7], [0,1,5], [0,5,4],
                     [1,2,6], [1,6,5], [2,3,7], [2,7,6], [3,0,4], [3,4,7]]
        var text = "solid LocalTestCube\n"
        for face in faces {
            text += "facet normal 0 0 0\nouter loop\n"
            for index in face { text += "vertex " + points[index].map(String.init).joined(separator: " ") + "\n" }
            text += "endloop\nendfacet\n"
        }
        text += "endsolid LocalTestCube\n"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
    }

    static var singleNozzleSetup: ProfileSelection {
        var selection = ProfileSelection()
        selection.printer = "Bambu Lab X1 Carbon 0.4 nozzle"
        selection.process = "0.20mm Standard @BBL X1C"
        selection.filaments = ["Generic PLA"]
        selection.filamentMap = [1]; selection.filamentVolumeMap = [0]
        selection.nozzleConfiguration = [[StudioNozzleCount(volumeType: 0, count: 1)]]
        selection.nozzleVolumeTypes = [0]
        return selection
    }

    #if targetEnvironment(simulator)
    /// Two closed components in one ordinary STL: one grounded and one
    /// floating. The real slicer must produce its own unsupported-region warning.
    static func writeFloatingRegions(to url: URL) throws {
        let faces = [[0,2,1], [0,3,2], [4,5,6], [4,6,7], [0,1,5], [0,5,4],
                     [1,2,6], [1,6,5], [2,3,7], [2,7,6], [3,0,4], [3,4,7]]
        let boxes = [(x: 0, y: 0, z: 0, size: 8), (x: 18, y: 0, z: 12, size: 8)]
        var text = "solid LocalFloatingRegions\n"
        for box in boxes {
            let x = box.x, y = box.y, z = box.z, s = box.size
            let points = [[x,y,z], [x+s,y,z], [x+s,y+s,z], [x,y+s,z],
                          [x,y,z+s], [x+s,y,z+s], [x+s,y+s,z+s], [x,y+s,z+s]]
            for face in faces {
                text += "facet normal 0 0 0\nouter loop\n"
                for index in face { text += "vertex " + points[index].map(String.init).joined(separator: " ") + "\n" }
                text += "endloop\nendfacet\n"
            }
        }
        text += "endsolid LocalFloatingRegions\n"
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
    }

    /// Explicit live test input: the pinned upstream Benchy is copied into an
    /// isolated session before launch, then imported through the ordinary core.
    /// This does not substitute a host-sliced package or fabricate a result.
    static func verifiedControllerBenchy(in root: URL) throws -> URL {
        let url = root.appendingPathComponent("TestFixtures/Controller Benchy.stl")
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              properties.fileSize == 11_257_784 else { throw StudioPrintPackageError.missingArtifact }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty { digest.update(data: chunk) }
        let observed = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard observed == "bda2c80f10195078cbca11753584087341ec13d530ac9282482bcebf6de9c59b" else {
            throw StudioPrintPackageError.changedArtifact
        }
        return url
    }
    static var controllerH2CSetup: ProfileSelection {
        var selection = ProfileSelection()
        selection.filamentMapMode = .custom
        selection.filamentMap = [2]
        selection.filamentVolumeMap = [0]
        selection.bedType = "Textured PEI Plate"
        return selection
    }
    #endif
}
