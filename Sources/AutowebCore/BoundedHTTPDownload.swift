import Foundation

/// One HTTP GET whose body may not pass `maxBytes`. `URLSession.data(for:)` buffers the whole body before it returns,
/// so a server that lies about its size, or sends a chunked body with no size, could fill memory. This streams the
/// body through a delegate and cancels the task the moment the cap would be passed.
public enum BoundedHTTPDownload {
    /// The body of a 200 answer to `request`. Throws `Failure` for any other status or a body over `maxBytes`, and
    /// `CancellationError` when the calling task is cancelled.
    public static func fetch(request: URLRequest, maxBytes: Int) async throws -> Data {
        let delegate = Delegate(maxBytes: maxBytes)
        // Ephemeral: a filter list download needs no cookies or cache on disk. The session holds its delegate strongly
        // until it is invalidated, so every exit path must invalidate it or both leak.
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                delegate.begin(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    static func sizeFailure(_ maxBytes: Int) -> Failure {
        maxBytes >= 1 << 20
            ? Failure("the list is larger than \(maxBytes >> 20) MB")
            : Failure("the response is larger than \(maxBytes) bytes")
    }

    /// URLSession calls a delegate on its own serial queue, but `begin` runs on the caller's: the lock covers both.
    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let lock = NSLock()
        private var received = Data()
        private var continuation: CheckedContinuation<Data, Error>?

        init(maxBytes: Int) { self.maxBytes = maxBytes }

        func begin(_ continuation: CheckedContinuation<Data, Error>) {
            lock.withLock { self.continuation = continuation }
        }

        /// Resumes the caller once; whatever URLSession reports after that (the cancel that follows a failure) is dropped.
        private func finish(_ result: Result<Data, Error>) {
            let continuation: CheckedContinuation<Data, Error>? = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(with: result)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status != 200 {
                finish(.failure(Failure("HTTP \(status)")))
                completionHandler(.cancel)
            } else if response.expectedContentLength > Int64(maxBytes) {
                finish(.failure(BoundedHTTPDownload.sizeFailure(maxBytes)))
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let over: Bool = lock.withLock {
                guard received.count + data.count <= maxBytes else { return true }
                received.append(data)
                return false
            }
            guard over else { return }
            dataTask.cancel()
            finish(.failure(BoundedHTTPDownload.sizeFailure(maxBytes)))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                // Only the caller's cancel reaches here as a cancel: the size and status checks already resumed.
                let cancelled = (error as? URLError)?.code == .cancelled
                finish(.failure(cancelled ? CancellationError() : error))
            } else {
                finish(.success(lock.withLock { received }))
            }
        }
    }
}
