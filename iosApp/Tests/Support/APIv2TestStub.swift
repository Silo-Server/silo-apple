import Foundation
import XCTest
@testable import Silo

/// Scenario wrapper over the shared `StubURLProtocol.Handler` for the API v2
/// wire tests. One persistent catch-all route answers every request from a
/// mutable scenario: a fallback reply, optional per-path replies, an ordered
/// queue of one-shot replies (global or per path), a transport failure, and
/// a hold that parks the next request (optionally the next one to a path)
/// until the test releases it. Test bodies read the recorded
/// requests straight from the handler.
///
/// This is not another `URLProtocol`; it only arranges routes on the one stub.
final class APIv2TestStub: @unchecked Sendable {
    enum Reply: Sendable {
        case response(StubURLProtocol.Response)
        case failure(URLError)
        /// Made for each request, for an answer that tells the time or takes some.
        case made(@Sendable () async -> StubURLProtocol.Response)

        /// A JSON body; problem+json for error statuses, the way the server
        /// answers.
        static func json(_ status: Int, _ body: String, headers: [String: String] = [:]) -> Reply {
            var merged = ["Content-Type": status >= 400 ? "application/problem+json" : "application/json"]
            merged.merge(headers) { _, new in new }
            return .response(StubURLProtocol.Response(status: status, headers: merged, body: Data(body.utf8)))
        }

        static func text(_ status: Int, _ body: String, contentType: String) -> Reply {
            .response(.text(body, status: status, contentType: contentType))
        }
    }

    let handler = StubURLProtocol.Handler()
    private let lock = NSLock()
    private var fallback: Reply
    private var routes: [String: Reply] = [:]
    private var queue: [Reply] = []
    private var pathQueues: [String: [Reply]] = [:]
    private var holdNext = false
    private var holdPath: String?
    private var gate: StubURLProtocol.Gate?
    private var heldArrived = false
    private var nextWaiterId = 0
    private var heldWaiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []

    init(fallback: Reply = .json(200, "{}")) {
        self.fallback = fallback
        installRoute()
    }

    private func installRoute() {
        handler.route(StubURLProtocol.any) { [self] request in
            let (reply, gate) = lock.withLock { () -> (Reply, StubURLProtocol.Gate?) in
                let reply: Reply
                if !queue.isEmpty {
                    reply = queue.removeFirst()
                } else if let next = pathQueues[request.path]?.first {
                    pathQueues[request.path]?.removeFirst()
                    reply = next
                } else {
                    reply = routes[request.path] ?? fallback
                }
                guard holdNext, holdPath == nil || holdPath == request.path,
                      let gate = self.gate else { return (reply, nil) }
                holdNext = false
                heldArrived = true
                let waiters = heldWaiters
                heldWaiters.removeAll()
                for waiter in waiters { waiter.continuation.resume(returning: true) }
                return (reply, gate)
            }
            if let gate { await gate.wait() }
            switch reply {
            case .response(let response): return response
            case .failure(let error): throw error
            case .made(let make): return await make()
            }
        }
    }

    // MARK: Scenario

    /// The reply for every request no queue entry or path route answers.
    func reply(_ status: Int, _ body: String, headers: [String: String] = [:]) {
        lock.withLock { fallback = .json(status, body, headers: headers) }
    }

    func reply(_ reply: Reply) {
        lock.withLock { fallback = reply }
    }

    func reply(path: String, _ status: Int, _ body: String) {
        lock.withLock { routes[path] = .json(status, body) }
    }

    func reply(path: String, _ reply: Reply) {
        lock.withLock { routes[path] = reply }
    }

    /// Ordered one-shot replies consumed before the path routes and fallback.
    func sequence(_ replies: [Reply]) {
        lock.withLock { queue = replies }
    }

    /// Ordered one-shot replies for one path, consumed after the global
    /// sequence and before that path's route.
    func sequence(path: String, _ replies: [Reply]) {
        lock.withLock { pathQueues[path] = replies }
    }

    /// Every following request fails at the transport layer.
    func fail(_ code: URLError.Code = .networkConnectionLost) {
        lock.withLock { fallback = .failure(URLError(code)) }
    }

    /// Parks the next request (to `path`, when given) until `release()`.
    /// Other requests are answered normally.
    func hold(path: String? = nil) {
        lock.withLock {
            holdNext = true
            holdPath = path
            heldArrived = false
            gate = StubURLProtocol.Gate()
        }
    }

    /// Suspends until the parked request has arrived at the stub or `timeout`
    /// expires. Fails the test with the expected path on timeout and resumes
    /// the continuation exactly once even when arrival and timeout race.
    func waitUntilHeld(
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let expectedPath = lock.withLock { holdPath }
        var timeoutTask: Task<Void, Never>?
        let arrived = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let waiterId: Int? = lock.withLock {
                if heldArrived { return nil }
                nextWaiterId += 1
                let id = nextWaiterId
                heldWaiters.append((id: id, continuation: continuation))
                return id
            }
            guard let waiterId else {
                continuation.resume(returning: true)
                return
            }
            timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                let timedOut: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                    guard let idx = self.heldWaiters.firstIndex(where: { $0.id == waiterId }) else {
                        return nil
                    }
                    return self.heldWaiters.remove(at: idx).continuation
                }
                timedOut?.resume(returning: false)
            }
        }
        timeoutTask?.cancel()
        if !arrived {
            let target = expectedPath.map { " to \($0)" } ?? ""
            XCTFail("Timed out waiting for held request\(target)", file: file, line: line)
        }
    }

    /// Delivers the parked reply.
    func release() {
        let gate = lock.withLock { () -> StubURLProtocol.Gate? in
            holdNext = false
            return self.gate
        }
        guard let gate else { return }
        Task { await gate.open() }
    }

    /// Clears routes, queue, hold, and recorded requests. Sessions created
    /// before the reset keep talking to this stub.
    func reset() {
        lock.withLock {
            routes.removeAll()
            queue.removeAll()
            pathQueues.removeAll()
            holdNext = false
            holdPath = nil
            heldArrived = false
        }
        release()
        handler.reset()
        installRoute()
    }

    // MARK: Observation

    var requests: [StubURLProtocol.Request] { handler.requests }
    var requestedPaths: [String] { handler.requests.map(\.path) }
    var methods: [String] { handler.requests.map(\.method) }

    func makeSession() -> URLSession { handler.makeSession() }
}
