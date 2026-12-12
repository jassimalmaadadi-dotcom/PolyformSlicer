import Foundation
import PrinterFileTransfer

/// A durable fence for the single project_file sent from printer storage.
/// No record is replayed or removed when a banner is dismissed.
@MainActor final class StudioStoragePrintHistory {
    struct Binding: Codable, Equatable {
        let printerSHA256: String
        let archiveSHA256: String
        let sessionID: UUID
        let controllerID: UUID?
        let controllerSessionID: UUID?
    }
    struct Record: Codable {
        let id: UUID
        let createdAt: Date
        let path: [String]
        let fileName: String
        let plateIndex: Int
        let binding: Binding
        var state: String
        var detail: String?
        var acknowledged: Bool
        var dismissed: Bool

        var job: StudioStoragePrintJob? {
            guard let path = try? PrinterStoragePath(components: path), path.components.count == 1,
                  path.name == fileName, (1...64).contains(plateIndex),
                  let state = StudioStoragePrintJob.State(rawValue: state),
                  StudioControllerReviewValidation.digest(binding.printerSHA256),
                  StudioControllerReviewValidation.digest(binding.archiveSHA256),
                  (binding.controllerID == nil) == (binding.controllerSessionID == nil) else { return nil }
            return StudioStoragePrintJob(id: id, path: path, fileName: fileName, plateIndex: plateIndex,
                                         state: state, detail: detail, acknowledged: acknowledged)
        }
    }
    private struct File: Codable { let schema: Int; let records: [Record] }
    private(set) var records: [Record] = []
    private(set) var issue: String?
    /// Only the transition made on this launch, never historical outcomes.
    private(set) var interruptedPrint: (id: UUID, startedAt: Date)?
    private let url: URL?
    nonisolated static let unavailable = "Polyform Slicer couldn't read or save the stored-file print history. No new print will be sent."
    static var applicationURL: URL {
        let environment = ProcessInfo.processInfo.environment
        let root: URL
        if let session = environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) {
            root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StudioUITests").appendingPathComponent(session.uuidString)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        return root.appendingPathComponent("StudioStoragePrint/records.json")
    }

    /// nil is an explicit in-memory test history. Normal application uses applicationURL.
    init(url: URL?) {
        self.url = url
        guard let url else { return }
        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
            guard file.schema == 1, Set(file.records.map(\.id)).count == file.records.count,
                  file.records.allSatisfy({ $0.job != nil }) else { throw Failure.unavailable }
            records = file.records
            var changed = false
            for index in records.indices where ["sending", "accepted"].contains(records[index].state)
                && !records[index].dismissed {
                interruptedPrint = (records[index].id, records[index].createdAt)
                records[index].state = "uncertain"
                records[index].detail = "Polyform Slicer closed before this print was checked. Check the printer; the command will not be sent again."
                records[index].acknowledged = false
                changed = true
            }
            if changed { try save() }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        } catch { issue = Self.unavailable }
    }
    var restoredJob: StudioStoragePrintJob? {
        records.last(where: { $0.job?.blocks == true })?.job ?? records.last(where: { !$0.dismissed })?.job
    }
    func begin(_ job: StudioStoragePrintJob, binding: Binding) throws {
        guard issue == nil, !records.contains(where: { $0.job?.blocks == true }),
              !records.contains(where: { $0.id == job.id }), job.state == .sending else { throw Failure.unavailable }
        let record = Record(id: job.id, createdAt: Date(), path: job.path.components, fileName: job.fileName,
                            plateIndex: job.plateIndex, binding: binding, state: job.state.rawValue,
                            detail: job.detail, acknowledged: false, dismissed: false)
        guard record.job != nil else { throw Failure.unavailable }
        records.append(record)
        try save() // Must complete before any transport receives project_file.
    }
    func update(_ job: StudioStoragePrintJob, dismissed: Bool = false) throws {
        guard let index = records.firstIndex(where: { $0.id == job.id }) else { throw Failure.unavailable }
        records[index].state = job.state.rawValue; records[index].detail = job.detail
        records[index].acknowledged = job.acknowledged; records[index].dismissed = dismissed
        try save()
    }
    private func save() throws {
        guard issue == nil else { throw Failure.unavailable }
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(File(schema: 1, records: records)).write(to: url,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { issue = Self.unavailable; throw Failure.unavailable }
    }
    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { StudioStoragePrintHistory.unavailable }
    }
}
