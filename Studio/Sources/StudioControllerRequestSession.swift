import Foundation

/// DRAFT: pooled transport with atomic task creation/retirement. Byte readers
/// retain caller total limits; default queue is 16 x 64 KiB. Known-size storage
/// may opt into an exact queue budget of at most 30 MiB for one finite response.
/// Buffered data/upload responses are capped at 1 MiB, including unknown lengths.
final class StudioControllerRequestSession: @unchecked Sendable {
    static let maximumData = 1_048_576
    static let maximumChunk = 65_536
    static let maximumQueuedChunks = 16
    static let maximumStorageQueue = 30 * 1_048_576
    private let lock = NSLock()
    private let session: URLSession
    private let delegate: StudioControllerSessionDelegate
    private let beforeAdmission: (@Sendable () -> Void)?
    private var retired = false
    private var requests: [UUID: Request] = [:]
    var hasActiveRequests: Bool { lock.lock(); defer { lock.unlock() }; return !requests.isEmpty }

    init(configuration: URLSessionConfiguration, delegate: StudioControllerSessionDelegate,
         delegateQueue: OperationQueue? = nil, beforeAdmission: (@Sendable () -> Void)? = nil) {
        self.delegate = delegate; self.beforeAdmission = beforeAdmission
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
    }
    deinit { invalidateAndCancel() }

    func invalidateAndCancel() {
        lock.lock()
        guard !retired else { lock.unlock(); return }
        retired = true
        let pending = Array(requests.values); requests.removeAll()
        lock.unlock()
        // No new task can pass admission after retired becomes true. Complete
        // waiters without depending on URLSession's asynchronous delegate calls.
        pending.forEach { $0.finish(CancellationError()) }
        session.invalidateAndCancel()
    }

