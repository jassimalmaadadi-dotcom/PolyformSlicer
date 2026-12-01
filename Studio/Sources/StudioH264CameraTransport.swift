import Foundation

/// Dedicated video response with a finite queue. Control/print requests keep
/// their existing short sessions and deadlines. Construction opens nothing.
final class StudioH264CameraTransport: StudioControllerSessionDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var responseWaiter: CheckedContinuation<Void, Error>?
    private var networkSession: URLSession?
    private var networkTask: URLSessionDataTask?
    private var finished = false
    private var accepted = false
    let bytes: AsyncThrowingStream<Data, Error>
    private let body: AsyncThrowingStream<Data, Error>.Continuation

    override init(configuration: StudioControllerConfiguration, proxyHost: String? = nil,
                  verification: StudioControllerPeerVerification = .init()) {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        bytes = AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation = $0 }
        body = continuation
        super.init(configuration: configuration, proxyHost: proxyHost, verification: verification)
    }

    func open(_ request: URLRequest, configuration: URLSessionConfiguration) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                lock.lock()
                guard !finished, networkTask == nil else {
                    lock.unlock(); waiter.resume(throwing: CancellationError()); return
                }
                responseWaiter = waiter
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                networkSession = session; networkTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: { self.cancel() }
    }

    func cancel() { finish(CancellationError()) }

    private func finish(_ error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let waiter = responseWaiter, session = networkSession
        responseWaiter = nil; networkTask = nil; networkSession = nil
        lock.unlock()
        waiter?.resume(throwing: error ?? StudioCameraError.unavailable)
        if let error { body.finish(throwing: error) } else { body.finish() }
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, let url = response.url,
              StudioControllerOrigin.matches(url, configuration.baseURL), response.statusCode == 200,
              response.mimeType?.lowercased() == "application/vnd.polyform.camera-h264",
              response.expectedContentLength < 0 else {
            completionHandler(.cancel); finish(StudioCameraError.unavailable); return
        }
        lock.lock()
        guard !finished, !accepted else {
            lock.unlock(); completionHandler(.cancel); finish(StudioCameraError.invalidFrame); return
        }
        accepted = true
        let waiter = responseWaiter; responseWaiter = nil
        lock.unlock()
        completionHandler(.allow)
        waiter?.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); let permits = accepted && !finished; lock.unlock()
        guard permits, !data.isEmpty, data.count <= 1_048_576 else {
            finish(StudioCameraError.invalidFrame); return
        }
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + 65_536)
            let chunk = data.subdata(in: offset..<end); offset = end
            switch body.yield(chunk) {
            case .enqueued: break
            case .dropped, .terminated:
                // Cancel an overwhelmed viewer instead of accumulating old
                // compressed frames or dropping dependencies unpredictably.
                finish(StudioCameraError.staleFrame); return
            @unknown default: finish(StudioCameraError.invalidFrame); return
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error)
    }
}
