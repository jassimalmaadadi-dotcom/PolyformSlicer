import Foundation

/// A sparse index (at least 128 lines per checkpoint, at most 1 MiB)
/// and one bounded text page. Every line still contributes to the exact count.
/// Neither the whole G-code nor one entry per line stays resident.
actor StudioGcodePageSource {
    enum Failure: LocalizedError {
        case changed, lineTooLong
        var errorDescription: String? {
            switch self {
            case .changed: return "The G-code file changed or could not be read."
            case .lineTooLong: return "This G-code line is too long to display in the window. The original file is unchanged."
            }
        }
    }
    struct Page: Sendable { let lines: [Int: String] }
    private struct Snapshot: Equatable, Sendable {
        let size: Int, modified: Date, inode: UInt64
        init(_ url: URL) throws {
            let a = try FileManager.default.attributesOfItem(atPath: url.path)
            guard a[.type] as? FileAttributeType == .typeRegular,
                  let size = a[.size] as? NSNumber, size.int64Value >= 0, size.int64Value < 1 << 31,
                  let modified = a[.modificationDate] as? Date, let inode = a[.systemFileNumber] as? NSNumber else { throw Failure.changed }
            self.size = size.intValue; self.modified = modified; self.inode = inode.uint64Value
        }
    }
    nonisolated let id = UUID()
    nonisolated let count: Int
    nonisolated let indexResidentBytes: Int
    private let url: URL, file: FileHandle, snapshot: Snapshot, checkpoints: [UInt64]
    private let checkpointStride: Int
    private init(url: URL, file: FileHandle, snapshot: Snapshot, count: Int, checkpoints: [UInt64], stride: Int) {
        self.url = url; self.file = file; self.snapshot = snapshot; self.count = count; self.checkpoints = checkpoints; checkpointStride = stride
        indexResidentBytes = checkpoints.count * MemoryLayout<UInt64>.stride
    }
    deinit { try? file.close() }
    static func open(_ url: URL) async throws -> StudioGcodePageSource {
        let worker = Task.detached(priority: .utility) {
            let snapshot = try Snapshot(url), file = try FileHandle(forReadingFrom: url)
            var keep = false; defer { if !keep { try? file.close() } }
            let stride = max(128, (snapshot.size + 131_071) / 131_072)
            var checkpoints: [UInt64] = [0], offset = 0, lines = 0, last: UInt8?
            while true {
                try Task.checkCancellation()
                let bytes = try autoreleasepool { try file.read(upToCount: 65_536) }
                guard let bytes, !bytes.isEmpty else { break }
                for (i, byte) in bytes.enumerated() where byte == 10 {
                    lines += 1
                    if lines.isMultiple(of: stride), offset + i + 1 < snapshot.size { checkpoints.append(UInt64(offset + i + 1)) }
                }
                offset += bytes.count; last = bytes.last
            }
            if offset > 0 && last != 10 { lines += 1 }
            guard offset == snapshot.size, try Snapshot(url) == snapshot else { throw Failure.changed }
            try Task.checkCancellation(); keep = true
            return StudioGcodePageSource(url: url, file: file, snapshot: snapshot, count: lines, checkpoints: checkpoints, stride: stride)
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }
    func page(around requested: Int) throws -> Page {
        try Task.checkCancellation()
        guard count > 0 else { return Page(lines: [:]) }
        guard try Snapshot(url) == snapshot else { throw Failure.changed }
        let first = max(1, min(requested - 5, count - 10)), last = min(first + 10, count)
        let block = (first - 1) / checkpointStride
        guard checkpoints.indices.contains(block) else { throw Failure.changed }
        try file.seek(toOffset: checkpoints[block])
        var number = block * checkpointStride + 1, text = Data(), lines: [Int: String] = [:]
        func commit() {
            guard number >= first && number <= last else { return }
            var value = String(decoding: text, as: UTF8.self)
            if value.hasSuffix("\r") { value.removeLast() }; lines[number] = value
        }
        while number <= last {
            try Task.checkCancellation()
            let bytes = try autoreleasepool { try file.read(upToCount: 65_536) }
            guard let bytes, !bytes.isEmpty else { commit(); break }
            for byte in bytes {
                if byte == 10 {
                    commit(); text.removeAll(keepingCapacity: true); number += 1
                    if number > last { break }
                } else if number >= first {
                    guard text.count < 65_536 else { throw Failure.lineTooLong }; text.append(byte)
                }
            }
        }
        guard try Snapshot(url) == snapshot else { throw Failure.changed }
        try Task.checkCancellation(); return Page(lines: lines)
    }
}
