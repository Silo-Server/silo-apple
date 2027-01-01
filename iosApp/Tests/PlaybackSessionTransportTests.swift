import AetherEngine
import AVFoundation
import Foundation
import SwiftUI
import XCTest
@testable import Silo

/// The v2 playback session operations on the wire: the exact body each one
/// sends, the one success status each accepts, and how the receipts are
/// checked.
final class PlaybackSessionTransportTests: XCTestCase {
    private typealias Support = APIv2FixtureTestSupport

    private let installation = "11111111-1111-4111-8111-111111111111"
    private let session = "22222222-2222-4222-8222-222222222222"

    fileprivate struct Harness {
        let api: APIv2Client
        let stub: APIv2TestStub
        let tokens: TokenStore
        let auth: CapturedOrdinaryRequestAuth
    }

    private func makeHarness() async throws -> Harness {
        let name = "PlaybackSessionTransportTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "server")
        await tokens.setServerUrl("https://playback.example")
        await tokens.setProfileId("profile-one")
        let stub = APIv2TestStub()
        let api = APIv2Client(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens),
            tokenStore: tokens, isUpdateRequired: { false })
        let captured = await tokens.captureOrdinaryRequestAuth()
        return Harness(api: api, stub: stub, tokens: tokens, auth: try XCTUnwrap(captured))
    }

    private func fixture(_ name: String) throws -> String {
        String(decoding: try Support.data(named: name, bundleClass: Self.self), as: UTF8.self)
    }

    private func body(_ request: StubURLProtocol.Request?) throws -> [String: Any] {
        try Support.jsonObject(try XCTUnwrap(request?.body))
    }

    private func assertInvalidResponse(_ operation: () async throws -> Void,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("expected an invalid response", file: file, line: line)
        } catch PlaybackSequencedError.invalidResponse {
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    // `PlaybackStartBody` and `ClientPlaybackContextV3` in the server's
    // contracts/api/v2/openapi.json at the commit Fixtures/APIv2/SOURCE pins.
    // Both declare additionalProperties: false.
    private static let startRequired: Set<String> = [
        "installation_id", "protocol_version", "client_features", "file_id", "profile_id",
        "playback_attempt_id", "quality_preference", "subtitle_fidelity_preference", "metered",
        "client_capabilities", "client_playback_context",
    ]
    private static let startMembers = startRequired.union([
        "allow_alternate_versions", "audio_track_id", "audio_track_index", "bandwidth_cap_kbps",
        "bandwidth_estimate_kbps", "progress_persistence", "start_position", "subtitle_track_id",
        "subtitle_track_index",
        // Added by the server's TV channels work, after the pinned commit.
        "origin",
    ])
    private static let contextRequired: Set<String> = [
        "protocol_version", "form_factor", "app_version", "device", "output", "deliveries",
    ]
    private static let contextMembers = contextRequired.union(["app_build", "app_channel"])

    private func startRequest() -> PlaybackV3StartRequest {
        let snapshot = ApplePlaybackV3Capabilities.audiobookSnapshot()
        return PlaybackV3StartRequest(
            protocolVersion: 3, clientFeatures: ApplePlaybackV3Capabilities.audiobookFeatures, fileId: 42,
            profileId: "profile-one", playbackAttemptId: "apple-audio:attempt", qualityPreference: "auto",
            subtitleFidelityPreference: "preserve", progressPersistence: "client", startPosition: 0,
            audioTrackId: nil, audioTrackIndex: nil, subtitleTrackId: nil, subtitleTrackIndex: nil,
            metered: false, bandwidthEstimateKbps: nil, bandwidthCapKbps: nil,
            clientCapabilities: snapshot.capabilities, clientPlaybackContext: snapshot.context)
    }

    /// A play started from a TV channel's tune.
    private func channelStartRequest() -> PlaybackV3StartRequest {
        var request = startRequest()
        request.origin = "tv"
        return request
    }

    private func terminalRouteEvent() -> PlaybackV3RouteEvent {
        PlaybackSessionBridge.terminalStartRouteEvent(
            playbackAttemptId: "apple:attempt", snapshot: ApplePlaybackV3Capabilities.snapshot(),
            terminal: PlaybackV3Terminal(reason: "no_route", message: "No route", retryable: false))
    }

    // MARK: Start and replan

    /// The server refuses `origin: "tv"` without client-owned progress.
    func testAChannelStartIsLabelledAndKeepsItsProgress() async throws {
        let h = try await makeHarness()
        h.stub.reply(201, try fixture("playback_start_opaque_ids"))

        _ = try await h.api.startPlayback(channelStartRequest(), installationID: installation, auth: h.auth)

        let sent = try body(try XCTUnwrap(h.stub.requests.single))
        XCTAssertEqual(sent["origin"] as? String, "tv")
        XCTAssertEqual(sent["progress_persistence"] as? String, "client")
        XCTAssertTrue(Set(sent.keys).isSubset(of: Self.startMembers))
    }

    /// The start is built in one place, which sets these together.
    func testAChannelStartAlwaysCarriesItsOriginItsProgressRuleAndItsPlace() throws {
        let received = Date(timeIntervalSince1970: 1_767_377_045)
        let tune = try XCTUnwrap(LiveTVOnAir(
            answer: LiveTVTune(
                status: "on_air", serverTime: received, lineupRevision: "rev", fileId: "4217", mediaItemId: "item",
                startPositionSeconds: 2045, slotEndAt: received.addingTimeInterval(1555),
                program: LiveTVFixtures.program("p", start: received.addingTimeInterval(-2045),
                                                end: received.addingTimeInterval(1555))
            ),
            receivedAt: received
        ))
        let later = received.addingTimeInterval(60)

        // A reload asking past the channel.
        let reload = PlaybackSessionBridge.channelStartFields(
            LiveChannelStart(tune: tune, followsLivePoint: false),
            startPosition: 9000, now: later
        )
        XCTAssertEqual(reload.origin, "tv")
        XCTAssertEqual(reload.progressPersistence, "client")
        XCTAssertEqual(try XCTUnwrap(reload.startPosition), 2105, accuracy: 0.001)

        let library = PlaybackSessionBridge.channelStartFields(
            nil, startPosition: 9000, now: later
        )
        XCTAssertNil(library.origin)
        XCTAssertNil(library.progressPersistence)
        XCTAssertEqual(library.startPosition, 9000)
    }

    func testALibraryStartNamesNoOrigin() async throws {
        let h = try await makeHarness()
        h.stub.reply(201, try fixture("playback_start_opaque_ids"))

        _ = try await h.api.startPlayback(startRequest(), installationID: installation, auth: h.auth)

        XCTAssertNil(try body(try XCTUnwrap(h.stub.requests.single))["origin"])
    }

    func testStartSendsTheV2BodyAndProjectsTheCreatedDecision() async throws {
        let h = try await makeHarness()
        h.stub.reply(201, try fixture("playback_start_opaque_ids"))

        let decision = try await h.api.startPlayback(startRequest(), installationID: installation, auth: h.auth)

        let request = try XCTUnwrap(h.stub.requests.single)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/v2/playback/start")
        XCTAssertEqual(request.headers["x-profile-id"], "profile-one")
        let sent = try body(request)
        XCTAssertEqual(sent["installation_id"] as? String, installation)
        XCTAssertEqual(sent["file_id"] as? String, "42", "v2 file ids are opaque strings")
        XCTAssertEqual(sent["progress_persistence"] as? String, "client")
        XCTAssertEqual(sent["start_position"] as? Double, 0, "an explicit zero start is sent, not omitted")
        XCTAssertTrue(Self.startRequired.isSubset(of: sent.keys), "missing \(Self.startRequired.subtracting(sent.keys))")
        XCTAssertTrue(Set(sent.keys).isSubset(of: Self.startMembers),
                      "the schema refuses unknown members: \(Set(sent.keys).subtracting(Self.startMembers))")
        let context = try XCTUnwrap(sent["client_playback_context"] as? [String: Any])
        XCTAssertTrue(Self.contextRequired.isSubset(of: context.keys), "missing \(Self.contextRequired.subtracting(context.keys))")
        XCTAssertTrue(Set(context.keys).isSubset(of: Self.contextMembers),
                      "the schema refuses unknown members: \(Set(context.keys).subtracting(Self.contextMembers))")
        guard case .playable(let plan, let sessionID) = decision.validatedForApple() else {
            return XCTFail("expected a playable decision")
        }
        XCTAssertEqual(sessionID, "11111111-1111-4111-8111-111111111111")
        XCTAssertEqual(plan.effectiveMediaFileId, 42)
        XCTAssertEqual(plan.stream.url, "/api/v2/stream/11111111-1111-4111-8111-111111111111")
    }

    // MARK: The media transport of a start

    private func authority(_ h: Harness) -> PlaybackV2SessionAuthority {
        PlaybackV2SessionAuthority(owner: h.auth, installationID: installation)
    }

    /// A server from before Direct connections refuses a body with a member
    /// it does not know, so a start that names no transport sends none.
    func testAStartWithNoAdviceNamesNoTransport() async throws {
        let h = try await makeHarness()
        h.stub.reply(201, try fixture("playback_start_opaque_ids"))

        let started = try await authority(h).start(
            startRequest(), transport: .advised, advice: { _, _ in .unspecified }, api: h.api)

        let sent = try body(h.stub.requests.single)
        XCTAssertNil(sent["media_transport"])
        XCTAssertTrue(Set(sent.keys).isSubset(of: Self.startMembers))
        XCTAssertNil(started.request.mediaTransport)
        XCTAssertNotNil(started.decision.rawPlaybackPlan, "the plan's bytes are kept as received")
    }

    func testAStartNamesTheTransportItWasAdvisedAndAsksWithItsOwnChoice() async throws {
        let h = try await makeHarness()
        h.stub.reply(201, try fixture("playback_start_opaque_ids"))
        let asked = Asked()

        let started = try await authority(h).start(
            startRequest(), transport: .fixed(.regular),
            advice: { owner, choice in
                await asked.note(owner, choice)
                return .transport(.direct)
            }, api: h.api)

        let sent = try body(h.stub.requests.single)
        XCTAssertEqual(sent["media_transport"] as? String, "direct")
        XCTAssertEqual(started.request.mediaTransport, "direct")
        let seen = await asked.seen
        XCTAssertEqual(seen.map(\.choice), [.fixed(.regular)])
        XCTAssertEqual(seen.map(\.owner), [h.auth], "asked once, for the session's owner")
    }

    func testADirectOnlyDeviceWithNoPathSendsNoStart() async throws {
        let h = try await makeHarness()
        do {
            _ = try await authority(h).start(startRequest(), transport: .advised, advice: { _, _ in .stop }, api: h.api)
            XCTFail("expected no start")
        } catch {
            XCTAssertTrue(error is DirectOnlyUnavailable, "\(error)")
        }
        XCTAssertTrue(h.stub.requests.isEmpty)
    }

    /// The transport is read once: the resend after a transport failure is
    /// the same body, which the server replays.
    func testTheResendAfterATransportFailureCarriesTheSameTransport() async throws {
        let h = try await makeHarness()
        h.stub.sequence([.failure(URLError(.networkConnectionLost)), .json(201, try fixture("playback_start_opaque_ids"))])
        let asked = Asked()

        _ = try await authority(h).start(
            startRequest(), transport: .advised,
            advice: { owner, choice in
                await asked.note(owner, choice)
                return .transport(.direct)
            }, api: h.api)

        XCTAssertEqual(h.stub.requests.count, 2)
        let bodies = try h.stub.requests.map { try body($0)["media_transport"] as? String }
        XCTAssertEqual(bodies, ["direct", "direct"])
        let count = await asked.seen.count
        XCTAssertEqual(count, 1)
    }

    /// The server could not read the device's enrollment and stored no
    /// decision: the same request goes once more after the wait.
    func testAStartIsSentAgainWhenTheServerCouldNotReadTheEnrollment() async throws {
        let unavailable = #"{"type":"https://siloserver.org/problems/dependency_unavailable","title":"t","status":503,"detail":"d"}"#
        let waits = Waits()
        func send(_ stub: APIv2TestStub, _ api: APIv2Client, _ auth: CapturedOrdinaryRequestAuth,
                  transport: String?) async throws -> PlaybackV3DecisionResponse {
            var request = startRequest()
            request.mediaTransport = transport
            return try await PlaybackV2SessionAuthority.resendingWhenEnrollmentUnreadable(
                namesTransport: transport != nil, sleep: { await waits.note($0) }
            ) {
                try await api.startPlayback(request, installationID: installation, auth: auth)
            }
        }

        let h = try await makeHarness()
        h.stub.sequence([.json(503, unavailable), .json(201, try fixture("playback_start_opaque_ids"))])
        _ = try await send(h.stub, h.api, h.auth, transport: "direct")
        XCTAssertEqual(h.stub.requests.count, 2)
        let bodies = try h.stub.requests.map { try body($0)["playback_attempt_id"] as? String }
        XCTAssertEqual(bodies[0], bodies[1], "the same request")
        let waited = await waits.all
        XCTAssertEqual(waited, [PlaybackV2SessionAuthority.enrollmentRetryDelay])

        // A second refusal is the answer, and a request that names no
        // transport is not sent again at all.
        let again = try await makeHarness()
        again.stub.reply(503, unavailable)
        do {
            _ = try await send(again.stub, again.api, again.auth, transport: "regular")
            XCTFail("expected the refusal")
        } catch APIv2Error.problem(let problem) {
            XCTAssertEqual(problem.status, 503)
        }
        XCTAssertEqual(again.stub.requests.count, 2)

        let plain = try await makeHarness()
        plain.stub.reply(503, unavailable)
        do {
            _ = try await send(plain.stub, plain.api, plain.auth, transport: nil)
            XCTFail("expected the refusal")
        } catch APIv2Error.problem {
        }
        XCTAssertEqual(plain.stub.requests.count, 1)
    }

    /// Cancelling the caller ends the wait for the transport, and nothing
    /// is sent.
    func testACancelledStartSendsNothing() async throws {
        let h = try await makeHarness()
        do {
            _ = try await authority(h).start(
                startRequest(), transport: .advised,
                advice: { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .unspecified
                }, api: h.api)
            XCTFail("expected the cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertTrue(h.stub.requests.isEmpty)
    }

    private func preparedPlan(output: String? = nil) throws -> PreparedPlaybackV3 {
        let data = Data(try fixture("playback_start_opaque_ids").utf8)
        let raw = try XCTUnwrap(JSONMemberSlice.value(of: "playback_plan", inObject: data))
        let plan = try APIv2Client.playbackPlan(from: raw)
        return PreparedPlaybackV3(
            playbackAttemptId: "attempt", planAttemptId: "plan", planAttemptKey: plan.planAttemptKey,
            outputContextId: output, serverFeatures: [PlaybackProtocolV3.headerAuthenticatedMediaFeature], plan: plan)
    }

    func testPreparedMediaRefusesTheProfileThatReplacedItsOwner() async throws {
        let h = try await makeHarness()
        let original = authority(h)
        let regular = try preparedPlan(), plan = regular.plan
        var direct = regular
        direct.route = PlaybackPlanRoute(id: UUID(), planID: plan.planId, usesGateway: true,
                                         mediaTransport: .direct, requiresHTTP11: false)
        let loopback = "http://127.0.0.1:54545/d/0123456789abcdef0123456789abcdef/api/v2/stream/session-1"
        for (prepared, url) in [(regular, plan.stream.url), (direct, loopback)] {
            let request = await original.mediaRequest(rawURL: url, sessionId: session, prepared: prepared, tokens: h.tokens)
            XCTAssertEqual(request?.capturedAuth?.profileId, "profile-one")
        }
        await h.tokens.setProfileId("profile-two")
        for (prepared, url) in [(regular, plan.stream.url), (direct, loopback)] {
            let request = await original.mediaRequest(rawURL: url, sessionId: session, prepared: prepared, tokens: h.tokens)
            XCTAssertNil(request)
        }
    }

    func testCancelledStartRetiresTheRouteAndSessionReturnedAfterTeardown() async throws {
        let h = try await makeHarness()
        let stopped = expectation(description: "The late session is stopped")
        let handler = StubURLProtocol.Handler()
        handler.route(StubURLProtocol.any) { _ in
            stopped.fulfill()
            return .json(#"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#, status: 200)
        }
        let api = APIv2Client(http: HTTPClient(session: handler.makeSession(), tokenStore: h.tokens),
                              tokenStore: h.tokens, isUpdateRequired: { false })
        let bridge = PlaybackSessionBridge()
        let issuingAuthority = authority(h)
        let allocated = session
        let route = PlaybackPlanRoute(id: UUID(), planID: "opened", usesGateway: true,
                                      mediaTransport: .direct, requiresHTTP11: false)
        let closed = expectation(description: "The late gateway route is closed")
        let start = Task {
            // Teardown cannot stop a session that has not yet been adopted.
            withUnsafeCurrentTask { $0?.cancel() }
            await bridge.stopSession(position: 0, isPaused: true)
            try await bridge.checkStartCancellation(allocated, route: route, authority: issuingAuthority, api: api) {
                XCTAssertFalse(Task.isCancelled)
                XCTAssertEqual($0, route)
                closed.fulfill()
            }
        }
        do {
            try await start.value
            XCTFail("A cancelled start must not hand the route to the player")
        } catch is CancellationError {}
        await fulfillment(of: [closed, stopped], timeout: 2)
        let request = try XCTUnwrap(handler.requests.single)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/v2/playback/\(allocated)")
        XCTAssertEqual(request.headers["x-profile-id"], "profile-one")
        let sent = try body(request)
        XCTAssertEqual(sent["installation_id"] as? String, installation)
        XCTAssertEqual(Set(sent.keys), ["installation_id", "stop_id"])
    }

    func testLiveStartKeepsItsRouteAndSessionForAdoption() async throws {
        let h = try await makeHarness()
        let route = PlaybackPlanRoute(id: UUID(), planID: "current", usesGateway: true,
                                      mediaTransport: .direct, requiresHTTP11: false)
        try await PlaybackSessionBridge().checkStartCancellation(session, route: route, authority: authority(h), api: h.api) { _ in
            XCTFail("The current route must be left open")
        }
        XCTAssertTrue(h.stub.requests.isEmpty)
    }

    func testAReplanNamesItsTransportOnlyWhenItHasOne() async throws {
        func replan(_ transport: String?) -> PlaybackV3ReplanRequest {
            let snapshot = ApplePlaybackV3Capabilities.snapshot()
            return PlaybackV3ReplanRequest(
                protocolVersion: 3, clientFeatures: ApplePlaybackV3Capabilities.features,
                operation: PlaybackProtocolV3.ReplanOperation.failureRecovery, playbackAttemptId: "apple:attempt",
                replanRequestId: "apple-replan:request", failedPlanId: "plan:fixture", planAttemptId: "apple-plan:attempt",
                planAttemptKey: "v3:opaque-fixture", attemptedPlanKeys: [], attemptCount: 1, qualityPreference: "auto",
                positionSeconds: 42.5, metered: false, bandwidthEstimateKbps: nil, bandwidthCapKbps: nil,
                selectedTracks: PlaybackV3SelectedTracks(audio: nil, subtitle: nil), failure: nil, localMutations: [],
                clientCapabilities: snapshot.capabilities, clientPlaybackContext: snapshot.context,
                mediaTransport: transport)
        }
        let h = try await makeHarness()
        h.stub.reply(200, try fixture("playback_start_opaque_ids"))
        _ = try await h.api.replanPlayback(sessionID: session, replan("regular"), installationID: installation, auth: h.auth)
        _ = try await h.api.replanPlayback(sessionID: session, replan(nil), installationID: installation, auth: h.auth)
        let sent = try h.stub.requests.map { try body($0) }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0]["media_transport"] as? String, "regular")
        XCTAssertFalse(sent[1].keys.contains("media_transport"), "a server that does not know the member refuses it")
    }

    private actor Waits {
        private(set) var all: [Duration] = []
        func note(_ wait: Duration) { all.append(wait) }
    }

    private actor Asked {
        private(set) var seen: [(owner: CapturedOrdinaryRequestAuth, choice: PlaybackTransportChoice)] = []
        func note(_ owner: CapturedOrdinaryRequestAuth, _ choice: PlaybackTransportChoice) { seen.append((owner, choice)) }
    }

    func testStartAcceptsOnlyCreated() async throws {
        let h = try await makeHarness()
        h.stub.reply(200, try fixture("playback_start_opaque_ids"))
        await assertInvalidResponse {
            _ = try await h.api.startPlayback(startRequest(), installationID: installation, auth: h.auth)
        }
    }

    func testStartSurfacesInstallationChangedForTheCapabilityRefresh() async throws {
        let h = try await makeHarness()
        h.stub.reply(409, try fixture("playback_installation_changed"))
        do {
            _ = try await h.api.startPlayback(startRequest(), installationID: installation, auth: h.auth)
            XCTFail("expected installation_changed")
        } catch {
            XCTAssertTrue(PlaybackV3CapabilityGate.isInstallationChanged(error))
        }
    }

    func testReplanPostsToTheSessionWithTheInstallation() async throws {
        let h = try await makeHarness()
        h.stub.reply(200, try fixture("playback_start_opaque_ids"))
        let snapshot = ApplePlaybackV3Capabilities.snapshot()
        let replan = PlaybackV3ReplanRequest(
            protocolVersion: 3, clientFeatures: ApplePlaybackV3Capabilities.features,
            operation: PlaybackProtocolV3.ReplanOperation.qualityChange, playbackAttemptId: "apple:attempt",
            replanRequestId: "apple-replan:request", failedPlanId: "plan:fixture", planAttemptId: "apple-plan:attempt",
            planAttemptKey: "v3:opaque-fixture", attemptedPlanKeys: [], attemptCount: 1, qualityPreference: "auto",
            positionSeconds: 42.5, metered: false, bandwidthEstimateKbps: nil, bandwidthCapKbps: nil,
            selectedTracks: PlaybackV3SelectedTracks(audio: nil, subtitle: nil), failure: nil, localMutations: [],
            clientCapabilities: snapshot.capabilities, clientPlaybackContext: snapshot.context)

        _ = try await h.api.replanPlayback(sessionID: session, replan, installationID: installation, auth: h.auth)

        let request = try XCTUnwrap(h.stub.requests.single)
        XCTAssertEqual(request.path, "/api/v2/playback/\(session)/replan")
        let sent = try body(request)
        XCTAssertEqual(sent["installation_id"] as? String, installation)
        XCTAssertEqual(sent["replan_request_id"] as? String, "apple-replan:request")
        XCTAssertEqual(sent["operation"] as? String, "quality_change")
        XCTAssertEqual(sent["plan_attempt_key"] as? String, "v3:opaque-fixture")
        XCTAssertEqual(sent["attempted_plan_keys"] as? [String], [])
        XCTAssertNil(sent["failure"], "an intent replan carries no failure block")
    }

    // MARK: Replan ownership

    func testSupersedingAReplanPreservesTheNeedToReopenTheCommittedRoute() {
        func gateway(_ plan: String) -> PlaybackPlanRoute {
            PlaybackPlanRoute(id: UUID(), planID: plan, usesGateway: true,
                              mediaTransport: .direct, requiresHTTP11: false)
        }

        // B opens in A's session and ends A's gateway handle. C supersedes B
        // from another session, then a candidate that never opened replaces C.
        let committed = gateway("A")
        let afterB = PlaybackSessionBridge.openEnded(
            of: committed, byOpening: gateway("B"), sameSession: true)
        let afterC = PlaybackSessionBridge.openEnded(
            of: committed, byOpening: gateway("C"), sameSession: false, previouslyEnded: afterB)
        XCTAssertTrue(afterC, "rolling C back must reopen A")
        XCTAssertTrue(PlaybackSessionBridge.openEnded(
            of: committed, byOpening: nil, sameSession: false, previouslyEnded: afterC))
        XCTAssertFalse(PlaybackSessionBridge.openEnded(
            of: committed, byOpening: gateway("D"), sameSession: false),
            "a committed transition starts a fresh rollback history")
    }

    func testALateReplanRetiresOnlyAnUnownedReplacementSession() {
        func retires(_ allocated: String, current: String? = nil,
                     pending: String? = nil, prior: String? = nil) -> Bool {
            PlaybackSessionBridge.shouldRetireStaleSession(
                allocated, replacing: "A", current: current, pending: pending, prior: prior)
        }

        XCTAssertTrue(retires("B"), "teardown stopped A while the Direct client was opening B")
        XCTAssertFalse(retires("A"), "teardown already stopped the original session")
        XCTAssertFalse(retires("B", current: "B"))
        XCTAssertFalse(retires("B", pending: "B"))
        XCTAssertFalse(retires("B", current: "C", pending: "C", prior: "B"),
                       "rolling back C would restore B")
        XCTAssertTrue(retires("B", current: "C", pending: "C", prior: "A"))
    }

    func testCancelledReplanStopsTheReplacementWithTheRequestAuthorityAfterTeardown() async throws {
        let h = try await makeHarness()
        h.stub.reply(200, #"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#)
        let bridge = PlaybackSessionBridge()
        let requestAuthority = authority(h)
        let original = "33333333-3333-4333-8333-333333333333"
        let replacement = session

        // The bridge has no current session. The cancelled replan still has
        // the authority it used to request the replacement.
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let cleanup = await bridge.stopStaleSession(
                replacement, replacing: original, authority: requestAuthority, api: h.api)
            if let cleanup { await cleanup.value }
        }.value

        let request = try XCTUnwrap(h.stub.requests.single)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/v2/playback/\(replacement)")
        XCTAssertEqual(request.headers["x-profile-id"], "profile-one")
        let sent = try body(request)
        XCTAssertEqual(sent["installation_id"] as? String, installation)
        XCTAssertEqual(Set(sent.keys), ["installation_id", "stop_id"])
    }

    // MARK: Route events

    func testRouteEventMintsAnEventIDAndRequiresItsEcho() async throws {
        let h = try await makeHarness()
        let event = terminalRouteEvent()
        // The receipt must echo the id the client minted; the stub cannot
        // know it, so the first call sees a foreign id and is refused.
        h.stub.reply(202, #"{"event_id":"33333333-3333-4333-8333-333333333333","outcome":"accepted"}"#)
        await assertInvalidResponse {
            try await h.api.reportPlaybackRouteEvent(event, installationID: installation, auth: h.auth)
        }
        let sent = try body(h.stub.requests.last)
        let eventID = try XCTUnwrap(sent["event_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: eventID))
        XCTAssertEqual(eventID, eventID.lowercased())
        XCTAssertEqual(sent["installation_id"] as? String, installation)
        XCTAssertEqual(sent["event"] as? String, "terminal")
        XCTAssertEqual(h.stub.requests.last?.path, "/api/v2/playback/route-events")
        XCTAssertEqual(h.stub.requests.count, 1, "a route event is never sent again")
    }

    func testRouteEventAcceptsTheEchoedReceipt() async throws {
        let h = try await makeHarness()
        let echo = StubURLProtocol.Handler()
        echo.route(StubURLProtocol.any) { request in
            let sent = try Support.jsonObject(request.body ?? Data())
            let eventID = sent["event_id"] as? String ?? ""
            return .json(#"{"event_id":"\#(eventID)","outcome":"accepted"}"#, status: 202)
        }
        let api = APIv2Client(http: HTTPClient(session: echo.makeSession(), tokenStore: h.tokens),
            tokenStore: h.tokens, isUpdateRequired: { false })
        let event = terminalRouteEvent()

        try await api.reportPlaybackRouteEvent(event, installationID: installation, auth: h.auth)

        XCTAssertEqual(echo.requests.count, 1)
    }

    func testRouteEventTooManyRequestsIsAProblemTheCallerDrops() async throws {
        let h = try await makeHarness()
        h.stub.reply(429, try fixture("rate_limited"))
        let event = terminalRouteEvent()
        do {
            try await h.api.reportPlaybackRouteEvent(event, installationID: installation, auth: h.auth)
            XCTFail("expected a problem")
        } catch APIv2Error.problem(let problem) {
            XCTAssertEqual(problem.status, 429)
        }
        XCTAssertEqual(h.stub.requests.count, 1)
    }

    // MARK: Progress

    func testProgressSendsTheSequencedSampleAndAcceptsEveryRecordedOutcome() async throws {
        let h = try await makeHarness()
        h.stub.sequence([.json(200, try fixture("playback_progress_applied")),
                         .json(200, try fixture("playback_progress_stale")),
                         .json(200, #"{"outcome":"replayed"}"#)])
        let sample = try PlaybackSequencedSample(sequence: 7, position: 120.5, isPaused: true)

        let applied = try await h.api.updatePlaybackProgress(sessionID: session, sample: sample,
            installationID: installation, auth: h.auth)
        let stale = try await h.api.updatePlaybackProgress(sessionID: session, sample: sample,
            installationID: installation, auth: h.auth)
        let replayed = try await h.api.updatePlaybackProgress(sessionID: session, sample: sample,
            installationID: installation, auth: h.auth)

        XCTAssertEqual(applied.outcome, "applied")
        XCTAssertEqual(stale.outcome, "stale_sample")
        XCTAssertEqual(stale.accepted?.sequence, 42)
        XCTAssertEqual(replayed.outcome, "replayed")
        let request = try XCTUnwrap(h.stub.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/v2/playback/\(session)/progress")
        let sent = try body(request)
        XCTAssertEqual(Set(sent.keys), ["installation_id", "sequence", "position", "is_paused"])
        XCTAssertEqual(sent["sequence"] as? Int, 7)
        XCTAssertEqual(sent["position"] as? Double, 120.5)
        XCTAssertEqual(sent["is_paused"] as? Bool, true)
    }

    func testProgressRefusesAnUnknownOutcomeAndSurfacesAMissingSession() async throws {
        let h = try await makeHarness()
        let sample = try PlaybackSequencedSample(sequence: 1, position: 0, isPaused: false)
        h.stub.sequence([.json(200, #"{"outcome":"draining"}"#), .json(404, try fixture("not_found"))])

        await assertInvalidResponse {
            _ = try await h.api.updatePlaybackProgress(sessionID: session, sample: sample,
                installationID: installation, auth: h.auth)
        }
        do {
            _ = try await h.api.updatePlaybackProgress(sessionID: session, sample: sample,
                installationID: installation, auth: h.auth)
            XCTFail("expected a 404 problem")
        } catch APIv2Error.problem(let problem) {
            XCTAssertEqual(problem.status, 404)
        }
    }

    func testSequenceIsStrictlyIncreasingPerSession() {
        var sequence = PlaybackProgressSequence()
        XCTAssertEqual(sequence.next(for: "a"), 1)
        XCTAssertEqual(sequence.next(for: "a"), 2)
        XCTAssertEqual(sequence.next(for: "b"), 1, "each server session has its own counter")
        XCTAssertEqual(sequence.next(for: "a"), 3)
        sequence.forget("a")
        XCTAssertEqual(sequence.next(for: "a"), 1)
    }

    // MARK: Stop

    func testStopCarriesTheFinalSampleAndSettlesOnItsOwnStopID() async throws {
        let h = try await makeHarness()
        let stopID = "44444444-4444-4444-8444-444444444444"
        h.stub.reply(200, try fixture("playback_stop_completed"))
        let sample = try PlaybackSequencedSample(sequence: 9, position: 61, isPaused: true)

        let receipt = try await h.api.stopPlayback(sessionID: session, stopID: stopID, finalSample: sample,
            installationID: installation, auth: h.auth)

        XCTAssertEqual(receipt.outcome, "stopped")
        let request = try XCTUnwrap(h.stub.requests.single)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/v2/playback/\(session)")
        let sent = try body(request)
        XCTAssertEqual(sent["installation_id"] as? String, installation)
        XCTAssertEqual(sent["stop_id"] as? String, stopID)
        XCTAssertEqual(sent["sequence"] as? Int, 9)
        XCTAssertEqual(sent["position"] as? Double, 61)
    }

    func testStopWithoutASampleSendsNeitherSequenceNorPosition() async throws {
        let h = try await makeHarness()
        h.stub.reply(200, #"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#)

        let receipt = try await h.api.stopPlayback(sessionID: session, stopID: "44444444-4444-4444-8444-444444444444",
            finalSample: nil, installationID: installation, auth: h.auth)

        XCTAssertEqual(receipt.outcome, "replayed", "an earlier stop already ended the session")
        XCTAssertEqual(Set(try body(h.stub.requests.single).keys), ["installation_id", "stop_id"])
    }

    func testStopRefusesAReceiptForAnotherStopOrADrainingOutcome() async throws {
        let h = try await makeHarness()
        h.stub.sequence([.json(200, try fixture("playback_stop_completed")),
                         .json(200, try fixture("playback_stop_draining"))])
        for _ in 0..<2 {
            await assertInvalidResponse {
                _ = try await h.api.stopPlayback(sessionID: session, stopID: "66666666-6666-4666-8666-666666666666",
                    finalSample: nil, installationID: installation, auth: h.auth)
            }
        }
    }

    func testRemoteStartRestoresOnlyAfterADefiniteRefusal() async throws {
        let lost = APIv2TestStub.Reply.failure(URLError(.networkConnectionLost))
        let forbidden = APIv2TestStub.Reply.text(403, "Forbidden", contentType: "text/plain")
        let scenarios: [([APIv2TestStub.Reply], Int?, Bool)] = [
            ([forbidden], 403, true),
            ([.text(404, "404 page not found\n", contentType: "text/plain")], 404, true),
            ([.json(409, try fixture("playback_installation_changed"))], 409, true),
            ([.text(503, "Unavailable", contentType: "text/plain")], 503, false),
            ([lost, lost], nil, false),
            ([lost, forbidden], 403, false),
        ]
        for (responses, status, canRestore) in scenarios {
            let h = try await makeHarness()
            let authority = PlaybackV2SessionAuthority(owner: h.auth, installationID: installation)
            let bridge = PlaybackSessionBridge()
            h.stub.sequence(responses)
            do {
                _ = try await bridge.allocateStart(channelStartRequest(), authority: authority, remote: true, api: h.api)
                return XCTFail("expected a failed start")
            } catch APIv2Error.httpStatus(let code) {
                XCTAssertEqual(code, status)
                XCTAssertNotEqual(code, 404, "the legacy listener should require a server update")
            } catch APIv2Error.serverUpdateRequired {
                XCTAssertEqual(status, 404)
            } catch APIv2Error.problem(let problem) {
                XCTAssertEqual(problem.status, 409)
                XCTAssertEqual(status, 409)
            } catch HTTPError.network {
                XCTAssertNil(status)
            }
            let released = await bridge.waitForRemoteRelease()
            XCTAssertEqual(released, canRestore, "start \(String(describing: status)), \(responses.count) requests")
            let isOver = await bridge.channelSessions.isEmpty
            XCTAssertEqual(isOver, canRestore, "The same holds for a channel")
            XCTAssertEqual(h.stub.requests.count, responses.count)
        }
    }

    func testSwitchingChannelsWaitsForTheAbandonedStartToReleaseItsStream() async throws {
        let h = try await makeHarness()
        let bridge = PlaybackSessionBridge()
        let owner = authority(h)
        let request = channelStartRequest()
        let path = "/api/v2/playback/start"
        h.stub.hold(path: path)
        h.stub.reply(path: path, 201, try fixture("playback_start_opaque_ids"))
        h.stub.reply(200, #"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#)

        let first = Task { try await bridge.allocateStart(request, authority: owner, remote: false, api: h.api) }
        await h.stub.waitUntilHeld()
        first.cancel()
        _ = await first.result

        // Switch back while the first POST is still starting a transcode.
        let next = Task {
            await bridge.stopSession(position: 0, isPaused: true)
            return try await bridge.allocateStart(request, authority: owner, remote: false, api: h.api)
        }
        let sentEarly = await eventually(timeout: .milliseconds(200)) { h.stub.requests.count > 1 }
        h.stub.release()
        _ = try await next.value
        try await waitUntil("abandoned session stopped") { h.stub.methods.contains("DELETE") }
        XCTAssertFalse(sentEarly)
        XCTAssertEqual(h.stub.methods, ["POST", "DELETE", "POST"])
    }

    func testSwitchingChannelsWaitsForTheStopOfAnUnadoptedPlan() async throws {
        let h = try await makeHarness()
        let bridge = PlaybackSessionBridge()
        let owner = authority(h)
        let request = channelStartRequest()
        h.stub.reply(path: "/api/v2/playback/start", 201, try fixture("playback_start_opaque_ids"))
        h.stub.reply(200, #"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#)
        let started = try await bridge.allocateStart(request, authority: owner, remote: false, api: h.api)
        let allocated = try XCTUnwrap(PlaybackSessionBridge.allocatedSessionId(in: started.decision))

        // The response arrived, but the viewer left while the route was opening.
        h.stub.hold()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await bridge.checkStartCancellation(allocated, route: nil, authority: owner, api: h.api)
        }
        _ = await cancelled.result
        await h.stub.waitUntilHeld()

        // Passing through a channel can cancel its wait, but must not
        // cancel the DELETE or let the following channel start early.
        let waiting = expectation(description: "another channel started waiting for the stop")
        let finished = expectation(description: "superseded wait ended before the stop replied")
        let passing = Task {
            waiting.fulfill()
            await bridge.stopSession(position: 0, isPaused: true)
            finished.fulfill()
        }
        await fulfillment(of: [waiting], timeout: 1)
        passing.cancel()
        await fulfillment(of: [finished], timeout: 1)

        let next = Task {
            await bridge.stopSession(position: 0, isPaused: true)
            return try await bridge.allocateStart(request, authority: owner, remote: false, api: h.api)
        }
        let sentEarly = await eventually(timeout: .milliseconds(200)) { h.stub.requests.count > 2 }
        h.stub.release()
        _ = try await next.value
        XCTAssertFalse(sentEarly)
        XCTAssertEqual(h.stub.methods, ["POST", "DELETE", "POST"])
    }

    func testCancelledRemoteStartHoldsRestorationUntilItsAllocatedSessionStops() async throws {
        for confirmed in [true, false] {
            let h = try await makeHarness()
            let authority = PlaybackV2SessionAuthority(owner: h.auth, installationID: installation)
            let bridge = PlaybackSessionBridge()
            let request = startRequest()
            let start = "/api/v2/playback/start"
            h.stub.hold(path: start)
            h.stub.reply(path: start, 201, try fixture("playback_start_opaque_ids"))
            if confirmed {
                h.stub.reply(200, #"{"outcome":"replayed","stop_id":"55555555-5555-4555-8555-555555555555"}"#)
            } else {
                h.stub.reply(503, #"{"status":503,"title":"Unavailable"}"#)
            }
            let task = Task { try await bridge.allocateStart(request, authority: authority, remote: true, api: h.api) }
            await h.stub.waitUntilHeld()
            task.cancel()
            _ = await task.result
            let release = Task { await bridge.waitForRemoteRelease() }
            h.stub.release()
            let restored = await release.value
            XCTAssertEqual(restored, confirmed)
            XCTAssertEqual(h.stub.methods, ["POST", "DELETE"])
        }
    }

    /// A lost first response may have allocated a session. When the device has
    /// since switched to Direct only, the replay names no session and says the
    /// stored one lives on, so the source must not resume beside it.
    func testRemoteStartOnTheDirectPathKeepsItsAttemptAndNeverReleasesAReplacedReplay() async throws {
        let h = try await makeHarness()
        let bridge = PlaybackSessionBridge()
        let start = startRequest()
        let outgoing = try await authority(h).prepareStart(
            start, transport: .advised, advice: { _, _ in .transport(.direct) })
        h.stub.sequence([.failure(URLError(.networkConnectionLost)), .json(201, """
        {"protocol_version":3,"server_features":["playback_plan_v3"],"outcome":"adaptation_unavailable",
         "terminal":{"reason":"replacement_required","message":"Start again.","retryable":true}}
        """)])
        let started = try await bridge.allocateStart(outgoing, authority: authority(h), remote: true, api: h.api)
        guard case .terminal(let terminal) = started.decision.validatedForApple() else { return XCTFail("expected a terminal") }
        XCTAssertEqual(terminal.reason, "replacement_required")
        XCTAssertEqual(h.stub.requests.count, 2)
        let sent = try body(h.stub.requests.first)
        XCTAssertEqual(sent as NSDictionary, try body(h.stub.requests.last) as NSDictionary)
        XCTAssertEqual(sent["media_transport"] as? String, "direct")
        XCTAssertEqual(sent["playback_attempt_id"] as? String, start.playbackAttemptId)
        let released = await bridge.waitForRemoteRelease()
        XCTAssertFalse(released)
    }

    func testRemoteMutationRetriesIdenticalBodyAndFencesChangedProfile() async throws {
        let h = try await makeHarness()
        let current = await h.tokens.profileSelectionGeneration(matchingIdentityOf: h.auth)
        let remote = SiloRemoteAPI(owner: h.auth, selection: try XCTUnwrap(current), client: h.api)
        let snapshot = """
        {"self_id":"a","revision":3,"server_ms":101,"devices":[],"groups":[],"commands":[],"operations":[]}
        """
        h.stub.sequence([.failure(URLError(.networkConnectionLost)), .json(200, snapshot)])
        let move = SiloRemoteOperation(action: "move", sourceId: "a", sessionId: session, targetIds: ["b"])
        let result = try await remote.send("operations", move)
        XCTAssertEqual(result.revision, 3)
        let requests = h.stub.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        XCTAssertEqual(first.method, "POST")
        XCTAssertEqual(first.path, "/api/v2/playback/remote/operations")
        XCTAssertEqual(first.headers["x-profile-id"], "profile-one")
        XCTAssertEqual(first.body, requests.last?.body)
        let wire = try body(first)
        XCTAssertEqual(wire["id"] as? String, move.id)
        XCTAssertEqual(wire["target_ids"] as? [String], ["b"])
        XCTAssertEqual(wire["session_id"] as? String, session)
        await h.tokens.setProfileId("profile-two")
        await h.tokens.setProfileId("profile-one")
        do {
            _ = try await remote.send("responses", SiloRemoteResponse(commandId: move.id, result: "ready"))
            XCTFail("A stale invitation must not survive profile reselection.")
        } catch HTTPError.requestIdentityChanged {}
        XCTAssertEqual(h.stub.requests.count, 2)
    }

    #if os(iOS) || os(tvOS)
    fileprivate static let remoteCapabilities = """
    {"revision":"1","state":"available","allowed":true,"protocol_versions":[3],
     "features":["remote_devices_v1","playback_move_v1","playback_group_v1","playback_launch_v1"]}
    """
    fileprivate static let capabilities = "/api/v2/playback/capabilities"
    fileprivate static let remoteSync = "/api/v2/playback/remote/sync"
    fileprivate static let remoteOperations = "/api/v2/playback/remote/operations"
    fileprivate static let remoteResponses = "/api/v2/playback/remote/responses"

    @MainActor private func bindRemoteSession(to model: PlayerViewModel, session: String? = nil, presented: Bool = true,
                                              hasShownFrame: Bool = true, plan: PreparedPlaybackV3? = nil) throws {
        let version = try HTTPClient.makeJSONDecoder().decode(FileVersion.self, from: Data(#"{"file_id":42}"#.utf8))
        model.bindMarkerReconciliationForTesting(
            sessionId: session ?? self.session, detail: WatchDetail(
                contentId: "title", type: "movie", title: "Movie", year: nil, overview: nil,
                versions: [version], subtitles: nil, intro: nil, credits: nil, userData: nil,
                seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
                effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
                effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
            ), version: version, presented: presented, hasShownFrame: hasShownFrame, plan: plan
        )
    }

    private func remoteSnapshot(_ revision: Int, group: String? = nil, commands: String = "",
                                operations: String = "") -> String {
        let member = group.map { #","group_id":"\#($0)","leader":true"# } ?? ""
        return """
        {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"commands":[\(commands)],
         "operations":[\(operations)],"devices":[{"id":"a","name":"This device","platform":"ios"},
         {"id":"tv","name":"Living Room","platform":"tvos","session_id":"\(session)","content_id":"title",
          "file_id":"42","position":50,"paused":false\(member)}]}
        """
    }

    /// Runs `devices` against the stub until its first snapshot arrives.
    @MainActor private func startRemote(_ h: Harness, _ snapshot: String,
                                        router: AppRouter? = nil) async throws -> SiloRemoteDevices {
        let router = router ?? AppRouter()
        router.authState = .authenticated
        let devices = SiloRemoteDevices(client: h.api)
        #if os(iOS)
        devices.sceneIsActive = true
        #endif
        devices.screen = SiloRemoteScreen(isCovered: { _, _ in false }, uncover: { _ in })
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        h.stub.reply(path: Self.remoteSync, 200, snapshot)
        h.stub.reply(path: Self.remoteOperations, 200, snapshot)
        h.stub.reply(path: Self.remoteResponses, 200, snapshot)
        let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        addTeardownBlock {
            run.cancel()
            await devices.end()
            await run.value
        }
        try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
        return devices
    }

    /// This screen and a TV, with the server's side of it.
    @MainActor private final class ChannelScreen {
        static let viewing = "44444444-4444-4444-8444-444444444444"
        let h: Harness
        let clock = LiveTVManualScheduler(), picture = LiveTVPictureStub(), router = AppRouter()
        let stream: LiveTVStreamPlayer
        let devices: SiloRemoteDevices
        /// Something stands where a player would open.
        var isCovered = false

        init(_ h: Harness) {
            self.h = h
            stream = LiveTVFixtures.player(picture, clock: clock)
            let store = LiveTVFixtures.quietStore(clock: clock)
            devices = SiloRemoteDevices(client: h.api, store: { store }, stream: stream)
            router.authState = .authenticated
            #if os(iOS)
            devices.sceneIsActive = true
            #endif
            devices.screen = SiloRemoteScreen(isCovered: { [weak self] _, _ in self?.isCovered == true }, uncover: { _ in })
            h.stub.reply(path: PlaybackSessionTransportTests.capabilities, 200, PlaybackSessionTransportTests.remoteCapabilities
                .replacingOccurrences(of: "\"playback_group_v1\"", with: "\"playback_group_v1\",\"remote_channels_v1\""))
        }

        func say(_ revision: Int, plays: Bool = false, _ command: String = "") {
            let channel = plays ? #","session_id":"\#(Self.viewing)","channel_id":"ch-5","channel_name":"News","position":0,"paused":false,"group_id":"g""# : ""
            let snapshot = """
            {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"operations":[],"commands":[\(command)],"devices":[
             {"id":"a","name":"This device","platform":"ios","channels":true\(channel)},
             {"id":"tv","name":"TV","platform":"tvos","channels":true,"session_id":"tv","channel_id":"ch-5","channel_name":"News",
              "position":0,"paused":false,"leader":true\(plays ? #","group_id":"g""# : "")}]}
            """
            for path in [PlaybackSessionTransportTests.remoteSync, PlaybackSessionTransportTests.remoteOperations,
                         PlaybackSessionTransportTests.remoteResponses] { h.stub.reply(path: path, 200, snapshot) }
        }

        func command(_ action: String, of operation: String = "move", channel: String = "ch-5", _ rest: String = "") -> String {
            #"{"id":"\#(action)-\#(operation)","action":"\#(action)","operation_id":"op","operation_action":"\#(operation)","channel_id":"\#(channel)"\#(rest)}"#
        }

        func show() {
            #if os(iOS)
            stream.coverPresented = true
            #else
            stream.coverAppeared()
            #endif
            picture.show()
        }
    }

    /// Up to the channel that the server moved here, and that the TV plays too.
    @MainActor private func sharedChannel() async throws -> ChannelScreen {
        let screen = ChannelScreen(try await makeHarness()), devices = screen.devices, stream = screen.stream, h = screen.h
        let viewing = ChannelScreen.viewing
        addTeardownBlock { @MainActor in stream.reset() }
        screen.say(1)
        let run = Task { await devices.run(router: screen.router, audio: AudioPlaybackStore(), prepare: {}) }
        addTeardownBlock {
            run.cancel()
            await devices.end()
        }
        try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
        XCTAssertTrue(devices.takesChannels)

        screen.say(2, screen.command("offer"))
        #if os(iOS)
        try await waitUntil("asks its viewer") { await MainActor.run { devices.invite != nil } }
        devices.answer(try XCTUnwrap(devices.invite), .once)
        #endif
        try await waitUntil("ready") { (try? self.remoteResults(h)) == ["ready"] }
        screen.say(3, screen.command("start", #","playback_attempt_id":"\#(viewing)""#))
        try await waitUntil("opens") { await MainActor.run { stream.isOpen } }
        XCTAssertEqual(stream.viewing?.id, viewing)
        XCTAssertEqual(try remoteResults(h), ["ready"])
        screen.show()
        try await waitUntil("started") { (try? self.remoteResults(h)) == ["ready", "started"] }
        screen.say(4, plays: true)
        try await waitUntil("shares it") { await MainActor.run { stream.isShared } }
        return screen
    }

    /// The app leaves while every room changes channel. What was opening here
    /// does not come back with the app.
    @MainActor func testAChangeEndsWithTheSession() async throws {
        let screen = try await sharedChannel(), stream = screen.stream
        screen.say(5, plays: true, screen.command("tune", of: "tune", channel: "ch-6",
            #","session_id":"\#(ChannelScreen.viewing)","playback_attempt_id":"55555555-5555-4555-8555-555555555555""#))
        try await waitUntil("changes") { await MainActor.run { stream.channel?.id == "ch-6" } }
        await screen.devices.end()
        XCTAssertNil(stream.channel)
        #if os(iOS)
        stream.appReturned()
        #endif
        screen.clock.advance(by: 1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(stream.channel)
        XCTAssertFalse(stream.isOpen)
    }

    /// The server takes a start back while the player before it still closes.
    @MainActor func testAStartThatWasTakenBackMeanwhileOpensNothing() async throws {
        let screen = try await sharedChannel(), stream = screen.stream, h = screen.h
        screen.say(5, plays: true, screen.command("stop", of: "tune", #","session_id":"\#(ChannelScreen.viewing)""#))
        try await waitUntil("ended") { (try? self.remoteResults(h).last) == "ended" }
        screen.isCovered = true
        let polls = h.stub.requests.count
        screen.say(6, screen.command("start", of: "tune", channel: "ch-6", #","playback_attempt_id":"55555555-5555-4555-8555-555555555555""#))
        try await waitUntil("hears of it") { h.stub.requests.count > polls + 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(stream.channel, "It waits")
        screen.say(7)
        try await waitUntil("is taken back") { await MainActor.run { screen.devices.snapshot?.revision == 7 } }
        screen.isCovered = false
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(stream.channel)
        XCTAssertEqual(try remoteResults(h).last, "ended")
    }

    /// A channel goes the same way as a film: an offer, a start, the other
    /// rooms' Pause, and a stop. The server hears of channels only if it has them.
    @MainActor func testAChannelStartsIsSharedAndStopsByCommand() async throws {
        let screen = try await sharedChannel(), stream = screen.stream, h = screen.h, stub = h.stub
        let viewing = ChannelScreen.viewing
        let sync = try body(stub.requests.last { $0.path == Self.remoteSync })
        XCTAssertEqual(sync["session_id"] as? String, viewing)
        XCTAssertEqual(sync["channel_id"] as? String, "ch-5")
        for key in ["content_id", "position", "sampled_at_ms", "subtitles_off"] { XCTAssertNil(sync[key], key) }

        // Pause here is for both rooms.
        stream.togglePause()
        try await waitUntil("asks for it") {
            stub.requests.last { $0.path == Self.remoteOperations }.map { (try? self.body($0)["action"] as? String) == "pause" } == true
        }
        XCTAssertFalse(stream.paused)
        screen.say(5, plays: true, screen.command("pause", #","session_id":"\#(viewing)""#))
        try await waitUntil("applied") { (try? self.remoteResults(h).last) == "applied" }
        XCTAssertTrue(stream.paused)
        screen.say(6, plays: true, screen.command("stop", #","session_id":"\#(viewing)""#))
        try await waitUntil("ended") { (try? self.remoteResults(h).last) == "ended" }
        XCTAssertNil(stream.channel)
        let answers = try stub.requests.filter { $0.path == Self.remoteResponses }.map { try body($0) }
        XCTAssertTrue(answers.dropFirst().allSatisfy { $0["session_id"] as? String == viewing && $0["position"] == nil })
    }

    /// One press more while the rooms change goes out on its own, for the newest channel.
    @MainActor func testRoomsChangeToTheLastChannelThatWasPicked() async throws {
        let h = try await makeHarness(), stub = h.stub
        func roster(_ revision: Int, operations: String = "") -> String {
            """
            {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"commands":[],"operations":[\(operations)],"devices":[
             {"id":"a","name":"This device","platform":"ios","channels":true},
             {"id":"old","name":"Old","platform":"tvos"},
             {"id":"tv","name":"TV","platform":"tvos","channels":true,"session_id":"tv","channel_id":"ch-1","position":0,"leader":true,"group_id":"g"},
             {"id":"bed","name":"Bedroom","platform":"tvos","channels":true,"session_id":"bed","channel_id":"ch-1","position":0,"group_id":"g"},
             {"id":"den","name":"Den","platform":"tvos","channels":true,"session_id":"den","channel_id":"ch-7","position":0,"leader":true,"group_id":"h"},
             {"id":"attic","name":"Attic","platform":"tvos","channels":true,"session_id":"attic","channel_id":"ch-7","position":0,"group_id":"h"}]}
            """
        }
        func tunes() throws -> [[String: Any]] {
            try stub.requests.filter { $0.path == Self.remoteOperations }.map { try body($0) }.filter { $0["action"] as? String == "tune" }
        }
        let devices = try await startRemote(h, roster(1))
        XCTAssertFalse(devices.tuneRooms(playing: "tv", to: LiveTVChannel(id: "ch-2", name: "Two")), "not with an older server")
        await devices.end()

        let next = SiloRemoteDevices(client: h.api), router = AppRouter()
        router.authState = .authenticated
        #if os(iOS)
        next.sceneIsActive = true
        #endif
        stub.reply(path: Self.capabilities, 200, Self.remoteCapabilities
            .replacingOccurrences(of: "\"playback_group_v1\"", with: "\"playback_group_v1\",\"remote_channels_v1\""))
        let run = Task { await next.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        addTeardownBlock {
            run.cancel()
            await next.end()
        }
        try await waitUntil("first snapshot") { await MainActor.run { next.snapshot != nil } }
        next.choose(try XCTUnwrap(next.snapshot?.devices.first { $0.id == "tv" }))
        XCTAssertEqual(next.availableTVs.map(\.id), ["tv", "bed"], "an older app takes no channel")
        XCTAssertTrue(next.tuneRooms(playing: "bed", to: LiveTVChannel(id: "ch-2", name: "Two")))
        XCTAssertFalse(next.tuneRooms(playing: nil, to: LiveTVChannel(id: "ch-9", name: "Nine")), "another TV, with nothing on")
        XCTAssertTrue(next.tuneRooms(playing: nil, to: LiveTVChannel(id: "ch-3", name: "Three"), continues: true))
        try await waitUntil("one request") { (try? tunes().count) == 1 }
        XCTAssertEqual(try tunes().first?["channel_id"] as? String, "ch-3")
        XCTAssertEqual(next.tuning?.channel.id, "ch-3")
        let id = try XCTUnwrap(next.tuning?.request?.id)
        stub.reply(path: Self.remoteSync, 200, roster(2, operations:
            #"{"id":"\#(id)","action":"tune","status":"failed","reason":"stream_limit_reached"}"#))
        try await waitUntil("it is over") { await MainActor.run { next.tuning == nil } }
        XCTAssertEqual(next.failure?.message, AppLanguage.string(.tvLiveRefusedLimitTitle))

        // Two playbacks change one after the other, each to its own channel.
        XCTAssertTrue(next.tuneRooms(playing: "tv", to: LiveTVChannel(id: "ch-4", name: "Four")))
        next.choose(try XCTUnwrap(next.snapshot?.devices.first { $0.id == "den" }))
        XCTAssertNil(next.selectedTuning)
        XCTAssertTrue(next.tuneRooms(playing: "den", to: LiveTVChannel(id: "ch-8", name: "Eight")))
        XCTAssertEqual(next.selectedTuning?.channel.id, "ch-8")
        try await waitUntil("both") { (try? tunes().count) == 3 }
        XCTAssertEqual(try tunes().suffix(2).map { "\($0["source_id"] ?? "") \($0["channel_id"] ?? "")" }, ["tv ch-4", "den ch-8"])

        // The room that led goes to a film meanwhile. The picker stays with the channel.
        next.choose(try XCTUnwrap(next.snapshot?.devices.first { $0.id == "tv" }))
        XCTAssertTrue(next.tuneRooms(playing: "bed", to: LiveTVChannel(id: "ch-5", name: "Five")))
        try await waitUntil("the last one") { (try? tunes().count) == 4 }
        let last = try XCTUnwrap(next.tuning?.request?.id)
        stub.reply(path: Self.remoteSync, 200, roster(3, operations:
            #"{"id":"\#(last)","action":"tune","status":"completed","skipped":["TV"]}"#)
            .replacingOccurrences(of: #""session_id":"tv","channel_id":"ch-1","position":0,"leader":true,"group_id":"g""#,
                                  with: #""session_id":"film","content_id":"film","file_id":"1","position":0"#)
            .replacingOccurrences(of: #""session_id":"bed","channel_id":"ch-1","position":0,"group_id":"g""#,
                                  with: #""session_id":"next","channel_id":"ch-5","position":0"#))
        try await waitUntil("it is done") { await MainActor.run { next.tuning == nil } }
        XCTAssertEqual(next.source?.id, "bed")

        // It goes to something else before the next change is sent.
        XCTAssertTrue(next.tuneRooms(playing: "den", to: LiveTVChannel(id: "ch-8", name: "Eight")))
        stub.reply(path: Self.remoteSync, 200, roster(4)
            .replacingOccurrences(of: #""session_id":"den","channel_id":"ch-7""#, with: #""session_id":"other","channel_id":"ch-9""#))
        try await waitUntil("it is dropped") { await MainActor.run { next.tuning == nil } }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(try tunes().count, 4)
    }

    private func remoteResults(_ h: Harness) throws -> [String] {
        try h.stub.requests.filter { $0.path == Self.remoteResponses }.compactMap { try body($0)["result"] as? String }
    }

    /// The viewer seeks in one room, picks another one that plays something
    /// else, and pauses there. Whatever becomes of the first, the Pause counts.
    @MainActor func testAControlForAnotherRoomSurvivesWhatHappensToTheFirst() async throws {
        /// Every control so far is done.
        @Sendable func roster(done: [String]) -> String {
            """
            {"self_id":"a","revision":\(done.count + 1),"server_ms":100,"groups":[],"commands":[],"operations":[\(done.joined(separator: ","))],
             "devices":[{"id":"a","name":"This device","platform":"ios"},
              {"id":"den","name":"Den","platform":"tvos","session_id":"den","content_id":"one","file_id":"1","position":5,"paused":false},
              {"id":"loft","name":"Loft","platform":"tvos","session_id":"loft","content_id":"two","file_id":"2","position":5,"paused":false}]}
            """
        }
        for way in ["refused", "a player opens here", "a player closes here"] {
            let h = try await makeHarness(), model = PlayerViewModel(), devices = try await startRemote(h, roster(done: [])), stub = h.stub
            addTeardownBlock { @MainActor in model.cleanup() }
            if way != "refused" { stub.reply(path: Self.remoteSync, .made {
                .json(roster(done: stub.requests.filter { $0.path == Self.remoteOperations }
                    .compactMap { $0.body.flatMap { try? Support.jsonObject($0) } }
                    .map { #"{"id":"\#($0["id"] ?? "")","action":"\#($0["action"] ?? "")","status":"completed"}"# }))
            }) }
            func sent() throws -> [String] {
                try stub.requests.filter { $0.path == Self.remoteOperations }.map { try body($0) }
                    .map { "\($0["source_id"] ?? "") \($0["action"] ?? "")" }
            }
            let room = { id in try XCTUnwrap(devices.snapshot?.devices.first { $0.id == id }) }
            if way == "a player closes here" { devices.attach(model, start: nil) }
            if way == "refused" { h.stub.reply(path: Self.remoteOperations, 409, #"{"status":409,"title":"Changed"}"#) }
            h.stub.hold(path: Self.remoteOperations)
            devices.perform("seek", from: try room("den"), position: 90)
            await h.stub.waitUntilHeld()
            devices.perform("pause", from: try room("den"))
            devices.perform("pause", from: try room("loft"))
            switch way {
            case "a player opens here": devices.attach(model, start: nil)
            case "a player closes here": devices.detach(model)
            default: break
            }
            h.stub.release()
            try await waitUntil("the Pause after \(way)") { (try? sent().contains("loft pause")) == true }
            // One playback that refused a control gets no more of them.
            XCTAssertEqual(try sent().contains("den pause"), way != "refused", way)
        }
    }

    @MainActor func testRepeatedGroupSeeksBuildOnTheNewestRequestAndLetGoWhenItFails() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        model.duration = 1_000
        func roster(_ revision: Int, group: String = #","group_id":"g","leader":true"#, commands: String = "",
                    operations: String = "") -> String {
            """
            {"self_id":"a","revision":\(revision),"server_ms":100,"devices":[{"id":"a","name":"TV","platform":"tvos",
             "session_id":"\(session)"\(group)}],"groups":[],"operations":[\(operations)],"commands":[\(commands)]}
            """
        }
        let devices = try await startRemote(h, roster(1))
        devices.attach(model, start: nil)

        model.seekTo(seconds: 100)
        let first = try XCTUnwrap(devices.transport?.request)
        XCTAssertEqual(first.position, 100)
        XCTAssertEqual(model.currentTime, 100, "the timeline shows the request at once")
        XCTAssertEqual(model.progressReportPosition, 0, "the engine has not moved yet")
        model.seekTo(seconds: 130)
        _ = model.skipForward(10)
        XCTAssertEqual(model.scrubPreviewTime, 140)
        try await waitUntil("skip queued") { await MainActor.run { model.pendingGroupSeek?() == 140 } }

        // The first seek runs under the newer request.
        h.stub.reply(path: Self.remoteSync, 200, roster(2, commands: """
        {"id":"run","action":"seek","operation_id":"\(first.id)","operation_action":"seek",
         "session_id":"\(session)","position":100}
        """))
        try await waitUntil("seek acknowledged") { h.stub.requests.contains { $0.path == Self.remoteResponses } }
        let receipt = try body(h.stub.requests.first { $0.path == Self.remoteResponses })
        XCTAssertEqual(receipt["result"] as? String, "applied")
        XCTAssertEqual(receipt["position"] as? Double, 100)
        XCTAssertEqual(model.currentTime, 140, "the newest request stays on the timeline")
        XCTAssertEqual(model.pendingGroupSeek?(), 140)

        // At once, not when the seek filter times out five seconds later.
        h.stub.reply(path: Self.remoteOperations, 409, #"{"status":409,"title":"Changed"}"#)
        h.stub.reply(path: Self.remoteSync, 200, roster(3, operations: """
        {"id":"\(first.id)","action":"seek","status":"completed"}
        """))
        try await waitUntil("refused seek released", timeout: .seconds(2)) { await MainActor.run { model.currentTime == 0 } }
        XCTAssertNil(model.pendingGroupSeek?())

        // Leaving the group cannot strand a request either.
        h.stub.reply(path: Self.remoteOperations, 200, roster(3))
        model.seekTo(seconds: 200)
        XCTAssertEqual(model.currentTime, 200)
        h.stub.reply(path: Self.remoteSync, 200, roster(4, group: ""))
        try await waitUntil("left the group", timeout: .seconds(2)) { await MainActor.run { model.currentTime == 0 } }
    }

    /// Rooms change independently, controls stay live meanwhile, and only the
    /// room that failed is named.
    @MainActor func testRoomsChangeWhileOthersJoinAndControlsStayLive() async throws {
        let h = try await makeHarness()
        func roster(_ revision: Int, playing: [String] = ["tv"], operations: String = "") -> String {
            let devices = ["tv", "bed", "den"].map { id in
                let play = playing.contains(id) ? """
                ,"session_id":"\(id == "tv" ? session : id)","content_id":"title","file_id":"42","position":50,"paused":false
                """ + (playing.count > 1 ? #","group_id":"g","leader":\#(id == "tv")"# : "") : ""
                return #"{"id":"\#(id)","name":"\#(id.capitalized)","platform":"tvos"\#(play)}"#
            }
            return """
            {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"commands":[],"operations":[\(operations)],
             "devices":[{"id":"a","name":"This device","platform":"ios"},\(devices.joined(separator: ","))]}
            """
        }
        func operations() throws -> [[String: Any]] {
            try h.stub.requests.filter { $0.path == Self.remoteOperations }.map { try body($0) }
        }
        func sent(_ action: String, _ target: String? = nil) throws -> String? {
            try operations().first {
                $0["action"] as? String == action && (target == nil || $0["target_ids"] as? [String] == [target!])
            }?["id"] as? String
        }
        let devices = try await startRemote(h, roster(1))
        let panel = UUID()
        devices.panel(panel, isVisible: true)
        devices.toggle("bed")
        devices.toggle("den")
        XCTAssertEqual(devices.roomsOn, ["tv", "bed", "den"], "both checks fill at once")
        let tv = try XCTUnwrap(devices.source)
        devices.perform("pause", from: tv)
        XCTAssertTrue(devices.isPaused(tv))
        devices.perform("seek", from: tv, position: devices.requestedPosition(tv) + 30)
        devices.perform("seek", from: tv, position: devices.requestedPosition(tv) + 30)
        XCTAssertGreaterThanOrEqual(devices.requestedPosition(tv), 110)
        try await waitUntil("each change sent on its own") {
            let ready = try? sent("add", "bed") != nil && sent("add", "den") != nil && sent("pause") != nil
            return ready == true
        }
        XCTAssertNil(devices.rootStatus, "the picker says it in its rows")
        devices.panel(panel, isVisible: false)
        try await waitUntil("progress outside the picker") { await MainActor.run { devices.rootStatus == .joining } }

        let bed = try XCTUnwrap(sent("add", "bed")), den = try XCTUnwrap(sent("add", "den"))
        h.stub.reply(path: Self.remoteOperations, 200, roster(2, playing: ["tv", "den"]))
        h.stub.reply(path: Self.remoteSync, 200, roster(2, playing: ["tv", "den"], operations: """
        {"id":"other","action":"teleport","status":"completed","payload":{"x":[1]}},
        {"id":"\(bed)","action":"add","status":"failed","reason":"declined","skipped":["Bed"],"later":true},
        {"id":"\(den)","action":"add","status":"completed"}
        """))
        try await waitUntil("both settled") { await MainActor.run { devices.rooms.isSettled } }
        XCTAssertEqual(devices.roomsOn, ["tv", "den"])
        let failure = try XCTUnwrap(devices.failure)
        XCTAssertEqual(failure.message, AppLanguage.string(.remoteDevicesDeclined("Bed")))
        XCTAssertEqual(devices.rootStatus, .failed(failure))
        devices.panel(panel, isVisible: true)
        XCTAssertNil(devices.failure, "an old error must not greet the next visit")
        XCTAssertTrue(devices.rooms.problems.isEmpty)

        // A busy room is asked for again without a word.
        h.stub.reply(path: Self.remoteOperations, 409, #"{"status":409,"title":"Changed"}"#)
        devices.toggle("bed")
        try await waitUntil("asked again", timeout: .seconds(4)) {
            ((try? operations()) ?? []).filter { $0["target_ids"] as? [String] == ["bed"] }.count >= 3
        }
        XCTAssertTrue(devices.roomsOn.contains("bed"))
        XCTAssertTrue(devices.rooms.problems.isEmpty)
        devices.panel(panel, isVisible: false)
    }

    /// The device slept until the server no longer listed the operation.
    @MainActor func testARoomStopsJoiningOnceTheServerForgetsIt() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, remoteSnapshot(1))
        h.stub.reply(path: Self.remoteOperations, 503, "{}")
        devices.toggle("a")
        let add = try XCTUnwrap(devices.rooms.changes.first)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, operations: """
        {"id":"\(add.key)","action":"add","status":"pending"}
        """))
        try await waitUntil("listed") { await MainActor.run { devices.snapshot?.operations.isEmpty == false } }
        XCTAssertEqual(devices.roomsOn, ["tv", "a"])
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3))
        try await waitUntil("given up", timeout: .seconds(2)) { await MainActor.run { devices.rooms.isSettled } }
        XCTAssertEqual(devices.roomsOn, ["tv"])
        XCTAssertNil(devices.failure)
    }

    /// Off at once, but until it has stopped it still plays this title.
    @MainActor func testARoomThatIsStoppingDoesNotPlaySomethingElse() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, remoteSnapshot(1))
        devices.panel(UUID(), isVisible: true)
        let tv = try XCTUnwrap(devices.source)
        devices.perform("stop_all", from: tv)
        XCTAssertEqual(devices.roomsOn, [])
        XCTAssertFalse(devices.playsSomethingElse(tv))
    }

    /// Nothing plays between the two rooms of a move, and the server refuses
    /// a stop then. The viewer asked for quiet all the same.
    @MainActor func testStopDuringAMoveStopsTheRoomThatTakesOver() async throws {
        let h = try await makeHarness()
        func roster(_ revision: Int, playing: String? = nil, move: String) -> String {
            let devices = ["tv", "bed"].map { (id: String) -> String in
                #"{"id":"\#(id)","name":"\#(id)","platform":"tvos""# + (playing != id ? "}" : """
                ,"session_id":"\(id == "tv" ? session : id)","content_id":"title","file_id":"42","position":50,"paused":false}
                """)
            }
            return """
            {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"commands":[],"operations":[\(move)],
             "devices":[{"id":"a","name":"This device","platform":"ios"},\(devices.joined(separator: ","))]}
            """
        }
        func stops() throws -> [String?] {
            try h.stub.requests.filter { $0.path == Self.remoteOperations }.map { try body($0) }
                .filter { $0["action"] as? String == "stop_all" }.map { $0["source_id"] as? String }
        }
        let devices = try await startRemote(h, roster(1, playing: "tv", move: ""))
        devices.panel(UUID(), isVisible: true)
        devices.play(in: ["bed"])
        let id = try XCTUnwrap(devices.rooms.changes.first?.key)
        h.stub.reply(path: Self.remoteSync, 200, roster(2, move: #"{"id":"\#(id)","action":"move","status":"pending"}"#))
        try await waitUntil("between rooms") { await MainActor.run { devices.snapshot?.revision == 2 } }
        h.stub.reply(path: Self.remoteOperations, 409, #"{"status":409,"title":"Changed"}"#)
        devices.perform("stop_all", from: try XCTUnwrap(devices.source))
        XCTAssertEqual(devices.roomsOn, [])
        try await waitUntil("refused") { ((try? stops()) ?? []).count == 1 }
        h.stub.reply(path: Self.remoteOperations, 200, roster(3, playing: "bed", move: ""))
        h.stub.reply(path: Self.remoteSync, 200, roster(3, playing: "bed", move: ""))
        try await waitUntil("stopped there", timeout: .seconds(3)) { ((try? stops()) ?? []).last == "bed" }
        XCTAssertNil(devices.failure)
    }

    /// Off and on again: the next start arrives while the player that just
    /// closed is still on its way off the screen.
    @MainActor func testARoomTurnedOnAgainWaitsForItsOldPlayerToLeave() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, remoteSnapshot(1))
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        devices.attach(model, start: nil)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: """
        {"id":"again","action":"offer","operation_id":"op","operation_action":"add","source_name":"Living Room",
         "content_id":"title","file_id":"42","position":0}
        """))
        try await waitUntil("offer arrives") { await MainActor.run { devices.snapshot?.commands.isEmpty == false } }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try remoteResults(h), [])
        devices.detach(model)
        #if os(iOS)
        try await waitUntil("invitation shows") { await MainActor.run { devices.invite != nil } }
        #else
        try await waitUntil("offer answered") { ((try? self.remoteResults(h)) ?? []).isEmpty == false }
        XCTAssertEqual(try remoteResults(h).first, "ready")
        #endif
    }

    /// Getting in step hides a short stop. A stop by the system in that
    /// moment is real, and only a call ends by itself.
    @MainActor func testACallOrUnpluggedHeadphonesEndGettingInStep() async throws {
        let events: [(Notification.Name, [String: UInt], goesOn: Bool)] = [
            (AVAudioSession.interruptionNotification,
             [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue], true),
            (AVAudioSession.routeChangeNotification,
             [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue], false),
        ]
        for (name, info, goesOn) in events {
            let model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            model.startRemote(at: 10, in: 0.3)
            XCTAssertTrue(model.isPlaying)
            NotificationCenter.default.post(name: name, object: nil, userInfo: info)
            try await waitUntil("stopped", timeout: .seconds(0.25)) { await MainActor.run { !model.isPlaying } }
            XCTAssertEqual(model.aetherPlaybackController.shouldPlayWhenReady, goesOn)
        }
    }

    /// This screen "a" and the TV that leads its group, both playing.
    private func groupRoster(_ revision: Int, own: String = #","group_id":"g""#, lead: String = #","group_id":"g","leader":true"#,
                             paused: Bool = false, position: String = "50", file: String = "42", commands: String = "") -> String {
        """
        {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"operations":[],"commands":[\(commands)],"devices":[
         {"id":"a","name":"This device","platform":"ios","session_id":"\(session)","content_id":"title","file_id":"42",
          "position":\(position),"paused":false\(own)},
         {"id":"tv","name":"TV","platform":"tvos","session_id":"tv","content_id":"title","file_id":"\(file)",
          "position":\(position),"paused":\(paused)\(lead)}]}
        """
    }

    /// Answers with the server's clock running. A `position` of "LINE" plays on
    /// from 2 seconds.
    private func live(_ roster: String, since start: Date = Date()) -> APIv2TestStub.Reply {
        .made {
            let now = Date()
            return .json(roster.replacingOccurrences(of: #""server_ms":100"#, with: #""server_ms":\#(Int(now.timeIntervalSince1970 * 1_000))"#)
                .replacingOccurrences(of: "LINE", with: String(max(0, 2 + now.timeIntervalSince(start)))))
        }
    }

    /// Nothing changes, so the server holds every poll for as long as it may.
    private func holdPolls(_ h: Harness, _ roster: String) {
        let stub = h.stub
        stub.reply(path: Self.remoteSync, .made {
            let request = stub.requests.last { $0.path == Self.remoteSync }?.body.flatMap { try? Support.jsonObject($0) }
            if let wait = request?["wait_ms"] as? Int { try? await Task.sleep(for: .milliseconds(wait)) }
            return .json(roster.replacingOccurrences(
                of: #""server_ms":100"#, with: #""server_ms":\#(Int(Date().timeIntervalSince1970 * 1_000))"#))
        })
    }

    /// Whether each report so far said that this screen is paused.
    private func pauseReports(_ h: Harness) throws -> [Bool] {
        try h.stub.requests.filter { $0.path == Self.remoteSync }.map { try body($0) }
            .filter { $0["position"] != nil }.map { $0["paused"] as? Bool == true }
    }

    private func groupCommand(_ action: String, position: Double = 90) -> String {
        """
        {"id":"\(action)","action":"\(action)","operation_id":"\(action)","operation_action":"\(action)",
         "session_id":"\(session)","position":\(position)}
        """
    }

    /// Plays a real file, so that the engine has its say as well.
    @MainActor private func loadPicture(in model: PlayerViewModel, at start: Double = 0, hasShownFrame: Bool = true) async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "authored", withExtension: "mkv"))
        let controller = model.aetherPlaybackController
        let epoch = controller.beginLoad(try AetherLoadSpec(offlineURL: url, startPosition: start, audioOnly: false, panelIsInHDRMode: false))
        try await controller.finishLoad(epoch)
        try bindRemoteSession(to: model, hasShownFrame: hasShownFrame, plan: preparedPlan())
        model.duration = 8
        if !hasShownFrame { return }
        controller.play()
        try await waitUntil("picture plays", timeout: .seconds(10)) { await MainActor.run { model.isPlaying && model.remoteReading?.isRolling == true } }
    }

    private func interrupt(_ type: AVAudioSession.InterruptionType, object: Any? = AVAudioSession.sharedInstance()) {
        var info: [String: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended { info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: object, userInfo: info)
    }

    /// A follower stands on a frame until its leader gets there. However that
    /// ends, it must be where a screen that did not wait would be: playing,
    /// unless someone meant it to pause.
    @MainActor func testEveryWayOutOfAHold() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let controller = model.aetherPlaybackController
        var revision = 0
        /// What the server says from now on.
        func say(own: String = #","group_id":"g""#, lead: String = #","group_id":"g","leader":true"#, paused: Bool = false,
                 command: String? = nil) {
            revision += 1
            let commands = command.map {
                groupCommand($0, position: 2).replacingOccurrences(of: #""id":"\#($0)""#, with: #""id":"\#($0)\#(revision)""#)
            }
            // The leader is still loading the frame it goes to.
            h.stub.reply(path: Self.remoteResponses, live(groupRoster(revision + 1, own: own, lead: lead, paused: paused, position: "2")))
            h.stub.reply(path: Self.remoteSync, live(groupRoster(revision, own: own, lead: lead, paused: paused, position: "2",
                                                                 commands: commands ?? "")))
            revision += 1
        }
        let devices = try await startRemote(h, groupRoster(0))
        devices.attach(model, start: nil)
        let ways: [(name: String, plays: Bool, happens: () async throws -> Void)] = [
            ("its start", true, { model.startRemote(at: model.remoteReading?.position ?? 0, in: 0.3) }),
            ("the group's Pause", false, { say(command: "pause") }),
            ("the group ends", true, { say(own: "", lead: "") }),
            ("others follow this screen", true, { say(own: #","group_id":"g","leader":true"#, lead: #","group_id":"g""#) }),
            ("the leader stops for a moment", true, {
                say(paused: true)
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertTrue(model.isHeldForOthers)
                say()
                try await Task.sleep(for: .seconds(1.2))
                XCTAssertTrue(model.isHeldForOthers, "it is on its way again")
                model.startRemote(at: model.remoteReading?.position ?? 0, in: 0.3)
            }),
            ("the leader takes a call", true, { say(paused: true) }),
            ("an administrator's pause", false, { controller.pause() }),
            ("the sleep timer", false, { model.sleepTimerDidExpire() }),
            ("a call here", true, {
                self.interrupt(.began)
                try await waitUntil("quiet") { await MainActor.run { !model.isPlaying && !model.isHeldForOthers } }
                try await Task.sleep(for: .seconds(1.2))
                XCTAssertEqual(controller.engine.state, .paused, "not during the call")
                self.interrupt(.ended)
            }),
            ("a pause during a call here", false, {
                self.interrupt(.began)
                controller.pause()
                self.interrupt(.ended)
            }),
            ("another session", true, { try self.bindRemoteSession(to: model, session: UUID().uuidString) }),
            ("the limit", true, {}),
        ]
        for way in ways {
            say()
            try bindRemoteSession(to: model, plan: preparedPlan())
            model.longestHold = way.name == "the limit" ? 1.5 : SiloRemoteHold.longest
            controller.play()
            try await waitUntil("plays before \(way.name)") { await MainActor.run { model.isPlaying && controller.engine.state == .playing } }
            say(command: "seek")
            // The server lists a command until it is answered, but `say` does
            // not. The answer to this seek must be in before the next command.
            try await waitUntil("held before \(way.name)") {
                await MainActor.run {
                    model.isHeldForOthers && controller.engine.state == .paused && devices.snapshot?.commands.isEmpty == true
                }
            }
            say()
            XCTAssertTrue(model.isPlaying, "standing still for others is no pause")
            try await way.happens()
            let isOver = { @MainActor () -> Bool in
                !model.isHeldForOthers && model.isPlaying == way.plays && (controller.engine.state == .playing) == way.plays
            }
            try await waitUntil(way.name, timeout: .seconds(4)) { await isOver() }
            // A hold that was not over would let go within a second.
            try await Task.sleep(for: .seconds(way.plays ? 0.3 : 1.2))
            XCTAssertTrue(isOver(), "\(way.name), a moment later")
            XCTAssertEqual(controller.shouldPlayWhenReady, way.plays, way.name)
        }
    }

    /// The leader took a call while this screen loaded. It joins on the frame
    /// where the leader stands, and goes on with it.
    @MainActor func testAScreenThatJoinsDuringItsLeadersCallGoesOnWithIt() async throws {
        let h = try await makeHarness()
        let router = AppRouter(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        model.aetherPlaybackController.pause()
        let devices = try await startRemote(h, groupRoster(0), router: router)
        func say(_ revision: Int, paused: Bool, position: String, commands: String = "") {
            h.stub.reply(path: Self.remoteSync, live(groupRoster(revision, paused: paused, position: position, commands: commands)))
            h.stub.reply(path: Self.remoteResponses, live(groupRoster(revision + 1, paused: paused, position: position)))
        }
        devices.yielded = ("next", false)
        say(1, paused: false, position: "LINE", commands: restore(session, position: 2))
        try await waitUntil("opens") { await MainActor.run { router.presentedPlayer != nil } }
        try await waitUntil("found its leader") { await MainActor.run { devices.snapshot?.serverMs ?? 0 > 0 && devices.followsAnyone } }
        say(2, paused: true, position: "2.5", commands: restore(session, position: 2))
        let commands = model.viewerTransportCommandCount
        devices.attach(model, start: router.presentedPlayer?.remoteStart)
        devices.playerChanged(model)
        try await waitUntil("joined") { (try? self.remoteResults(h)) == ["started"] }
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(try XCTUnwrap(model.remoteReading?.position), 2.5, accuracy: 0.2)
        XCTAssertFalse(model.playIntent(since: commands, fallback: true), "nor does a new stream play")
        say(4, paused: false, position: "LINE")
        try await waitUntil("goes on") { await MainActor.run { model.remoteReading?.isRolling == true } }
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.playIntent(since: commands, fallback: false))
    }

    /// Binds a session whose plan plays over a direct path. Returns the plan's ID.
    @MainActor private func bindDirectSession(to model: PlayerViewModel) throws -> String {
        var prepared = try preparedPlan()
        prepared.route = PlaybackPlanRoute(id: UUID(), planID: prepared.plan.planId, usesGateway: true,
                                           mediaTransport: .direct, requiresHTTP11: false)
        try bindRemoteSession(to: model, plan: prepared)
        return prepared.plan.planId
    }

    /// A title that is all here needs no other path, however little of it is
    /// left. While some is missing, the clock finds the buffer low.
    @MainActor func testASlowOrLostPathIsNotLeftForATitleThatIsAllBuffered() async throws {
        for action in [PlaybackPlanAction.leaveSlowPath, .replan] {
            let model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            try await loadPicture(in: model)
            let planID = try bindDirectSession(to: model)
            try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }

            model.handleDirectPlanAction(action, planID: planID)
            let from = model.currentTime
            try await waitUntil("plays on") { await MainActor.run { model.currentTime > from + 1 } }
            XCTAssertFalse(model.isLoading, "\(action)")

            var replans = 0
            model.replanWillAsk = { replans += 1; throw URLError(.timedOut) }
            model.duration = 7_200
            try await waitUntil("leaves the path") { await MainActor.run { replans > 0 } }
        }
    }

    /// The gateway's addresses are dead after a reopen, and the path was
    /// already given up: the plan is not opened on it again.
    @MainActor func testAReopenLeavesALostPathAtOnce() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }
        var replans = 0
        model.replanWillAsk = { replans += 1; throw URLError(.timedOut) }

        model.handleDirectPlanAction(.replan, planID: planID)
        XCTAssertFalse(model.isLoading)
        model.handleDirectPlanAction(.reopen, planID: planID)
        try await waitUntil("leaves the path") { await MainActor.run { replans > 0 } }
    }

    #if os(iOS)
    /// A title that is all here plays to its end at the quality it has, and
    /// nothing more is read. Once some of it is missing, the quality changes:
    /// the simulator plays on the software route, whose reading cannot stop.
    @MainActor func testAConnectionChangeDoesNotDropATitleThatIsAllBuffered() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let engine = model.aetherPlaybackController.engine
        let quality = try XCTUnwrap(model.networkQuality)
        let low = AppleQualityAxes(resolution: "480p", bitrateKbps: 100)
        model.replanWillAsk = { throw URLError(.timedOut) }
        try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }

        quality.sessionStarted(tier: .unmetered, keepsViewerPick: false)
        model.limitReadAhead(to: 45)
        XCTAssertEqual(model.replanForConnectionChange(low), .held)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(engine.readAheadLimitSeconds, 0)
        model.limitReadAhead(to: 60)
        XCTAssertEqual(engine.readAheadLimitSeconds, 0, "the group's limit does not lift it")
        XCTAssertEqual(engine.maximumSubtitleAdvanceSeconds, 0, "the subtitle reader would load the file again")
        quality.onHoldEnded?()
        XCTAssertEqual(engine.readAheadLimitSeconds, 60)
        XCTAssertGreaterThan(engine.maximumSubtitleAdvanceSeconds, 0)

        model.hasReachedEndOfFile = true
        XCTAssertEqual(model.replanForConnectionChange(low), .unavailable, "a finished title is not loaded again")
        model.hasReachedEndOfFile = false

        XCTAssertEqual(model.replanForConnectionChange(low), .held)
        model.duration = 7_200
        XCTAssertEqual(model.replanForConnectionChange(low), .issued)
        quality.onHoldEnded?()
        XCTAssertEqual(engine.readAheadLimitSeconds, 0, "the old stream plays until the server answers")
        try await waitUntil("the failed replan lifts it") { await MainActor.run { engine.readAheadLimitSeconds == 60 } }
        XCTAssertGreaterThan(engine.maximumSubtitleAdvanceSeconds, 0)
    }

    /// A seek sent to a stream that is not ready makes the engine report 0.
    /// Neither the timeline, a saved position nor a replan may take it.
    @MainActor func testAStreamThatIsNotReadyDoesNotStartTheTitleOver() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model, at: 4, hasShownFrame: false)
        model.replanWillAsk = { throw URLError(.timedOut) }
        try XCTUnwrap(model.networkQuality).sessionStarted(tier: .unmetered, keepsViewerPick: false)
        // As a seek kept for this load: the timeline shows its target already.
        model.currentTime = 6
        model.seekTo(seconds: 6)
        model.aetherPlaybackController.clockTicked(0)
        XCTAssertEqual(model.currentTime, 6)
        XCTAssertEqual(model.progressReportPosition, 6)

        model.isLoading = false
        model.duration = 7_200
        XCTAssertEqual(model.replanForConnectionChange(AppleQualityAxes(resolution: "480p", bitrateKbps: 100)), .issued)
        XCTAssertEqual(model.lastReplan?.position, 6)

        XCTAssertFalse(PlayerViewModel.isBeforeStart(1.2, start: 4, currentTime: 1), "the viewer went back")
        XCTAssertFalse(PlayerViewModel.isBeforeStart(0, start: 0, currentTime: 6), "a title from its beginning")
    }

    /// A lost or slow direct path and a lower quality that waits make one
    /// switch, whichever falls due first.
    @MainActor func testALostPathTakesTheWaitingQualityWithIt() async throws {
        // Not the qualities saved in the simulator, which could be lower.
        let harness = try PlayerSettingsHarness()
        await harness.settings.refreshFromServer()
        harness.settings.setQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "auto")))
        harness.settings.setCellularQualityPreset(try XCTUnwrap(SiloQualityPresets.preset(id: "auto-10mbps")))
        for pathFirst in [true, false] {
            let model = PlayerViewModel(settings: harness.settings)
            addTeardownBlock { @MainActor in
                model.cleanup()
                ConnectionMonitor.shared.noteServerResponded()
            }
            try await loadPicture(in: model)
            let planID = try bindDirectSession(to: model), quality = try XCTUnwrap(model.networkQuality)
            try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }
            var replans = 0, fails = false
            model.replanWillAsk = {
                replans += 1
                while !fails { try await Task.sleep(for: .milliseconds(10)) }
                throw URLError(.timedOut)
            }
            quality.sessionStarted(tier: .unmetered, keepsViewerPick: false)
            model.connectionTier = { .lowData }
            quality.checkConnection()
            XCTAssertTrue(quality.isHeld)
            model.handleDirectPlanAction(.leaveSlowPath, planID: planID)
            XCTAssertNil(model.lastReplan, "both wait for the buffer")

            model.duration = 7_200
            if pathFirst { model.handleDirectPlanAction(.leaveSlowPath, planID: planID) } else { quality.checkConnection() }
            try await waitUntil("asks the server") { await MainActor.run { replans == 1 } }
            XCTAssertEqual(model.lastReplan?.classification, "network_degraded")
            XCTAssertEqual(model.lastReplan?.qualityAxes, AppleQualityAxes(resolution: "auto", bitrateKbps: 2_000))
            XCTAssertEqual(quality.sessionTier, .lowData)
            try await Task.sleep(for: .seconds(1.5))
            XCTAssertEqual(replans, 1)
            XCTAssertFalse(quality.isHeld || quality.hasPendingCheck, "nothing is left to change")

            fails = true
            try await waitUntil("the change is due again") { await MainActor.run { quality.hasPendingCheck } }
            XCTAssertEqual(quality.sessionTier, .unmetered, "no plan came, so the old quality plays on")
            XCTAssertTrue(model.isReconnecting)
            model.isLoading = false
            XCTAssertEqual(model.replanForConnectionChange(AppleQualityAxes(resolution: "480p", bitrateKbps: 100)), .busy,
                           "a reconnect comes first")
        }
    }

    /// A load that replaces the one that waited, for another audio track say,
    /// does not start the wait again with what it loads at the old quality.
    @MainActor func testAReplacedLoadGetsNoWaitOfItsOwn() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        let low = AppleQualityAxes(resolution: "480p", bitrateKbps: 100)
        model.replanWillAsk = { throw URLError(.timedOut) }
        for expected in [PlaybackNetworkQualityController.ReplanOutcome.held, .issued] {
            try await loadPicture(in: model)
            try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }
            try XCTUnwrap(model.networkQuality).sessionStarted(tier: .unmetered, keepsViewerPick: false)
            XCTAssertEqual(model.replanForConnectionChange(low), expected)
        }
    }

    /// A better connection raises the quality at once, whatever is buffered.
    @MainActor func testABetterConnectionDoesNotWaitForTheBuffer() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        model.replanWillAsk = { throw URLError(.timedOut) }
        try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }
        try XCTUnwrap(model.networkQuality).sessionStarted(tier: .lowData, keepsViewerPick: false)
        // More than Low Data Mode allows, and not the original as it is.
        XCTAssertEqual(model.replanForConnectionChange(AppleQualityAxes(resolution: "480p", bitrateKbps: 5_000)), .issued)
    }
    #endif

    /// The replacement loads where the path was left, so a seek made
    /// meanwhile has to follow it there. Here it gets no answer and
    /// reconnects, at the place the viewer chose.
    @MainActor func testASeekWhileTheLostPathIsLeftIsKept() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in
            model.cleanup()
            ConnectionMonitor.shared.noteServerResponded()
        }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        model.duration = 7_200
        var hasFailed = false
        model.replanWillAsk = {
            while !hasFailed { try await Task.sleep(for: .milliseconds(10)) }
            throw URLError(.timedOut)
        }
        model.handleDirectPlanAction(.replan, planID: planID)
        XCTAssertTrue(model.isLoading)
        model.seekTo(seconds: 1_200)
        model.seekTo(seconds: 600)
        // Longer than the filter for ticks from before a seek lasts.
        for wait in [0, 5.5] {
            try await Task.sleep(for: .seconds(wait))
            for tick in [5.0, 700] {
                model.aetherPlaybackController.clockTicked(tick)
                await Task.yield()
                XCTAssertEqual(model.currentTime, 600, "the old stream's clock does not move the timeline, after \(wait) s")
            }
        }
        hasFailed = true
        try await waitUntil("reconnects") { await MainActor.run { model.isReconnecting } }
        try await waitUntil("goes on at the seek") { await MainActor.run { model.reconnectCycle.position == 600 } }
    }

    /// The switch ends while the viewer drags the timeline again. The seek
    /// that waited runs, and what they choose now still counts.
    @MainActor func testAWaitingSeekDoesNotEndTheNextScrub() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in
            model.cleanup()
            ConnectionMonitor.shared.noteServerResponded()
        }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        model.duration = 7_200
        var hasFailed = false
        model.replanWillAsk = {
            while !hasFailed { try await Task.sleep(for: .milliseconds(10)) }
            throw URLError(.timedOut)
        }
        model.handleDirectPlanAction(.replan, planID: planID)
        model.seekTo(seconds: 600)
        model.beginScrub(fraction: 0.1)
        model.updateScrub(fraction: 0.5)
        hasFailed = true
        try await waitUntil("the waiting seek runs") { await MainActor.run { model.isReconnecting && model.reconnectCycle.position == 600 } }
        XCTAssertTrue(model.isScrubbing)
        model.endScrub()
        XCTAssertEqual(model.reconnectCycle.position, 3_600)
    }

    /// The old stream plays on to its end while the switch takes its time.
    /// The viewer went back, so the title is not finished.
    @MainActor func testTheOldStreamsEndDoesNotFinishATitleThatWasSoughtBack() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in
            model.cleanup()
            ConnectionMonitor.shared.noteServerResponded()
        }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        model.duration = 7_200
        var hasFailed = false
        model.replanWillAsk = {
            while !hasFailed { try await Task.sleep(for: .milliseconds(10)) }
            throw URLError(.timedOut)
        }
        model.handleDirectPlanAction(.replan, planID: planID)
        model.seekTo(seconds: 0)
        try await waitUntil("the old stream ends", timeout: .seconds(20)) { await MainActor.run { model.aetherPlaybackController.engine.state == .ended } }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.hasReachedEndOfFile)
        XCTAssertEqual(model.currentTime, 0)
        hasFailed = true
        try await waitUntil("reconnects") { await MainActor.run { model.isReconnecting } }
        XCTAssertEqual(model.reconnectCycle.position, 0, "the reconnect takes the seek")
    }

    /// A paused player has no clock that would notice the seek.
    @MainActor func testAPausedSeekPastTheBufferLeavesTheLostPath() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }
        var replans = 0
        model.replanWillAsk = { replans += 1; throw URLError(.timedOut) }
        model.aetherPlaybackController.pause()
        try await waitUntil("pauses") { await MainActor.run { !model.isPlaying } }
        model.handleDirectPlanAction(.replan, planID: planID)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(replans, 0, "a pause does not leave the path")

        model.duration = 7_200
        let sent = ContinuousClock.now
        model.seekTo(seconds: 600)
        try await waitUntil("leaves the path") { await MainActor.run { replans > 0 } }
        XCTAssertLessThan(sent.duration(to: .now), .seconds(4))
    }

    /// The engine gave up during the wait, while the timeline shows a seek
    /// the group has yet to run: the title goes on where it played.
    @MainActor func testALostSourceIsReplacedWhereTheGroupPlays() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in
            model.cleanup()
            ConnectionMonitor.shared.noteServerResponded()
        }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        try await waitUntil("the rest is buffered") { await MainActor.run { model.currentTime + model.bufferedAheadSeconds >= model.duration - 4 } }
        model.replanWillAsk = { throw URLError(.timedOut) }
        model.handleDirectPlanAction(.replan, planID: planID)
        XCTAssertFalse(model.isLoading)
        model.duration = 7_200
        model.sendGroupTransport = { _, _ in true }
        model.seekTo(seconds: 600)
        model.handleAetherFailure(PlaybackErrorInfo(kind: .vodSourceFailed, message: "Source read failed"))
        try await waitUntil("reconnects") { await MainActor.run { model.isReconnecting } }
        XCTAssertLessThan(model.reconnectCycle.position, 60)
    }

    /// The timeline on the TV pauses while the viewer picks a place. Playing
    /// on from there is their command, also when the switch gets no answer.
    @MainActor func testAScrubThatResumesWhileTheLostPathIsLeftPlaysOn() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in
            model.cleanup()
            ConnectionMonitor.shared.noteServerResponded()
        }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        model.duration = 7_200
        model.aetherPlaybackController.pause()
        var hasFailed = false
        model.replanWillAsk = {
            while !hasFailed { try await Task.sleep(for: .milliseconds(10)) }
            throw URLError(.timedOut)
        }
        model.handleDirectPlanAction(.replan, planID: planID)
        XCTAssertTrue(model.isLoading)
        model.beginScrub(fraction: 0.01)
        model.updateScrub(fraction: 0.05)
        model.endScrub(resumePlayback: true)
        hasFailed = true
        try await waitUntil("reconnects") { await MainActor.run { model.isReconnecting } }
        XCTAssertTrue(model.isMeantToPlay)
        XCTAssertEqual(model.reconnectCycle.position, 360)
    }

    /// The timeline shows a group's seek before the group runs it, which can
    /// take longer than a skip. The engine still plays where it was, and a
    /// replan from the target would leave the group.
    @MainActor func testASlowPathIsNotLeftWhileTheGroupHasYetToRunASeek() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let planID = try bindDirectSession(to: model)
        var replans = 0
        model.replanWillAsk = { replans += 1; throw URLError(.timedOut) }
        model.duration = 7_200
        model.sendGroupTransport = { _, _ in true }
        model.seekTo(seconds: 600)
        XCTAssertEqual(model.currentTime, 600)

        model.handleDirectPlanAction(.leaveSlowPath, planID: planID)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(replans, 0)
        // The group never ran it: the timeline is the engine's again.
        try await waitUntil("leaves the path") { await MainActor.run { replans > 0 } }
    }

    /// A replan that gets no answer reconnects, and then plays or not as the
    /// viewer last wanted. For a screen in a group, the group says that.
    @MainActor func testTheGroupsLastCommandHoldsWhenAReplanFails() async throws {
        for (commands, plays) in [([], true), (["pause"], false), (["pause", "play"], true)] {
            let h = try await makeHarness(), model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            try await loadPicture(in: model)
            var prepared = try preparedPlan()
            prepared.route = PlaybackPlanRoute(id: UUID(), planID: prepared.plan.planId, usesGateway: true,
                                               mediaTransport: .direct, requiresHTTP11: false)
            try bindRemoteSession(to: model, plan: prepared)
            model.duration = 7_200 // Not all buffered: the lost path is left at once.
            let devices = try await startRemote(h, groupRoster(0))
            devices.attach(model, start: nil)
            try await waitUntil("follows") { await MainActor.run { devices.followsAnyone } }
            var hasFailed = false
            model.replanWillAsk = {
                while !hasFailed { try await Task.sleep(for: .milliseconds(10)) }
                throw URLError(.timedOut)
            }
            model.handleDirectPlanAction(.replan, planID: prepared.plan.planId)
            for (i, command) in commands.enumerated() {
                let paused = command == "pause", at = Int(Date().timeIntervalSince1970 * 1_000) + 400
                let json = groupCommand(command, position: 2.5)
                    .replacingOccurrences(of: #""position""#, with: #""execute_at_ms":\#(at),"position""#)
                h.stub.reply(path: Self.remoteResponses, live(groupRoster(2 * i + 2, paused: paused, position: "2.5")))
                h.stub.reply(path: Self.remoteSync, live(groupRoster(2 * i + 1, paused: paused, position: "2.5", commands: json)))
                try await waitUntil(command) { (try? self.remoteResults(h)) == Array(repeating: "applied", count: i + 1) }
            }
            hasFailed = true
            try await waitUntil("reconnects") { await MainActor.run { model.isReconnecting } }
            XCTAssertEqual(model.isMeantToPlay, plays, "\(commands)")
        }
    }

    /// A reconnect takes a while. Whoever pauses or plays meanwhile means the
    /// stream that comes out of it, and the others hear of it at once.
    @MainActor func testACommandDuringAReconnectDecidesWhetherItPlaysOn() async throws {
        typealias Press = (PlayerViewModel) throws -> Void
        // Now Playing and the phone's Remote share these.
        let pause: Press = { try $0.applySiloControlCommand(.init(name: .pause)) }
        let play: Press = { try $0.applySiloControlCommand(.init(name: .play)) }
        // The button on screen says Play until there is a new stream.
        let button: Press = { $0.togglePlayPause() }
        let cases: [(name: String, wasPlaying: Bool, group: String?, presses: [Press], plays: Bool)] = [
            ("nothing", true, nil, [], true),
            ("the group's Pause", true, "pause", [], false),
            ("the group's Play", false, "play", [], true),
            ("Pause", true, nil, [pause], false),
            ("Play", false, nil, [play], true),
            ("Pause, then Play", true, nil, [pause, play], true),
            ("the button", false, nil, [button], true),
            ("the button twice", true, nil, [button, button], true),
            ("getting in step", false, nil, [{ $0.parkRemote(at: 1) }, { $0.startRemote(at: 1, in: 0.1) }], false),
            // The others would go to where this screen stopped.
            ("Play in a paused group", false, "", [play, button], false),
        ]
        for (name, wasPlaying, command, presses, plays) in cases {
            let h = try await makeHarness(), model = PlayerViewModel()
            addTeardownBlock { @MainActor in
                model.cleanup()
                ConnectionMonitor.shared.noteServerResponded()
            }
            try await loadPicture(in: model)
            func roster(_ revision: Int, paused: Bool, commands: String = "") -> String {
                command == nil ? groupRoster(revision, own: "", lead: "", paused: paused, position: "2.5")
                    : groupRoster(revision, paused: paused, position: "2.5", commands: commands)
            }
            let devices = try await startRemote(h, roster(0, paused: !wasPlaying))
            devices.attach(model, start: nil)
            // The server does not answer while this looks.
            model.replanWillAsk = { try await Task.sleep(for: .seconds(60)) }
            if !wasPlaying { model.aetherPlaybackController.pause() }
            model.duration = 1_000
            ConnectionMonitor.shared.noteServerUnreachable()
            model.handleEndOfFile()
            XCTAssertTrue(model.isReconnecting, name)
            XCTAssertEqual(model.reconnectCycle.resume, wasPlaying, name)
            if let command, !command.isEmpty {
                h.stub.reply(path: Self.remoteResponses, live(roster(2, paused: !plays)))
                h.stub.reply(path: Self.remoteSync, live(roster(1, paused: !plays, commands: groupCommand(command, position: 2.5))))
                try await waitUntil(name) { (try? self.remoteResults(h)) == ["applied"] }
            }
            for press in presses { try press(model) }
            XCTAssertTrue(model.isReconnecting, name)
            XCTAssertEqual(model.reconnectCycle.resume, plays, name)
            XCTAssertFalse(h.stub.requests.contains { $0.path == Self.remoteOperations }, name)
            // Getting in step hides its stops, so that one says it plays.
            guard model.reconnectCycle.resume == plays, name != "getting in step" else { continue }
            try await waitUntil("told about \(name)") { (try? self.pauseReports(h).last) == !plays }
        }
    }

    /// Go Live is a Play as well, also for a channel that was paused when the
    /// connection was lost.
    @MainActor func testGoLiveDuringAReconnectPlaysThePausedChannel() async throws {
        let model = PlayerViewModel(), now = Date()
        addTeardownBlock { @MainActor in
            model.cleanup()
            ConnectionMonitor.shared.noteServerResponded()
        }
        try await loadPicture(in: model)
        let session = LiveChannelSession(channelId: "ch", dependencies: LiveChannelSession.Dependencies(
            tune: LiveTVTuneStub([{ nil }]).tune, isNotFound: { _ in false },
            channel: { _ in nil }, neighbour: { _, _ in nil },
            storedLastChannelId: { nil }, rememberChannel: { _ in }, noteAnswer: { _ in },
            scheduler: LiveTVManualScheduler()
        ))
        model.prepareLiveChannel(session: session)
        model.duration = 1_000
        model.liveChannelPlay = LiveChannelPlay(
            playKey: "tv:ch:p:1", channel: LiveTVChannel(id: "ch", number: "8", name: "Channel"), contentId: "title",
            tune: try XCTUnwrap(LiveTVOnAir(
                answer: LiveTVTune(
                    status: "on_air", serverTime: now, lineupRevision: "rev", fileId: "42", mediaItemId: "title",
                    startPositionSeconds: 600, slotEndAt: now.addingTimeInterval(400),
                    program: LiveTVFixtures.program("p", start: now.addingTimeInterval(-600), end: now.addingTimeInterval(400))
                ),
                receivedAt: now
            ))
        )
        // The server does not answer while this looks.
        model.replanWillAsk = { try await Task.sleep(for: .seconds(60)) }
        model.togglePlayPause()
        ConnectionMonitor.shared.noteServerUnreachable()
        model.handleEndOfFile()
        XCTAssertTrue(model.isReconnecting)
        XCTAssertFalse(model.playsWhenLoaded(model.reconnectCycle.resume))

        model.goToLiveChannelPoint()
        XCTAssertTrue(model.isReconnecting)
        XCTAssertTrue(model.playsWhenLoaded(model.reconnectCycle.resume))
    }

    /// The timeline compares the count to see whether anyone pressed something.
    @MainActor func testGettingInStepIsNoCommand() async throws {
        let h = try await makeHarness(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let devices = try await startRemote(h, groupRoster(0))
        let commands = model.viewerTransportCommandCount
        // The leader is two seconds ahead.
        let began = Date().addingTimeInterval(-(try XCTUnwrap(model.remoteReading?.position)))
        h.stub.reply(path: Self.remoteSync, live(groupRoster(1, position: "LINE"), since: began))
        devices.attach(model, start: nil)
        try await waitUntil("in step") {
            guard let reading = model.remoteReading, reading.isRolling, !model.isHeldForOthers else { return false }
            return abs(reading.position - 2 - Date().timeIntervalSince(began)) < 0.3
        }
        XCTAssertEqual(model.viewerTransportCommandCount, commands)
    }

    /// "Play on all TVs" from a phone. This TV is the slowest. While it loads,
    /// another one joins and leads from then on, as the server prefers a TV.
    @MainActor func testASlowScreenFollowsItsGroupWhileItLoads() async throws {
        enum Later { case nothing, phoneLeaves, pause, seek }
        for later in [Later.nothing, .phoneLeaves, .pause, .seek] {
            let h = try await makeHarness()
            let router = AppRouter(), model = PlayerViewModel()
            defer { model.cleanup() }
            try await loadPicture(in: model)
            model.aetherPlaybackController.pause()
            let devices = try await startRemote(h, groupRoster(0), router: router)
            var revision = 0
            let began = Date()
            func say(_ screens: [(id: String, group: Bool, leads: Bool)], paused: String? = nil, since: Date? = nil, commands: String = "") {
                revision += 1
                let list = screens.map { screen in
                    """
                    {"id":"\(screen.id)","name":"\(screen.id)","platform":"tvos","session_id":"\(screen.id)","content_id":"title","file_id":"42",
                     "position":\(paused ?? "LINE"),"paused":\(paused != nil)\(screen.group ? #","group_id":"g","leader":\#(screen.leads)"# : "")}
                    """
                }
                func roster(_ revision: Int, _ commands: String) -> String {
                    """
                    {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"operations":[],"commands":[\(commands)],
                     "devices":[{"id":"a","name":"This device","platform":"ios"},\(list.joined(separator: ","))]}
                    """
                }
                h.stub.reply(path: Self.remoteSync, live(roster(revision, commands), since: since ?? began))
                // Once it is answered, a command is gone.
                h.stub.reply(path: Self.remoteResponses, live(roster(revision + 1, ""), since: since ?? began))
            }
            let start = restore(session, position: 2)
            devices.yielded = ("next", false)
            say([("phone", false, false)], commands: start)
            try await waitUntil("opens") { await MainActor.run { router.presentedPlayer != nil && devices.followsAnyone } }
            say([("phone", true, false), ("den", true, true)], commands: start)
            try await waitUntil("the lead passes") { await MainActor.run { devices.snapshot?.revision == 2 } }
            var line = began
            switch later {
            case .nothing: break
            case .phoneLeaves: say([("den", false, false)], commands: start)
            case .pause: say([("phone", true, false), ("den", true, true)], paused: "3.5", commands: start)
            case .seek:
                line = began.addingTimeInterval(-1.5)
                say([("phone", true, false), ("den", true, true)], since: line, commands: start)
            }
            devices.attach(model, start: router.presentedPlayer?.remoteStart)
            devices.playerChanged(model)

            // Every stop after its first start would be one that the viewer sees.
            var stops = 0, off: Double?, wasRolling = false
            let deadline = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < deadline, try remoteResults(h).isEmpty || off == nil && later != .pause {
                if let reading = model.remoteReading {
                    if reading.isRolling, off == nil { off = reading.position - (2 + Date().timeIntervalSince(line)) }
                    if wasRolling, !reading.isRolling { stops += 1 }
                    wasRolling = reading.isRolling
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(try remoteResults(h), ["started"], "\(later)")
            if later == .pause {
                XCTAssertNil(off, "nothing plays")
                try await waitUntil("on their frame") { await MainActor.run { abs((model.remoteReading?.position ?? 0) - 3.5) < 0.2 } }
                XCTAssertFalse(model.isPlaying)
            } else {
                XCTAssertEqual(try XCTUnwrap(off), 0, accuracy: 0.15, "\(later)")
                XCTAssertEqual(stops, 0, "\(later)")
            }
        }
    }

    /// A TV takes the lead from a phone as soon as it can, also while it waits
    /// on a frame after a skip. It must start where the phone gets there. If it
    /// started just so, everyone else would have to correct to that.
    @MainActor func testAScreenThatGetsTheLeadWhileItWaitsStillStartsInStep() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let devices = try await startRemote(h, groupRoster(0))
        devices.attach(model, start: nil)
        // The other screen takes its time. It gets to the frame that this one
        // waits on in 2.5 seconds, long after a hold without a leader ends.
        let line = Date()
        func say(_ revision: Int, leads: Bool, commands: String = "") {
            let own = #","group_id":"g","leader":\#(leads)"#, other = #","group_id":"g","leader":\#(!leads)"#
            h.stub.reply(path: Self.remoteResponses, live(groupRoster(revision + 1, own: own, lead: other, position: "LINE"), since: line))
            h.stub.reply(path: Self.remoteSync, live(groupRoster(revision, own: own, lead: other, position: "LINE", commands: commands), since: line))
        }
        say(1, leads: false, commands: groupCommand("seek", position: 3))
        try await waitUntil("held") { (try? self.remoteResults(h)) == ["applied"] }
        XCTAssertTrue(model.isHeldForOthers)
        say(3, leads: true)
        try await waitUntil("plays", timeout: .seconds(4)) {
            await MainActor.run { !model.isHeldForOthers && model.remoteReading?.isRolling == true }
        }
        let position = try XCTUnwrap(model.remoteReading?.position)
        XCTAssertEqual(position, 2 + Date().timeIntervalSince(line), accuracy: 0.15)
    }

    /// A joining screen gives up waiting for its leader at some point. A seek of
    /// its own that takes long is no reason to.
    @MainActor func testAJoiningScreenDoesNotStartWhileItStillLoads() async throws {
        let h = try await makeHarness()
        let router = AppRouter(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        model.aetherPlaybackController.pause()
        let devices = try await startRemote(h, groupRoster(0), router: router)
        devices.longestCue = 0.5
        devices.yielded = ("next", false)
        let began = Date()
        h.stub.reply(path: Self.remoteResponses, live(groupRoster(2, own: "", position: "LINE"), since: began))
        h.stub.reply(path: Self.remoteSync, live(groupRoster(1, own: "", position: "LINE", commands: restore(session, position: 2)), since: began))
        try await waitUntil("opens") { await MainActor.run { router.presentedPlayer != nil } }
        // Stands for anything that keeps it from being ready.
        model.isScrubbing = true
        devices.attach(model, start: router.presentedPlayer?.remoteStart)
        devices.playerChanged(model)
        try await Task.sleep(for: .seconds(0.9))
        XCTAssertEqual(try remoteResults(h), [], "it would start far behind and stop again")
        devices.longestCue = 10
        model.isScrubbing = false
        try await waitUntil("started") { (try? self.remoteResults(h)) == ["started"] }
        XCTAssertEqual(try XCTUnwrap(model.remoteReading?.position), 2 + Date().timeIntervalSince(began), accuracy: 0.2)
    }

    /// Someone else has the same title on pause. This screen joins others that
    /// it cannot see yet, and goes by what the command says.
    @MainActor func testAScreenDoesNotJoinAnotherGroupsPause() async throws {
        let h = try await makeHarness()
        let router = AppRouter(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        model.aetherPlaybackController.pause()
        let devices = try await startRemote(h, groupRoster(0), router: router)
        devices.yielded = ("next", false)
        h.stub.reply(path: Self.remoteSync, live(groupRoster(1, paused: true, position: "2.5", commands: restore(session, position: 2))))
        h.stub.reply(path: Self.remoteResponses, live(groupRoster(2, paused: true, position: "2.5")))
        try await waitUntil("opens") { await MainActor.run { router.presentedPlayer != nil } }
        devices.attach(model, start: router.presentedPlayer?.remoteStart)
        devices.playerChanged(model)
        try await waitUntil("joined") { (try? self.remoteResults(h)) == ["started"] }
        try await waitUntil("plays") { await MainActor.run { model.remoteReading?.isRolling == true } }
    }

    /// A leader that loads for seconds, without a picture to read a position
    /// from, has to say so all the time. Others take its silence for playback.
    @MainActor func testALeaderThatLoadsKeepsReporting() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let devices = SiloRemoteDevices(client: h.api), router = AppRouter()
        router.authState = .authenticated
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities
            .replacingOccurrences(of: "\"playback_group_v1\"", with: "\"playback_group_v1\",\"remote_sample_time_v1\""))
        holdPolls(h, groupRoster(1, own: #","group_id":"g","leader":true"#, lead: #","group_id":"g""#))
        devices.attach(model, start: nil)
        model.isPlaying = true
        model.currentTime = 700
        let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        addTeardownBlock {
            run.cancel()
            await devices.end()
        }
        // The first moments are brisk anyway.
        try await Task.sleep(for: .seconds(3))
        let before = h.stub.requests.count
        try await Task.sleep(for: .seconds(3))
        let reports = try h.stub.requests.dropFirst(before).filter { $0.path == Self.remoteSync }.map { try body($0) }
        XCTAssertTrue(reports.allSatisfy { $0["position"] as? Double == 700 && $0["paused"] as? Bool != true })
        let times = reports.compactMap { $0["sampled_at_ms"] as? Int }.reduce(into: [Int]()) { if $0.last != $1 { $0.append($1) } }
        XCTAssertGreaterThanOrEqual(times.count, 6, "at least every 500 ms")
        for (last, next) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThan(next - last, 50, "moments apart they would look like playback")
            XCTAssertLessThan(next - last, 1_000, "silence for a second counts as playing")
        }
    }

    /// Moving away from a screen that hangs is what a viewer does then, and the
    /// film has to play in the next room. Only the end screen stands still for
    /// good. None of them may ask the server without end.
    @MainActor func testAScreenThatLoadsOrHangsIsNotPausedAndAnEndedOneIsQuiet() async throws {
        enum Kind: CaseIterable { case loads, loadsForLong, hangs, lostSound, ended }
        var screens: [(name: String, kind: Kind, isGrouped: Bool, model: PlayerViewModel, h: Harness, before: Int)] = []
        for (kind, isGrouped) in Kind.allCases.flatMap({ [($0, true), ($0, false)] }) {
            let h = try await makeHarness(), model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            try bindRemoteSession(to: model)
            let roster = isGrouped ? groupRoster(1, own: #","group_id":"g","leader":true"#, lead: #","group_id":"g""#)
                : groupRoster(1, own: "", lead: "")
            let devices = try await startRemote(h, roster)
            holdPolls(h, roster)
            if kind == .loadsForLong || kind == .lostSound { devices.longestLoad = .seconds(3) }
            model.isPlaying = kind != .lostSound
            if kind == .lostSound {
                // It was playing as the call came.
                model.aetherPlaybackController.holdForSync()
                interrupt(.began)
            }
            model.isLoading = kind == .loads || kind == .loadsForLong
            model.hasReachedEndOfFile = kind == .ended
            model.currentTime = 700
            devices.attach(model, start: nil)
            screens.append(("\(kind) grouped \(isGrouped)", kind, isGrouped, model, h, 0))
        }
        // The first moments are brisk.
        try await Task.sleep(for: .seconds(5.5))
        for i in screens.indices { screens[i].before = try pauseReports(screens[i].h).count }
        try await Task.sleep(for: .seconds(4))
        for (name, kind, isGrouped, _, h, before) in screens {
            let count = try pauseReports(h).count - before
            switch (kind, isGrouped) {
            case (.loads, _): XCTAssertTrue((8...17).contains(count), "every half a second: \(name) \(count)")
            case (.hangs, _), (.loadsForLong, true): XCTAssertTrue((4...6).contains(count), "never silent for a second: \(name) \(count)")
            default: XCTAssertLessThanOrEqual(count, 1, "only the usual polls: \(name)")
            }
        }
        // Others gave up on it after 12 seconds. It is still not paused.
        try await Task.sleep(for: .seconds(4))
        for (name, kind, isGrouped, _, h, _) in screens {
            XCTAssertEqual(Set(try pauseReports(h)), [kind == .ended || kind == .lostSound && isGrouped], name)
        }
        // One that nobody follows was left to the usual polls. Now it moves.
        let alone = try XCTUnwrap(screens.first { $0.kind == .loadsForLong && !$0.isGrouped })
        let before = try pauseReports(alone.h).count
        alone.model.currentTime = 710
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertGreaterThanOrEqual(try pauseReports(alone.h).count - before, 3)
    }

    /// Paused for minutes, a screen stands still for minutes. Play is news all the same.
    @MainActor func testPlayAfterALongPauseIsReportedLikeAnyOther() async throws {
        let h = try await makeHarness(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let roster = groupRoster(1, own: #","group_id":"g","leader":true"#, lead: #","group_id":"g""#)
        let devices = try await startRemote(h, roster)
        holdPolls(h, roster)
        model.isLoading = false
        model.currentTime = 700
        model.isPlaying = true
        devices.attach(model, start: nil)
        try await Task.sleep(for: .seconds(1))
        model.isPlaying = false
        try await Task.sleep(for: .seconds(3.5))
        let before = try pauseReports(h).count
        model.isPlaying = true
        try await Task.sleep(for: .seconds(1.2))
        let reports = try pauseReports(h).dropFirst(before)
        XCTAssertEqual(Set(reports), [false])
        XCTAssertGreaterThanOrEqual(reports.count, 4, "others go by it once a second report agrees")
    }

    /// A film that moves to another room goes on there as the viewer left it.
    /// The system stopping it here is no Pause.
    @MainActor func testOnlyTheViewersPauseIsReportedAsOne() async throws {
        let unplugged = [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        for way in ["headphones", "a reconnect", "another app's pause", "a call"] {
            let h = try await makeHarness(), model = PlayerViewModel()
            addTeardownBlock { @MainActor in
                model.cleanup()
                ConnectionMonitor.shared.noteServerResponded()
            }
            try await loadPicture(in: model)
            // Losing the headphones changes no plan.
            try bindRemoteSession(to: model, plan: preparedPlan(output: ApplePlaybackV3Capabilities.snapshot().outputContextId))
            let controller = model.aetherPlaybackController
            let devices = try await startRemote(h, groupRoster(1, own: "", lead: ""))
            var revision = 1
            func say(own: String, lead: String) {
                revision += 1
                holdPolls(h, groupRoster(revision, own: own, lead: lead))
            }
            say(own: "", lead: "")
            devices.attach(model, start: nil)
            try await waitUntil("plays before \(way)") { (try? self.pauseReports(h).last) == false }
            switch way {
            case "a call":
                interrupt(.began)
                // On a device the system does this.
                controller.engine.pause()
            case "headphones":
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: unplugged)
                try await waitUntil("unplugged") { await MainActor.run { controller.isOutputGone } }
                controller.engine.pause()
            case "a reconnect":
                model.duration = 1_000
                ConnectionMonitor.shared.noteServerUnreachable()
                model.handleEndOfFile()
                XCTAssertTrue(model.isReconnecting)
            default: controller.engine.pause()
            }
            try await waitUntil("stopped by \(way)") { await MainActor.run { !model.isPlaying } }
            guard way != "another app's pause" else {
                try await waitUntil("told") { (try? self.pauseReports(h).last) == true }
                continue
            }
            let before = try pauseReports(h).count
            try await waitUntil("told about \(way)") { ((try? self.pauseReports(h).count) ?? 0) >= before + 3 }
            XCTAssertEqual(Set(try pauseReports(h)), [false], way)
            guard way == "a call" else { continue }
            // A group plays on without it.
            for (own, lead) in [(#","group_id":"g","leader":true"#, #","group_id":"g""#), (#","group_id":"g""#, #","group_id":"g","leader":true"#)] {
                say(own: own, lead: lead)
                try await waitUntil("in a group") { (try? self.pauseReports(h).last) == true }
                say(own: "", lead: "")
                try await waitUntil("on its own again") { (try? self.pauseReports(h).last) == false }
            }
            controller.pause()
            try await waitUntil("a Pause during the call") { (try? self.pauseReports(h).last) == true }
        }
    }

    /// The call takes over the leading phone, and its reports stop. The server
    /// moves it on from what it said last. The others must not go back there.
    @MainActor func testACallOnTheLeaderDoesNotPullTheOthersBack() async throws {
        let phone = try await makeHarness(), phoneModel = PlayerViewModel()
        addTeardownBlock { @MainActor in phoneModel.cleanup() }
        try await loadPicture(in: phoneModel)
        let leads = groupRoster(1, own: #","group_id":"g","leader":true"#, lead: #","group_id":"g""#)
        let phoneDevices = try await startRemote(phone, leads)
        holdPolls(phone, leads)
        phoneDevices.attach(phoneModel, start: nil)
        try await waitUntil("leads") { (try? self.pauseReports(phone).last) == false }
        interrupt(.began)
        phoneModel.aetherPlaybackController.engine.pause()
        try await waitUntil("the call") { await MainActor.run { !phoneModel.isPlaying } }
        try await Task.sleep(for: .seconds(1))
        let paused = try XCTUnwrap(pauseReports(phone).last)
        XCTAssertTrue(paused)
        phoneModel.cleanup()

        let h = try await makeHarness(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let devices = try await startRemote(h, groupRoster(0))
        // "LINE" is where this screen is, so both are in step.
        let began = Date().addingTimeInterval(2 - (try XCTUnwrap(model.remoteReading?.position)))
        h.stub.reply(path: Self.remoteSync, live(groupRoster(1, position: "LINE"), since: began))
        devices.attach(model, start: nil)
        try await waitUntil("follows") { await MainActor.run { devices.snapshot?.revision == 1 && devices.followsAnyone } }
        try await Task.sleep(for: .milliseconds(500))
        // The phone stood still for two seconds before it went silent.
        h.stub.reply(path: Self.remoteSync, live(groupRoster(2, paused: paused, position: paused ? "2" : "LINE"),
                                                 since: began.addingTimeInterval(2)))
        // A jump back there, or a wait for it, would leave it two seconds behind.
        var behind = 0.0
        for _ in 0..<150 {
            if let position = model.remoteReading?.position {
                behind = max(behind, 2 + Date().timeIntervalSince(began) - position)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertLessThan(behind, 1)
    }

    /// Every answer takes 400 ms. A leader that loads reports all the time, and
    /// still has to hear what the others want.
    @MainActor func testASlowConnectionStillBringsAPauseToALoadingLeader() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let own = #","group_id":"g","leader":true"#, lead = #","group_id":"g""#, stub = h.stub
        func say(_ roster: String) {
            h.stub.reply(path: Self.remoteSync, .made {
                let request = stub.requests.last { $0.path == Self.remoteSync }?.body.flatMap { try? Support.jsonObject($0) }
                try? await Task.sleep(for: .milliseconds(200))
                let server = Int(Date().timeIntervalSince1970 * 1_000)
                if let wait = request?["wait_ms"] as? Int { try? await Task.sleep(for: .milliseconds(min(wait, 2_000))) }
                try? await Task.sleep(for: .milliseconds(200))
                return .json(roster.replacingOccurrences(of: #""server_ms":100"#, with: #""server_ms":\#(server)"#))
            })
        }
        let devices = SiloRemoteDevices(client: h.api), router = AppRouter()
        router.authState = .authenticated
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        say(groupRoster(1, own: own, lead: lead))
        devices.attach(model, start: nil)
        model.isPlaying = true
        model.currentTime = 700
        let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        addTeardownBlock {
            run.cancel()
            await devices.end()
        }
        try await waitUntil("in a group") { await MainActor.run { devices.snapshot != nil } }
        try await Task.sleep(for: .seconds(2))
        let reports = h.stub.requests.filter { $0.path == Self.remoteSync }.count
        h.stub.reply(path: Self.remoteResponses, 200, groupRoster(3, own: own, lead: lead))
        say(groupRoster(2, own: own, lead: lead, commands: groupCommand("pause")))
        try await waitUntil("paused", timeout: .seconds(2)) { (try? self.remoteResults(h)) == ["applied"] }
        XCTAssertFalse(model.isPlaying)
        XCTAssertGreaterThanOrEqual(reports, 4, "one in 400 ms is as often as it gets")
        XCTAssertLessThan(reports, 12, "and no more than that")
    }

    /// Everyone's film reaches the intro at the same time. One seek takes the
    /// whole group past it.
    @MainActor func testOnlyTheLeaderSkipsForTheGroup() async throws {
        for follows in [true, false] {
            let suite = "RemoteSkip.\(UUID().uuidString)"
            defer { UserDefaults().removePersistentDomain(forName: suite) }
            let settings = PlayerSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), scopeIdentifier: { nil })
            settings.setIntroSkipMode(.always)
            settings.setAutoSkipRecap(true)
            settings.setAutoSkipCredits(true)
            for (intro, recap, credits) in [(true, false, false), (false, true, false), (false, false, true)] {
                let model = PlayerViewModel(settings: settings)
                defer { model.cleanup() }
                var asked: [Double] = []
                model.sendGroupTransport = { _, position in asked.append(position ?? -1); return true }
                model.followsGroup = { follows }
                try await loadPicture(in: model)
                model.isLoading = false
                let range = TimeRange(start: 0.5, end: 4)
                model.restoreReplacedMarkers(PlayerMarkerTimeline(
                    markerSegments: nil, intro: intro ? range : nil, credits: credits ? range : nil, recap: recap ? range : nil))
                try await waitUntil("in the range") { await MainActor.run { (model.remoteReading?.position ?? 0) > 1 } }
                XCTAssertEqual(asked, follows ? [] : [4], "intro \(intro) recap \(recap) credits \(credits)")
            }
        }
    }

    /// The next file lists its tracks a moment after it is chosen. Until then
    /// the old numbers would name other tracks in it.
    @MainActor func testAReportNamesNoTrackOfAnotherFile() throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        func track(_ id: Int64, _ kind: PlayerTrack.Kind) -> PlayerTrack {
            PlayerTrack(trackId: id, kind: kind, title: nil, lang: "en", codec: "aac", audioChannelCount: 2, bitrate: nil,
                        isDefault: false, isForced: false, isHearingImpaired: false, isExternal: kind == .sub,
                        isSelected: true, ffIndex: 1, srcId: 1)
        }
        model.audioTracks = [track(1, .audio)]
        model.subtitleTracks = [track(2, .sub)]
        model.selectedAudioId = 1
        model.selectedSubtitleId = 2
        XCTAssertEqual(model.remotePlaybackSample.audioTrackId, "file:42:audio:1")
        XCTAssertEqual(model.remotePlaybackSample.subtitleTrackId, "file:42:subtitle:1")
        model.adoptReplannedVersion(try HTTPClient.makeJSONDecoder().decode(FileVersion.self, from: Data(#"{"file_id":43}"#.utf8)))
        XCTAssertNil(model.remotePlaybackSample.audioTrackId)
        XCTAssertNil(model.remotePlaybackSample.subtitleTrackId)
        XCTAssertEqual(model.remotePlaybackSample.subtitlesOff, false, "subtitles are still on")
        model.audioTracks = [track(1, .audio)]
        XCTAssertEqual(model.remotePlaybackSample.audioTrackId, "file:43:audio:1")
    }

    /// The old transport says once more what it has, after the next file was
    /// chosen and before that replaces it.
    @MainActor func testALateListOfTheOldFileIsNotTakenForTheNextOne() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let controller = model.aetherPlaybackController
        func listAgain() throws {
            controller.onEvent?(.init(epoch: try XCTUnwrap(controller.activeLoadEpoch), event: .inventoryChanged))
        }
        try listAgain()
        XCTAssertEqual(model.remotePlaybackSample.audioTrackId, "file:42:audio:0")
        model.adoptReplannedVersion(try HTTPClient.makeJSONDecoder().decode(FileVersion.self, from: Data(#"{"file_id":43}"#.utf8)))
        try listAgain()
        XCTAssertFalse(model.audioTracks.isEmpty)
        XCTAssertNil(model.remotePlaybackSample.audioTrackId)
        XCTAssertNil(model.remotePlaybackSample.subtitleTrackId)
    }

    /// A room that joins needs something left to start. A move does not.
    func testOnlyAJoiningScreenKeepsAwayFromTheEnd() throws {
        var start = SiloRemoteStart(attemptId: "a", selection: UUID(), paused: true, subtitleIndex: nil)
        func version(_ json: String) throws -> FileVersion { try HTTPClient.makeJSONDecoder().decode(FileVersion.self, from: Data(json.utf8)) }
        let known = try version(#"{"file_id":42,"duration":100}"#), unknown = try version(#"{"file_id":42}"#)
        XCTAssertEqual(PlaybackSessionBridge.startPosition(98, for: start, in: known), 98)
        // They were at 90 a second ago, whatever the command said.
        start.aim = SiloRemoteAim(line: 90, setup: 2, speed: nil)
        XCTAssertEqual(PlaybackSessionBridge.startPosition(98, for: start, in: known, at: 1), 93 + SiloRemoteAim.margin)
        XCTAssertEqual(PlaybackSessionBridge.startPosition(98, for: start, in: known, at: 8), 95)
        XCTAssertEqual(PlaybackSessionBridge.startPosition(98, for: start, in: unknown, at: 8), 100 + SiloRemoteAim.margin)
    }

    /// A film the server converts takes no longer to load than the line allows.
    func testTheAimGoesByWhatTheServerWillSend() throws {
        let big = try HTTPClient.makeJSONDecoder().decode(FileVersion.self, from: Data(#"{"file_id":42,"duration":7200,"bitrate":66000}"#.utf8))
        var start = SiloRemoteStart(attemptId: "a", selection: UUID(), paused: true, subtitleIndex: nil)
        start.aim = SiloRemoteAim(line: 100, setup: 2, speed: 20_000)
        func ahead(_ quality: String?, cap: Int? = nil) -> Double {
            PlaybackSessionBridge.startPosition(0, for: start, in: big, quality: quality, cap: cap, at: 0) - 102 - SiloRemoteAim.margin
        }
        XCTAssertEqual(ahead("auto"), SiloRemoteAim.firstLoad * 0.8, accuracy: 0.001, "converted to fit the line")
        XCTAssertEqual(ahead("1080p", cap: 8_000), SiloRemoteAim.firstLoad * 0.4, accuracy: 0.001)
        XCTAssertEqual(ahead("2160p"), SiloRemoteAim.furthest - 2, accuracy: 0.001, "all of it, on a line that is too slow")
    }

    /// Two screens on one line. The one with minutes in hand leaves it to the
    /// new one at first, and shares it for as long as they play together.
    @MainActor func testAScreenLeavesTheLineToOneThatJoins() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let engine = model.aetherPlaybackController.engine
        let devices = try await startRemote(h, groupRoster(1, own: "", lead: ""))
        devices.joiningTime = .seconds(1)
        devices.attach(model, start: nil)
        try await waitUntil("plays alone") { await MainActor.run { devices.snapshot?.local != nil } }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(engine.readAheadLimitSeconds)
        h.stub.reply(path: Self.remoteSync, 200, groupRoster(2))
        try await waitUntil("leaves the line") { await MainActor.run { engine.readAheadLimitSeconds != nil } }
        let first = try XCTUnwrap(engine.readAheadLimitSeconds)
        XCTAssertGreaterThanOrEqual(first, 20, "its own film must not stop for that")
        try await waitUntil("shares it") { await MainActor.run { engine.readAheadLimitSeconds ?? 0 > first } }
        h.stub.reply(path: Self.remoteSync, 200, groupRoster(3, own: "", lead: ""))
        try await waitUntil("reads on") { await MainActor.run { engine.readAheadLimitSeconds == nil } }
    }

    /// The one that joins needs the line most. It is no reason to leave it to
    /// the others that they are there already.
    @MainActor func testAScreenThatJoinsOnlySharesTheLine() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let engine = model.aetherPlaybackController.engine
        let waiting = groupRoster(1, own: "").replacingOccurrences(
            of: #""session_id":"\#(session)","content_id":"title","file_id":"42","#, with: "")
        let devices = try await startRemote(h, waiting)
        devices.attach(model, start: nil)
        try await waitUntil("waits") { await MainActor.run { devices.snapshot?.local != nil } }
        XCTAssertNil(devices.snapshot?.local?.sessionId)
        h.stub.reply(path: Self.remoteSync, 200, groupRoster(2))
        try await waitUntil("joined") { await MainActor.run { engine.readAheadLimitSeconds != nil } }
        XCTAssertGreaterThan(try XCTUnwrap(engine.readAheadLimitSeconds), 30)
    }

    /// A timed Play waits for its moment. Someone presses Pause just then.
    @MainActor func testAPauseBeforeATimedPlayStartsIsForTheWholeGroup() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let devices = try await startRemote(h, groupRoster(0))
        devices.attach(model, start: nil)
        let when = Date().addingTimeInterval(1.2)
        let play = groupCommand("play").replacingOccurrences(
            of: #""position""#, with: #""execute_at_ms":\#(Int(when.timeIntervalSince1970 * 1_000)),"position""#)
        h.stub.reply(path: Self.remoteResponses, live(groupRoster(2, paused: true)))
        h.stub.reply(path: Self.remoteSync, live(groupRoster(1, paused: true, commands: play)))
        try await Task.sleep(for: .seconds(when.timeIntervalSinceNow - 0.22))
        XCTAssertEqual(try remoteResults(h), [], "it still waits")
        try model.applySiloControlCommand(.init(name: .pause))
        XCTAssertEqual(devices.transport?.request.action, "pause")
        try await waitUntil("answered") { (try? self.remoteResults(h)) == ["applied"] }
        XCTAssertFalse(model.aetherPlaybackController.shouldPlayWhenReady, "it did not start after all")
    }

    /// Settings come from the server now and then, also while a phone plays a
    /// little faster to catch up.
    @MainActor func testNewSettingsDoNotEndANudge() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        func speed() -> Double {
            let engine = model.aetherPlaybackController.engine
            return engine.softwarePresentationTimebase.map(CMTimebaseGetRate) ?? Double(engine.currentAVPlayer?.rate ?? 0)
        }
        model.setRemoteGroupActive(true)
        model.setRemoteRate(1.03)
        try await waitUntil("faster") { await MainActor.run { abs(speed() - 1.03) < 0.001 } }
        model.applySettingsToPlayer()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(speed(), 1.03, accuracy: 0.001)
        model.setRemoteRate(1)
        try await waitUntil("in step") { await MainActor.run { speed() == 1 } }
    }

    /// During a call no start may be timed. The group's Play counts once it is over.
    @MainActor func testAScreenInACallJoinsInAfterIt() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        let controller = model.aetherPlaybackController
        func say(_ revision: Int, _ command: String = "") {
            h.stub.reply(path: Self.remoteSync, live(groupRoster(revision, paused: true, position: "5", commands: command)))
            h.stub.reply(path: Self.remoteResponses, live(groupRoster(revision + 1, paused: true, position: "5")))
        }
        let devices = try await startRemote(h, groupRoster(0))
        devices.attach(model, start: nil)
        say(1)
        try await waitUntil("following") { await MainActor.run { devices.snapshot?.revision == 1 } }
        model.pauseRemote()
        try await waitUntil("ready") { await MainActor.run { model.remoteScreen?.isReady == true } }
        interrupt(.began)
        XCTAssertEqual(model.remoteScreen?.isReady, false)
        let at = Int(Date().timeIntervalSince1970 * 1_000) + 900
        say(2, groupCommand("play", position: 5).replacingOccurrences(of: #""position""#, with: #""execute_at_ms":\#(at),"position""#))
        try await waitUntil("Play answered") { h.stub.requests.contains { $0.path == Self.remoteResponses } }
        let answer = try body(h.stub.requests.first { $0.path == Self.remoteResponses })
        XCTAssertEqual(answer["result"] as? String, "applied")
        XCTAssertLessThan(try XCTUnwrap(answer["position"] as? Double), 4, "it did not start with the others")
        XCTAssertEqual(model.remoteScreen?.isReady, false)
        interrupt(.ended)
        try await waitUntil("plays after the call") { await MainActor.run { model.remoteReading?.isRolling == true } }
        XCTAssertEqual(model.remoteScreen?.isReady, true)

        // Not every interruption says that it ended. A picture that moves does.
        interrupt(.began, object: nil)
        XCTAssertTrue(model.isInterrupted)
        try await waitUntil("over") { await MainActor.run { !model.isInterrupted } }
        XCTAssertEqual(model.remoteScreen?.isReady, true)
    }

    @MainActor func testAScreenWithAnotherVersionSeeksWithoutWaitingForAnyone() async throws {
        let h = try await makeHarness()
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        model.duration = 1_000
        let devices = try await startRemote(h, groupRoster(1, file: "43"))
        devices.attach(model, start: nil)
        model.isPlaying = true
        h.stub.reply(path: Self.remoteResponses, 200, groupRoster(3, file: "43"))
        h.stub.reply(path: Self.remoteSync, 200, groupRoster(2, file: "43", commands: groupCommand("seek")))
        try await waitUntil("seek answered") { ((try? self.remoteResults(h)) ?? []) == ["applied"] }
        XCTAssertFalse(model.isHeldForOthers)
    }

    @MainActor func testAHoldEndsEveryEarlierStart() {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        let start = model.aetherPlaybackController.beginSyncTransport()
        model.aetherPlaybackController.holdForSync()
        XCTAssertFalse(model.aetherPlaybackController.isCurrentTransport(start))
        XCTAssertTrue(model.aetherPlaybackController.shouldPlayWhenReady)
    }

    /// Every real Apple TV plays over HDMI, and no simulator does.
    @MainActor func testOnlyAPictureOnAnotherDeviceRulesOutTimedStarts() {
        final class AirPlayVideo: AVPlayer { override var isExternalPlaybackActive: Bool { true } }
        for (ports, name) in [([AVAudioSession.Port.HDMI], "hdmi"), ([.builtInSpeaker], "speaker"),
                              ([.bluetoothA2DP], "bluetooth"), ([.airPlay], "airplay"), ([], "none")] {
            let output = AetherSyncOutput(player: AVPlayer(), ports: ports)
            XCTAssertTrue(output.takesTimedStarts, name)
            XCTAssertEqual(output.name, name)
        }
        XCTAssertFalse(AetherSyncOutput(player: AirPlayVideo(), ports: [.airPlay]).takesTimedStarts)
        for port in [AVAudioSession.Port.headphones, .bluetoothA2DP, .airPlay, .usbAudio, .carAudio, .lineOut] {
            XCTAssertTrue(AetherSyncOutput.pauses(withoutPorts: [port]), port.rawValue)
        }
        for port in [AVAudioSession.Port.HDMI, .builtInSpeaker, .builtInReceiver] {
            XCTAssertFalse(AetherSyncOutput.pauses(withoutPorts: [port]), "a TV that changes its display mode plays on")
        }
    }

    /// The group's seek, or this screen's own correction, may have to wait for
    /// a replan. Issued again it must not become a seek for every screen.
    @MainActor func testASeekThatWaitedForAReplanStaysOnItsScreen() {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        model.setRemoteGroupActive(true)
        var asked: [String] = []
        func joinGroup() { model.sendGroupTransport = { action, _ in asked.append(action); return true } }
        joinGroup()
        model.parkRemote(at: 50)
        model.commitQueuedSeek(to: 50, source: "test")
        model.seekRemote(to: 60)
        model.commitQueuedSeek(to: 60, source: "test")
        XCTAssertEqual(asked, [])
        // The viewer's own, from before the group could take it, still counts for all.
        model.sendGroupTransport = nil
        model.seekTo(seconds: 70)
        joinGroup()
        model.commitQueuedSeek(to: 70, source: "test")
        XCTAssertEqual(asked.first, "seek")
    }

    /// Finding its place may take a seek that waited, or a new stream. Both go
    /// on by themselves, but this screen still waits for its start.
    @MainActor func testASeekOrANewStreamDoesNotEndAHold() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        model.setRemoteGroupActive(true)
        let steps: [(String, () -> Void)] = [
            ("a seek that waited", { model.commitQueuedSeek(to: 3, source: "test") }),
            // What the end of every load calls.
            ("a new stream", { model.playUnlessHeld() }),
        ]
        for (name, goOn) in steps {
            model.parkRemote(at: 2)
            goOn()
            try await waitUntil(name) { await MainActor.run { model.remoteScreen?.isReady == true } }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(model.isHeldForOthers, name)
            XCTAssertEqual(model.remoteReading?.isRolling, false, name)
            model.startRemote(at: model.remoteReading?.position ?? 0, in: 0.2)
            try await waitUntil("starts after \(name)") { await MainActor.run { model.remoteReading?.isRolling == true } }
        }
    }

    /// A server stream has no film ahead of it, so getting in step loads a new
    /// one. That waits on its first frame. Counted as a Pause, nobody would
    /// start it when its leader gets there.
    @MainActor func testANewStreamThatWaitsForItsLeaderIsNotPaused() async throws {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try await loadPicture(in: model)
        model.setRemoteGroupActive(true)
        model.parkRemote(at: 2)
        try await waitUntil("on its frame") { await MainActor.run { model.remoteScreen?.isReady == true } }
        model.handleFileLoaded()
        XCTAssertTrue(model.isHeldForOthers)
        XCTAssertTrue(model.isPlaying)
    }

    /// One group seek is landing when the next is asked for. Until that runs,
    /// a Stop hands over where the group is going, not where it came from.
    @MainActor func testASecondGroupSeekReportsWhereTheFirstOneGoes() {
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        model.duration = 1_000
        model.setRemoteGroupActive(true)
        model.seekRemote(to: 200)
        model.sendGroupTransport = { _, _ in true }
        model.seekTo(seconds: 300)
        XCTAssertEqual(model.currentTime, 300)
        XCTAssertEqual(model.progressReportPosition, 200)
    }

    /// Play and Pause change whether a seek under way has moved on since.
    @MainActor func testAPendingSeekCountsOnlyTheTimeItsScreenPlays() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, remoteSnapshot(1).replacingOccurrences(of: #""paused":false"#, with: #""paused":true"#))
        let tv = try XCTUnwrap(devices.snapshot?.devices.first { $0.id == "tv" })
        devices.perform("seek", from: tv, position: 100)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(devices.requestedPosition(tv), 100)
        devices.perform("play", from: tv)
        XCTAssertEqual(devices.requestedPosition(tv), 100, accuracy: 0.3, "it only starts now")
        try await Task.sleep(for: .milliseconds(700))
        devices.perform("pause", from: tv)
        XCTAssertEqual(devices.requestedPosition(tv), 100.7, accuracy: 0.4, "it does not go back either")
        XCTAssertGreaterThan(devices.requestedPosition(tv), 100.6)
    }

    func testTimedStartsAreGivenUpAfterTwoThatFailed() {
        var starts = AetherTimedStarts()
        starts.record(gap: nil)
        starts.record(gap: 0.02)
        starts.record(gap: 0.3)
        XCTAssertTrue(starts.isTrusted, "one may be a slow connection")
        starts.record(gap: nil)
        XCTAssertFalse(starts.isTrusted)
    }

    /// Swapping rooms and locking the phone: the old room stops once the new
    /// one plays, which is seconds later.
    @MainActor func testRoomsFinishChangingAfterTheAppLeavesTheScreen() async throws {
        for comesBack in [false, true] {
            let h = try await makeHarness()
            /// Everything asked for so far has worked by the time of ``roster``.
            func roster(_ revision: Int, playing: [String], done: Bool = false) throws -> String {
                let asked = done ? h.stub.requests.filter { $0.path == Self.remoteOperations } : []
                let operations = try asked.map { request -> String in
                    let operation = try body(request)
                    return #"{"id":"\#(operation["id"] ?? "")","action":"\#(operation["action"] ?? "")","status":"completed"}"#
                }
                let devices = ["tv", "bed"].map { (id: String) -> String in
                    #"{"id":"\#(id)","name":"\#(id)","platform":"tvos""# + (playing.contains(id) ? """
                    ,"session_id":"\(id)","content_id":"title","file_id":"42","position":50,"paused":false,"group_id":"g","leader":\(id == "tv")}
                    """ : "}")
                }
                return """
                {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"commands":[],
                 "operations":[\(operations.joined(separator: ","))],
                 "devices":[{"id":"a","name":"This device","platform":"ios"},\(devices.joined(separator: ","))]}
                """
            }
            func removed() throws -> [String] {
                try h.stub.requests.filter { $0.path == Self.remoteOperations }.map { try body($0) }
                    .filter { $0["action"] as? String == "remove" }.flatMap { $0["target_ids"] as? [String] ?? [] }
            }
            let router = AppRouter(), devices = SiloRemoteDevices(client: h.api)
            router.authState = .authenticated
            h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
            for path in [Self.remoteSync, Self.remoteOperations] { h.stub.reply(path: path, 200, try roster(1, playing: ["tv"])) }
            func show() -> Task<Void, Never> { Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) } }
            var run = show()
            addTeardownBlock { await devices.end() }
            try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
            devices.panel(UUID(), isVisible: true)
            devices.toggle("bed")
            devices.toggle("tv")
            XCTAssertEqual(devices.roomsOn, ["bed"])
            run.cancel()
            try await Task.sleep(for: .milliseconds(300))
            if comesBack {
                run = show()
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(devices.roomsOn, ["bed"])
            }
            h.stub.reply(path: Self.remoteOperations, 200, try roster(2, playing: ["tv", "bed"], done: true))
            h.stub.reply(path: Self.remoteSync, 200, try roster(2, playing: ["tv", "bed"], done: true))
            try await waitUntil("the old room stops", timeout: .seconds(4)) { (try? removed()) == ["tv"] }
            h.stub.reply(path: Self.remoteSync, 200, try roster(3, playing: ["bed"], done: true))
            if !comesBack { try await waitUntil("then it rests", timeout: .seconds(3)) { await MainActor.run { devices.snapshot == nil } } }
            run.cancel()
        }
    }

    #if os(tvOS)
    /// Turned off while it loaded, and on again: its first player may not even
    /// have been there, but the page for it still leaves the screen.
    @MainActor func testARoomTurnedOnAgainWaitsForAPlayerThatNeverOpened() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        let first = UUID().uuidString, second = UUID().uuidString
        var leaves = ContinuousClock.now
        devices.screen.isCovered = { _, _ in ContinuousClock.now < leaves }
        func start(_ id: String) -> String {
            """
            {"id":"\(id)","action":"start","operation_id":"\(id)","operation_action":"add","content_id":"title",
             "file_id":"42","playback_attempt_id":"\(id)","position":0,"paused":true}
            """
        }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: start(first)))
        try await waitUntil("opens") { await MainActor.run { router.presentedPlayer?.remoteStart?.attemptId == first } }
        leaves = .now + .seconds(1)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3, commands: start(second)))
        try await waitUntil("opens again") { await MainActor.run { router.presentedPlayer?.remoteStart?.attemptId == second } }
        XCTAssertFalse(try remoteResults(h).contains("declined"))
    }
    #endif

    @MainActor func testNextPressedAgainReplacesAnUnfinishedRestore() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        devices.yielded = ("next", false)
        func restore(_ id: String, attempt: String, episode: String) -> String {
            """
            {"id":"\(id)","action":"restore","operation_id":"next","operation_action":"next","content_id":"\(episode)",
             "file_id":"7","playback_attempt_id":"\(attempt)","position":0}
            """
        }
        let second = "44444444-4444-4444-8444-444444444444"
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: restore("r1", attempt: session, episode: "e2")))
        try await waitUntil("episode opens") { await MainActor.run { router.presentedPlayer?.contentId == "e2" } }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3, commands: restore("r2", attempt: second, episode: "e3")))
        try await waitUntil("next episode replaces it") { await MainActor.run { router.presentedPlayer?.contentId == "e3" } }
        XCTAssertEqual(router.presentedPlayer?.remoteStart?.attemptId, second)
        XCTAssertEqual(try remoteResults(h), [])
        // A viewer closing the player answers for the last one only.
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(4))
        try await waitUntil("permission spent") { await MainActor.run { devices.yielded == nil } }
        XCTAssertNil(router.presentedPlayer)
    }

    /// Others follow this position to the hundredth, so the server has to know
    /// when it was true. A server that does not ask refuses the field.
    @MainActor func testPositionsSayWhenTheyWereReadOnlyWhereTheServerAsks() async throws {
        for asks in [true, false] {
            let h = try await makeHarness()
            let model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            try bindRemoteSession(to: model)
            func roster(_ revision: Int, _ commands: String = "") -> String {
                """
                {"self_id":"a","revision":\(revision),"server_ms":\(Int(Date().timeIntervalSince1970 * 1_000)),"groups":[],"operations":[],
                 "commands":[\(commands)],"devices":[{"id":"a","name":"TV","platform":"tvos","session_id":"\(session)","group_id":"g","leader":true}]}
                """
            }
            let devices = SiloRemoteDevices(client: h.api)
            let router = AppRouter()
            router.authState = .authenticated
            h.stub.reply(path: "/api/v2/playback/capabilities", 200, asks
                ? Self.remoteCapabilities.replacingOccurrences(of: "\"playback_group_v1\"", with: "\"playback_group_v1\",\"remote_sample_time_v1\"")
                : Self.remoteCapabilities)
            h.stub.reply(path: Self.remoteSync, 200, roster(1))
            devices.attach(model, start: nil)
            let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
            defer { run.cancel() }
            try await waitUntil("attached") { await MainActor.run { devices.snapshot != nil } }
            // The first answer is lost, so it goes out again.
            h.stub.reply(path: Self.remoteResponses, 503, "{}")
            h.stub.reply(path: Self.remoteSync, 200, roster(2, """
            {"id":"p","action":"pause","operation_id":"op","operation_action":"pause","session_id":"\(session)","position":5}
            """))
            try await waitUntil("answered twice", timeout: .seconds(5)) {
                h.stub.requests.filter { $0.path == Self.remoteResponses }.count >= 2
            }
            let answers = try h.stub.requests.filter { $0.path == Self.remoteResponses }.map { try body($0)["sampled_at_ms"] as? Int }
            XCTAssertEqual(Set(answers).count, 1, "a retry repeats the original")
            XCTAssertEqual(answers.first.map { $0 != nil }, asks)
            let reports = try h.stub.requests.filter { $0.path == Self.remoteSync }.map { try body($0) }
                .filter { $0["position"] != nil && $0["revision"] as? Int != 0 }
            XCTAssertFalse(reports.isEmpty)
            XCTAssertTrue(reports.allSatisfy { ($0["sampled_at_ms"] != nil) == asks })
            run.cancel()
            await run.value
        }
    }

    /// A room turned off while it loads has its stream already. Its start
    /// goes away and a stop for the new session takes its place.
    @MainActor func testAStopBeforeTheFirstFrameEndsTheLoadingPlayer() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        func command(_ action: String) -> String {
            """
            {"id":"\(action)","action":"\(action)","operation_id":"op","operation_action":"add","content_id":"title",
             "file_id":"42","playback_attempt_id":"\(session)","session_id":"\(action == "stop" ? session : "")","position":0}
            """
        }
        // The player opened and took its stream, without a frame yet.
        devices.yielded = ("op", false)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: command("restore")))
        try await waitUntil("player opens") { await MainActor.run { router.presentedPlayer != nil } }
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model, presented: false)
        devices.attach(model, start: router.presentedPlayer?.remoteStart)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3, commands: command("stop")))
        try await waitUntil("stop answered") { ((try? self.remoteResults(h)) ?? []).isEmpty == false }
        XCTAssertEqual(try remoteResults(h).first, "ended")
        let reply = try body(h.stub.requests.first { $0.path == Self.remoteResponses })
        XCTAssertEqual(reply["session_id"] as? String, session)
        XCTAssertNil(router.presentedPlayer)
        XCTAssertNil(devices.failure, "nothing went wrong")
    }

    /// Opens a restore of `devices` and mounts its player.
    @MainActor private func openRestore(_ h: Harness, _ devices: SiloRemoteDevices, _ router: AppRouter, revision: Int,
                                        attempt: String) async throws -> PlayerViewModel {
        devices.yielded = ("next", false)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(revision, commands: restore(attempt)))
        try await waitUntil("\(attempt) opens") { await MainActor.run { router.presentedPlayer?.remoteStart?.attemptId == attempt } }
        let model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model, presented: false)
        devices.attach(model, start: router.presentedPlayer?.remoteStart)
        return model
    }

    private func restore(_ attempt: String, position: Double = 0) -> String {
        """
        {"id":"\(attempt)","action":"restore","operation_id":"next","operation_action":"next","content_id":"title",
         "file_id":"42","playback_attempt_id":"\(attempt)","position":\(position)}
        """
    }

    /// Next pressed again and again closes players one after the other.
    @MainActor func testAStartWaitsForEveryEarlierPlayerToGiveBackItsStream() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        let stopped = StubURLProtocol.Gate()
        devices.waitForRelease = { _ in await stopped.wait(); return true }
        let first = try await openRestore(h, devices, router, revision: 2, attempt: UUID().uuidString)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3))
        try await waitUntil("closed") { await MainActor.run { router.presentedPlayer == nil && devices.joining == nil } }
        devices.detach(first)
        // The second goes away before its player opens, which has nothing to give back.
        devices.yielded = ("next", false)
        let second = UUID().uuidString, third = UUID().uuidString
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(4, commands: restore(second)))
        try await waitUntil("second waits") { await MainActor.run { devices.joining?.id == second } }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(5, commands: restore(third)))
        try await waitUntil("third waits") { await MainActor.run { devices.joining?.id == third } }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(router.presentedPlayer, "the first still has its stream")
        await stopped.open()
        try await waitUntil("third opens") { await MainActor.run { router.presentedPlayer?.remoteStart?.attemptId == third } }
    }

    /// Nobody answered the stop. The server says whether the next start gets a
    /// stream, and the source must not play before it is sure of its own.
    @MainActor func testAStopWithoutAnAnswerNeitherBlocksTheNextStartNorIsForgotten() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        let never = StubURLProtocol.Gate()
        addTeardownBlock { await never.open() }
        let first = try await openRestore(h, devices, router, revision: 2, attempt: UUID().uuidString)
        devices.waitForRelease = { model in
            if model === first { await never.wait() }
            return true
        }
        devices.longestRelease = .milliseconds(500)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3))
        try await waitUntil("closed") { await MainActor.run { router.presentedPlayer == nil && devices.joining == nil } }
        devices.detach(first)
        let second = try await openRestore(h, devices, router, revision: 4, attempt: UUID().uuidString)
        XCTAssertNil(devices.failure)
        second.error = "no stream"
        devices.playerChanged(second)
        XCTAssertNil(router.presentedPlayer)
        XCTAssertNotNil(devices.failure, "the viewer sees why it closed")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(try remoteResults(h), [])
    }

    /// A page that will not go away keeps the next player from opening. That
    /// failure has to wait for the stream of the one before, too.
    @MainActor func testAStartThatCannotOpenFailsOnlyOnceTheEarlierStreamIsFree() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        let stopped = StubURLProtocol.Gate()
        devices.waitForRelease = { _ in await stopped.wait(); return true }
        let first = try await openRestore(h, devices, router, revision: 2, attempt: UUID().uuidString)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3))
        try await waitUntil("closed") { await MainActor.run { router.presentedPlayer == nil && devices.joining == nil } }
        devices.detach(first)
        devices.screen.isCovered = { _, _ in true }
        devices.yielded = ("next", false)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(4, commands: restore(UUID().uuidString)))
        try await waitUntil("tries") { await MainActor.run { devices.joining != nil } }
        try await waitUntil("gives up") { await MainActor.run { devices.joining == nil } }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try remoteResults(h), [], "the source would start beside it")
        await stopped.open()
        try await waitUntil("failed") { (try? self.remoteResults(h).first) == "failed" }
    }

    /// The app left the screen while a start loaded, and comes back to the same
    /// command. It no longer knows that it accepted it.
    @MainActor func testAStartSeenAgainAfterLeavingFailsOnlyOnceItsStreamIsFree() async throws {
        let h = try await makeHarness()
        let router = AppRouter(), devices = SiloRemoteDevices(client: h.api)
        router.authState = .authenticated
        #if os(iOS)
        devices.sceneIsActive = true
        #endif
        devices.screen = SiloRemoteScreen(isCovered: { _, _ in false }, uncover: { _ in })
        let stopped = StubURLProtocol.Gate()
        devices.waitForRelease = { _ in await stopped.wait(); return true }
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        for path in [Self.remoteSync, Self.remoteResponses] { h.stub.reply(path: path, 200, remoteSnapshot(1)) }
        func show() -> Task<Void, Never> { Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) } }
        var run = show()
        addTeardownBlock { await devices.end() }
        try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
        let model = try await openRestore(h, devices, router, revision: 2, attempt: UUID().uuidString)
        run.cancel()
        try await waitUntil("left") { await MainActor.run { devices.snapshot == nil && router.presentedPlayer == nil } }
        devices.detach(model)
        run = show()
        try await waitUntil("sees it again") { await MainActor.run { devices.snapshot?.commands.isEmpty == false } }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(try remoteResults(h), [], "the source would start beside it")
        await stopped.open()
        try await waitUntil("failed") { (try? self.remoteResults(h).first) == "failed" }
        run.cancel()
    }

    /// Runs Remote the way the app does, as its scene changes.
    @MainActor private final class RemoteScene {
        let devices: SiloRemoteDevices, router: AppRouter
        private var run: Task<Void, Never>?
        private var activity: ContentView.RemoteActivity?
        private var phase = ScenePhase.background, isReturning = false, pictureInPicture = false

        init(_ devices: SiloRemoteDevices, _ router: AppRouter) {
            self.devices = devices
            self.router = router
        }

        func enter(_ phase: ScenePhase, pictureInPicture: Bool = false) {
            #if os(iOS)
            devices.sceneIsActive = phase == .active
            if phase == .background { devices.enteredBackground() }
            #endif
            if phase != .inactive { isReturning = phase == .background }
            self.phase = phase
            self.pictureInPicture = pictureInPicture
            update()
        }

        /// SwiftUI looks again after every change of what it has read.
        private func update() {
            let profile = ContentView.ConfigurationKey(signedIn: true, server: "server", profile: "one", generation: 1, switching: false)
            let new = withObservationTracking {
                ContentView.RemoteActivity(profile: profile, phase: phase, isReturning: isReturning,
                                           hasPlayer: devices.staysInactive(router), showingSplash: false,
                                           pictureInPicture: pictureInPicture)
            } onChange: { [weak self] in
                Task { @MainActor in self?.update() }
            }
            guard new != activity else { return }
            activity = new
            run?.cancel()
            run = new.enabled ? Task { [devices, router] in
                await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {})
            } : nil
        }
    }

    @MainActor private func openScene(_ h: Harness, _ roster: String,
                                      prepare: (SiloRemoteDevices) -> Void = { _ in }) async throws -> (SiloRemoteDevices, RemoteScene) {
        let router = AppRouter(), devices = SiloRemoteDevices(client: h.api)
        prepare(devices)
        router.authState = .authenticated
        devices.screen = SiloRemoteScreen(isCovered: { _, _ in false }, uncover: { _ in })
        h.stub.reply(path: Self.capabilities, 200, Self.remoteCapabilities)
        for path in [Self.remoteOperations, Self.remoteResponses] { h.stub.reply(path: path, 200, roster) }
        holdPolls(h, roster)
        let scene = RemoteScene(devices, router)
        addTeardownBlock { @MainActor in
            scene.enter(.background)
            await devices.end()
        }
        scene.enter(.active)
        try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
        return (devices, scene)
    }

    /// Opens `model` on the screen of `scene`, which closes as its stop goes out.
    @MainActor private func openPlayer(_ model: PlayerViewModel, in scene: RemoteScene) {
        scene.router.presentedPlayer = AppRouter.PlayerPresentation(
            contentId: "title", fileId: 42, audioTrackIndex: nil, subtitleTrackIndex: nil, startFromBeginning: false,
            resumePosition: nil, prefersLastUsedVersion: false, returnToContentId: nil, detailPresentationID: nil,
            posterURL: nil, backdropURL: nil)
        scene.devices.attach(model, start: nil)
        scene.devices.confirmStop = { [devices = scene.devices, router = scene.router] model, _ in
            router.presentedPlayer = nil
            devices.detach(model)
            try? await Task.sleep(for: .milliseconds(300))
            return true
        }
    }

    private func leave(_ action: String, for operation: String) -> String {
        """
        {"id":"\(action)","action":"\(action)","operation_id":"next","operation_action":"\(operation)",
         "content_id":"title","file_id":"42","session_id":"\(session)","position":50}
        """
    }

    /// Control Center lies over the app, and the film plays on. What is pressed
    /// there is for the group.
    @MainActor func testAPauseUnderControlCenterGoesToTheGroup() async throws {
        let h = try await makeHarness(), model = PlayerViewModel()
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        let (devices, scene) = try await openScene(h, groupRoster(1))
        openPlayer(model, in: scene)
        model.isPlaying = true
        func asked() -> Int { h.stub.requests.filter { $0.path == Self.capabilities }.count }
        XCTAssertEqual(asked(), 1)

        scene.enter(.inactive)
        try await Task.sleep(for: .milliseconds(300))
        try model.applySiloControlCommand(.init(name: .pause))
        try await waitUntil("the group hears of it") {
            (try? h.stub.requests.last { $0.path == Self.remoteOperations }.map { try self.body($0)["action"] as? String }) == "pause"
        }
        XCTAssertTrue(model.isPlaying, "it pauses with the others")
        for phase in [ScenePhase.active, .inactive, .active] { scene.enter(phase) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(asked(), 1, "still the same session")

        scene.enter(.background)
        try await waitUntil("it ends") { await MainActor.run { devices.snapshot == nil } }
        scene.enter(.inactive)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(devices.snapshot, "not back yet")
        scene.enter(.active)
        try await waitUntil("back") { await MainActor.run { devices.snapshot != nil } }
        XCTAssertEqual(asked(), 2)
    }

    #if os(tvOS)
    /// The screen saver makes the app inactive too, and nothing should start
    /// under it.
    @MainActor func testAnIdleTVLeavesAsItBecomesInactive() async throws {
        let h = try await makeHarness()
        let (devices, scene) = try await openScene(h, remoteSnapshot(1))
        scene.enter(.inactive)
        try await waitUntil("left") { await MainActor.run { devices.snapshot == nil } }
        scene.enter(.active)
        try await waitUntil("back") { await MainActor.run { devices.snapshot != nil } }
    }

    /// Its player closes for others under the screen saver. The server has to
    /// hear of that, and may send the next episode or bring the film back.
    @MainActor func testAnInactiveTVStaysUntilNothingIsExpectedOfIt() async throws {
        for (action, operation) in [("yield", "next"), ("yield", "move"), ("stop", "stop_all")] {
            let h = try await makeHarness(), model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            try bindRemoteSession(to: model)
            let (devices, scene) = try await openScene(h, groupRoster(1))
            openPlayer(model, in: scene)
            scene.enter(.inactive)
            let back = restore(session)
            h.stub.reply(path: Self.remoteResponses, live(groupRoster(3, own: "", commands: operation == "next" ? back : "")))
            h.stub.reply(path: Self.remoteSync, live(groupRoster(2, commands: leave(action, for: operation))))
            try await waitUntil("closed") { (try? self.remoteResults(h)) == ["ended"] }
            if action == "stop" {
                try await waitUntil("nothing left to do") { await MainActor.run { devices.snapshot == nil } }
                continue
            }
            if operation == "move" {
                try await Task.sleep(for: .milliseconds(500))
                XCTAssertNotNil(devices.snapshot, "the other screen may not start")
                h.stub.reply(path: Self.remoteSync, live(groupRoster(4, own: "", commands: back)))
            }
            try await waitUntil("plays again") { await MainActor.run { scene.router.presentedPlayer?.remoteStart != nil } }
        }
    }
    #endif

    #if os(iOS)
    /// Next on the TV closes the film under Control Center as well. The next
    /// episode waits for the viewer and then plays along, wherever the others
    /// are by then.
    @MainActor func testTheNextEpisodeWaitsUnderControlCenter() async throws {
        for pauses in [false, true] {
            let h = try await makeHarness(), model = PlayerViewModel(), next = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup(); next.cleanup() }
            try bindRemoteSession(to: model)
            try await loadPicture(in: next)
            next.aetherPlaybackController.pause()
            let (devices, scene) = try await openScene(h, groupRoster(1))
            openPlayer(model, in: scene)
            scene.enter(.inactive)
            // The TV shows the next episode after 2.5 seconds.
            let line = Date().addingTimeInterval(4.5)
            func say(_ revision: Int, paused: Bool = false, commands: String = "") -> APIv2TestStub.Reply {
                live(groupRoster(revision, own: "", paused: paused, position: paused ? "1.5" : "LINE", commands: commands), since: line)
            }
            h.stub.reply(path: Self.remoteResponses, say(3, commands: restore(session)))
            h.stub.reply(path: Self.remoteSync, live(groupRoster(2, commands: leave("yield", for: "next"))))
            try await waitUntil("closed") { (try? self.remoteResults(h)) == ["ended"] }
            h.stub.reply(path: Self.remoteResponses, say(6, paused: pauses))
            h.stub.reply(path: Self.remoteSync, say(4, commands: restore(session)))
            try await Task.sleep(for: .seconds(pauses ? 1 : 5))
            if pauses {
                h.stub.reply(path: Self.remoteSync, say(5, paused: true, commands: restore(session)))
                try await waitUntil("the TV pauses") { await MainActor.run { devices.snapshot?.revision == 5 } }
            }
            XCTAssertEqual(try remoteResults(h), ["ended"])
            XCTAssertNil(scene.router.presentedPlayer, "nothing starts by itself")

            scene.enter(.active)
            try await waitUntil("opens") { await MainActor.run { scene.router.presentedPlayer?.remoteStart != nil } }
            devices.attach(next, start: scene.router.presentedPlayer?.remoteStart)
            devices.playerChanged(next)
            try await waitUntil("started", timeout: .seconds(4)) { (try? self.remoteResults(h)) == ["ended", "started"] }
            if pauses {
                try await waitUntil("on their frame") { await MainActor.run { abs((next.remoteReading?.position ?? 0) - 1.5) < 0.2 } }
                XCTAssertFalse(next.isPlaying)
            } else {
                try await waitUntil("plays") { await MainActor.run { next.remoteReading?.isRolling == true } }
                XCTAssertEqual(try XCTUnwrap(next.remoteReading?.position), 2 + Date().timeIntervalSince(line), accuracy: 0.15)
            }
        }
    }

    /// However else that wait ends, the server hears it once at the most, and
    /// in time to go on without this phone.
    @MainActor func testEveryOtherWayOutOfThatWait() async throws {
        enum End: CaseIterable { case tooLate, tooLong, background, pictureInPicture, takenBack, nextAgain }
        for end in End.allCases {
            let h = try await makeHarness()
            let (devices, scene) = try await openScene(h, groupRoster(1, own: ""))
            devices.yielded = ("next", false)
            scene.enter(.inactive)
            let again = UUID().uuidString
            var command = restore(session)
            if end == .tooLong { devices.longestAbsence = .seconds(1.5) }
            let deadline = Date().addingTimeInterval(22)
            if end == .tooLate {
                command = command.replacingOccurrences(
                    of: #""position":"#, with: #""expires_at_ms":\#(Int(deadline.timeIntervalSince1970 * 1_000)),"position":"#)
            }
            h.stub.reply(path: Self.remoteResponses, live(groupRoster(9, own: "")))
            h.stub.reply(path: Self.remoteSync, live(groupRoster(2, own: "", commands: command)))
            try await waitUntil("comes") { await MainActor.run { devices.snapshot?.commands.isEmpty == false } }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(try remoteResults(h), [], "\(end)")
            var answers: [String] = []
            switch end {
            case .tooLate, .tooLong:
                // Both after about two seconds, with 20 to spare.
                try await waitUntil("gives up", timeout: .seconds(4)) { (try? self.remoteResults(h)) == ["failed"] }
                answers = ["failed"]
            case .background:
                scene.enter(.background)
                try await waitUntil("ends") { await MainActor.run { devices.snapshot == nil } }
            case .pictureInPicture:
                scene.enter(.background, pictureInPicture: true)
                try await waitUntil("refused at once") { (try? self.remoteResults(h)) == ["failed"] }
                answers = ["failed"]
            case .takenBack:
                h.stub.reply(path: Self.remoteSync, live(groupRoster(3, own: "")))
                try await waitUntil("gone") { await MainActor.run { devices.snapshot?.revision == 3 } }
            case .nextAgain:
                h.stub.reply(path: Self.remoteSync, live(groupRoster(3, own: "", commands: restore(again))))
                try await waitUntil("replaced") { await MainActor.run { devices.snapshot?.revision == 3 } }
            }
            scene.enter(.active)
            if end == .nextAgain {
                try await waitUntil("opens") { await MainActor.run { scene.router.presentedPlayer != nil } }
                XCTAssertEqual(scene.router.presentedPlayer?.remoteStart?.attemptId, again)
            } else {
                try await Task.sleep(for: .milliseconds(700))
                XCTAssertNil(scene.router.presentedPlayer, "\(end)")
            }
            let sent = try remoteResults(h)
            if end == .background {
                // Its session ended with the wait. The next one refuses.
                XCTAssertEqual(sent.last, "failed")
            } else {
                XCTAssertEqual(sent, answers, "\(end)")
            }
        }
    }

    /// The TV stops while the phone waits. The next episode then begins where
    /// the command says, not where the group would be by now.
    @MainActor func testAPhoneThatIsLeftAloneMeanwhileStartsFromTheBeginning() async throws {
        for stays in [true, false] {
            let h = try await makeHarness()
            let (devices, scene) = try await openScene(h, groupRoster(1, own: ""))
            devices.yielded = ("next", false)
            scene.enter(.inactive)
            let line = Date()
            h.stub.reply(path: Self.remoteSync, live(groupRoster(2, own: "", position: "LINE", commands: restore(session, position: 2)), since: line))
            try await waitUntil("comes") { await MainActor.run { devices.snapshot?.commands.isEmpty == false } }
            try await Task.sleep(for: .seconds(1))
            if !stays {
                let gone = groupRoster(3, own: "", commands: restore(session, position: 2))
                    .replacingOccurrences(of: #""session_id":"tv","content_id":"title""#, with: #""session_id":"tv","content_id":"other""#)
                h.stub.reply(path: Self.remoteSync, live(gone))
                try await waitUntil("the TV stops") { await MainActor.run { devices.snapshot?.revision == 3 } }
            }
            scene.enter(.active)
            try await waitUntil("opens") { await MainActor.run { scene.router.presentedPlayer != nil } }
            let player = try XCTUnwrap(scene.router.presentedPlayer)
            XCTAssertEqual(player.remoteStart?.paused, stays, "nobody would start it")
            XCTAssertEqual(player.remoteStart?.aim != nil, stays)
            XCTAssertEqual(player.resumePosition, 2)
            if let aim = player.remoteStart?.aim { XCTAssertGreaterThan(aim.position(bitrate: nil, at: SiloRemoteClock.now), 3) }
        }
    }

    /// An invitation waits as well, for as long as someone could still answer.
    @MainActor func testAnInvitationShowsOnceTheViewerIsBack() async throws {
        for comesBack in [true, false] {
            let h = try await makeHarness()
            let (devices, scene) = try await openScene(h, remoteSnapshot(1))
            scene.enter(.inactive)
            let deadline = Date().addingTimeInterval(22)
            h.stub.reply(path: Self.remoteResponses, live(remoteSnapshot(3)))
            h.stub.reply(path: Self.remoteSync, live(remoteSnapshot(2, commands: """
            {"id":"offer","action":"offer","operation_id":"op","operation_action":"add","content_id":"title","file_id":"42",
             "position":0,"expires_at_ms":\(Int(deadline.timeIntervalSince1970 * 1_000))}
            """)))
            try await waitUntil("comes") { await MainActor.run { devices.snapshot?.commands.isEmpty == false } }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNil(devices.invite)
            XCTAssertEqual(try remoteResults(h), [])
            if comesBack {
                scene.enter(.active)
                try await waitUntil("asks") { await MainActor.run { devices.invite != nil } }
                XCTAssertEqual(try remoteResults(h), [])
                devices.answer(try XCTUnwrap(devices.invite), .decline)
                try await waitUntil("declined") { (try? self.remoteResults(h)) == ["declined"] }
            } else {
                try await waitUntil("nobody answered", timeout: .seconds(4)) { (try? self.remoteResults(h)) == ["failed"] }
            }
        }
    }

    /// "Always" and "Never" hold for the device that asked, "Allow this time"
    /// for nothing after it. The next launch of the app still knows.
    @MainActor func testAPhoneAsksUntilItsViewerDecidesForGood() async throws {
        let h = try await makeHarness(), suite = "remote-permissions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (devices, _) = try await openScene(h, remoteSnapshot(1)) { $0.savedPermissions.defaults = defaults }
        var revision = 1
        /// - Parameter reply: What the viewer taps, or nil if nobody may be asked.
        func offer(from device: String, _ reply: SiloRemoteAnswer?) async throws -> String? {
            revision += 2
            let id = "offer\(revision)", answered = try remoteResults(h).count
            h.stub.reply(path: Self.remoteResponses, live(remoteSnapshot(revision + 1)))
            h.stub.reply(path: Self.remoteSync, live(remoteSnapshot(revision, commands: """
            {"id":"\(id)","action":"offer","operation_id":"\(id)","operation_action":"launch","content_id":"title","file_id":"42",
             "position":0,"requested_by":"\(device)","requested_by_name":"Tablet \(device)"}
            """)))
            if let reply {
                try await waitUntil("asks \(id)") { await MainActor.run { devices.invite?.id == id } }
                devices.answer(try XCTUnwrap(devices.invite), reply)
            }
            try await waitUntil("answers \(id)") { (try? self.remoteResults(h).count) == answered + 1 }
            holdPolls(h, remoteSnapshot(revision + 1))
            try await waitUntil("done \(id)") { await MainActor.run { devices.snapshot?.commands.isEmpty == true } }
            return try remoteResults(h).last
        }
        let results = [
            try await offer(from: "a", .once), try await offer(from: "a", .always), try await offer(from: "a", nil),
            try await offer(from: "b", .never), try await offer(from: "b", nil),
        ]
        XCTAssertEqual(results, ["ready", "ready", "ready", "declined", "declined"])
        XCTAssertEqual(devices.permissions, [.init(id: "a", name: "Tablet a", allowed: true),
                                             .init(id: "b", name: "Tablet b", allowed: false)])

        let next = try await openScene(h, remoteSnapshot(1)) { $0.savedPermissions.defaults = defaults }.0
        XCTAssertEqual(next.permissions, devices.permissions)
        next.askAgain(try XCTUnwrap(next.permissions.first))
        XCTAssertEqual(next.permissions.map(\.id), ["b"])
        XCTAssertEqual(SiloRemotePermissions(defaults: defaults).load(for: "another profile"), [])
    }

    /// The film page can start its title on a phone that only has the app open.
    @MainActor func testATitleStartsOnAPhoneThatOnlyHasTheAppOpen() async throws {
        func roster(_ revision: Int, plays: Bool = false, operations: String = "") -> String {
            let playing = plays ? #","session_id":"there","content_id":"movie","file_id":"12""# : ""
            return """
            {"self_id":"a","revision":\(revision),"server_ms":100,"groups":[],"commands":[],"operations":[\(operations)],
             "devices":[{"id":"a","name":"This device","platform":"ios"},{"id":"tv","name":"Den","platform":"tvos"},
             {"id":"tab","name":"Tablet","platform":"android"\(playing)}]}
            """
        }
        let title = SiloControlPlaybackRequest(contentId: "movie", fileId: 12, audioTrackIndex: 1, subtitleTrackIndex: -1,
                                               startFromBeginning: false, resumePosition: 61.5)
        enum Leaves { case never, untilTheAnswer, untilTheSystemStopsIt }
        for (reason, leaves) in [(nil, .never), ("declined", .never), ("timeout", .never), ("declined", .untilTheAnswer),
                                 ("declined", .untilTheSystemStopsIt),
                                 ("lost", .untilTheSystemStopsIt)] as [(String?, Leaves)] {
            let h = try await makeHarness()
            let (devices, scene) = try await openScene(h, roster(1)) {
                if leaves == .untilTheSystemStopsIt { $0.longestLinger = .milliseconds(200) }
            }
            var opened: [String] = []
            devices.openPicker = { opened.append($0) }
            XCTAssertEqual(devices.launchTargets.map(\.id), ["tab"], "neither this phone nor a TV")
            devices.launch(title, on: try XCTUnwrap(devices.launchTargets.first))
            XCTAssertEqual(devices.rootStatus, .asking("Tablet"))
            try await waitUntil("sent") { h.stub.requests.contains { $0.path == Self.remoteOperations } }
            let sent = try body(h.stub.requests.last { $0.path == Self.remoteOperations })
            XCTAssertEqual(sent["action"] as? String, "launch")
            XCTAssertEqual(sent["target_ids"] as? [String], ["tab"])
            XCTAssertEqual(sent["content_id"] as? String, "movie")
            XCTAssertEqual(sent["file_id"] as? String, "12")
            XCTAssertEqual(sent["position"] as? Double, 61.5)
            XCTAssertEqual(sent["audio_track_id"] as? String, "file:12:audio:1")
            XCTAssertEqual(sent["subtitles_off"] as? Bool, true)
            XCTAssertNil(sent["subtitle_track_id"])
            XCTAssertNil(sent["source_id"])
            let id = try XCTUnwrap(sent["id"] as? String)
            let status = reason.map { #""failed","reason":"\#($0)","skipped":["Tablet"]"# } ?? #""completed""#
            // The phone is locked before the answer comes, and opened after.
            if leaves != .never { scene.enter(.background) }
            if leaves == .untilTheSystemStopsIt {
                try await waitUntil("stopped", timeout: .seconds(15)) { await MainActor.run { devices.snapshot == nil } }
            }
            // A lost request never reached the server, which has nothing to say about it.
            let operations = reason == "lost" ? "" : #"{"id":"\#(id)","action":"launch","status":\#(status)}"#
            holdPolls(h, roster(2, plays: reason == nil, operations: operations))
            if leaves != .untilTheSystemStopsIt {
                try await waitUntil("ends", timeout: .seconds(15)) { await MainActor.run { devices.rootStatus != .asking("Tablet") } }
            }
            if leaves != .never {
                XCTAssertNil(devices.failure, "nobody would see it")
                // A glance on the way through the app switcher is no reading.
                for _ in 0..<2 {
                    scene.enter(.active)
                    try await waitUntil("told on return", timeout: .seconds(15)) { await MainActor.run { devices.failure != nil } }
                    scene.enter(.background)
                    try await waitUntil("left", timeout: .seconds(15)) { await MainActor.run { devices.failure == nil } }
                }
                scene.enter(.active)
                try await waitUntil("told again", timeout: .seconds(15)) { await MainActor.run { devices.failure != nil } }
            }
            XCTAssertEqual(opened, reason == nil ? ["there"] : [])
            XCTAssertEqual(devices.failure?.message, reason.map {
                SiloRemoteDevices.message(for: $0 == "declined" ? .declined : .didNotStart, ["Tablet"])
            })
        }
    }

    /// The group refuses a Pause from Control Center. The viewer hears of it
    /// back in the app, unless they have pressed something else since.
    @MainActor func testARefusedPauseIsToldOnceTheViewerIsBack() async throws {
        for pressesAgain in [false, true] {
            let h = try await makeHarness(), model = PlayerViewModel()
            addTeardownBlock { @MainActor in model.cleanup() }
            try bindRemoteSession(to: model)
            let (devices, scene) = try await openScene(h, groupRoster(1))
            openPlayer(model, in: scene)
            model.isPlaying = true
            scene.enter(.inactive)
            h.stub.reply(path: Self.remoteOperations, 409, "{}")
            try model.applySiloControlCommand(.init(name: .pause))
            XCTAssertNotNil(devices.transport)
            try await waitUntil("refused") { await MainActor.run { devices.transport == nil } }
            XCTAssertNil(model.activeNotice, "nobody would read it")
            if pressesAgain {
                h.stub.reply(path: Self.remoteOperations, 200, groupRoster(1))
                try model.applySiloControlCommand(.init(name: .pause))
            }
            scene.enter(.active)
            XCTAssertEqual(model.activeNotice != nil, !pressesAgain)
        }
    }

    /// Under Control Center nobody can answer an invitation or read a message,
    /// and a change of rooms goes on.
    @MainActor func testUnderControlCenterThePhoneTakesNothingAndLosesNothing() async throws {
        let h = try await makeHarness()
        let (devices, scene) = try await openScene(h, remoteSnapshot(1))
        devices.toggle("a")
        let add = try XCTUnwrap(devices.rooms.changes.first?.key)
        scene.enter(.inactive)
        XCTAssertEqual(devices.rooms.changes.keys.first, add)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: """
        {"id":"offer","action":"offer","operation_id":"\(add)","operation_action":"add","content_id":"title","file_id":"42","position":0}
        """, operations: #"{"id":"\#(add)","action":"add","status":"pending"}"#))
        try await waitUntil("comes") { await MainActor.run { devices.snapshot?.revision == 2 } }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3, operations: """
        {"id":"\(add)","action":"add","status":"failed","reason":"timeout","skipped":["This device"]}
        """))
        try await waitUntil("over") { await MainActor.run { devices.rooms.changes.isEmpty } }
        XCTAssertNil(devices.invite)
        XCTAssertEqual(try remoteResults(h), [])
        XCTAssertNil(devices.failure, "nobody would read it")
        scene.enter(.active)
        try await waitUntil("says why") { await MainActor.run { devices.failure?.message.contains("This device") == true } }
    }

    /// Remote Control offers Play on only while something plays, and needs to
    /// know that before the picker has chosen one of several.
    @MainActor func testEveryPlaybackIsListedBeforeThePickerOpens() async throws {
        let h = try await makeHarness()
        func snapshot(_ revision: Int, _ rooms: String) -> String {
            #"{"self_id":"a","revision":\#(revision),"server_ms":100,"groups":[],"commands":[],"operations":[],"devices":[{"id":"a","name":"iPhone","platform":"ios"},\#(rooms)]}"#
        }
        func tv(_ id: String, plays: Bool) -> String {
            #"{"id":"\#(id)","name":"\#(id)","platform":"tvos""# + (plays ? #","session_id":"\#(id)-1","content_id":"\#(id)-title","file_id":"1"}"# : "}")
        }
        let devices = try await startRemote(h, snapshot(1, tv("den", plays: true) + "," + tv("bed", plays: true)))
        XCTAssertNil(devices.source, "neither has been chosen")
        XCTAssertEqual(devices.activeSources.map(devices.roomNames(for:)), ["den", "bed"])
        h.stub.reply(path: Self.remoteSync, 200, snapshot(2, tv("den", plays: false) + "," + tv("bed", plays: false)))
        try await waitUntil("nothing plays") { await MainActor.run { !devices.hasActivePlayback } }
        XCTAssertTrue(devices.isAvailable, "the TVs are still there")
    }

    /// All screens play the same version, so the viewer has to pick another one.
    @MainActor func testATVThatCannotPlayTheVersionIsNamed() async throws {
        let h = try await makeHarness()
        let router = AppRouter(), devices = SiloRemoteDevices(client: h.api)
        router.authState = .authenticated
        devices.sceneIsActive = true
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        for path in [Self.remoteSync, Self.remoteOperations, Self.remoteResponses] { h.stub.reply(path: path, 200, remoteSnapshot(1)) }
        let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        defer { run.cancel() }
        addTeardownBlock { await devices.end() }
        try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
        devices.toggle("a")
        let add = try XCTUnwrap(devices.rooms.changes.first?.key)
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, operations: """
        {"id":"\(add)","action":"add","status":"failed","reason":"version_unsupported","skipped":["This device"]}
        """))
        try await waitUntil("says why") { await MainActor.run { devices.failure != nil } }
        XCTAssertEqual(devices.rooms.problems, ["a": .unsupported])
        XCTAssertEqual(devices.failure?.message, AppLanguage.string(.remoteDevicesUnsupported("This device")))
        XCTAssertEqual(devices.roomsOn, ["tv"], "the first TV plays on")
    }

    /// Added in its own picker and locked before it could start. Sound must not
    /// come from a pocket, and the viewer hears why once they look again.
    @MainActor func testALockedPhoneDoesNotStartAndSaysSoLater() async throws {
        let h = try await makeHarness()
        let router = AppRouter(), devices = SiloRemoteDevices(client: h.api)
        router.authState = .authenticated
        devices.sceneIsActive = true
        devices.screen = SiloRemoteScreen(isCovered: { _, _ in false }, uncover: { _ in })
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        for path in [Self.remoteSync, Self.remoteOperations, Self.remoteResponses] { h.stub.reply(path: path, 200, remoteSnapshot(1)) }
        func show() -> Task<Void, Never> { Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) } }
        var run = show()
        addTeardownBlock { await devices.end() }
        try await waitUntil("first snapshot") { await MainActor.run { devices.snapshot != nil } }
        devices.toggle("a")
        let add = try XCTUnwrap(devices.rooms.changes.first?.key)
        func command(_ action: String) -> String {
            """
            {"id":"\(action)","action":"\(action)","operation_id":"\(add)","operation_action":"add","content_id":"title",
             "file_id":"42","playback_attempt_id":"\(session)","position":0,"paused":true}
            """
        }
        let pending = #"{"id":"\#(add)","action":"add","status":"pending"}"#
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: command("offer"), operations: pending))
        try await waitUntil("accepted") { (try? self.remoteResults(h)) == ["ready"] }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(3, commands: command("start"), operations: pending))
        try await waitUntil("player opens") { await MainActor.run { router.presentedPlayer != nil } }

        devices.sceneIsActive = false
        run.cancel()
        devices.enteredBackground()
        XCTAssertNil(router.presentedPlayer)
        try await waitUntil("the others hear of it") { (try? self.remoteResults(h).last) == "failed" }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(4, operations: """
        {"id":"\(add)","action":"add","status":"failed","reason":"failed","skipped":["This device"]}
        """))
        try await waitUntil("rests") { await MainActor.run { devices.snapshot == nil } }

        devices.sceneIsActive = true
        run = show()
        try await waitUntil("says why") { await MainActor.run { devices.failure?.message.contains("This device") == true } }
        XCTAssertEqual(devices.rooms.problems, ["a": .didNotStart])
        XCTAssertEqual(devices.roomsOn, ["tv"])
        // The app switcher shows the app for a moment only.
        run.cancel()
        try await waitUntil("gone again") { await MainActor.run { devices.snapshot == nil && devices.failure == nil } }
        run = show()
        try await waitUntil("says it again") { await MainActor.run { devices.failure?.message.contains("This device") == true } }
        run.cancel()
    }
    #endif

    @MainActor func testAStartThatHangsFailsBeforeTheServerGivesUp() async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        let command = """
        {"id":"start","action":"restore","operation_id":"move","operation_action":"move","content_id":"title",
         "file_id":"42","playback_attempt_id":"\(session)","position":0,"expires_at_ms":8100}
        """
        let devices = try await startRemote(h, remoteSnapshot(1), router: router)
        devices.yielded = ("move", false)
        // A page that opened once the player had closed gives way to it.
        var covered = true
        devices.screen = SiloRemoteScreen(isCovered: { _, _ in covered }, uncover: { _ in covered = false })
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: command))
        try await waitUntil("player opens") { await MainActor.run { router.presentedPlayer != nil } }
        // The server waits 8 seconds for this start.
        try await waitUntil("failure reported early", timeout: .seconds(5)) { (try? self.remoteResults(h))?.first == "failed" }
        XCTAssertNil(router.presentedPlayer)
        XCTAssertNotNil(devices.failure, "here as well")
    }

    #if os(tvOS)
    @Observable @MainActor final class DevicesPage {
        var showsPicker = false
    }

    private struct DevicesPageView: View {
        let page: DevicesPage
        let devices: SiloRemoteDevices
        @FocusState private var focused: Int?

        var body: some View {
            VStack {
                Button("Info") {}.focused($focused, equals: 0)
                Button {} label: { Text("Devices").frame(width: 700) }.focused($focused, equals: 1)
            }
            .defaultFocus($focused, 1)
            .tvFocusCover(isPresented: page.showsPicker) {
                SiloRemoteTVPicker(preferredSession: nil, devices: devices) { page.showsPicker = false }
            }
        }
    }

    /// Opens the picker from the second button of a page, and returns the
    /// frame of that button.
    @MainActor private func openDevicesPicker(_ devices: SiloRemoteDevices, on page: DevicesPage) async throws -> CGRect {
        let previousKeyWindow = TVFocusSystemProbe.keyWindow
        let window = try makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: DevicesPageView(page: page, devices: devices))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            previousKeyWindow?.makeKeyAndVisible()
        }
        try await waitUntil("Devices has focus") {
            await MainActor.run { TVFocusSystemProbe.focusedItemFrame().map { $0.width >= 700 } == true }
        }
        let opener = try XCTUnwrap(TVFocusSystemProbe.focusedItemFrame())
        page.showsPicker = true
        try await waitUntil("picker has focus") {
            await MainActor.run { devices.showsPicker && TVFocusSystemProbe.focusedItemFrame().map { $0 != opener } == true }
        }
        return opener
    }

    /// The picker has no button for this. Its page has to take it down, and
    /// focus goes back to the row that opened it.
    @MainActor func testTheDevicesPickerClosesWhenRemoteGoesAway() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, groupRoster(1))
        let page = DevicesPage()
        let opener = try await openDevicesPicker(devices, on: page)

        devices.end()
        try await waitUntil("focus is back") { await MainActor.run { TVFocusSystemProbe.focusedItemFrame() == opener } }
        XCTAssertFalse(page.showsPicker)
    }

    /// Back goes to whatever has focus, so the picker needs something that has
    /// it when nothing plays.
    @MainActor func testTheDevicesPickerTakesFocusWithNothingPlaying() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, """
        {"self_id":"a","revision":1,"server_ms":100,"groups":[],"operations":[],"commands":[],
         "devices":[{"id":"a","name":"This device","platform":"tvos"}]}
        """)
        _ = try await openDevicesPicker(devices, on: DevicesPage())
        XCTAssertNil(devices.source)
    }

    @MainActor func testATVRefusesWhileAPageWouldHideThePlayer() async throws {
        let h = try await makeHarness()
        let devices = try await startRemote(h, remoteSnapshot(1))
        devices.screen.isCovered = { _, _ in true }
        h.stub.reply(path: Self.remoteSync, 200, remoteSnapshot(2, commands: """
        {"id":"offer","action":"offer","operation_id":"op","operation_action":"move","content_id":"title","file_id":"42"}
        """))
        try await waitUntil("offer answered") { h.stub.requests.contains { $0.path == Self.remoteResponses } }
        XCTAssertEqual(try remoteResults(h).first, "failed", "nobody said no")
    }
    #endif

    @MainActor func testGroupKeepsTheLastPlayIntentAndRestoresTheViewersSpeed() async throws {
        let h = try await makeHarness()
        let devices = SiloRemoteDevices(client: h.api)
        let suite = "RemoteSpeed.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = PlayerSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), scopeIdentifier: { nil })
        settings.setPlaybackSpeed(1.5)
        let model = PlayerViewModel(settings: settings)
        defer { model.cleanup() }
        try bindRemoteSession(to: model)
        model.isPlaying = true
        devices.attach(model, start: nil)
        let sync = "/api/v2/playback/remote/sync"
        let roster = """
        {"self_id":"a","revision":1,"server_ms":100,"devices":[{"id":"a","name":"TV","platform":"tvos",
         "session_id":"\(session)","group_id":"g","leader":true}],"groups":[],"operations":[],"commands":[]}
        """
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        h.stub.reply(path: sync, 200, roster)
        h.stub.reply(path: "/api/v2/playback/remote/operations", 200, roster)
        let run = Task { await devices.run(router: AppRouter(), audio: AudioPlaybackStore(), prepare: {}) }
        defer { run.cancel() }
        try await waitUntil("group attached") { await MainActor.run { devices.snapshot != nil } }
        XCTAssertEqual(model.effectivePlaybackSpeed, 1)
        model.beginHoldFastForward()
        XCTAssertFalse(model.isHoldFastForwarding)
        model.endHoldFastForward()
        model.setPlaybackSpeed(1.75)
        XCTAssertThrowsError(try model.applySiloControlCommand(.setPlaybackSpeed(1.75)))
        XCTAssertEqual(settings.playbackSpeed, 1.5)

        model.togglePlayPause()
        let pause = try XCTUnwrap(devices.transport?.request)
        XCTAssertEqual(pause.action, "pause")
        model.togglePlayPause()
        XCTAssertTrue(model.isPlaying)
        h.stub.reply(path: sync, 200, roster.replacingOccurrences(of: "\"revision\":1", with: "\"revision\":2")
            .replacingOccurrences(of: "\"operations\":[]", with: """
            "operations":[{"id":"\(pause.id)","action":"pause","status":"completed"}]
            """))
        try await waitUntil("second tap sent") { await MainActor.run { devices.transport?.request.id != pause.id } }
        XCTAssertEqual(devices.transport?.request.action, "play")
        run.cancel()
        await run.value
        XCTAssertEqual(model.effectivePlaybackSpeed, 1.5)
        try model.applySiloControlCommand(.setPlaybackSpeed(1.75))
        XCTAssertEqual(model.effectivePlaybackSpeed, 1.75)
    }

    /// The server moves a position on at normal speed. A room that joins would
    /// miss a faster screen by seconds.
    @MainActor func testAddingARoomPutsPlaybackAtNormalSpeedUntilItFails() async throws {
        let h = try await makeHarness()
        let suite = "RemoteSpeed.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = PlayerSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), scopeIdentifier: { nil })
        settings.setPlaybackSpeed(1.5)
        let model = PlayerViewModel(settings: settings)
        addTeardownBlock { @MainActor in model.cleanup() }
        try bindRemoteSession(to: model)
        func roster(_ revision: Int, _ operations: String = "") -> String {
            groupRoster(revision, own: "", lead: "").replacingOccurrences(of: #""operations":[]"#, with: #""operations":[\#(operations)]"#)
                .replacingOccurrences(of: #","session_id":"tv","content_id":"title","file_id":"42""#, with: "")
        }
        let devices = try await startRemote(h, roster(1))
        devices.attach(model, start: nil)
        devices.panel(UUID(), isVisible: true, session: session)
        XCTAssertEqual(model.effectivePlaybackSpeed, 1.5)
        devices.toggle("tv")
        XCTAssertEqual(model.effectivePlaybackSpeed, 1)
        let add = try XCTUnwrap(devices.rooms.changes.first?.key)
        h.stub.reply(path: Self.remoteSync, 200, roster(2, #"{"id":"\#(add)","action":"add","status":"failed","reason":"declined"}"#))
        try await waitUntil("declined") { await MainActor.run { devices.rooms.isSettled } }
        try await waitUntil("back to the viewer's speed") { await MainActor.run { model.effectivePlaybackSpeed == 1.5 } }
    }

    @MainActor func testGroupedScrubResumesOnlyWhenRequested() {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        var sent: [String] = []
        model.sendGroupTransport = { action, _ in sent.append(action); return true }
        for resume in [false, true] {
            model.isScrubbing = true
            model.scrubPreviewTime = 42
            model.endScrub(resumePlayback: resume)
        }
        XCTAssertEqual(sent, ["seek", "seek", "play"])
    }

    @MainActor func testRemoteOfferRequiresConsentAndNeverConfirmsBeforeFirstFrame() async throws {
        try await exerciseRemoteOffer(backgroundBeforeConsent: false)
    }

    #if os(iOS)
    @MainActor func testBackgroundPhoneCannotAcceptAnOutstandingInvitation() async throws {
        try await exerciseRemoteOffer(backgroundBeforeConsent: true)
    }
    #endif

    @MainActor private func exerciseRemoteOffer(backgroundBeforeConsent: Bool) async throws {
        let h = try await makeHarness()
        let router = AppRouter()
        router.authState = .authenticated
        let devices = SiloRemoteDevices(client: h.api)
        #if os(iOS)
        devices.sceneIsActive = true
        #endif
        // A sheet of the app's own is up; the accepted start has to close it.
        var covered = false
        devices.screen = SiloRemoteScreen(isCovered: { _, _ in covered }, uncover: { _ in covered = false })
        let offer = """
        {"self_id":"a","revision":1,"server_ms":100,"devices":[{"id":"a","name":"Bedroom","platform":"tvos"}],
         "groups":[],"operations":[],"commands":[{"id":"first","action":"offer","operation_id":"op",
         "operation_action":"move","source_name":"Living Room","content_id":"title","file_id":"42",
         "position":0,"paused":true,"subtitles_off":true}]}
        """
        let start = offer.replacingOccurrences(of: "\"revision\":1", with: "\"revision\":2")
            .replacingOccurrences(of: "\"id\":\"first\",\"action\":\"offer\"",
                                 with: "\"id\":\"second\",\"action\":\"start\",\"playback_attempt_id\":\"\(session)\"")
        let responses = "/api/v2/playback/remote/responses"
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, Self.remoteCapabilities)
        h.stub.reply(path: "/api/v2/playback/remote/sync", 200, offer)
        h.stub.reply(path: responses, 200, start)
        let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        defer { run.cancel() }
        #if os(iOS)
        try await waitUntil("phone invitation visible") { await MainActor.run { devices.invite != nil } }
        XCTAssertNil(router.presentedPlayer)
        XCTAssertFalse(h.stub.requests.contains { $0.path == responses })
        devices.sceneIsActive = !backgroundBeforeConsent
        covered = true
        devices.answer(try XCTUnwrap(devices.invite), .once)
        if backgroundBeforeConsent {
            try await waitUntil("phone replies to invitation") { h.stub.requests.contains { $0.path == responses } }
            let first = h.stub.requests.first { $0.path == responses }
            XCTAssertEqual(try body(first)["result"] as? String, "failed", "the viewer had said yes")
            XCTAssertNil(router.presentedPlayer)
            run.cancel()
            await run.value
            return
        }
        #endif
        try await waitUntil("accepted start reaches player") { await MainActor.run { router.presentedPlayer != nil } }
        let presentation = try XCTUnwrap(router.presentedPlayer)
        XCTAssertEqual(presentation.remoteStart?.attemptId, session)
        XCTAssertEqual(presentation.remoteStart?.paused, true)
        XCTAssertEqual(presentation.remoteStart?.subtitleIndex, -1)
        XCTAssertEqual(presentation.fileId, 42)
        XCTAssertTrue(presentation.pinsVersion)
        XCTAssertEqual(presentation.resumePosition, 0)
        XCTAssertEqual(devices.joining?.id, "second")
        let replies = h.stub.requests.filter { $0.path == responses }
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(try body(replies.first)["result"] as? String, "ready")
        run.cancel()
        await run.value
        XCTAssertNil(devices.snapshot)
    }

    @MainActor func testUnsupportedServerDoesNotRegisterAnOutput() async throws {
        let h = try await makeHarness()
        h.stub.reply(200, #"{"revision":"1","state":"available","allowed":true,"protocol_versions":[3],"features":[]}"#)
        let devices = SiloRemoteDevices(client: h.api)
        await devices.run(router: AppRouter(), audio: AudioPlaybackStore(), prepare: {})
        XCTAssertEqual(h.stub.requests.map(\.path), ["/api/v2/playback/capabilities"])
        XCTAssertNil(devices.snapshot)
    }
    #endif

    // MARK: Fences

    func testNonCanonicalSessionIDNeverLeavesTheDevice() async throws {
        let h = try await makeHarness()
        let sample = try PlaybackSequencedSample(sequence: 1, position: 0, isPaused: false)
        for bad in ["session-1", "../admin", "ABCDEF12-3456-4789-8ABC-DEF012345678"] {
            do {
                _ = try await h.api.updatePlaybackProgress(sessionID: bad, sample: sample,
                    installationID: installation, auth: h.auth)
                XCTFail("expected invalidSession for \(bad)")
            } catch PlaybackSequencedError.invalidSession {}
        }
        XCTAssertTrue(h.stub.requests.isEmpty)
    }

    func testMutationForAReplacedProfileIsNotSent() async throws {
        let h = try await makeHarness()
        await h.tokens.setProfileId("profile-two")
        do {
            _ = try await h.api.stopPlayback(sessionID: session, stopID: "44444444-4444-4444-8444-444444444444",
                finalSample: nil, installationID: installation, auth: h.auth)
            XCTFail("a stop captured for the old profile must not run for the new one")
        } catch HTTPError.authorityChanged {}
        XCTAssertTrue(h.stub.requests.isEmpty)
    }
}

private extension Array {
    var single: Element? { count == 1 ? first : nil }
}
