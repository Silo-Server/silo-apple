import XCTest
@testable import Silo

/// The speed test's arithmetic, replayed against the vendored vectors'
/// `probe_cases` (see `Fixtures/BufferingQuality/SOURCE`). Web and Android
/// replay the same cases.
final class BandwidthProbeMeterTests: XCTestCase {
    private func probeVectors() throws -> [String: Any] {
        let url = try PlaybackV3FixtureTestSupport.fixtureURL(named: "vectors", bundleClass: Self.self)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// A leg of a Test speed that also measures the direct path: the
    /// accurate test on half the bytes, so both legs of one tap stay under
    /// the account's byte limit, and short enough to end before the bundle
    /// revokes the direct probe's URL, 10 s after handing it out.
    func testACompareLegIsTheAccurateTestOnHalfTheBytesForLessTime() {
        let accurate = BandwidthProbeMeter(mode: .accurate), compare = BandwidthProbeMeter(mode: .compare)
        XCTAssertEqual(compare.requestedBytes, 500_000_000)
        XCTAssertEqual(compare.requestedBytes * 2, accurate.requestedBytes)
        XCTAssertEqual(compare.maxMs, 8_000)
        XCTAssertLessThan(compare.maxMs, accurate.maxMs)
    }

    /// A link that delivers the leg's bytes before its time is up is faster
    /// than the leg could show (silo-direct contract v1, step 10).
    func testACompareLegThatRunsOutOfBytesIsALowerBound() {
        /// `megabytes` arrive in each of `windows` windows; then the
        /// transfer ends, or the leg's time does.
        func settled(_ mode: BandwidthProbeMeter.Mode, windows: Int, megabytes: Int,
                     transferEnds: Bool) -> BandwidthProbeMeter.Measurement? {
            var meter = BandwidthProbeMeter(mode: mode)
            for window in 0..<windows { meter.receive(megabytes * 1_000_000, at: window * 500 + 10) }
            if transferEnds { meter.transferEnded(at: windows * 500 + 10) } else { meter.advance(to: meter.maxMs) }
            return meter.result
        }
        // 800 Mbps: the leg's 500 MB are gone in 5 s.
        let fast = settled(.compare, windows: 10, megabytes: 50, transferEnds: true)
        XCTAssertEqual(fast?.kbps, 800_000)
        XCTAssertEqual(fast?.lowerBound, true)
        XCTAssertEqual(settled(.accurate, windows: 10, megabytes: 50, transferEnds: true)?.lowerBound, false,
                       "the accurate test is unchanged")
        // 320 Mbps: the leg's time ends first, so it measured the link.
        let slow = settled(.compare, windows: 16, megabytes: 20, transferEnds: false)
        XCTAssertEqual(slow?.kbps, 320_000)
        XCTAssertEqual(slow?.lowerBound, false)
        // The automatic test's legs, on 100 MB: 400 Mbps, then 160 Mbps.
        XCTAssertEqual(settled(.quickCompare, windows: 4, megabytes: 25, transferEnds: true)?.lowerBound, true)
        XCTAssertEqual(settled(.quickCompare, windows: 6, megabytes: 10, transferEnds: false)?.lowerBound, false)
        // A transfer that ended short of its bytes proved no such thing.
        XCTAssertEqual(settled(.compare, windows: 6, megabytes: 50, transferEnds: true)?.lowerBound, false)
    }

    func testEveryProbeCase() throws {
        let cases = try XCTUnwrap(try probeVectors()["probe_cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for probeCase in cases {
            let name = try XCTUnwrap(probeCase["name"] as? String)
            let known: Set<String> = ["name", "mode", "target_kbps", "chunks", "end", "expect", "note"]
            XCTAssertEqual(Set(probeCase.keys).subtracting(known), [], "\(name): a new key needs the replay's attention")
            let mode: BandwidthProbeMeter.Mode
            switch probeCase["mode"] as? String {
            case "quick": mode = .quick(targetKbps: probeCase["target_kbps"] as? Int)
            case "accurate": mode = .accurate
            case let other:
                // The rest of the cases still run.
                XCTFail("\(name): mode \(String(describing: other))")
                continue
            }
            var meter = BandwidthProbeMeter(mode: mode)
            for chunk in try XCTUnwrap(probeCase["chunks"] as? [[Int]]) {
                meter.receive(chunk[1], at: chunk[0])
            }
            if let end = probeCase["end"] as? Int {
                meter.transferEnded(at: end)
            } else {
                meter.advance(to: meter.maxMs)
            }
            if let expect = probeCase["expect"] as? [String: Any] {
                XCTAssertEqual(meter.stoppedAt, expect["stop"] as? Int, "\(name): stop")
                XCTAssertEqual(meter.result, BandwidthProbeMeter.Measurement(
                    kbps: try XCTUnwrap(expect["kbps"] as? Int),
                    lowerBound: try XCTUnwrap(expect["lower_bound"] as? Bool),
                    bytes: try XCTUnwrap(expect["bytes"] as? Int),
                    durationMs: try XCTUnwrap(expect["duration_ms"] as? Int)
                ), name)
            } else {
                XCTAssertNil(meter.result, "\(name): measured nothing")
            }
        }
    }

    func testTheConstantsMatchTheVectors() throws {
        let constants = try XCTUnwrap(try probeVectors()["probe_constants"] as? [String: Int])
        XCTAssertEqual(constants, [
            "PROBE_WINDOW_MS": BandwidthProbe.windowMs,
            "QUICK_PROBE_BYTES": BandwidthProbe.quickBytes,
            "QUICK_PROBE_MAX_MS": BandwidthProbe.quickMaxMs,
            "QUICK_SETTLE_WINDOWS": BandwidthProbe.quickSettleWindows,
            "ACCURATE_PROBE_BYTES": BandwidthProbe.accurateBytes,
            "ACCURATE_PROBE_MAX_MS": BandwidthProbe.accurateMaxMs,
            "ACCURATE_SETTLE_WINDOWS": BandwidthProbe.accurateSettleWindows,
            "PROBE_FIRST_BYTE_DEADLINE_MS": BandwidthProbe.firstByteDeadlineMs,
            "MIN_PROBE_KBPS": BandwidthProbe.minKbps,
            "MAX_PROBE_KBPS": BandwidthProbe.maxKbps,
        ], "a new constant needs a counterpart")
    }

    /// A target under 100 kbps is reported as 100, a value the server takes.
    func testTheQuickTestNeverReportsATargetUnder100() {
        var meter = BandwidthProbeMeter(mode: .quick(targetKbps: 40))
        meter.receive(10_000, at: 0)
        meter.receive(10_000, at: 600)
        meter.advance(to: 1_000)
        XCTAssertEqual(meter.result?.kbps, 100)
        XCTAssertEqual(meter.result?.lowerBound, true)
    }

    func testEachModeAsksForItsOwnSize() throws {
        let server = try XCTUnwrap(URL(string: "https://silo.example"))
        XCTAssertEqual(BandwidthProbeMeter(mode: .quick(targetKbps: nil)).requestedBytes, 100_000_000)
        XCTAssertEqual(BandwidthProbeMeter(mode: .accurate).requestedBytes, 1_000_000_000)
        XCTAssertEqual(
            BandwidthProbe.downloadURL(
                try XCTUnwrap(URL(string: "https://silo.example/api/v2/playback/bandwidth-probe?media_path=true")),
                serverURL: server, bytes: 100_000_000
            )?.absoluteString,
            "https://silo.example/api/v2/playback/bandwidth-probe?media_path=true&size=100000000"
        )
        XCTAssertEqual(
            BandwidthProbe.downloadURL(
                try XCTUnwrap(URL(string: "https://silo.example:8096/api/v2/playback/bandwidth-probe?size=5")),
                serverURL: server, bytes: 1_000_000_000
            )?.absoluteString,
            "https://silo.example:8096/api/v2/playback/bandwidth-probe?size=1000000000"
        )
        XCTAssertNil(BandwidthProbe.downloadURL(try XCTUnwrap(URL(string: "ftp://silo.example/probe")), serverURL: server, bytes: 1))
        // The download carries credentials: an https server's never go to
        // cleartext, while an http server's already do.
        let cleartext = try XCTUnwrap(URL(string: "http://silo.example/api/v2/playback/bandwidth-probe"))
        XCTAssertNil(BandwidthProbe.downloadURL(cleartext, serverURL: server, bytes: 1))
        XCTAssertNotNil(BandwidthProbe.downloadURL(
            cleartext, serverURL: try XCTUnwrap(URL(string: "http://silo.example")), bytes: 1
        ))
    }
}

/// The timed download over a stubbed transport: its answers to the server's
/// refusals, and the redirect to a proxy.
final class BandwidthProbeDownloadTests: XCTestCase {
    private let probeURL = URL(string: "https://silo.example/api/v2/playback/bandwidth-probe?media_path=true&size=40000000")!
    private let stub = StubURLProtocol.Handler()

    private func download() -> BandwidthProbeDownload {
        let configuration = BandwidthProbeDownload.defaultConfiguration()
        stub.install(into: configuration)
        return BandwidthProbeDownload(mode: .quick(targetKbps: 115_000), configuration: configuration)
    }

    private func request() -> URLRequest {
        var request = URLRequest(url: probeURL)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        request.setValue("p-1", forHTTPHeaderField: "X-Profile-Id")
        request.setValue("device-1", forHTTPHeaderField: "X-Silo-Device-Id")
        return request
    }

    func testARateLimitWithoutRetryAfterWaits30Seconds() async throws {
        stub.route(StubURLProtocol.any) { _ in .status(429) }
        let result = try await download().measure(request())
        XCTAssertEqual(result, .rateLimited(retryAfterSeconds: 30))
    }

    func testARateLimitIsTypedWithItsRetryAfter() async throws {
        stub.route(StubURLProtocol.any) { _ in .init(status: 429, headers: ["Retry-After": "42"]) }
        let result = try await download().measure(request())
        XCTAssertEqual(result, .rateLimited(retryAfterSeconds: 42))
    }

    func testARefusalIsUnavailableAndNeverAnotherPath() async throws {
        stub.route(StubURLProtocol.any) { _ in .status(503) }
        let result = try await download().measure(request())
        XCTAssertEqual(result, .unavailable(status: 503))
        XCTAssertEqual(stub.requests.map(\.url), [probeURL])
    }

    func testAShortBodyIsTooLittleData() async throws {
        stub.route(StubURLProtocol.any) { _ in .init(status: 200, body: Data(count: 1_024)) }
        let result = try await download().measure(request())
        XCTAssertEqual(result, .tooLittleData)
    }

    /// The proxy's URL carries its own short-lived token; the account's
    /// credentials stay with the API.
    func testTheRedirectToTheProxyDropsTheCredentials() async throws {
        let proxy = URL(string: "https://proxy.example/stream/bandwidth-probe/token?size=40000000")!
        stub.route({ $0.url == proxy }) { _ in .init(status: 200, body: Data(count: 1_024)) }
        stub.route(StubURLProtocol.any) { _ in .init(status: 307, redirect: proxy) }
        _ = try await download().measure(request())
        XCTAssertEqual(stub.requests.map(\.url), [probeURL, proxy])
        let proxied = try XCTUnwrap(stub.requests.last)
        XCTAssertNil(proxied.header("Authorization"))
        XCTAssertNil(proxied.header("X-Profile-Id"))
        XCTAssertEqual(proxied.header("X-Silo-Device-Id"), "device-1")
    }

    /// Failures are logged publicly, so they never carry the host.
    func testAFailureIsDescribedWithoutItsHost() {
        let error = URLError(.serverCertificateUntrusted, userInfo: [
            NSLocalizedDescriptionKey: "The certificate for this server is invalid. You might be connecting to a server that is pretending to be “silo.example”.",
            NSURLErrorFailingURLErrorKey: probeURL,
        ])
        XCTAssertEqual(BandwidthProbeDownload.describe(error), "NSURLErrorDomain -1202")
    }

    /// Windows close on the download's clock, not only when data arrives: a
    /// transfer that goes silent still stops at the test's limit, and the
    /// silent windows after the ramp-up measure nothing.
    func testWindowsCloseOnTheClockWhileNoDataArrives() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var ms = 0
            private var readCount = 0
            var reads: Int { lock.withLock { readCount } }
            func read() -> Int {
                lock.withLock {
                    readCount += 1
                    return ms
                }
            }
            func set(_ value: Int) { lock.withLock { ms = value } }
        }
        let clock = Clock()
        stub.route(StubURLProtocol.any) { _ in
            .init(status: 200, body: Data(count: 2_000_000), finishes: false)
        }
        let configuration = BandwidthProbeDownload.defaultConfiguration()
        stub.install(into: configuration)
        let probe = BandwidthProbeDownload(
            mode: .quick(targetKbps: nil), configuration: configuration
        ) { clock.read() }
        let task = Task { try await probe.measure(request()) }
        defer { task.cancel() }
        // The first read stamps the first bytes at 0 and the second times
        // them; then the clock passes the limit with nothing more arriving.
        guard await eventually({ clock.reads >= 2 }) else {
            XCTFail("the first bytes did not land at 0")
            return
        }
        clock.set(BandwidthProbe.quickMaxMs + 1_000)
        let result = try await task.value
        // Without the clock it would wait for the session's idle timeout and
        // fail as a network error.
        XCTAssertEqual(result, .tooLittleData)
    }

