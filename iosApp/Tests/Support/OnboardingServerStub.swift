import Foundation
import XCTest
@testable import Silo

/// A small v2 onboarding server on the shared `StubURLProtocol.Handler`: one
/// profile's tour state with a revision, the `ETag` rule (`"r<revision>"`),
/// If-Match checks (428 missing, 412 stale), and switches for a failed
/// state read, a write that never arrives, and a write whose reply is lost
/// after the server applied it. A write naming a tour other than the
/// current one gets 409. Applied writes are recorded in `events`.
final class OnboardingServerStub: @unchecked Sendable {
    let handler = StubURLProtocol.Handler()
    private let lock = NSLock()
    private var revision = 1
    private var lastStep: String?
    private var done = false
    private var flowSteps = "[]"
    private var stateFailure: StubURLProtocol.Response?
    private var writeFailure: URLError.Code?
    private var dropNextReply = false
    private var weakTag = false
    private var recorded: [String] = []
    private var currentTourId = "tour"
    private var capabilities = #"{"available":true,"revision_guarded":true}"#
    private var tasks: [String: (state: String, surface: String?)] = [:]
    private var taskFailures: Set<String> = []

    /// The tour the scenario starts with.
    let tourId = "tour"

    init() {
        handler.route(StubURLProtocol.method("GET", path: "/api/v2/onboarding/state")) { [self] _ in
            try lock.withLock {
                if let stateFailure { return stateFailure }
                return try stateResponse()
            }
        }
        handler.route(StubURLProtocol.method("GET", path: "/api/v2/onboarding/flow")) { [self] _ in
            lock.withLock {
                .json(#"{"version":1,"tour_id":"\#(currentTourId)","steps":\#(flowSteps)}"#)
            }
        }
        handler.route(StubURLProtocol.method("PUT", path: "/api/v2/onboarding/progress")) { [self] request in
            try lock.withLock { try write(request) }
        }
        handler.route(StubURLProtocol.method("GET", path: "/api/v2/onboarding/capabilities")) { [self] _ in
            lock.withLock { .json(capabilities) }
        }
        handler.route(StubURLProtocol.method("GET", path: "/api/v2/onboarding/tasks")) { [self] _ in
            try lock.withLock {
                let rows: [[String: Any]] = tasks.keys.sorted().map { id in
                    var row: [String: Any] = ["id": id, "state": tasks[id]!.state, "updated_at": "2026-12-19T00:00:00Z"]
                    if let surface = tasks[id]!.surface { row["surface"] = surface }
                    return row
                }
                let data = try JSONSerialization.data(withJSONObject: ["tasks": rows])
                return StubURLProtocol.Response(status: 200, headers: ["Content-Type": "application/json"], body: data)
            }
        }
        handler.route({ $0.method == "PUT" && $0.path.hasPrefix("/api/v2/onboarding/tasks/") }) { [self] request in
            try lock.withLock { try writeTask(request) }
        }
    }

    // MARK: Scenario

    func setFlow(steps json: String) { lock.withLock { flowSteps = json } }
    func setState(lastStep: String?, done: Bool) {
        lock.withLock {
            self.lastStep = lastStep
            self.done = done
        }
    }
    /// Another device finishes the tour: the stored tag moves on.
    func finishElsewhere() {
        lock.withLock {
            done = true
            revision += 1
        }
    }
    /// The server moves to a new tour; writes for the old one get 409.
    func replaceTour() {
        lock.withLock { currentTourId = "tour-next" }
    }
    func failStateReads(with response: StubURLProtocol.Response?) { lock.withLock { stateFailure = response } }
    func failNextWrite(_ code: URLError.Code = .notConnectedToInternet) { lock.withLock { writeFailure = code } }
    func dropNextWriteReply() { lock.withLock { dropNextReply = true } }
    func sendWeakTags() { lock.withLock { weakTag = true } }
    /// Onboarding v2: the capability document's body.
    func setCapabilities(_ json: String) { lock.withLock { capabilities = json } }
    func setTask(_ id: String, state: String, surface: String? = nil) {
        lock.withLock { tasks[id] = (state, surface) }
    }
    func failTaskWrites(_ id: String) { lock.withLock { _ = taskFailures.insert(id) } }

    // MARK: Observation

    var events: [String] { lock.withLock { recorded } }
    var requests: [StubURLProtocol.Request] { handler.requests }
    var requestLines: [String] { handler.requests.map { "\($0.method) \($0.path)" } }
    func makeSession() -> URLSession { handler.makeSession() }

    /// Records a non-network event in the same order as applied writes.
    func record(_ event: String) { lock.withLock { recorded.append(event) } }

    // MARK: Wire

    private var tag: String { weakTag ? #"W/"r\#(revision)""# : #""r\#(revision)""# }

    private func stateResponse() throws -> StubURLProtocol.Response {
        var body: [String: Any] = ["tour_id": currentTourId, "done": done]
        if let lastStep { body["last_step"] = lastStep }
        let data = try JSONSerialization.data(withJSONObject: body)
        return StubURLProtocol.Response(
            status: 200,
            headers: ["Content-Type": "application/json", "ETag": tag],
            body: data
        )
    }

    private func write(_ request: StubURLProtocol.Request) throws -> StubURLProtocol.Response {
        if let code = writeFailure {
            writeFailure = nil
            throw URLError(code)
        }
        guard let ifMatch = request.header("if-match") else {
            return Self.problem(428, "precondition_required")
        }
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any]
        )
        // The server refuses a replaced tour before it checks the tag.
        guard body["tour_id"] as? String == currentTourId else {
            return Self.problem(409, "conflict")
        }
        guard ifMatch == tag else {
            return Self.problem(412, "precondition_failed", headers: ["ETag": tag])
        }
        let completed = body["completed"] as? Bool ?? false
        let skipped = body["skipped"] as? Bool ?? false
        let step = body["last_step"] as? String
        revision += 1
        lastStep = step
        done = done || completed || skipped
        let disposition = skipped ? "skipped" : completed ? "completed" : "progress"
        recorded.append("progress:\(step ?? "none"):\(disposition)")
        if dropNextReply {
            dropNextReply = false
            throw URLError(.networkConnectionLost)
        }
        return try stateResponse()
    }

