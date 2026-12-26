import XCTest
@testable import Silo

/// Plan summaries kept on the device for when the app ends before its plan:
/// the server repo's buffering-quality spec, *Telemetry*.
@MainActor
final class PlanSummaryJournalTests: XCTestCase {
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        private var samples: [String?] = []
        var failure: Error?
        /// How long each send waits before it answers.
        var delay: Duration?

        func append(_ entry: PlanSummaryJournal.Entry) throws {
            try lock.withLock {
                values.append(entry.eventId)
                samples.append(entry.event.diagnostics["throughput_kbps"])
                if let failure { throw failure }
            }
        }

        var eventIds: [String] { lock.withLock { values } }
        var throughputs: [String?] { lock.withLock { samples } }
    }

    private var sent = Sent()
    private var journal: PlanSummaryJournal!
    private let now = Date()

    override func setUp() async throws {
        let name = "PlanSummaryJournalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let sent = sent
        journal = PlanSummaryJournal(defaults: defaults) { entry, _ in
            if let delay = sent.delay { try await Task.sleep(for: delay) }
            try sent.append(entry)
        }
    }

    private func entry(_ eventId: String, server: String = "server", profile: String = "profile",
                       startedHoursAgo: Double = 1, playedMs: String = "1000",
                       throughputKbps: String? = nil) -> PlanSummaryJournal.Entry {
        PlanSummaryJournal.Entry(
            eventId: eventId, installationID: "installation", serverId: server, profileId: profile,
            planStartedAt: now.addingTimeInterval(-startedHoursAgo * 3_600),
            event: PlaybackV3RouteEvent(
                protocolVersion: 3, playbackAttemptId: "attempt", sessionId: "session", planId: "plan",
                planAttemptId: nil, planAttemptKey: nil, event: "plan_summary", failureClassification: nil,
                fallbackReason: nil, appliedQuirkIds: [], quirkRegistryRevision: nil, outputContextId: nil,
                diagnostics: ["played_ms": playedMs, "throughput_kbps": throughputKbps].compactMapValues { $0 }
            )
        )
    }

    private func owner(server: String = "server", profile: String? = "profile") -> CapturedOrdinaryRequestAuth {
        CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: server, serverURL: "https://silo.example", credentialGenerationID: UUID()),
            credentialOwner: .persistentServer(serverId: server),
            accessToken: "token", profileId: profile, profileToken: nil
        )
    }

    func testAPlansLaterSummaryReplacesItsEarlierOne() {
        journal.keep(entry("a", playedMs: "1000"))
        journal.keep(entry("b"))
        journal.keep(entry("a", playedMs: "5000"))
        XCTAssertEqual(journal.entries.map(\.eventId), ["b", "a"])
        XCTAssertEqual(journal.entries.last?.event.diagnostics["played_ms"], "5000")
    }

    /// The next launch sends what the server and profile it signs in to
    /// kept, under the same `event_id`; another profile's waits, and one past
    /// its attempt's 24 hours is dropped.
    func testALaunchSendsWhatItsSessionKept() async {
        journal.keep(entry("mine"))
        journal.keep(entry("other profile", profile: "someone else"))
        journal.keep(entry("other server", server: "elsewhere"))
        journal.keep(entry("too old", startedHoursAgo: 23))

        await journal.replay(as: owner(), now: now.addingTimeInterval(3_600))

        XCTAssertEqual(sent.eventIds, ["mine"])
        XCTAssertEqual(journal.entries.map(\.eventId), ["other profile", "other server"])
    }

    /// One the network cut short stays for the next launch; one the server
    /// refused would be refused again.
    func testOnlyAnAnsweredSendIsForgotten() async {
        journal.keep(entry("a"))
        sent.failure = HTTPError.network(underlying: URLError(.notConnectedToInternet))
        await journal.replay(as: owner(), now: now)
        XCTAssertEqual(journal.entries.map(\.eventId), ["a"])

        sent.failure = PlaybackSequencedError.invalidResponse
        await journal.replay(as: owner(), now: now)
        XCTAssertTrue(journal.entries.isEmpty)
        XCTAssertEqual(sent.eventIds, ["a", "a"], "the same event_id both times")
    }

    /// A server that is restarting answers through its proxy, or says itself
    /// that it cannot take the event now. That passes, so the summary waits
    /// for the next launch. A 429 means drop it, by the server's contract.
    func testASummaryTheServerCouldNotTakeYetIsKept() async throws {
        func problem(_ status: Int, _ type: String) throws -> Error {
            APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(
                #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"t","status":\#(status),"detail":"d"}"#.utf8)))
        }
        let cases: [(error: Error, kept: Bool)] = [
            (APIv2Error.httpStatus(502), true),
            (try problem(503, "dependency_unavailable"), true),
            (try problem(401, "unauthorized"), true),
            (APIv2Error.httpStatus(408), true),
            (try problem(429, "rate_limited"), false),
            (try problem(422, "validation_failed"), false),
        ]
        for (error, kept) in cases {
            journal.keep(entry("a"))
            sent.failure = error
            await journal.replay(as: owner(), now: now)
            XCTAssertEqual(journal.entries.map(\.eventId), kept ? ["a"] : [], "\(error)")
        }
    }

    /// A server that stays down while the app plays on takes no summary, and
    /// no launch replays them: what is too old to send goes, then the oldest.
    func testTheListStaysBoundedWhileTheServerIsDown() async {
        journal.keep(entry("yesterday", startedHoursAgo: 25))
        journal.keep(entry("first"))
        XCTAssertEqual(journal.entries.map(\.eventId), ["first"])

        sent.failure = APIv2Error.httpStatus(503)
        let auth = owner()
        let later = (1...100).map { "plan \($0)" }
        for plan in later {
            let final = entry(plan)
            journal.record(sending: true) { (final, auth) }
            await journal.waitForWork(upTo: .seconds(5))
        }
        XCTAssertEqual(sent.eventIds, later)
        XCTAssertEqual(journal.entries.map(\.eventId), later)
    }

    func testExpiredIncomingSummaryCannotEvictOrReplaceACurrentPlan() {
        let plans = (1...PlanSummaryJournal.entryLimit).map { entry("plan \($0)") }
        for plan in plans { journal.keep(plan) }

        journal.keep(entry("expired", startedHoursAgo: 25))
        XCTAssertEqual(journal.entries, plans)
        journal.keep(entry("plan 1", startedHoursAgo: 25))
        XCTAssertEqual(journal.entries, plans)
    }

    /// A quitting Mac waits no longer than its limit, even for a send that
    /// is still waiting on the server; that summary stays kept.
    func testTheQuitWaitEndsAtItsLimit() async {
        sent.delay = .seconds(5)
        let auth = owner()
        let slow = entry("slow")
        journal.record(sending: true) { (slow, auth) }
        let clock = ContinuousClock()
        let started = clock.now
        await journal.waitForWork(upTo: .milliseconds(200))
        XCTAssertLessThan(started.duration(to: clock.now), .seconds(2))
        XCTAssertTrue(journal.hasWorkInFlight)
        XCTAssertEqual(journal.entries.map(\.eventId), ["slow"])
    }

    /// A playback start or a connection read waits for the summary on its
    /// way, so the server has it first, and no longer than that.
    func testWaitForSendsEndsOnceTheSummaryIsSent() async {
        sent.delay = .milliseconds(300)
        let auth = owner()
        let final = entry("final")
        journal.record(sending: true) { (final, auth) }
        let clock = ContinuousClock()
        let started = clock.now
        await journal.waitForSends()
        XCTAssertEqual(sent.eventIds, ["final"], "sent before the wait ends")
        XCTAssertFalse(journal.hasWorkInFlight)
        XCTAssertLessThan(started.duration(to: clock.now), PlanSummaryJournal.sendWait)
    }

    /// A send that does not get through holds the start up for 1000 ms at
    /// most; the summary stays kept for the next launch.
    func testWaitForSendsEndsAtItsBound() async {
        sent.delay = .seconds(5)
        let auth = owner()
        let slow = entry("slow")
        journal.record(sending: true) { (slow, auth) }
        let clock = ContinuousClock()
        let started = clock.now
        await journal.waitForSends()
        let waited = started.duration(to: clock.now)
        XCTAssertGreaterThanOrEqual(waited, .milliseconds(950))
        XCTAssertLessThan(waited, .seconds(3))
        XCTAssertTrue(journal.hasWorkInFlight)
        XCTAssertEqual(journal.entries.map(\.eventId), ["slow"])
    }

    /// With nothing on its way, a start does not wait at all.
    func testWaitForSendsReturnsAtOnceWithNothingOnItsWay() async {
        let clock = ContinuousClock()
        let started = clock.now
        await journal.waitForSends()
        XCTAssertLessThan(started.duration(to: clock.now), .milliseconds(100))
    }

    /// A summary this run kept belongs to a plan that may still be playing:
    /// a sign-in during the run replays only what earlier runs kept.
    func testAReplayLeavesThisRunsSummaries() async {
        let auth = owner()
        let running = entry("running")
        journal.record(sending: false) { (running, auth) }
        await journal.waitForWork(upTo: .seconds(5))
        journal.keep(entry("earlier run"))

        await journal.replay(as: auth, now: now)

        XCTAssertEqual(sent.eventIds, ["earlier run"])
        XCTAssertEqual(journal.entries.map(\.eventId), ["running"])
    }

    /// A summary sent live is kept until the server has it, so a quit or kill
    /// mid-send still delivers it; a running one is only kept.
    func testARecordedSummaryIsKeptUntilSent() async {
        let auth = owner()
        let kept = entry("running")
        journal.record(sending: false) { (kept, auth) }
        await journal.waitForWork(upTo: .seconds(5))
        XCTAssertEqual(journal.entries.map(\.eventId), ["running"])
        XCTAssertTrue(sent.eventIds.isEmpty)

        sent.failure = HTTPError.network(underlying: URLError(.timedOut))
        let final = entry("running", playedMs: "9000", throughputKbps: "21000")
        journal.record(sending: true) { (final, auth) }
        XCTAssertTrue(journal.hasWorkInFlight, "counted from the call, before it runs")
        await journal.waitForWork(upTo: .seconds(5))
        // A later launch sends no throughput: it could credit another network.
        XCTAssertEqual(journal.entries, [entry("running", playedMs: "9000")], "the final summary, for the next launch")
        XCTAssertEqual(sent.throughputs, ["21000"], "the live send carries it")

        sent.failure = nil
        journal.record(sending: true) { (final, auth) }
        await journal.waitForWork(upTo: .seconds(5))
        XCTAssertTrue(journal.entries.isEmpty)
        XCTAssertFalse(journal.hasWorkInFlight)
    }
}