    /// The host that serves the bytes names the connection it measured in
    /// `Silo-Connection-Receipt`, and the result carries what it said.
    func testAMeasuredResultCarriesTheReceiptItsBytesCameWith() async throws {
        // The first bytes are stamped at 0 and counted at 600 ms, in window
        // 1; every later read is past that window's end, where its rate
        // reaches the target and the test stops.
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var reads = 0
            func read() -> Int {
                lock.withLock {
                    reads += 1
                    return reads == 1 ? 0 : reads == 2 ? 600 : 1_001
                }
            }
        }
        let clock = Clock()
        stub.route(StubURLProtocol.any) { _ in
            .init(status: 200, headers: [BandwidthProbeDownload.receiptHeader: "receipt-1"],
                  body: Data(count: 2_000_000), finishes: false)
        }
        let configuration = BandwidthProbeDownload.defaultConfiguration()
        stub.install(into: configuration)
        let probe = BandwidthProbeDownload(
            mode: .quick(targetKbps: 100), configuration: configuration
        ) { clock.read() }
        guard case .measured(let measured, let receipt, _) = try await probe.measure(request()) else {
            XCTFail("the window that reached the target is a result")
            return
        }
        XCTAssertEqual(measured.kbps, 100)
        XCTAssertEqual(receipt, "receipt-1")
    }

    /// A response with no receipt, an empty one, or one longer than the
    /// report takes has none to return.
    func testOnlyAReceiptTheReportCanCarryIsKept() throws {
        func response(_ headers: [String: String]) throws -> URLResponse {
            try XCTUnwrap(HTTPURLResponse(url: probeURL, statusCode: 200, httpVersion: nil, headerFields: headers))
        }
        let header = BandwidthProbeDownload.receiptHeader
        XCTAssertEqual(BandwidthProbeDownload.receipt(in: try response([header: " receipt-1 "])), "receipt-1")
        XCTAssertNil(BandwidthProbeDownload.receipt(in: try response([:])))
        XCTAssertNil(BandwidthProbeDownload.receipt(in: try response([header: " "])))
        let longest = String(repeating: "r", count: BandwidthProbeDownload.maxReceiptLength)
        XCTAssertEqual(BandwidthProbeDownload.receipt(in: try response([header: longest])), longest)
        XCTAssertNil(BandwidthProbeDownload.receipt(in: try response([header: longest + "r"])))
    }

    func testCancellingTheCallerCancelsTheProbe() async throws {
        stub.route(StubURLProtocol.any) { _ in .init(status: 200, finishes: false) }
        let probe = download()
        let task = Task { try await probe.measure(request()) }
        defer { task.cancel() }
        try await stub.waitForRequest { _ in true }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a cancelled probe has no result")
        } catch is CancellationError {}
    }

    func testRegularSampleCompletionBeforeRegistrationReturnsWithoutStartingARead() async {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: probeURL)
        let reader = DirectConnectionsSample.Reader(maxBytes: 1_024)
        // Deliver the completion first, as when cancellation wins the startup race.
        reader.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        let completed = expectation(description: "Reader returns the cancellation")
        Task {
            let outcome = await reader.run(task)
            XCTAssertFalse(outcome.isMedia)
            XCTAssertEqual(outcome.bytes, 0)
            XCTAssertEqual(task.state, .suspended)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
    }

    /// The regular sample carries the account's credentials, so a redirect
    /// must not take them to another host.
    func testRegularSampleDoesNotFollowARedirect() async throws {
        let media = Data(count: Int(DirectConnectionsSample.minimumBytes))
        let elsewhere = try LoopbackHTTPListener(status: 200, body: media)
        let elsewherePort = try await elsewhere.start()
        defer { elsewhere.stop() }
        let server = try LoopbackHTTPListener(
            status: 302, headers: ["Location": "http://127.0.0.1:\(elsewherePort)/media"])
        let serverPort = try await server.start()
        defer { server.stop() }

        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(serverPort)/media")))
        request.setValue("synthetic", forHTTPHeaderField: "X-Profile-Token")
        let sample = await DirectConnectionsSample.take(
            request, maxBytes: DirectConnectionsSample.minimumBytes, maxMilliseconds: 5_000)

        XCTAssertNil(sample)
        XCTAssertEqual(server.requestLines().count, 1)
        XCTAssertTrue(elsewhere.requestLines().isEmpty)
    }
}

/// When the probe runs, what it keeps, and what stops it.
@MainActor
final class BandwidthProbeSchedulerTests: XCTestCase {
    private static let wifi = BandwidthProbeNetwork(
        isConnected: true, transport: "wifi", usesCellular: false, isMetered: false, key: "wifi|en0|gw1"
    )
    private static let otherWifi = BandwidthProbeNetwork(
        isConnected: true, transport: "wifi", usesCellular: false, isMetered: false, key: "wifi|en0|gw2"
    )
    private static let cellular = BandwidthProbeNetwork(
        isConnected: true, transport: "cellular", usesCellular: true, isMetered: true, key: "cellular|pdp0|"
    )
    private static let day: TimeInterval = 24 * 60 * 60

    private var clock: ManualBufferingQualityClock!
    private var server: FakeProbeServer!
    private var scheduler: BandwidthProbeScheduler!

    override func setUp() async throws {
        clock = ManualBufferingQualityClock()
        server = FakeProbeServer()
        scheduler = BandwidthProbeScheduler(server: server, clock: clock)
        scheduler.planSummariesSent = {}
        scheduler.setForeground(true)
    }

    private func advance(seconds: TimeInterval) async {
        clock.advance(to: clock.nowMs + Int(seconds * 1000))
        // Let a look the timer started run on the main actor.
        for _ in 0..<50 { await Task.yield() }
    }

    private func probe(kbps: Int, lowerBound: Bool = false, ageDays: Double) -> BandwidthReading {
        BandwidthReading(kbps: kbps, lowerBound: lowerBound,
                         measuredAt: clock.now.addingTimeInterval(-ageDays * Self.day), source: .probe(transport: "wifi"))
    }

    private func sample(kbps: Int, ageDays: Double) -> BandwidthReading {
        BandwidthReading(kbps: kbps, lowerBound: true,
                         measuredAt: clock.now.addingTimeInterval(-ageDays * Self.day), source: .playbackSample)
    }

