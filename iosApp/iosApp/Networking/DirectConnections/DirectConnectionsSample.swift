import Foundation

/// One bounded read of a plan's media on the app's own HTTP stack, for the
/// Silo Direct bundle's `regular_sample` action (contract v1, step 8). The
/// bundle asks for it when a Direct play runs slower than its plan needs, and
/// compares the result with the direct path.
enum DirectConnectionsSample {
    /// What one read measured.
    struct Result: Equatable, Sendable {
        let bytes: Int64
        let milliseconds: Int64
        let startedAt: Date
        /// The protocol the connection negotiated, as URLSession names it
        /// (`http/1.1`, `h2`, `h3`); nil when it reported none.
        let networkProtocol: String?
        /// The time limit ended the read, so the speed is a lower bound.
        let endedAtTimeLimit: Bool
    }

    /// A body this small says nothing about speed: an HLS playlist, not
    /// media. The action is answered as failed instead.
    static let minimumBytes: Int64 = 256 * 1024

    /// Reads at most `maxBytes` of `request` for at most `maxMilliseconds`
    /// on one connection. Nil when the server did not answer with media, the
    /// read failed, or it read less than ``minimumBytes``.
    static func take(_ request: URLRequest, maxBytes: Int64, maxMilliseconds: Int64) async -> Result? {
        guard maxBytes > 0, maxMilliseconds > 0 else { return nil }
        var request = request
        request.httpMethod = "GET"
        request.setValue("bytes=0-\(maxBytes - 1)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let reader = Reader(maxBytes: maxBytes)
        let session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let startedAt = Date()
        let clock = ContinuousClock()
        let start = clock.now
        let task = session.dataTask(with: request)
        let timeLimit = Task {
            try await Task.sleep(for: .milliseconds(maxMilliseconds))
            reader.endAtTimeLimit(task)
        }
        defer { timeLimit.cancel() }
        let outcome = await withTaskCancellationHandler {
            await reader.run(task)
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, outcome.isMedia, outcome.bytes >= minimumBytes else { return nil }
        let elapsed = clock.now - start
        let milliseconds = max(1, elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        return Result(bytes: outcome.bytes, milliseconds: milliseconds, startedAt: startedAt,
                      networkProtocol: outcome.networkProtocol, endedAtTimeLimit: outcome.endedAtTimeLimit)
    }

    struct Outcome {
        var bytes: Int64 = 0
        var isMedia = false
        var networkProtocol: String?
        var endedAtTimeLimit = false
    }

    /// Counts the bytes of one data task and ends it at the byte limit.
    final class Reader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int64
        private let lock = NSLock()
        private var outcome = Outcome()
        private var continuation: CheckedContinuation<Outcome, Never>?
        private var finished = false

        init(maxBytes: Int64) {
            self.maxBytes = maxBytes
        }

        func run(_ task: URLSessionDataTask) async -> Outcome {
            await withCheckedContinuation { continuation in
                // Cancellation can finish a suspended task before run registers its waiter.
                let completed = lock.withLock { () -> Outcome? in
                    if finished { return outcome }
                    self.continuation = continuation
                    return nil
                }
                if let completed {
                    continuation.resume(returning: completed)
                } else {
                    task.resume()
                }
            }
        }

        func endAtTimeLimit(_ task: URLSessionDataTask) {
            lock.withLock { outcome.endedAtTimeLimit = true }
            task.cancel()
        }

        /// The request carries the account's credentials, some in headers
        /// URLSession would copy to another host. A redirect is not followed,
        /// so its own status ends the read.
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            // An error body is not speed.
            let status = (response as? HTTPURLResponse)?.statusCode
            let isMedia = status == 200 || status == 206
            lock.withLock { outcome.isMedia = isMedia }
            completionHandler(isMedia ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let reachedLimit = lock.withLock {
                outcome.bytes += Int64(data.count)
                return outcome.bytes >= maxBytes
            }
            if reachedLimit { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let name = metrics.transactionMetrics.last?.networkProtocolName
            lock.withLock { outcome.networkProtocol = name }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, outcome) = lock.withLock { () -> (CheckedContinuation<Outcome, Never>?, Outcome) in
                guard !finished else { return (nil, self.outcome) }
                finished = true
                // A cancel this reader made (a limit) is the read's normal
                // end. Any other error leaves no reading.
                let cancelled = (error as? URLError)?.code == .cancelled
                if error != nil, !(cancelled && (self.outcome.endedAtTimeLimit || self.outcome.bytes >= maxBytes)) {
                    self.outcome.isMedia = false
                }
                defer { self.continuation = nil }
                return (self.continuation, self.outcome)
            }
            continuation?.resume(returning: outcome)
        }
    }
}
