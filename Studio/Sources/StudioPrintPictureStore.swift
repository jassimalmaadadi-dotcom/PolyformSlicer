import CryptoKit
import Foundation
import PrinterFileTransfer
import UIKit

enum StudioPrintPictureDigest {
    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// The picture of the print on the Device screen (owner's choice, 11 Nov 2026:
/// fetch it from the printer once per print).
///
/// On the home network the first two megabytes of the print's own file are
/// read from the printer's storage, and the plate picture inside them is kept
/// in memory and in the caches folder. Every later look at the same print,
/// including away from home, uses that copy. Nothing is ever written on the
/// printer. A print whose file is not on the storage (or has no picture)
/// keeps the plain block, and the printer is not asked again.
@MainActor final class StudioPrintPictureStore: ObservableObject {
    /// Reads the first bytes of one file on the printer's storage. Throws
    /// `FileMissing` when the printer says it has no such file; anything else
    /// is trouble with the connection.
    typealias Reader = @Sendable (_ file: PrinterStoragePath, _ maximumBytes: Int) async throws -> Data
    struct FileMissing: Error {}

    static let maximumAttempts = 3
    static let retrySeconds: TimeInterval = 60
    static let maximumAge: TimeInterval = 3 * 86_400

    @Published private(set) var current: (key: String, image: UIImage)?

    private var settled = Set<String>()
    private var attempts: [String: (count: Int, next: TimeInterval)] = [:]
    private var loading: String?
    private let directory: URL?
    private let uptime: () -> TimeInterval
    private let now: () -> Date
    private let fixture: UIImage?

    init(directory: URL? = StudioPrintPictureStore.defaultDirectory, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         now: @escaping () -> Date = Date.init, fixture: UIImage? = StudioPrintPictureStore.fixturePicture()) {
        self.directory = directory; self.uptime = uptime; self.now = now; self.fixture = fixture
        prune()
    }

    func image(for job: StudioPrintPictureJob?) -> UIImage? {
        // The simulator's Device fixtures carry no job identity; the stand-in shows regardless.
        if let fixture { return fixture }
        guard let job else { return nil }
        return current?.key == job.key ? current?.image : nil
    }

    /// True when nothing more will be tried for this print in this run.
    func isSettled(_ job: StudioPrintPictureJob) -> Bool {
        current?.key == job.key || settled.contains(job.key) || (attempts[job.key]?.count ?? 0) >= Self.maximumAttempts
    }

    /// Memory, then the saved copy, then the printer. `reader` is nil when the
    /// printer's storage cannot be reached (away from home, not connected).
    func load(_ job: StudioPrintPictureJob, reader: Reader?) async {
        guard fixture == nil, current?.key != job.key, !settled.contains(job.key), loading != job.key else { return }
        if let saved = savedPicture(job.key) { current = (job.key, saved); settled.insert(job.key); return }
        guard let reader else { return }
        let attempt = attempts[job.key] ?? (0, 0), time = uptime()
        guard attempt.count < Self.maximumAttempts, time >= attempt.next else { return }
        attempts[job.key] = (attempt.count + 1, time + Self.retrySeconds)
        loading = job.key
        defer { if loading == job.key { loading = nil } }
        var answered = false
        for file in job.files {
            guard let path = try? PrinterStoragePath(relativePath: file) else { continue }
            do {
                let prefix = try await reader(path, StudioPrintPictureArchive.prefixBytes)
                answered = true
                guard let png = StudioPrintPictureArchive.platePicture(in: prefix, plate: job.plate),
                      let image = UIImage(data: png) else { continue }
                save(png, key: job.key)
                current = (job.key, image); settled.insert(job.key)
                return
            } catch is FileMissing {
                answered = true     // No such file under this name: try the next.
            } catch {
                return              // The connection, not the file: a later attempt may work.
            }
        }
        // The printer answered for every name: this print has no picture to show.
        if answered { settled.insert(job.key) }
    }

    // MARK: Saved copies