    /// Signs in on Wi-Fi and lets the first look run.
    private func signIn() async {
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 5)
    }

    func testALookReadsTheServerThenRunsAQuickTestWhenNothingProvesTheLink() async {
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 4.9)
        XCTAssertEqual(server.storedCount, 1, "the server's readings are read at once")
        XCTAssertEqual(server.modes, [], "the test lets the first screen settle")
        await advance(seconds: 0.1)
        XCTAssertEqual(server.storedCount, 2, "the look reads them again first")
        XCTAssertEqual(server.modes, [.quick(targetKbps: 115_000)])
        XCTAssertEqual(scheduler.freshEstimateKbps(), 115_000)
        XCTAssertEqual(server.reports.map(\.lowerBound), [true])
        XCTAssertEqual(server.reports.map(\.manual), [false], "the automatic test never lifts a limit")
        XCTAssertEqual(scheduler.probeReading?.kbps, 115_000)
    }

    func testACurrentSettledProbeProvesTheLink() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 6)
        await signIn()
        XCTAssertEqual(server.modes, [])
        XCTAssertEqual(scheduler.freshEstimateKbps(), 48_000)
    }

    func testALowerBoundProvesTheLinkOnlyWhileItReachesTheTarget() async {
        server.stored.probe = probe(kbps: 115_000, lowerBound: true, ageDays: 1)
        await signIn()
        XCTAssertEqual(server.modes, [], "it reaches the 115 Mbps target")

        // The library grew: the target rose past the lower bound.
        server.targetKbps = 150_000
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes, [.quick(targetKbps: 150_000)])
    }

    /// The server's clock can run ahead of the device's.
    func testAReadingDatedAheadOfTheDeviceClockIsCurrent() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: -30.0 / Self.day)
        await signIn()
        XCTAssertEqual(scheduler.freshEstimateKbps(), 48_000)
        XCTAssertEqual(server.modes, [], "it proves the link")
    }

    func testAPlaybackSampleAloneCanSkipATestButCannotSetTheStartEstimate() async {
        server.stored.playbackSample = sample(kbps: 120_000, ageDays: 1)
        await signIn()
        XCTAssertEqual(server.modes, [], "above the target, it proves the link")
        XCTAssertNil(scheduler.freshEstimateKbps())
        XCTAssertEqual(scheduler.currentSpeedKbps(), 120_000, "a Remote join still times its load by it")

        let slow = FakeProbeServer()
        slow.stored.playbackSample = sample(kbps: 51_200, ageDays: 1)
        let other = BandwidthProbeScheduler(server: slow, clock: clock)
        other.setForeground(true)
        other.networkChanged(Self.wifi)
        other.setActiveServer("server")
        await advance(seconds: 5)
        XCTAssertEqual(slow.modes, [.quick(targetKbps: 115_000)], "below the target, it does not")
    }

    func testAStartBeforeTheQuickTestIgnoresAPlaybackSampleAlone() async {
        server.stored.playbackSample = sample(kbps: 15_858, ageDays: 0)
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 1)
        XCTAssertEqual(scheduler.playbackSample, server.stored.playbackSample)
        XCTAssertNil(scheduler.freshEstimateKbps(forServer: "server", overLocalRoute: false))
    }

    func testAStartAfterTheProbeExpiresIgnoresTheStillCurrentSample() async {
        server.maxAge = Self.day
        server.targetKbps = 45_000
        server.stored.probe = probe(kbps: 45_908, lowerBound: true, ageDays: 0.5)
        server.stored.playbackSample = sample(kbps: 15_512, ageDays: 0)
        await signIn()
        XCTAssertEqual(scheduler.freshEstimateKbps(), 45_908)

        await advance(seconds: Self.day / 2)
        XCTAssertNil(scheduler.freshEstimateKbps())
        XCTAssertEqual(scheduler.currentSpeedKbps(), 15_512, "the expired test no longer counts")
        XCTAssertEqual(server.storedCount, 1, "no refresh between starts")
    }

    func testAStartSendsTheHighestCurrentReading() async {
        server.stored.playbackSample = sample(kbps: 60_000, ageDays: 1)
        server.stored.probe = probe(kbps: 30_000, ageDays: 1)
        await signIn()
        XCTAssertEqual(server.modes, [], "the settled probe proves the link")
        XCTAssertEqual(scheduler.freshEstimateKbps(), 60_000)
    }

    /// A lower Test speed result replaces the playback sample, as on the
    /// server, even when the read after it fails; an automatic test's result
    /// leaves the higher sample.
    func testOnlyATestSpeedResultReplacesThePlaybackSample() async {
        let rows: [(name: String, testSpeed: Bool, readFails: Bool, estimate: Int)] = [
            ("Test speed", true, false, 20_000),
            ("Test speed, the read after it fails", true, true, 20_000),
            ("automatic test", false, false, 60_000),
        ]
        for row in rows {
            let server = FakeProbeServer()
            server.automatic = !row.testSpeed
            server.stored.playbackSample = sample(kbps: 60_000, ageDays: 0)
            server.result = .measured(.init(kbps: 20_000, lowerBound: false, bytes: 7_500_000, durationMs: 3_000))
            let scheduler = BandwidthProbeScheduler(server: server, clock: clock)
            scheduler.setForeground(true)
            scheduler.networkChanged(Self.wifi)
            scheduler.setActiveServer("server")
            await advance(seconds: 5)
            server.readsFail = row.readFails
            if row.testSpeed { _ = await scheduler.runNow() }
            XCTAssertEqual(server.reports.count, 1, "\(row.name): the test ran")
            XCTAssertEqual(scheduler.freshEstimateKbps(), row.estimate, row.name)
        }
    }

    func testReadingsOlderThanTheMaxAgeAreNotCurrent() async {
        server.maxAge = 3 * Self.day
        server.stored.probe = probe(kbps: 48_000, ageDays: 3.1)
        await signIn()
        XCTAssertEqual(server.modes, [.quick(targetKbps: 115_000)])
    }

    /// No timer re-tests a reading: a look after its lifetime does.
    func testThereIsNoPeriodicTest() async {
        await signIn()
        XCTAssertEqual(server.modes.count, 1)
        await advance(seconds: 30 * Self.day)
        XCTAssertEqual(server.modes.count, 1, "nothing re-tests by itself")
        XCTAssertNil(scheduler.freshEstimateKbps(), "past its lifetime")
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 2)
    }

    func testAutomaticTestsOffLeaveTestSpeed() async {
        server.automatic = false
        await signIn()
        XCTAssertEqual(server.modes, [])
        let outcome = await scheduler.runNow()
        XCTAssertEqual(server.modes, [.accurate])
        // Test speed's result is the viewer's: `manual`, which can lift a learned limit.
        XCTAssertEqual(outcome, .measured(BandwidthMeasurement(
            kbps: 115_000, lowerBound: true, bytes: 7_187_500, durationMs: 500, transport: "wifi", measuredAt: clock.now,
            manual: true
        )))
    }

    func testTestSpeedRunsTheAccurateTestWhateverTheReading() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 1)
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertEqual(server.modes, [.accurate])
        XCTAssertEqual(server.directModes, [], "an account with no direct path measures one")
    }

    // MARK: The direct path

    /// Where the account has a direct path, Test speed measures the regular
    /// path and then the direct one, each on half the bytes. The direct
    /// result goes to the server with its receipt, which is what files it
    /// under the direct connection.
    func testTestSpeedMeasuresTheRegularPathThenTheDirectOne() async {
        server.automatic = false
        server.offersDirect = true
        server.result = .measured(
            .init(kbps: 115_000, lowerBound: true, bytes: 7_187_500, durationMs: 500),
            receipt: "regular-receipt", networkProtocol: "h2")
        await signIn()
        let outcome = await scheduler.runNow()

        XCTAssertEqual(server.modes, [.compare])
        XCTAssertEqual(server.directModes, [.compare])
        XCTAssertEqual(server.receipts, ["regular-receipt", "direct-receipt"])
        XCTAssertEqual(server.reports.map(\.kbps), [115_000, 80_000])
        XCTAssertEqual(server.reports.map(\.manual), [true, true])
        // The test's outcome is the regular path's, as without a direct one.
        guard case .measured(let measurement) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(measurement.kbps, 115_000)
        XCTAssertEqual(scheduler.probeReading?.kbps, 115_000, "rereading the regular connection keeps its result")
        XCTAssertEqual(server.storedDirectProbe?.kbps, 80_000)
        XCTAssertFalse(scheduler.directSpeedUnavailable)
        XCTAssertEqual(scheduler.directReading?.kbps, 80_000)
        XCTAssertEqual(scheduler.directReading?.source, .probe(transport: "wifi"))
        // The Direct connections client is told of both.
        XCTAssertEqual(server.recorded.map(\.path), [.regular, .direct])
        XCTAssertEqual(server.recorded.map(\.networkProtocol), ["h2", "http/1.1"])
        XCTAssertEqual(server.recorded.map(\.manual), [true, true])
        XCTAssertEqual(server.recorded.last?.kbps, 80_000)
        XCTAssertEqual(server.comparisons.map(\.comparison.regularKbps), [115_000])
        // Another network has its own direct path, not yet measured.
        scheduler.networkChanged(Self.otherWifi)
        XCTAssertNil(scheduler.directReading)
    }

    func testATestSpeedWithNoDirectPathSaysSoAndFilesNothingForIt() async {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .unavailable(status: 0)
        await signIn()
        let outcome = await scheduler.runNow()

        if case .measured = outcome {} else { XCTFail("the regular path was measured, not \(outcome)") }
        XCTAssertTrue(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directReading)
        XCTAssertEqual(server.reports.count, 1, "nothing is filed for the direct path")
        XCTAssertEqual(server.recorded.map(\.path), [.regular])

        // The next test that finds the path clears the note.
        server.directResult = .measured(
            .init(kbps: 80_000, lowerBound: false, bytes: 30_000_000, durationMs: 3_000), receipt: "direct-receipt")
        _ = await scheduler.runNow()
        XCTAssertFalse(scheduler.directSpeedUnavailable)
    }

    /// A download the server refused over a path that is there is a failed
    /// test, not a missing path.
    func testARefusedDirectDownloadIsNotCalledAMissingPath() async {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .unavailable(status: 503)
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertFalse(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directReading)
        XCTAssertEqual(server.reports.count, 1)
    }

    /// Hold the scheduler's final read after the refusal. Settings can
    /// display only the part of Retry-After left when the read finishes.
    private func settingsAfterDirectRefusal(readDelay: TimeInterval) async -> SettingsViewModel {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .rateLimited(retryAfterSeconds: 10)
        await signIn()
        let settings = SettingsViewModel()
        let reads = server.storedCount
        server.holdsReads = true
        let test = Task { await settings.testConnectionSpeed(using: scheduler) {} }
        await expectEventually("the post-test connection read") { self.server.storedCount > reads }
        await advance(seconds: readDelay)
        server.releaseReads()
        await test.value
        return settings
    }

    func testSettingsShowsOnlyTheRemainingDirectWait() async {
        let settings = await settingsAfterDirectRefusal(readDelay: 3.25)
        XCTAssertEqual(scheduler.directRetryAfterSeconds, 6.75)
        XCTAssertEqual(settings.connectionSpeedMessage.map { AppLanguage.string($0) },
                       AppLanguage.string(SettingsViewModel.tryAgainMessage(seconds: 7)))
    }

    func testSettingsOmitsADirectWaitThatExpiredDuringTheRead() async {
        let settings = await settingsAfterDirectRefusal(readDelay: 10)
        XCTAssertNil(scheduler.directRetryAfterSeconds)
        XCTAssertNil(settings.connectionSpeedMessage)
    }

    func testSettingsKeepsTheDirectWaitOnlyOnTheSameConnection() async {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .rateLimited(retryAfterSeconds: 10)
        await signIn()
        let settings = SettingsViewModel()
        await settings.testConnectionSpeed(using: scheduler) {
            settings.clearStaleDirectRetry(for: scheduler.connectionRevision)
        }
        XCTAssertEqual(settings.connectionSpeedMessage.map { AppLanguage.string($0) },
                       AppLanguage.string(SettingsViewModel.tryAgainMessage(seconds: 10)))

        scheduler.networkChanged(Self.otherWifi)
        settings.clearStaleDirectRetry(for: scheduler.connectionRevision)
        XCTAssertNil(settings.connectionSpeedMessage)

        // The existing whole-test limit applies across networks.
        server.result = .rateLimited(retryAfterSeconds: 30)
        await settings.testConnectionSpeed(using: scheduler) {}
        scheduler.networkChanged(Self.wifi)
        settings.clearStaleDirectRetry(for: scheduler.connectionRevision)
        XCTAssertEqual(settings.connectionSpeedMessage.map { AppLanguage.string($0) },
                       AppLanguage.string(SettingsViewModel.tryAgainMessage(seconds: 30)))
    }

    /// A direct leg the server's rate limit refused says nothing about the
    /// path. The earlier reading stays, nothing is filed or recorded for the
    /// leg, and the scheduler keeps the wait for Settings to show.
    func testARateLimitedDirectLegKeepsTheEarlierReadingAndFilesNothingForIt() async {
        server.automatic = false
        server.offersDirect = true
        await signIn()
        _ = await scheduler.runNow()
        let earlier = scheduler.directReading
        XCTAssertEqual(earlier?.kbps, 80_000)
        XCTAssertNil(scheduler.directRetryAfterSeconds)

        await advance(seconds: 60)
        server.directResult = .rateLimited(retryAfterSeconds: 288)
        let outcome = await scheduler.runNow()

        if case .measured = outcome {} else { XCTFail("the regular path was measured, not \(outcome)") }
        XCTAssertEqual(scheduler.directRetryAfterSeconds, 288)
        XCTAssertFalse(scheduler.directSpeedUnavailable, "a refused test is not a missing path")
        XCTAssertEqual(scheduler.directReading, earlier, "the earlier reading and its time")
        XCTAssertEqual(server.reports.map(\.kbps), [115_000, 80_000, 115_000], "nothing is sent for the refused leg")
        XCTAssertEqual(server.recorded.map(\.path), [.regular, .direct, .regular])

        // The wait belongs to the test that was refused: one that never
        // reaches its direct leg has none.
        let regular = server.result
        server.result = .rateLimited(retryAfterSeconds: 30)
        let refused = await scheduler.runNow()
        XCTAssertEqual(refused, .rateLimited(retryAfterSeconds: 30))
        XCTAssertNil(scheduler.directRetryAfterSeconds)
        XCTAssertEqual(scheduler.directReading, earlier)

        server.result = regular
        server.directResult = .measured(
            .init(kbps: 60_000, lowerBound: false, bytes: 30_000_000, durationMs: 4_000), receipt: "direct-receipt")
        _ = await scheduler.runNow()
        XCTAssertNil(scheduler.directRetryAfterSeconds)
        XCTAssertEqual(scheduler.directReading?.kbps, 60_000)
    }

    /// A leg the rate limit refused did not run: the line stays as the last
    /// leg that ran left it. After a missing path that is "Direct
    /// unavailable", and not the reading from before the path went missing.
    func testARefusedDirectLegAfterAMissingPathLeavesTheLineAsItWas() async {
        server.automatic = false
        server.offersDirect = true
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertEqual(scheduler.directReading?.kbps, 80_000)

        server.directResult = .unavailable(status: 0)
        _ = await scheduler.runNow()
        XCTAssertTrue(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directReading)

        server.directResult = .rateLimited(retryAfterSeconds: 288)
        _ = await scheduler.runNow()
        XCTAssertTrue(scheduler.directSpeedUnavailable, "still what the last leg that ran found")
        XCTAssertNil(scheduler.directReading)
        XCTAssertEqual(scheduler.directRetryAfterSeconds, 288)

        // Another network has no such finding.
        scheduler.networkChanged(Self.otherWifi)
        XCTAssertFalse(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directReading)
        XCTAssertNil(scheduler.directRetryAfterSeconds, "the earlier network's retry message must not carry over")
    }

    /// A leg that could not be asked for (no token just then, the client
    /// replaced, a fault in the bundle) never had or lacked a path. The line
    /// stays as it was, whichever way that was, and nothing is filed.
    func testADirectLegThatCouldNotBeAskedForLeavesTheLineAsItWas() async {
        server.automatic = false
        server.offersDirect = true
        await signIn()
        _ = await scheduler.runNow()
        let earlier = scheduler.directReading
        XCTAssertEqual(earlier?.kbps, 80_000)

        await advance(seconds: 60)
        server.directError = DirectSpeedTestNotStarted()
        let outcome = await scheduler.runNow()
        if case .measured = outcome {} else { XCTFail("the regular path was measured, not \(outcome)") }
        XCTAssertEqual(scheduler.directReading, earlier, "the earlier reading and its time")
        XCTAssertFalse(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directRetryAfterSeconds, "nothing was refused by the server")
        XCTAssertEqual(server.reports.map(\.kbps), [115_000, 80_000, 115_000])
        XCTAssertEqual(server.recorded.map(\.path), [.regular, .direct, .regular])

        // And where the last leg that ran found no path, it still says so.
        server.directError = nil
        server.directResult = .unavailable(status: 0)
        _ = await scheduler.runNow()
        XCTAssertTrue(scheduler.directSpeedUnavailable)
        server.directError = DirectSpeedTestNotStarted()
        _ = await scheduler.runNow()
        XCTAssertTrue(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directReading)
    }

    /// A leg that playback cut short did not run either. The line stays as
    /// the last leg that ran left it, and takes nothing from the one cut.
    func testADirectLegCutShortByPlaybackLeavesTheLineAsItWas() async {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .unavailable(status: 0)
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertTrue(scheduler.directSpeedUnavailable)

        let player = NSObject()
        server.directResult = .measured(
            .init(kbps: 80_000, lowerBound: false, bytes: 30_000_000, durationMs: 3_000), receipt: "direct-receipt")
        server.duringDirect = { [unowned self] in self.scheduler.playbackStarting(by: player) }
        _ = await scheduler.runNow()
        XCTAssertTrue(scheduler.directSpeedUnavailable)
        XCTAssertNil(scheduler.directReading)
        XCTAssertEqual(server.recorded.map(\.path), [.regular, .regular], "nothing is recorded for the leg cut short")
        scheduler.playbackEnded(by: player)
    }

    /// With no earlier reading there is still none, and no missing path.
    func testARateLimitedFirstDirectLegLeavesNoReading() async {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .rateLimited(retryAfterSeconds: 288)
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertNil(scheduler.directReading)
        XCTAssertFalse(scheduler.directSpeedUnavailable)
        XCTAssertEqual(scheduler.directRetryAfterSeconds, 288)
        XCTAssertEqual(server.reports.count, 1)
        XCTAssertEqual(server.recorded.map(\.path), [.regular])
    }

    /// Over the Local route the direct path carries nothing and its probe is
    /// refused, so Test speed stays the one accurate test.
    func testOverTheLocalRouteTestSpeedMeasuresOnePath() async {
        server.automatic = false
        server.offersDirect = true
        scheduler.localRouteServerId = { "server" }
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertEqual(server.modes, [.accurate])
        XCTAssertEqual(server.directModes, [])
        XCTAssertFalse(scheduler.directSpeedUnavailable)
    }

    /// Without a receipt the server would file the result under the regular
    /// path, so it is not sent. The client is still told what was measured.
    func testADirectResultWithoutAReceiptIsNotSentToTheServer() async {
        server.automatic = false
        server.offersDirect = true
        server.directResult = .measured(
            .init(kbps: 80_000, lowerBound: false, bytes: 30_000_000, durationMs: 3_000), networkProtocol: "http/1.1")
        await signIn()
        _ = await scheduler.runNow()
        XCTAssertEqual(server.reports.map(\.kbps), [115_000])
        XCTAssertEqual(server.recorded.map(\.path), [.regular, .direct])
    }

    /// An automatic test with nothing to compare measures the regular path
    /// only, and the client is told of it as a quick reading.
    func testAnAutomaticTestWithNothingToCompareMeasuresTheRegularPath() async {
        server.offersDirect = true
        await signIn()
        XCTAssertEqual(server.modes, [.quick(targetKbps: 115_000)])
        XCTAssertEqual(server.directModes, [])
        XCTAssertEqual(server.recorded.map(\.path), [.regular])
        XCTAssertEqual(server.recorded.map(\.manual), [false])
    }

    /// Where nothing compared the paths lately, an automatic test measures
    /// both even with a current reading, neither stopping at the target.
    func testAnAutomaticTestComparesThePathsWhereNothingDidLately() async {
        server.needsComparison = true
        server.stored.probe = probe(kbps: 300_000, ageDays: 1)
        server.result = .measured(
            .init(kbps: 484_000, lowerBound: false, bytes: 60_500_000, durationMs: 1_000),
            receipt: "regular-receipt", networkProtocol: "h2")
        await signIn()
        XCTAssertEqual(server.modes, [.quickCompare])
        XCTAssertEqual(server.directModes, [.quickCompare])
        XCTAssertEqual(server.reports.map(\.manual), [false, false])
        XCTAssertEqual(server.recorded.map(\.manual), [false, false])
        XCTAssertEqual(server.comparisons.map(\.network), [Self.wifi.key])
        XCTAssertEqual(server.comparisons.first?.comparison.regularKbps, 484_000)
        XCTAssertEqual(server.comparisons.first?.comparison.directKbps, 80_000)
        XCTAssertEqual(server.comparisons.first?.comparison.prefersRegular, true)
    }

    /// A path that is still coming up holds no ordinary test back.
    func testTheOrdinaryTestRunsBeforeTheWaitForADirectPath() async {
        server.needsComparison = true
        server.directPathIsUp = false
        await signIn()
        XCTAssertEqual(server.modes, [.quick(targetKbps: 115_000), .quickCompare])
        XCTAssertEqual(server.directModes, [.quickCompare])
    }

    /// A direct leg that measured nothing leaves nothing to go by. The next
    /// return to the app does not spend the data again, a later one does.
    func testAComparisonThatFailedIsNotRepeatedAtOnce() async {
        server.needsComparison = true
        server.stored.probe = probe(kbps: 300_000, ageDays: 1)
        server.directResult = .tooLittleData
        await signIn()
        XCTAssertEqual(server.directModes.count, 1)
        XCTAssertEqual(server.comparisons.count, 0)

        await returnToTheApp()
        XCTAssertEqual(server.directModes.count, 1)
        await advance(seconds: BandwidthProbeScheduler.comparisonRetryInterval)
        await returnToTheApp()
        XCTAssertEqual(server.directModes.count, 2)

        scheduler.networkChanged(Self.otherWifi)
        await advance(seconds: BandwidthProbeScheduler.startDelay)
        XCTAssertEqual(server.directModes.count, 3, "another network")
    }

    private func returnToTheApp() async {
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: BandwidthProbeScheduler.startDelay)
    }

    /// The test starts seconds after the app opens, when a viewer often
    /// presses Play. A comparison that Play cut short runs again after it.
    func testAComparisonCutShortByPlaybackRunsAgainAfterIt() async {
        server.needsComparison = true
        server.stored.probe = probe(kbps: 300_000, ageDays: 1)
        let player = NSObject()
        server.duringDirect = { [unowned self] in self.scheduler.playbackStarting(by: player) }
        await signIn()
        XCTAssertEqual(server.directModes.count, 1)
        XCTAssertEqual(server.comparisons.count, 0)

        server.duringDirect = nil
        scheduler.playbackEnded(by: player)
        await advance(seconds: 0)
        await advance(seconds: BandwidthProbeScheduler.playbackQuietPeriod)
        await advance(seconds: BandwidthProbeScheduler.startDelay)
        XCTAssertEqual(server.comparisons.count, 1)
    }

    /// Playback the server limited is checked as it ends, inside the quiet
    /// period. The comparison still runs after it.
    func testAComparisonRunsAfterConstrainedPlayback() async {
        server.needsComparison = true
        server.stored.probe = probe(kbps: 300_000, ageDays: 1)
        let player = NSObject()
        server.duringDirect = { [unowned self] in self.scheduler.playbackStarting(by: player) }
        await signIn()
        server.duringDirect = nil
        scheduler.noteConstrainedPlayback()
        scheduler.playbackEnded(by: player)
        await advance(seconds: BandwidthProbeScheduler.startDelay)
        XCTAssertEqual(server.comparisons.count, 0, "the quiet period holds it")
        await advance(seconds: BandwidthProbeScheduler.playbackQuietPeriod)
        await advance(seconds: BandwidthProbeScheduler.startDelay)
        XCTAssertEqual(server.comparisons.count, 1)
    }

    /// The server holds tests after it learned a limit, which the result of
    /// one could lift.
    func testTheServersHoldOnTestsAppliesToAComparison() async {
        server.needsComparison = true
        server.stored.retestAfter = clock.now.addingTimeInterval(600)
        await signIn()
        XCTAssertEqual(server.modes, [])
        XCTAssertEqual(server.directModes, [])
        await advance(seconds: 600)
        await advance(seconds: BandwidthProbeScheduler.startDelay)
        XCTAssertEqual(server.directModes, [.quickCompare])
    }

    /// A result the server refused is kept nowhere, so no start goes by it.
    func testAComparisonTheServerRefusedIsNotKept() async {
        server.needsComparison = true
        server.reportResult = .refused
        await signIn()
        XCTAssertEqual(server.directModes, [.quickCompare])
        XCTAssertEqual(server.comparisons.count, 0)
    }

    /// The setting is read again just before a test, whose data is spent
    /// without the viewer asking.
    func testAnAutomaticTestDoesNotRunOnceTheAdminTurnedThemOff() async {
        server.needsComparison = true
        server.duringNeedsComparison = { [unowned self] in
            // The look has read the setting; only the test itself reads it again.
            self.server.turnsAutomaticOffAfterReads = 1
        }
        await signIn()
        XCTAssertEqual(server.modes, [])
        XCTAssertEqual(server.directModes, [])
    }

    func testNoAutomaticComparisonWhereTheAdminTurnedAutomaticTestsOff() async {
        server.automatic = false
        server.needsComparison = true
        await signIn()
        XCTAssertEqual(server.modes, [])
        XCTAssertEqual(server.directModes, [])
    }

    func testANetworkChangeDuringTheDirectLegFilesNothingForIt() async {
        server.automatic = false
        server.offersDirect = true
        await signIn()
        server.duringDirect = { [unowned self] in self.scheduler.networkChanged(Self.otherWifi) }
        _ = await scheduler.runNow()
        XCTAssertEqual(server.reports.map(\.kbps), [115_000])
        XCTAssertEqual(server.recorded.map(\.path), [.regular])
    }

    /// A start in the first seconds sends the server's reading.
    func testEachCheckReadsTheServerAtOnce() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 1)
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 0)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 48_000, "on sign-in")

        server.stored.probe = probe(kbps: 300_000, ageDays: 2)
        scheduler.networkChanged(Self.otherWifi)
        await advance(seconds: 0)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 300_000, "after a network change")

        server.stored.playbackSample = sample(kbps: 400_000, ageDays: 0)
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 0)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 400_000, "on a return to the foreground")
        XCTAssertEqual(server.modes, [])
    }

    /// Another network has its own reading on the server.
    func testANetworkChangeLooksAgainForThatNetwork() async {
        await signIn()
        XCTAssertEqual(server.modes.count, 1)
        server.stored.probe = probe(kbps: 300_000, ageDays: 2)
        scheduler.networkChanged(Self.otherWifi)
        XCTAssertNil(scheduler.freshEstimateKbps(), "the old network's readings go")
        XCTAssertNil(scheduler.probeReading)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 1, "the server had one")
        XCTAssertEqual(scheduler.freshEstimateKbps(), 300_000)
    }

    func testAMeteredNetworkIsNeitherTestedNorSent() async {
        await signIn()
        scheduler.networkChanged(Self.cellular)
        XCTAssertNil(scheduler.freshEstimateKbps())
        await advance(seconds: Self.day)
        XCTAssertEqual(server.modes.count, 1, "no test on cellular")
        let outcome = await scheduler.runNow()
        XCTAssertEqual(outcome, .metered)
    }

    func testAFailureWaitsForTheNextLook() async {
        server.result = .networkError("reset")
        await signIn()
        XCTAssertEqual(server.modes.count, 1)
        await advance(seconds: Self.day)
        XCTAssertEqual(server.modes.count, 1, "no retry timer")
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 2)
    }

    /// The hold belongs to the server that sent the 429, on any network.
    func testARateLimitHoldsAcrossANetworkChange() async {
        server.result = .rateLimited(retryAfterSeconds: 600)
        await signIn()
        server.result = .measured(.init(kbps: 48_000, lowerBound: false, bytes: 6_000_000, durationMs: 1_000))
        scheduler.networkChanged(Self.otherWifi)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 1, "still within Retry-After")
        await advance(seconds: 600)
        scheduler.networkChanged(Self.wifi)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 2)
    }

    /// Test speed measures accurately even while an automatic test runs.
    func testTestSpeedReplacesARunningAutomaticTest() async {
        server.hangs = true
        await signIn()
        XCTAssertTrue(scheduler.isProbing)
        server.hangs = false
        let outcome = await scheduler.runNow()
        if case .measured = outcome {} else { XCTFail("Test speed ran its own test, not \(outcome)") }
        XCTAssertEqual(server.modes, [.quick(targetKbps: 115_000), .accurate])
    }

    /// A network change while a look still waits on the server keeps its own
    /// look, which runs once the earlier one finishes.
    func testANetworkChangeDuringALookStillLooks() async {
        server.holdsReads = true
        await signIn()
        scheduler.networkChanged(Self.otherWifi)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes, [], "the first look still waits")
        server.releaseReads()
        await expectEventually("the second look tests") { !server.modes.isEmpty }
        XCTAssertEqual(server.modes, [.quick(targetKbps: 115_000)])
    }

    func testARateLimitHoldsLooksUntilItsRetryAfter() async {
        server.result = .rateLimited(retryAfterSeconds: 600)
        await signIn()
        server.result = .measured(.init(kbps: 48_000, lowerBound: false, bytes: 6_000_000, durationMs: 1_000))
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 1, "too soon")
        await advance(seconds: 600)
        XCTAssertEqual(server.modes.count, 1, "and still no timer")
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 2)
    }

    func testPlaybackStartingCancelsARunningTestWhichMeasuresNothing() async {
        server.hangs = true
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 5)
        XCTAssertTrue(scheduler.isProbing)

        scheduler.playbackStarting()
        // The cancelled download wakes off the main actor before it returns.
        await expectEventually("the cancelled test ends") { !scheduler.isProbing }
        XCTAssertNil(scheduler.freshEstimateKbps())

        server.hangs = false
        if case .measured = await scheduler.runNow() {} else { XCTFail("Test speed runs once nothing plays") }
    }

    /// Media is still loading for a while after a start, which holds
    /// automatic tests but not **Test speed**.
    func testTheQuietPeriodAfterAStartHoldsOnlyAutomaticTests() async {
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.playbackStarting()
        await advance(seconds: 30)
        XCTAssertEqual(server.modes, [])
        if case .measured = await scheduler.runNow() {} else { XCTFail("Test speed runs when nothing plays") }
        XCTAssertEqual(server.modes, [.accurate])
    }

    /// However the player is presented, including picture in picture, its
    /// playback holds tests off for as long as it lasts.
    func testAVideoPlayerHoldsLooksOffUntilItEnds() async {
        let player = NSObject()
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.playbackStarting(by: player)
        await advance(seconds: 10 * 60)
        XCTAssertEqual(server.modes, [])
        let refused = await scheduler.runNow()
        XCTAssertEqual(refused, .playbackActive)
        scheduler.playbackEnded(by: player)
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(server.modes.count, 1)
    }

    func testAReleasedPlayerDoesNotHoldTestsOff() async {
        var player: NSObject? = NSObject()
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.playbackStarting(by: player!)
        player = nil
        await advance(seconds: 61)
        if case .measured = await scheduler.runNow() {} else { XCTFail("the released player left no hold") }
    }

    func testBackgroundAndHiddenStopLooksAndCancelTests() async {
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.setForeground(false)
        await advance(seconds: 60)
        XCTAssertEqual(server.storedCount, 0)
        scheduler.setForeground(true)
        scheduler.setHidden(true)
        await advance(seconds: 60)
        XCTAssertEqual(server.storedCount, 0, "a hidden or minimized Mac counts as background")
        server.hangs = true
        scheduler.setHidden(false)
        await advance(seconds: 5)
        XCTAssertTrue(scheduler.isProbing)
        scheduler.setHidden(true)
        await expectEventually("the cancelled test ends") { !scheduler.isProbing }
        XCTAssertNil(scheduler.freshEstimateKbps(), "a cancelled test measured nothing")
    }

    func testAServerWithoutAProbeIsLeftAlone() async {
        server.hasTarget = false
        await signIn()
        await advance(seconds: Self.day)
        XCTAssertEqual(server.targetCount, 1)
        XCTAssertEqual(server.modes, [])
    }

    /// A switch to another server while signed in: the old server's estimate
    /// goes at once and the new server's reading is read at once.
    func testAServerSwitchReadsTheNewServerAtOnce() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 1)
        await signIn()
        XCTAssertEqual(scheduler.freshEstimateKbps(), 48_000)

        server.stored.probe = probe(kbps: 300_000, ageDays: 1)
        server.serverId = "other"
        scheduler.setActiveServer("other")
        XCTAssertNil(scheduler.freshEstimateKbps(), "it belonged to the other server")
        await advance(seconds: 0)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 300_000)
    }

    /// A failed connection read changes nothing held and runs no test.
    func testAFailedReadChangesNothingAndRunsNoTest() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 1)
        server.stored.playbackSample = sample(kbps: 120_000, ageDays: 1)
        await signIn()
        XCTAssertEqual(scheduler.freshEstimateKbps(), 120_000)
        server.stored = .none
        server.readsFail = true
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 5)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 120_000, "the sample it held stays")
        XCTAssertEqual(server.modes, [], "and no test runs on a read that failed")
    }

    /// Nothing is current until the server's reading lifetime is known.
    func testNoReadingIsCurrentBeforeTheLifetimeIsKnown() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 1)
        server.targetFails = true
        await signIn()
        XCTAssertNil(scheduler.freshEstimateKbps())
        XCTAssertEqual(server.modes, [])
    }

    /// Every sign-in is a check, even to the same server; the same session
    /// signing in again is not.
    func testASignInToTheSameServerIsACheck() async {
        let first = BandwidthProbeSession(serverId: "server", credentialGeneration: UUID(), profileId: "p-1")
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveSession(first)
        await advance(seconds: 0)
        XCTAssertEqual(server.storedCount, 1)
        scheduler.setActiveSession(first)
        await advance(seconds: 0)
        XCTAssertEqual(server.storedCount, 1, "the same session is not signed in again")
        scheduler.setActiveSession(BandwidthProbeSession(serverId: "server", credentialGeneration: UUID(), profileId: "p-1"))
        await advance(seconds: 0)
        XCTAssertEqual(server.storedCount, 2, "a new sign-in reads again")
    }

    /// Test speed's 429 holds automatic tests on that server, across a
    /// sign-out and sign-in.
    func testATestSpeedRateLimitHoldsAutomaticTestsAcrossSignIns() async {
        server.result = .rateLimited(retryAfterSeconds: 600)
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        server.automatic = false
        await advance(seconds: 5)
        let outcome = await scheduler.runNow()
        XCTAssertEqual(outcome, .rateLimited(retryAfterSeconds: 600))
        server.automatic = true
        server.result = .measured(.init(kbps: 48_000, lowerBound: false, bytes: 6_000_000, durationMs: 1_000))
        scheduler.setActiveServer(nil)
        scheduler.setActiveServer("server")
        await advance(seconds: 5)
        XCTAssertEqual(server.modes, [.accurate], "held until its Retry-After")
    }

    /// A result the server refuses is not kept; one whose report never got
    /// an answer is.
    func testOnlyAResultTheServerDidNotRefuseIsKept() async {
        server.automatic = false
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 5)
        server.reportResult = .refused
        if case .notSaved = await scheduler.runNow() {} else { XCTFail("a refused result is not saved") }
        XCTAssertNil(scheduler.probeReading)
        server.reportResult = .failed
        if case .notSaved = await scheduler.runNow() {} else { XCTFail("a failed report is not saved") }
        XCTAssertEqual(scheduler.probeReading?.kbps, 115_000, "but it still describes this connection")
    }

    /// The receipt a download came with goes back with its result, so the
    /// server files the result under the connection that carried the bytes.
    /// A device that holds a Direct connections enrollment is refused
    /// without it.
    func testAResultIsReportedWithTheReceiptItsDownloadCameWith() async {
        server.automatic = false
        await signIn()
        let measured = BandwidthProbeMeter.Measurement(kbps: 48_000, lowerBound: false, bytes: 6_000_000, durationMs: 1_000)
        server.result = .measured(measured, receipt: "receipt-1")
        _ = await scheduler.runNow()
        server.result = .measured(measured)
        _ = await scheduler.runNow()
        XCTAssertEqual(server.receipts, ["receipt-1", nil])
    }

    /// The member is sent only with a receipt: a server that issues none may
    /// not know it, and would refuse a body that names it.
    func testTheReportNamesAReceiptOnlyWhenItHasOne() throws {
        func body(receipt: String?) throws -> [String: Any] {
            let result = APIv2PlaybackBandwidthProbeResult(
                kbps: 48_000, bytes: 6_000_000, durationMs: 1_000, transport: "wifi", lowerBound: false,
                connectionReceipt: receipt)
            let data = try APIv2Client.snakeCaseEncoder.encode(result)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertEqual(try body(receipt: "receipt-1")["connection_receipt"] as? String, "receipt-1")
        XCTAssertNil(try body(receipt: nil)["connection_receipt"])
        XCTAssertEqual(Set(try body(receipt: nil).keys), ["kbps", "bytes", "duration_ms", "transport"])
    }

    /// A report still waiting when the network changes keeps nothing for the
    /// network it measured: the new network's readings stay as they are.
    func testAReportThatOutlivesItsNetworkKeepsNothing() async {
        server.automatic = false
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 5)
        server.reportResult = .failed
        let scheduler = scheduler!
        server.duringReport = { scheduler.networkChanged(Self.otherWifi) }
        _ = await scheduler.runNow()
        XCTAssertNil(scheduler.probeReading)
    }

    /// A report still waiting when a new session signs in to the same server
    /// keeps nothing for the new session.
    func testAReportThatOutlivesItsSessionKeepsNothing() async {
        server.automatic = false
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveSession(BandwidthProbeSession(serverId: "server", credentialGeneration: UUID(), profileId: "p-1"))
        await advance(seconds: 5)
        server.reportResult = .failed
        let scheduler = scheduler!
        server.duringReport = {
            scheduler.setActiveSession(BandwidthProbeSession(serverId: "server", credentialGeneration: UUID(), profileId: "p-1"))
        }
        _ = await scheduler.runNow()
        XCTAssertNil(scheduler.probeReading)
    }

    /// The app hiding while the look reads the server again starts no test.
    func testAnAutomaticTestDoesNotStartAfterTheAppHidDuringItsRead() async {
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        for _ in 0..<50 { await Task.yield() }
        server.holdsReads = true
        await advance(seconds: 5)
        scheduler.setForeground(false)
        server.releaseReads()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(server.modes.isEmpty, "no test in the background")
    }

    /// Settings reads the connection again whenever it changes, including
    /// when the local route to the server comes or goes on the same network.
    func testTheConnectionRevisionMovesWithTheRoute() async {
        var local: String? = nil
        scheduler.localRouteServerId = { local }
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        let before = scheduler.connectionRevision
        local = "server"
        scheduler.localRouteChanged()
        XCTAssertEqual(scheduler.connectionRevision, before + 1)
        scheduler.networkChanged(Self.otherWifi)
        XCTAssertEqual(scheduler.connectionRevision, before + 2)
    }

    /// A report the server answered without storing is refused; one that got
    /// no answer failed.
    func testAReportTheServerAnsweredIsRefused() throws {
        let problem = try HTTPClient.makeJSONDecoder().decode(
            APIv2Problem.self,
            from: Data(#"{"type":"about:blank","title":"Unprocessable","status":422,"detail":"kbps out of range"}"#.utf8))
        let refused: [Error] = [
            APIv2Error.problem(problem), APIv2Error.httpStatus(500), PlaybackSequencedError.invalidResponse,
        ]
        for error in refused {
            XCTAssertEqual(LiveBandwidthProbeServer.reportResult(for: error), .refused, "\(error)")
        }
        let failed: [Error] = [
            HTTPError.network(underlying: URLError(.timedOut)), CancellationError(),
            HTTPError.requestIdentityChanged, APIv2Error.serverUpdateRequired,
        ]
        for error in failed {
            XCTAssertEqual(LiveBandwidthProbeServer.reportResult(for: error), .failed, "\(error)")
        }
    }

    /// Test speed waits for the automatic test it replaced to stop. The
    /// network changing, or the app hiding, while it waits stops it too.
    func testTestSpeedStopsForWhatHappensWhileItWaits() async {
        for interrupt in ["network", "hidden"] {
            clock = ManualBufferingQualityClock()
            server = FakeProbeServer()
            scheduler = BandwidthProbeScheduler(server: server, clock: clock)
            scheduler.setForeground(true)
            scheduler.networkChanged(Self.wifi)
            scheduler.setActiveServer("server")
            server.holdsMeasures = true
            await advance(seconds: 5)
            XCTAssertEqual(server.modes.count, 1, "\(interrupt): the automatic test is running")
            let scheduler = scheduler!
            let testSpeed = Task { await scheduler.runNow() }
            for _ in 0..<50 { await Task.yield() }
            if interrupt == "network" { scheduler.networkChanged(Self.otherWifi) } else { scheduler.setForeground(false) }
            server.releaseMeasures()
            let outcome = await testSpeed.value
            XCTAssertEqual(outcome, .interrupted, interrupt)
            XCTAssertFalse(server.modes.contains(.accurate), "\(interrupt): Test speed never measured")
        }
    }

    /// A paused video player does not hold Test speed off; one that plays or
    /// loads does.
    func testAPausedPlayerDoesNotHoldTestSpeedOff() async {
        let player = NSObject()
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.playbackStarting(by: player)
        let playing = await scheduler.runNow()
        XCTAssertEqual(playing, .playbackActive)
        scheduler.videoPlayer(player, isActive: false)
        if case .measured = await scheduler.runNow() {} else { XCTFail("a paused player holds nothing off") }
        withExtendedLifetime(player) {}
    }

    /// A start sends only a reading of its own server, taken over the route
    /// its media takes.
    func testAStartSendsOnlyAReadingOfItsServerAndRoute() async {
        server.stored.probe = probe(kbps: 48_000, ageDays: 1)
        await signIn()
        XCTAssertEqual(scheduler.freshEstimateKbps(forServer: "server", overLocalRoute: false), 48_000)
        XCTAssertNil(scheduler.freshEstimateKbps(forServer: "elsewhere", overLocalRoute: false), "another server's start")
        XCTAssertNil(scheduler.freshEstimateKbps(forServer: "server", overLocalRoute: true), "media on the local route")

        // The local route coming up is a new connection: read again over it.
        scheduler.localRouteServerId = { "server" }
        scheduler.localRouteChanged()
        await advance(seconds: 0)
        XCTAssertEqual(server.storedCount, 2, "one read at sign-in, one over the route")
        XCTAssertEqual(scheduler.freshEstimateKbps(forServer: "server", overLocalRoute: true), 48_000)
        XCTAssertNil(scheduler.freshEstimateKbps(forServer: "server", overLocalRoute: false))
    }

    func testSigningOutForgetsTheReadings() async {
        await signIn()
        XCTAssertNotNil(scheduler.freshEstimateKbps())
        scheduler.setActiveServer(nil)
        XCTAssertNil(scheduler.freshEstimateKbps(), "they belonged to that server")
    }

    func testRetestAfterDefersEarlyProbingAndWakesUpWhenDue() async {
        server.targetKbps = 50_000
        let deadline = clock.now.addingTimeInterval(15 * 60)
        server.stored = BandwidthStoredReadings(
            probe: BandwidthReading(
                kbps: 10_000,
                lowerBound: false,
                measuredAt: clock.now.addingTimeInterval(-15 * 60),
                source: .probe(transport: "wifi")
            ),
            playbackSample: nil,
            learnedLimitPresent: false,
            retestAfter: deadline
        )
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 60)
        XCTAssertEqual(server.modes, [], "must not probe before retest_after")

        // Advance past retest_after + start delay: wakeup fires and probes.
        await advance(seconds: 15 * 60 + 6)
        XCTAssertEqual(server.modes, [.quick(targetKbps: 50_000)])
    }

    /// Clean playback that outgrew the cached settled probe replaces it with
    /// its headroom, a lower bound measured now, so the next start sends the
    /// headroom rather than the stale slow rate. A later read that returns the
    /// server's older copy keeps it; the server's own replacement, once the
    /// summary reaches it, is newer and is adopted.
    func testPlaybackRecoveryReplacesAnOutgrownProbeWithItsHeadroom() async {
        server.targetKbps = 50_000
        server.stored = BandwidthStoredReadings(
            probe: probe(kbps: 10_000, ageDays: 10.0 / (24 * 60)),
            playbackSample: nil,
            learnedLimitPresent: true,
            retestAfter: clock.now.addingTimeInterval(20 * 60)
        )
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 1)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 10_000)

        scheduler.notePlaybackRecovery(headroomKbps: 40_000, cleanPlayedMs: 180_000)
        XCTAssertEqual(scheduler.probeReading, BandwidthReading(
            kbps: 40_000, lowerBound: true, measuredAt: clock.now, source: .probe(transport: "wifi")
        ))
        XCTAssertEqual(scheduler.freshEstimateKbps(), 40_000)

        // Playback exits while constrained: the check's read returns the
        // server's stale copy, which is older than the replacement.
        let player = NSObject()
        scheduler.playbackStarting(by: player)
        await advance(seconds: 120)
        let readsBefore = server.storedCount
        scheduler.playbackEnded(by: player)
        await advance(seconds: 1)
        XCTAssertGreaterThan(server.storedCount, readsBefore)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 40_000)

        server.stored.probe = probe(kbps: 40_000, lowerBound: true, ageDays: 0)
        scheduler.setForeground(false)
        scheduler.setForeground(true)
        await advance(seconds: 1)
        XCTAssertEqual(scheduler.probeReading, server.stored.probe, "the server's replacement, as it stored it")
    }

    func testPlaybackRecoveryCannotReviveAProbeThatExpiredDuringPlayback() async {
        server.maxAge = Self.day
        server.stored.probe = probe(kbps: 10_000, ageDays: 0.5)
        await signIn()
        XCTAssertEqual(scheduler.freshEstimateKbps(), 10_000)

        await advance(seconds: Self.day / 2)
        scheduler.notePlaybackRecovery(headroomKbps: 40_000, cleanPlayedMs: 180_000)
        XCTAssertNil(scheduler.freshEstimateKbps())
    }

    /// Only an outgrown settled probe is replaced: one measured before the
    /// clean window began, below the target, with headroom of at least
    /// ceil(1.25 x) its rate, after 2 minutes of clean playback.
    func testPlaybackRecoveryReplacesOnlyAnOutgrownSettledProbe() async {
        func recovered(
            probe stale: BandwidthReading, target: Int? = 50_000, headroom: Int, cleanPlayedMs: Int = 180_000
        ) async -> BandwidthReading? {
            let server = FakeProbeServer()
            server.targetKbps = target
            server.stored = BandwidthStoredReadings(probe: stale)
            let scheduler = BandwidthProbeScheduler(server: server, clock: clock)
            scheduler.planSummariesSent = {}
            scheduler.setForeground(true)
            scheduler.networkChanged(Self.wifi)
            scheduler.setActiveServer("server")
            for _ in 0..<50 { await Task.yield() }
            scheduler.notePlaybackRecovery(headroomKbps: headroom, cleanPlayedMs: cleanPlayedMs)
            return scheduler.probeReading
        }
        let stale = probe(kbps: 10_000, ageDays: 10.0 / (24 * 60))
        let replaced = await recovered(probe: stale, headroom: 12_500)
        XCTAssertEqual(replaced?.kbps, 12_500, "ceil(1.25 x 10000) is enough")
        XCTAssertEqual(replaced?.lowerBound, true)
        let unknownTarget = await recovered(probe: stale, target: nil, headroom: 12_500)
        XCTAssertEqual(unknownTarget?.kbps, 12_500, "with no target there is none to reach")

        let short = await recovered(probe: stale, headroom: 12_499)
        XCTAssertEqual(short, stale, "headroom under 1.25 x")
        let early = await recovered(probe: stale, headroom: 40_000, cleanPlayedMs: 119_999)
        XCTAssertEqual(early, stale, "under 2 minutes of clean playback")
        let inWindow = await recovered(probe: stale, headroom: 40_000, cleanPlayedMs: 11 * 60_000)
        XCTAssertEqual(inWindow, stale, "measured inside the clean window")
        let atTarget = probe(kbps: 50_000, ageDays: 10.0 / (24 * 60))
        let reached = await recovered(probe: atTarget, headroom: 80_000)
        XCTAssertEqual(reached, atTarget, "a probe at the target is not outgrown")
        let bound = probe(kbps: 10_000, lowerBound: true, ageDays: 10.0 / (24 * 60))
        let lowerBound = await recovered(probe: bound, headroom: 40_000)
        XCTAssertEqual(lowerBound, bound, "a lower bound is not a settled rate")
    }

    /// A connection read waits for the plan summaries on their way: one can
    /// carry headroom that changes what the server answers.
    func testAConnectionReadWaitsForThePlanSummariesOnTheirWay() async {
        final class Gate {
            var waiting: CheckedContinuation<Void, Never>?
            var passed = false
        }
        let gate = Gate()
        scheduler.planSummariesSent = {
            await withCheckedContinuation { gate.waiting = $0 }
            gate.passed = true
        }
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 1)
        XCTAssertNotNil(gate.waiting)
        XCTAssertEqual(server.storedCount, 0, "the read waits for the summaries")

        gate.waiting?.resume()
        await advance(seconds: 1)
        XCTAssertTrue(gate.passed)
        XCTAssertEqual(server.storedCount, 1)
        XCTAssertEqual(scheduler.freshEstimateKbps(), nil, "nothing stored yet")
    }

    func testPlaybackRecoveryIgnoresStaleScopeAfterLocalRouteChange() async {
        var local: String? = nil
        scheduler.localRouteServerId = { local }
        server.targetKbps = 50_000
        server.stored = BandwidthStoredReadings(
            probe: BandwidthReading(
                kbps: 10_000,
                lowerBound: false,
                measuredAt: clock.now.addingTimeInterval(-10 * 60),
                source: .probe(transport: "wifi")
            ),
            playbackSample: nil,
            learnedLimitPresent: true,
            retestAfter: clock.now.addingTimeInterval(20 * 60)
        )
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 1)
        let remoteScope = scheduler.recoveryScope()
        XCTAssertNotNil(remoteScope)

        // Local route comes up mid-playback and loads its own cached probe.
        server.stored.probe = BandwidthReading(
            kbps: 12_000,
            lowerBound: false,
            measuredAt: clock.now.addingTimeInterval(-10 * 60),
            source: .probe(transport: "wifi")
        )
        local = "server"
        scheduler.localRouteChanged()
        await advance(seconds: 1)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 12_000)

        // Recovery from the outgoing remote plan must not clear the local route's probe.
        scheduler.notePlaybackRecovery(headroomKbps: 40_000, cleanPlayedMs: 180_000, scope: remoteScope)
        XCTAssertEqual(scheduler.freshEstimateKbps(), 12_000)
    }

    func testDueRetestBlockedByQuietPeriodWakesWhenQuietPeriodEnds() async {
        server.targetKbps = 50_000
        server.stored = BandwidthStoredReadings(
            probe: BandwidthReading(
                kbps: 10_000,
                lowerBound: false,
                measuredAt: clock.now.addingTimeInterval(-35 * 60),
                source: .probe(transport: "wifi")
            ),
            playbackSample: nil,
            learnedLimitPresent: true,
            retestAfter: clock.now.addingTimeInterval(-60)
        )
        let player = NSObject()
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.playbackStarting(by: player)
        await advance(seconds: 10)
        XCTAssertEqual(server.modes, [], "active playback holds probes off")

        // Playback ends at t=10s while still inside the 60s quiet period (ends at t=60s).
        scheduler.playbackEnded(by: player)
        await advance(seconds: 10) // t=20s: look() runs and is rejected by playbackQuietPeriod
        XCTAssertEqual(server.modes, [], "must stay quiet during playbackQuietPeriod")
        await advance(seconds: 39) // t=59s
        XCTAssertEqual(server.modes, [], "must stay quiet until playbackQuietPeriod expires")

        // Advance past t=60s + startDelay (5s): quiet-period wakeup fires and probes.
        await advance(seconds: 7) // t=66s
        XCTAssertEqual(server.modes, [.quick(targetKbps: 50_000)])
    }

    func testFutureRetestInsideQuietPeriodWakesWhenQuietPeriodEnds() async {
        server.targetKbps = 50_000
        server.stored = BandwidthStoredReadings(
            probe: BandwidthReading(
                kbps: 10_000,
                lowerBound: false,
                measuredAt: clock.now.addingTimeInterval(-30 * 60),
                source: .probe(transport: "wifi")
            ),
            playbackSample: nil,
            learnedLimitPresent: true,
            retestAfter: clock.now.addingTimeInterval(12)
        )
        let player = NSObject()
        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        scheduler.playbackStarting(by: player)
        await advance(seconds: 10)
        scheduler.playbackEnded(by: player)

        // Deadline passes at t=12s during the 60s quiet period; must not probe early.
        await advance(seconds: 10) // t=20s
        XCTAssertEqual(server.modes, [])
        await advance(seconds: 39) // t=59s
        XCTAssertEqual(server.modes, [])

        // Quiet period expires at t=60s; wakeup runs check() and probes after startDelay.
        await advance(seconds: 7) // t=66s
        XCTAssertEqual(server.modes, [.quick(targetKbps: 50_000)])
    }

    func testConstrainedAutomaticProbeRearmsRetestTimer() async {
        server.targetKbps = 50_000
        server.stored = BandwidthStoredReadings(
            probe: BandwidthReading(
                kbps: 10_000,
                lowerBound: false,
                measuredAt: clock.now.addingTimeInterval(-20 * 60),
                source: .probe(transport: "wifi")
            ),
            playbackSample: nil,
            learnedLimitPresent: true,
            retestAfter: clock.now.addingTimeInterval(10 * 60)
        )
        // First automatic probe still measures below target, so the server advances retest_after by 30m.
        server.result = .measured(.init(kbps: 12_000, lowerBound: false, bytes: 4_500_000, durationMs: 3_000))
        let clock = self.clock!
        let server = self.server!
        server.duringReport = {
            server.stored.retestAfter = clock.now.addingTimeInterval(30 * 60)
        }

        scheduler.networkChanged(Self.wifi)
        scheduler.setActiveServer("server")
        await advance(seconds: 10 * 60 + 6)
        XCTAssertEqual(server.modes, [.quick(targetKbps: 50_000)])

        // Must stay quiet until the server's updated 30-minute retest_after.
        await advance(seconds: 29 * 60)
        XCTAssertEqual(server.modes.count, 1, "must not probe before the updated retest_after")

        // Next probe succeeds at target and clears retest_after on the server.
        server.result = .measured(.init(kbps: 50_000, lowerBound: true, bytes: 6_250_000, durationMs: 1_000))
        server.duringReport = {
            server.stored.retestAfter = nil
            server.stored.learnedLimitPresent = false
        }
        await advance(seconds: 60 + 6)
        XCTAssertEqual(server.modes.count, 2, "re-armed retestTimer must fire at the new retest_after")

        // Once recovered and retest_after is cleared, no further periodic probes run.
        await advance(seconds: 40 * 60)
        XCTAssertEqual(server.modes.count, 2)
    }
}