    struct Bytes: AsyncSequence, Sendable {
        typealias Element = UInt8
        let task: URLSessionDataTask
        fileprivate let chunks: AsyncThrowingStream<Data, Error>
        fileprivate let consumed: @Sendable (Int) -> Void
        struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate var chunks: AsyncThrowingStream<Data, Error>.Iterator
            fileprivate let consumed: @Sendable (Int) -> Void
            private var chunk = Data(), offset = 0
            fileprivate init(_ chunks: AsyncThrowingStream<Data, Error>.Iterator, consumed: @escaping @Sendable (Int) -> Void) {
                self.chunks = chunks; self.consumed = consumed
            }
            mutating func next() async throws -> UInt8? {
                try Task.checkCancellation()
                while offset == chunk.count {
                    guard let value = try await chunks.next() else { return nil }
                    chunk = value; offset = 0; consumed(value.count)
                }
                defer { offset += 1 }
                return chunk[chunk.startIndex + offset]
            }
        }
        func makeAsyncIterator() -> AsyncIterator { .init(chunks.makeAsyncIterator(), consumed: consumed) }
    }

    func bytes(for request: URLRequest, maximumQueuedBytes: Int64 = 1_048_576) async throws -> (Bytes, URLResponse) {
        guard (1...Int64(Self.maximumStorageQueue)).contains(maximumQueuedBytes) else { throw URLError(.dataLengthExceedsMaximum) }
        return try await exchange(request, file: nil, limit: Int(maximumQueuedBytes))
    }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let response = try await exchange(request, file: nil, limit: Self.maximumData)
        return try await Self.collect(response)
    }
    func upload(for request: URLRequest, fromFile file: URL) async throws -> (Data, URLResponse) {
        let response = try await exchange(request, file: file, limit: Self.maximumData)
        return try await Self.collect(response)
    }
    private static func collect(_ response: (Bytes, URLResponse)) async throws -> (Data, URLResponse) {
        let (bytes, metadata) = response
        defer { bytes.task.cancel() }
        guard metadata.expectedContentLength <= maximumData else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumData else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (data, metadata)
    }
    private func exchange(_ request: URLRequest, file: URL?, limit: Int) async throws -> (Bytes, URLResponse) {
        let capacity = (limit + Self.maximumChunk - 1) / Self.maximumChunk
        let body = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        let pending = makeRequest(body.continuation, limit: limit)
        body.continuation.onTermination = { [weak pending] state in
            if case .cancelled = state { pending?.finish(CancellationError()) }
        }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation(); beforeAdmission?(); try Task.checkCancellation()
                let task = try admit(request, file: file, pending: pending)
                let response = try await pending.response()
                return (Bytes(task: task, chunks: body.stream, consumed: { [weak pending] in pending?.consumed($0) }), response)
            } catch { pending.finish(error); throw error }
        } onCancel: { pending.finish(CancellationError()) }
    }
    /// For an unadmitted byte-transfer cancellation only. Does not inherit the
    /// caller's cancelled Task; a retired session refuses it synchronously.
    @discardableResult func sendBestEffort(_ request: URLRequest) -> Bool {
        let pending = makeRequest(nil, limit: Self.maximumData)
        do { beforeAdmission?(); _ = try admit(request, file: nil, pending: pending); return true }
        catch { pending.finish(error); return false }
    }
    private func makeRequest(_ body: AsyncThrowingStream<Data, Error>.Continuation?, limit: Int) -> Request {
        let id = UUID()
        return Request(id: id, template: delegate, body: body, limit: limit) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.requests.removeValue(forKey: id); self.lock.unlock()
        }
    }
    private func admit(_ request: URLRequest, file: URL?, pending: Request) throws -> URLSessionDataTask {
        lock.lock()
        guard !retired else { lock.unlock(); throw CancellationError() }
        // URLSession's async convenience functions create their task after an
        // executor hop. Only these synchronous factories share retirement's lock.
        let task: URLSessionDataTask
        if let file { task = session.uploadTask(with: request, fromFile: file) }
        else { task = session.dataTask(with: request) }
        task.delegate = pending
        guard pending.install(task) else { lock.unlock(); task.cancel(); throw CancellationError() }
        requests[pending.id] = pending
        lock.unlock()
        task.resume() // Resuming an already-cancelled admitted task creates no new task.
        return task
    }

    private final class Request: StudioControllerSessionDelegate, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let body: AsyncThrowingStream<Data, Error>.Continuation?
        private let completed: @Sendable () -> Void
        private var task: URLSessionDataTask?
        private var waiter: CheckedContinuation<URLResponse, Error>?
        private var header: URLResponse?, failure: Error?
        private var ended = false
        private let limit: Int
        private var bufferedBytes = 0, fragment = Data()
        let id: UUID
        init(id: UUID, template: StudioControllerSessionDelegate, body: AsyncThrowingStream<Data, Error>.Continuation?,
             limit: Int, completed: @escaping @Sendable () -> Void) {
            self.id = id; self.body = body; self.limit = limit; self.completed = completed
            super.init(configuration: template.configuration, proxyHost: template.proxyHost, verification: template.verification)
        }
        func install(_ task: URLSessionDataTask) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !ended else { return false }; self.task = task; return true
        }
        func consumed(_ count: Int) { lock.lock(); bufferedBytes -= count; lock.unlock() }
        func response() async throws -> URLResponse {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let failure { lock.unlock(); continuation.resume(throwing: failure) }
                else if let header { lock.unlock(); continuation.resume(returning: header) }
                else if ended { lock.unlock(); continuation.resume(throwing: URLError(.badServerResponse)) }
                else { waiter = continuation; lock.unlock() }
            }
        }
        func finish(_ error: Error?) {
            lock.lock()
            guard !ended else { lock.unlock(); return }
            ended = true
            var error = error ?? (header == nil && body != nil ? URLError(.badServerResponse) : nil)
            failure = error
            let task = task, waiter = waiter; self.task = nil; self.waiter = nil
            let last = fragment; fragment = Data()
            lock.unlock()
            if error == nil, !last.isEmpty { error = enqueue(last) }
            waiter?.resume(throwing: error ?? URLError(.badServerResponse))
            if let error { body?.finish(throwing: error); task?.cancel() } else { body?.finish() }
            completed()
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard body != nil else { completionHandler(.cancel); finish(nil); return }
            lock.lock()
            guard !ended, header == nil else { lock.unlock(); completionHandler(.cancel); return }
            header = response; let waiter = waiter; self.waiter = nil
            lock.unlock()
            completionHandler(.allow); waiter?.resume(returning: response)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard body != nil, !data.isEmpty else { return }
            lock.lock()
            guard !ended else { lock.unlock(); return }
            guard data.count <= limit - bufferedBytes else { lock.unlock(); finish(URLError(.dataLengthExceedsMaximum)); return }
            bufferedBytes += data.count; lock.unlock()
            var offset = 0
            while offset < data.count {
                lock.lock()
                guard !ended else { lock.unlock(); return }
                let end = min(data.count, offset + StudioControllerRequestSession.maximumChunk - fragment.count)
                fragment.append(contentsOf: data[(data.startIndex + offset)..<(data.startIndex + end)]); offset = end
                let chunk = fragment.count == StudioControllerRequestSession.maximumChunk ? fragment : nil
                if chunk != nil { fragment = Data() }; lock.unlock()
                if let chunk, let error = enqueue(chunk) { finish(error); return }
            }
        }
        private func enqueue(_ chunk: Data) -> Error? {
            guard let body else { return nil }
            switch body.yield(chunk) {
            case .enqueued: return nil
            case .dropped: return URLError(.dataLengthExceedsMaximum)
            case .terminated: return CancellationError()
            @unknown default: return URLError(.badServerResponse)
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finish(error) }
    }
}