    nonisolated static var defaultDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        // An isolated test session never reads or writes the owner's copies.
        if let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"], UUID(uuidString: session) != nil {
            return caches.appendingPathComponent("PrintPictures-" + session, isDirectory: true)
        }
        return caches.appendingPathComponent("PrintPictures", isDirectory: true)
    }

    private func file(_ key: String) -> URL? {
        guard key.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return directory?.appendingPathComponent(key + ".png")
    }

    private func savedPicture(_ key: String) -> UIImage? {
        guard let url = file(key),
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              now().timeIntervalSince(modified) <= Self.maximumAge, now().timeIntervalSince(modified) >= -60,
              let data = try? Data(contentsOf: url), data.count <= StudioPrintPictureArchive.maximumPictureBytes,
              StudioPrintPictureArchive.pngLength([UInt8](data), at: 0) == data.count else { return nil }
        return UIImage(data: data)
    }

    private func save(_ png: Data, key: String) {
        guard let directory, let url = file(key) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: url, options: .atomic)
    }

    /// Pictures of prints long over are not kept.
    private func prune() {
        guard let directory, let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in files where url.pathExtension == "png" {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if modified.map({ now().timeIntervalSince($0) > Self.maximumAge }) ?? true { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Simulator look check

    /// A drawn stand-in for the simulator's Device fixtures, only inside an
    /// isolated test session that asks for it. Never on a device.
    nonisolated static func fixturePicture() -> UIImage? {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard let session = environment["STUDIO_UI_TEST_SESSION"], UUID(uuidString: session) != nil,
              environment["STUDIO_PRINT_PICTURE_FIXTURE"] == "1" else { return nil }
        let size = CGSize(width: 512, height: 512)
        return UIGraphicsImageRenderer(size: size).image { context in
            // A plain model on a transparent plate picture: a cylinder with a lit top.
            let body = UIBezierPath(roundedRect: CGRect(x: 126, y: 150, width: 260, height: 280), cornerRadius: 26)
            UIColor(red: 0.93, green: 0.45, blue: 0.13, alpha: 1).setFill(); body.fill()
            UIColor(red: 0.98, green: 0.62, blue: 0.30, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 126, y: 110, width: 260, height: 90)).fill()
            UIColor(red: 0.78, green: 0.34, blue: 0.08, alpha: 1).setFill()
            UIBezierPath(ovalIn: CGRect(x: 186, y: 132, width: 140, height: 46)).fill()
            context.cgContext.setBlendMode(.normal)
        }
        #else
        return nil
        #endif
    }
}

extension StudioPrintPictureJob {
    /// From the printer's own report of the job. Nil when the report names no
    /// file that the storage could hold.
    init?(task: StudioPrinterTaskIdentity, jobName: String?, plate: Int?) {
        self.init(printerSerialSHA256: task.printerSerialSHA256, jobID: task.jobID, taskID: task.taskID,
                  file: task.filename, jobName: jobName, plate: plate)
    }
}

extension StudioPrintPictureStore {
    /// The home-network session the device store verified, or nil when there
    /// is none (away from home, through the Mac, not connected).
    static func session(for device: StudioDeviceStore) -> UUID? {
        device.connectionUsesRemoteAccess ? nil : device.localPrintAccess()?.session
    }

    /// A reader bound to that session. It reads; it has no way to write.
    static func reader(for device: StudioDeviceStore) -> Reader? {
        guard !device.connectionUsesRemoteAccess, let access = device.localPrintAccess(),
              let limits = try? TransferLimits(wholeOperationSeconds: 60, idleSeconds: 15),
              let client = try? PrinterStorageClient(sourceCertificateChainDER: access.chain, limits: limits),
              let lease = try? PrinterSelectionLease(serial: access.serial, ipv4: access.host, generation: access.session) else { return nil }
        let code = access.accessCode
        return { file, maximumBytes in
            do { return try await client.readPrefix(file, maximumBytes: maximumBytes, selection: lease, accessCode: code).data }
            catch let failure as TransferFailure where failure.code == .remoteRejected { throw FileMissing() }
        }
    }
}
