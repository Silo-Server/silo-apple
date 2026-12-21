import Foundation
import XCTest
@testable import Silo

/// The v2 playback session operations on the wire: the exact body each one
/// sends, the one success status each accepts, and how the receipts are
/// checked.
final class PlaybackSessionTransportTests: XCTestCase {
    private typealias Support = APIv2FixtureTestSupport

    private let installation = "11111111-1111-4111-8111-111111111111"
    private let session = "22222222-2222-4222-8222-222222222222"

    private struct Harness {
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

    private func terminalRouteEvent() -> PlaybackV3RouteEvent {
        PlaybackSessionBridge.terminalStartRouteEvent(
            playbackAttemptId: "apple:attempt", snapshot: ApplePlaybackV3Capabilities.snapshot(),
            terminal: PlaybackV3Terminal(reason: "no_route", message: "No route", retryable: false))
    }

    // MARK: Start and replan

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
        XCTAssertNil(sent["failure"], "an intent replan carries no failure block")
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
                _ = try await bridge.allocateStart(startRequest(), authority: authority, remote: true, api: h.api)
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
            XCTAssertEqual(h.stub.requests.count, responses.count)
        }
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
    @MainActor func testGroupKeepsTheLastPlayIntentAndRestoresTheViewersSpeed() async throws {
        let h = try await makeHarness()
        let devices = SiloRemoteDevices(client: h.api)
        let suite = "RemoteSpeed.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = PlayerSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), scopeIdentifier: { nil })
        settings.setPlaybackSpeed(1.5)
        let model = PlayerViewModel(settings: settings)
        defer { model.cleanup() }
        let version = try HTTPClient.makeJSONDecoder().decode(FileVersion.self, from: Data(#"{"file_id":42}"#.utf8))
        model.bindMarkerReconciliationForTesting(
            sessionId: session, detail: WatchDetail(
                contentId: "title", type: "movie", title: "Movie", year: nil, overview: nil,
                versions: [version], subtitles: nil, intro: nil, credits: nil, userData: nil,
                seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
                effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
                effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
            ), version: version
        )
        model.isPlaying = true
        devices.attach(model, start: nil)
        let sync = "/api/v2/playback/remote/sync"
        let roster = """
        {"self_id":"a","revision":1,"server_ms":100,"devices":[{"id":"a","name":"TV","platform":"tvos",
         "session_id":"\(session)","group_id":"g","leader":true}],"groups":[],"operations":[],"commands":[]}
        """
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, """
        {"revision":"1","state":"available","allowed":true,"protocol_versions":[3],
         "features":["remote_devices_v1","playback_move_v1","playback_group_v1"]}
        """)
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
        let pause = try XCTUnwrap(devices.pending)
        XCTAssertEqual(pause.action, "pause")
        model.togglePlayPause()
        XCTAssertTrue(model.isPlaying)
        h.stub.reply(path: sync, 200, roster.replacingOccurrences(of: "\"revision\":1", with: "\"revision\":2")
            .replacingOccurrences(of: "\"operations\":[]", with: """
            "operations":[{"id":"\(pause.id)","action":"pause","status":"completed"}]
            """))
        try await waitUntil("second tap sent") { await MainActor.run { devices.pending?.id != pause.id } }
        XCTAssertEqual(devices.pending?.action, "play")
        run.cancel()
        await run.value
        XCTAssertEqual(model.effectivePlaybackSpeed, 1.5)
        try model.applySiloControlCommand(.setPlaybackSpeed(1.75))
        XCTAssertEqual(model.effectivePlaybackSpeed, 1.75)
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
        let caps = """
        {"revision":"1","state":"available","allowed":true,"protocol_versions":[3],
         "features":["remote_devices_v1","playback_move_v1","playback_group_v1"]}
        """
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
        h.stub.reply(path: "/api/v2/playback/capabilities", 200, caps)
        h.stub.reply(path: "/api/v2/playback/remote/sync", 200, offer)
        h.stub.reply(path: responses, 200, start)
        let run = Task { await devices.run(router: router, audio: AudioPlaybackStore(), prepare: {}) }
        defer { run.cancel() }
        #if os(iOS)
        try await waitUntil("phone invitation visible") { await MainActor.run { devices.invite != nil } }
        XCTAssertNil(router.presentedPlayer)
        XCTAssertFalse(h.stub.requests.contains { $0.path == responses })
        devices.sceneIsActive = !backgroundBeforeConsent
        devices.answer(try XCTUnwrap(devices.invite), accept: true)
        if backgroundBeforeConsent {
            try await waitUntil("phone replies to invitation") { h.stub.requests.contains { $0.path == responses } }
            let first = h.stub.requests.first { $0.path == responses }
            XCTAssertEqual(try body(first)["result"] as? String, "declined")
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