/// A probe server whose answers the test sets. Main-actor isolated, so a
/// test runs entirely on the main actor and a few yields let it finish. Like
/// the real one, it keeps the latest result it is sent, and a Test speed
/// result clears its playback sample.
@MainActor
final class FakeProbeServer: BandwidthProbeServer {
    var result: BandwidthProbeResult = .measured(.init(kbps: 115_000, lowerBound: true, bytes: 7_187_500, durationMs: 500))
    /// The download never ends until cancelled.
    var hangs = false
    var hasTarget = true
    var targetKbps: Int? = 115_000
    var automatic = true
    var maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// The server the speed test belongs to.
    var serverId = "server"
    var stored = BandwidthStoredReadings.none
    private(set) var storedDirectProbe: BandwidthReading?
    private(set) var storedCount = 0
    private(set) var targetCount = 0
    private(set) var modes: [BandwidthProbeMeter.Mode] = []
    private(set) var reports: [BandwidthMeasurement] = []
    private(set) var receipts: [String?] = []

    struct ReadFailed: Error {}
    /// The capability read throws.
    var targetFails = false
    /// The connection read throws.
    var readsFail = false

    func target() async throws -> BandwidthProbeTarget? {
        targetCount += 1
        if targetFails { throw ReadFailed() }
        guard hasTarget else { return nil }
        if let left = turnsAutomaticOffAfterReads {
            if left == 0 { automatic = false }
            turnsAutomaticOffAfterReads = left == 0 ? nil : left - 1
        }
        return BandwidthProbeTarget(
            url: URL(string: "https://silo.example/api/v2/playback/bandwidth-probe")!,
            targetKbps: targetKbps,
            automatic: automatic,
            maxAge: maxAge,
            auth: CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(serverId: serverId, serverURL: "https://silo.example",
                                                credentialGenerationID: UUID()),
                credentialOwner: .persistentServer(serverId: serverId),
                accessToken: "token", profileId: "p-1", profileToken: nil
            )
        )
    }

    /// Reads wait until ``releaseReads()``.
    var holdsReads = false
    private var heldReads: [CheckedContinuation<Void, Never>] = []

    func releaseReads() {
        holdsReads = false
        heldReads.forEach { $0.resume() }
        heldReads = []
    }

    func storedReadings() async throws -> BandwidthStoredReadings {
        storedCount += 1
        if holdsReads { await withCheckedContinuation { heldReads.append($0) } }
        if readsFail { throw ReadFailed() }
        return stored
    }

    /// Measurements wait, ignoring cancellation, until ``releaseMeasures()``.
    var holdsMeasures = false
    private var heldMeasures: [CheckedContinuation<Void, Never>] = []

    func releaseMeasures() {
        holdsMeasures = false
        heldMeasures.forEach { $0.resume() }
        heldMeasures = []
    }

    func measure(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult {
        modes.append(mode)
        if holdsMeasures { await withCheckedContinuation { heldMeasures.append($0) } }
        if hangs { try await Task.sleep(for: .seconds(3_600)) }
        return result
    }

    /// Whether the account has a direct path to measure after the regular one.
    var offersDirect = false
    var directResult: BandwidthProbeResult = .measured(
        .init(kbps: 80_000, lowerBound: false, bytes: 30_000_000, durationMs: 3_000),
        receipt: "direct-receipt", networkProtocol: "http/1.1")
    private(set) var directModes: [BandwidthProbeMeter.Mode] = []
    private(set) var recorded: [DirectSpeedTestReading] = []
    /// Runs while the direct download waits for its answer.
    var duringDirect: (@MainActor () -> Void)?

    func measuresDirect(_ target: BandwidthProbeTarget) async -> Bool { offersDirect }

    /// Nothing compared the two paths on this network lately.
    var needsComparison = false
    private(set) var comparisons: [(comparison: DirectRouteComparison, network: String)] = []

    var duringNeedsComparison: (@MainActor () -> Void)?
    /// Automatic tests go off once the settings were read this often again.
    var turnsAutomaticOffAfterReads: Int?
    /// Otherwise it comes up only for a caller that waits.
    var directPathIsUp = true

    func needsRouteComparison(_ target: BandwidthProbeTarget, network: String, waitsForPath: Bool) async -> Bool {
        duringNeedsComparison?()
        duringNeedsComparison = nil
        return needsComparison && (directPathIsUp || waitsForPath)
    }

    func record(_ comparison: DirectRouteComparison, network: String, for target: BandwidthProbeTarget) async {
        comparisons.append((comparison, network))
    }

    /// What the direct leg throws in place of a result.
    var directError: Error?

    func measureDirect(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult {
        directModes.append(mode)
        duringDirect?()
        if let directError { throw directError }
        return directResult
    }

    func record(_ reading: DirectSpeedTestReading, for target: BandwidthProbeTarget) async {
        recorded.append(reading)
    }

    var reportResult = BandwidthReportResult.stored
    /// Runs while the report waits for its answer.
    var duringReport: (@MainActor () -> Void)?

    func report(_ measurement: BandwidthMeasurement, receipt: String?,
                to target: BandwidthProbeTarget) async -> BandwidthReportResult {
        reports.append(measurement)
        receipts.append(receipt)
        duringReport?()
        if reportResult == .stored, receipt == "direct-receipt" {
            storedDirectProbe = measurement.reading
        } else if reportResult == .stored {
            stored.probe = measurement.reading
            if measurement.manual { stored.playbackSample = nil }
        }
        return reportResult
    }
}

/// The Connection group's lines, as Android words them.
final class ConnectionSpeedTextTests: XCTestCase {
    private typealias VM = SettingsViewModel
    private let measured = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func text(_ kbps: Int, after seconds: TimeInterval, on transport: String = "wifi") -> String {
        VM.connectionSpeedText(kbps: kbps, measuredAt: measured, transport: transport,
                               now: measured.addingTimeInterval(seconds))
    }

    func testTheSpeedLineSaysWhenAndOnWhatNetwork() {
        XCTAssertEqual(text(48_317, after: 3 * 60 + 59), "48 Mbps · measured 3 minutes ago on Wi-Fi")
        XCTAssertEqual(text(48_000, after: 59), "48 Mbps · measured just now on Wi-Fi")
        XCTAssertEqual(text(48_000, after: -30), "48 Mbps · measured just now on Wi-Fi", "a clock behind the measurement")
        XCTAssertEqual(text(48_000, after: 60, on: "ethernet"), "48 Mbps · measured 1 minute ago on Ethernet")
        XCTAssertEqual(text(48_000, after: 2 * 3_600, on: "cellular"), "48 Mbps · measured 2 hours ago on cellular")
        XCTAssertEqual(text(48_000, after: 3_600, on: "other"), "48 Mbps · measured 1 hour ago on this connection")
        XCTAssertEqual(text(48_000, after: 26 * 3_600), "48 Mbps · measured 1 day ago on Wi-Fi")
        XCTAssertEqual(text(400, after: 0), "400 kbps · measured just now on Wi-Fi")
    }

    func testALowerBoundReadsFasterThan() {
        XCTAssertEqual(
            VM.connectionSpeedText(kbps: 115_000, lowerBound: true, measuredAt: measured, transport: "wifi",
                                   now: measured.addingTimeInterval(180)),
            "Faster than 115 Mbps · measured 3 minutes ago on Wi-Fi"
        )
        XCTAssertEqual(
            VM.playbackSampleText(kbps: 51_200, measuredAt: measured, now: measured.addingTimeInterval(2 * 3_600)),
            "Faster than 51 Mbps · seen during playback 2 hours ago"
        )
    }

    /// The direct path's line: its speed worded as the regular path's, or
    /// that the last test found no direct path. Nothing before a test.
    func testTheDirectSpeedLine() {
        let now = measured.addingTimeInterval(180)
        let reading = BandwidthReading(kbps: 80_000, lowerBound: true, measuredAt: measured, source: .probe(transport: "wifi"))
        XCTAssertNil(VM.directSpeedText(reading: nil, unavailable: false, now: now))
        XCTAssertEqual(VM.directSpeedText(reading: reading, unavailable: false, now: now),
                       "Faster than 80 Mbps · measured 3 minutes ago on Wi-Fi")
        XCTAssertEqual(VM.directSpeedText(reading: reading, unavailable: true, now: now), "Direct unavailable")
    }

    /// Rounded down, so a lower bound or the budget never overstates the
    /// link.
    func testRatesRoundDown() {
        XCTAssertEqual(VM.connectionRateText(kbps: 114_600), "114 Mbps")
        XCTAssertEqual(VM.connectionRateText(kbps: 10_000), "10 Mbps")
        XCTAssertEqual(VM.connectionRateText(kbps: 9_990), "9.9 Mbps")
        XCTAssertEqual(VM.connectionRateText(kbps: 4_000), "4 Mbps")
        XCTAssertEqual(VM.connectionRateText(kbps: 1_050), "1 Mbps")
        XCTAssertEqual(VM.connectionRateText(kbps: 999), "999 kbps")
        XCTAssertEqual(VM.connectionRateText(kbps: 1_000_000), "1000 Mbps", "no digit grouping")
    }

    /// The limit row reads rates the same way as the speed and the budget.
    func testTheLimitRowSaysTheRateAndTheDay() throws {
        let observed = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-17T12:00:00Z"))
        let limit = APIv2PlaybackConnection.LearnedLimit(
            kbps: 44_100, observedAt: observed, expiresAt: observed.addingTimeInterval(7 * 86_400)
        )
        XCTAssertEqual(
            VM.learnedLimitText(limit, locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!),
            "Limited to 44 Mbps after buffering on Oct 17"
        )
    }

    func testTryAgainSaysOneSecondAtOne() {
        XCTAssertEqual(AppLanguage.string(VM.tryAgainMessage(seconds: 1)), "Try again in 1 second")
        XCTAssertEqual(AppLanguage.string(VM.tryAgainMessage(seconds: 30)), "Try again in 30 seconds")
    }

    func testSpeedTestsAreSkippedOnMeteredNetworks() {
        let cellular = BandwidthProbeNetwork(isConnected: true, transport: "cellular", usesCellular: true,
                                             isMetered: true, key: "c")
        let hotspot = BandwidthProbeNetwork(isConnected: true, transport: "wifi", usesCellular: false,
                                            isMetered: true, key: "h")
        let home = BandwidthProbeNetwork(isConnected: true, transport: "wifi", usesCellular: false,
                                         isMetered: false, key: "w")
        XCTAssertEqual(
            VM.connectionSpeedSkippedText(network: cellular, cellularQualityApplies: true),
            "Speed tests are skipped on cellular, and the Cellular Quality settings apply."
        )
        XCTAssertEqual(
            VM.connectionSpeedSkippedText(network: hotspot, cellularQualityApplies: true),
            "Speed tests are skipped on metered networks, and the Cellular Quality settings apply."
        )
        XCTAssertEqual(
            VM.connectionSpeedSkippedText(network: hotspot, cellularQualityApplies: false),
            "Speed tests are skipped on metered networks."
        )
        XCTAssertNil(VM.connectionSpeedSkippedText(network: home, cellularQualityApplies: true))
        XCTAssertNil(VM.connectionSpeedSkippedText(network: .offline, cellularQualityApplies: true))
    }
}

/// The download of the Direct gateway's speed test URL: a loopback URL with
/// its token in its path, which the gateway ends ten seconds after handing
/// it out. The listeners are real, because where a request goes (to its
/// host or to a proxy) and what a connection that closes under a body looks
/// like are both decided below `URLProtocol`.
final class BandwidthProbeGatewayDownloadTests: XCTestCase {
    private let token = String(repeating: "7", count: 32)

    private func gatewayRequest(port: Int) -> URLRequest {
        URLRequest(url: URL(string: "http://127.0.0.1:\(port)/d/\(token)/api/v2/playback/bandwidth-probe?size=500000000")!)
    }

    /// A gateway that promises a whole test's bytes, sends for `seconds`,
    /// then closes the connection.
    private func cuttingGateway(after seconds: TimeInterval) throws -> LoopbackHTTPListener {
        try LoopbackHTTPListener(
            sending: Data(count: 65_536), for: seconds, of: BandwidthProbe.compareBytes,
            headers: [BandwidthProbeDownload.receiptHeader: "receipt-1"])
    }

    /// The device's own proxy, as a session finds it in its configuration.
    private func configuration(withProxyOn port: Int) -> URLSessionConfiguration {
        let configuration = BandwidthProbeDownload.defaultConfiguration()
        configuration.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port]
        return configuration
    }

    private func target() -> BandwidthProbeTarget {
        BandwidthProbeTarget(
            url: URL(string: "https://silo.example/api/v2/playback/bandwidth-probe")!,
            targetKbps: nil, automatic: true, maxAge: 3_600,
            auth: CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(serverId: "server-1", serverURL: "https://silo.example",
                                                credentialGenerationID: UUID()),
                credentialOwner: .persistentServer(serverId: "server-1"),
                accessToken: "token", profileId: "p-1", profileToken: nil))
    }

    // MARK: A transfer the gateway cuts

    /// Windows 1 to 3 count: the first is the ramp, and the one the cut
    /// came in is not complete.
    func testACutTransferReportsItsCompleteWindowsAsALowerBound() {
        var meter = BandwidthProbeMeter(mode: .compare)
        for window in 0..<4 { meter.receive(1_000_000, at: window * 500 + 10) }
        meter.receive(500_000, at: 2_050)
        meter.transferCut(at: 2_100)
        XCTAssertEqual(meter.result, .init(kbps: 16_000, lowerBound: true, bytes: 3_000_000, durationMs: 1_500))
    }

    /// Two complete windows after the first are the least a rate is taken
    /// from: what the quick test settles on.
    func testACutTransferThatFilledTooFewWindowsReportsNothing() {
        func cut(at t: Int) -> BandwidthProbeMeter.Measurement? {
            var meter = BandwidthProbeMeter(mode: .compare)
            for window in 0..<3 { meter.receive(1_000_000, at: window * 500 + 10) }
            meter.transferCut(at: t)
            return meter.result
        }
        XCTAssertNil(cut(at: 1_499), "one complete window after the first")
        XCTAssertEqual(cut(at: 1_500), .init(kbps: 16_000, lowerBound: true, bytes: 2_000_000, durationMs: 1_000))
    }

    /// A test that stopped at its own limit has its rate. What becomes of
    /// the connection after that changes nothing.
    func testACutAfterTheTestStoppedChangesNothing() {
        var meter = BandwidthProbeMeter(mode: .compare)
        for window in 0..<16 { meter.receive(1_000_000, at: window * 500 + 10) }
        meter.advance(to: BandwidthProbe.compareMaxMs)
        let settled = meter.result
        XCTAssertEqual(settled?.lowerBound, false)
        meter.transferCut(at: 9_000)
        XCTAssertEqual(meter.result, settled)
    }

    /// Cut after one complete window past the first: under the floor.
    func testAGatewayDownloadCutTooEarlyMeasuredNothing() async throws {
        let gateway = try cuttingGateway(after: 1.15)
        let port = try await gateway.start()
        defer { gateway.stop() }
        let result = try await BandwidthProbeDownload.overGateway(mode: .compare).measure(gatewayRequest(port: port))
        if case .measured = result { XCTFail("one complete window after the first is no rate, got \(result)") }
    }

    /// The caller's configuration keeps its proxy: the regular leg, which
    /// may share it, still goes the device's way.
    func testTheGatewaysDownloadLeavesTheCallersConfigurationAlone() {
        let shared = configuration(withProxyOn: 8_080)
        _ = BandwidthProbeDownload.overGateway(mode: .compare, base: shared)
        XCTAssertEqual(shared.connectionProxyDictionary?["HTTPPort"] as? Int, 8_080)
    }

    /// On the regular path a connection that drops is a failed test, as
    /// before: nothing there ends a download on purpose.
    func testADownloadOnTheRegularPathCutMidTransferStillFails() async throws {
        let origin = try cuttingGateway(after: 2.3)
        let port = try await origin.start()
        defer { origin.stop() }
        let result = try await BandwidthProbeDownload(mode: .compare).measure(gatewayRequest(port: port))
        guard case .networkError = result else {
            XCTFail("a dropped connection is a failed test, got \(result)")
            return
        }
    }

    // MARK: A device proxy

    /// A configured HTTP proxy is sent every URL it carries, loopback ones
    /// too. The gateway's URL holds its token in its path, so its download
    /// uses no proxy.
    func testAGatewayDownloadGoesPastAConfiguredProxy() async throws {
        let gateway = try LoopbackHTTPListener(status: 200, body: Data(count: 1_024))
        let proxy = try LoopbackHTTPListener(status: 502)
        let gatewayPort = try await gateway.start()
        let proxyPort = try await proxy.start()
        defer {
            gateway.stop()
            proxy.stop()
        }
        let request = gatewayRequest(port: gatewayPort)

        // What any other download does: the proxy is handed the URL, token
        // and all, and the gateway never hears of it.
        _ = try await BandwidthProbeDownload(mode: .compare, configuration: configuration(withProxyOn: proxyPort)).measure(request)
        XCTAssertEqual(proxy.requestLines().count, 1)
        XCTAssertTrue(proxy.requestLines().first?.contains(token) == true)
        XCTAssertEqual(gateway.requestLines(), [])

        _ = try await BandwidthProbeDownload.overGateway(mode: .compare, base: configuration(withProxyOn: proxyPort))
            .measure(request)
        XCTAssertEqual(proxy.requestLines().count, 1, "nothing more reached the proxy")
        XCTAssertEqual(gateway.requestLines().count, 1)
        XCTAssertTrue(gateway.requestLines().first?.hasPrefix("GET /d/\(token)/") == true)
    }

    // MARK: Test speed's direct leg

    /// The direct leg of **Test speed** is such a download. On a device
    /// with a proxy, with a first byte so late that the gateway ends the
    /// URL under the leg, it reaches the gateway and reports what it read.
    func testTheDirectLegGoesPastAProxyAndKeepsWhatACutTransferMeasured() async throws {
        let gateway = try cuttingGateway(after: 2.3)
        let proxy = try LoopbackHTTPListener(status: 502)
        let gatewayPort = try await gateway.start()
        let proxyPort = try await proxy.start()
        defer {
            gateway.stop()
            proxy.stop()
        }
        let url = try XCTUnwrap(gatewayRequest(port: gatewayPort).url)
        var server = LiveBandwidthProbeServer()
        server.openDirectProbe = { _, _ in url }
        server.directDownloadConfiguration = { [self] in configuration(withProxyOn: proxyPort) }

        let result = try await server.measureDirect(target(), mode: .compare)
        guard case .measured(let measured, let receipt, _) = result else {
            XCTFail("more than two complete windows are a rate, got \(result)")
            return
        }
        XCTAssertTrue(measured.lowerBound, "the path carried this much; the test never saw it settle")
        XCTAssertGreaterThanOrEqual(measured.durationMs, BandwidthProbeMeter.cutFloorWindows * BandwidthProbe.windowMs)
        XCTAssertGreaterThanOrEqual(measured.kbps, BandwidthProbe.minKbps)
        XCTAssertEqual(receipt, "receipt-1", "the receipt names the direct connection, so the result is filed under it")
        XCTAssertEqual(proxy.requestLines(), [], "the proxy never saw the URL")
        XCTAssertEqual(gateway.requestLines().count, 1)
    }
}