    /// Tasks never move backwards: deferred < dismissed < answered.
    private func writeTask(_ request: StubURLProtocol.Request) throws -> StubURLProtocol.Response {
        let id = String(request.path.dropFirst("/api/v2/onboarding/tasks/".count))
        if taskFailures.contains(id) { throw URLError(.notConnectedToInternet) }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        let state = try XCTUnwrap(body["state"] as? String)
        let rank = ["deferred": 0, "dismissed": 1, "answered": 2]
        let surface = body["surface"] as? String
        if let stored = tasks[id], rank[stored.state, default: 0] >= rank[state, default: 0] {
            // A weaker or repeated write changes nothing.
        } else {
            tasks[id] = (state, surface)
            recorded.append("task:\(id):\(state)")
        }
        var row: [String: Any] = ["id": id, "state": tasks[id]!.state, "updated_at": "2026-12-19T00:00:00Z"]
        if let surface = tasks[id]!.surface { row["surface"] = surface }
        return StubURLProtocol.Response(status: 200, headers: ["Content-Type": "application/json"],
                                        body: try JSONSerialization.data(withJSONObject: row))
    }

    static func problem(_ status: Int, _ type: String, headers: [String: String] = [:]) -> StubURLProtocol.Response {
        let body = #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"\#(type)","status":\#(status),"detail":"\#(type)","instance":"urn:test"}"#
        var merged = ["Content-Type": "application/problem+json"]
        merged.merge(headers) { _, new in new }
        return StubURLProtocol.Response(status: status, headers: merged, body: Data(body.utf8))
    }

    /// A token store signed in to this stub's server with `profileId` selected.
    static func tokenStore(profileId: String = "profile-1", testCase: XCTestCase) async throws -> TokenStore {
        let name = "OnboardingServerStub.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        testCase.addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(
            keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite)
        )
        await tokens.switchActiveServer(serverId: "onboarding-server")
        await tokens.setServerUrl("https://onboarding.example")
        await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        await tokens.setProfileId(profileId)
        return tokens
    }
}
