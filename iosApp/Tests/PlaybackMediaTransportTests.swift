import AVFoundation
import Foundation
import XCTest
@testable import Silo

/// The playback side of Direct connections that needs no engine: the
/// transport a request names, the plan bytes a response keeps, and the
/// loopback URLs a gateway plan may point the player at.
final class PlaybackMediaTransportTests: XCTestCase {
    private let token = "0123456789abcdef0123456789abcdef"

    // MARK: The request

    private func start(features: [String], estimate: Int? = 8_000) -> PlaybackV3StartRequest {
        let snapshot = ApplePlaybackV3Capabilities.audiobookSnapshot()
        return PlaybackV3StartRequest(
            protocolVersion: 3, clientFeatures: features, fileId: 42, profileId: "profile-one",
            playbackAttemptId: "apple:attempt", qualityPreference: "auto", subtitleFidelityPreference: "preserve",
            progressPersistence: nil, startPosition: 0, audioTrackId: nil, audioTrackIndex: nil, subtitleTrackId: nil,
            subtitleTrackIndex: nil, metered: false, bandwidthEstimateKbps: estimate, bandwidthCapKbps: nil,
            clientCapabilities: snapshot.capabilities, clientPlaybackContext: snapshot.context,
            bandwidthEstimateSource: estimate == nil ? nil : PlaybackProtocolV3.BandwidthEstimateSource.probe)
    }

    private let features = [
        PlaybackProtocolV3.headerAuthenticatedMediaFeature, PlaybackProtocolV3.authorizedMediaOriginsFeature,
    ]

    func testAStartThatNamesNoTransportIsSentAsItWas() {
        let sent = start(features: features).applying(.unspecified)
        XCTAssertNil(sent.mediaTransport, "a server from before Direct connections refuses the member")
        XCTAssertEqual(sent.clientFeatures, features)
        XCTAssertEqual(sent.bandwidthEstimateKbps, 8_000)
    }

    func testARegularStartKeepsProxyOriginsAndItsEstimate() {
        let sent = start(features: features).applying(.transport(.regular))
        XCTAssertEqual(sent.mediaTransport, "regular")
        XCTAssertEqual(sent.clientFeatures, features)
        XCTAssertEqual(sent.bandwidthEstimateKbps, 8_000)
        XCTAssertEqual(sent.bandwidthEstimateSource, PlaybackProtocolV3.BandwidthEstimateSource.probe)
    }

    /// A Direct attempt never gets a proxy origin, and the stored reading of
    /// the regular path says nothing about the direct one.
    func testADirectStartLeavesOutProxyOriginsAndTheRegularPathsEstimate() {
        let sent = start(features: features).applying(.transport(.direct))
        XCTAssertEqual(sent.mediaTransport, "direct")
        XCTAssertEqual(sent.clientFeatures, [PlaybackProtocolV3.headerAuthenticatedMediaFeature])
        XCTAssertNil(sent.bandwidthEstimateKbps)
        XCTAssertNil(sent.bandwidthEstimateSource)
    }

    func testThePlansOwnTransportIsRegularUnlessItSaysDirect() throws {
        func plan(_ member: String) throws -> PlaybackV3Plan {
            let fixture = try APIv2FixtureTestSupport.data(named: "playback_start_opaque_ids", bundleClass: Self.self)
            let raw = try XCTUnwrap(JSONMemberSlice.value(of: "playback_plan", inObject: fixture))
            var text = String(decoding: raw, as: UTF8.self)
            let brace = try XCTUnwrap(text.firstIndex(of: "{"))
            text.insert(contentsOf: member, at: text.index(after: brace))
            return try APIv2Client.playbackPlan(from: Data(text.utf8))
        }
        XCTAssertEqual(try plan("").transport, .regular)
        XCTAssertEqual(try plan(#""media_transport":"regular","#).transport, .regular)
        XCTAssertEqual(try plan(#""media_transport":"direct","#).transport, .direct)
        XCTAssertEqual(try plan(#""media_transport":"something_new","#).transport, .regular)
    }

    // MARK: The plan as received

    func testTheSliceIsTheMembersBytesExactlyAsReceived() {
        func slice(_ json: String, _ key: String = "playback_plan") -> String? {
            JSONMemberSlice.value(of: key, inObject: Data(json.utf8)).map { String(decoding: $0, as: UTF8.self) }
        }
        // Spacing, number spelling, key order and unknown members survive.
        XCTAssertEqual(slice(#"{"a":1,"playback_plan":{ "z" : 1.0e3,"new":[1, 2],"a":"x" },"b":2}"#),
                       #"{ "z" : 1.0e3,"new":[1, 2],"a":"x" }"#)
        XCTAssertEqual(slice(#"{"playback_plan":{"s":"a \"quoted\" } brace","n":{"playback_plan":1}}}"#),
                       #"{"s":"a \"quoted\" } brace","n":{"playback_plan":1}}"#)
        XCTAssertEqual(slice(#"{"x":{"playback_plan":{"nested":true}},"playback_plan":{"top":true}}"#),
                       #"{"top":true}"#, "only the top-level member")
        XCTAssertEqual(slice(#"{"playback_plan":null}"#), "null")
        XCTAssertEqual(slice(#"{"playback_plan":{"a":1},"playback_plan":{"a":2}}"#), #"{"a":2}"#, "the last one wins")
        XCTAssertEqual(slice(#"{"playback_plan":0,"\u0070layback_plan":{ "value":1.0e3, "s":"\u0061" }}"#),
                       #"{ "value":1.0e3, "s":"\u0061" }"#)
        XCTAssertNil(slice(#"{"\\u0070layback_plan":1}"#), "a literal backslash is part of the key")
        XCTAssertEqual(slice(#"{"a\"b":42}"#, #"a"b"#), "42")
        XCTAssertEqual(slice("  {\n \"playback_plan\" :\t[1,{\"a\":\"]\"}]\n}"), #"[1,{"a":"]"}]"#)
        XCTAssertNil(slice(#"{"other":1}"#))
        XCTAssertNil(slice(#"[{"playback_plan":{}}]"#), "not an object")
        XCTAssertNil(slice(#"{"playback_plan":{"a":1}"#), "the object never ends")
        XCTAssertNil(slice(#"{"playback_plan":{"a":"unterminated}}"#))
        XCTAssertNil(slice(""))
    }

    func testAStartResponseKeepsItsPlanBytes() throws {
        let fixture = try APIv2FixtureTestSupport.data(named: "playback_start_opaque_ids", bundleClass: Self.self)
        let raw = try XCTUnwrap(JSONMemberSlice.value(of: "playback_plan", inObject: fixture))
        // The same plan, decoded from the slice alone.
        let plan = try APIv2Client.playbackPlan(from: raw)
        XCTAssertEqual(plan.stream.url, "/api/v2/stream/11111111-1111-4111-8111-111111111111")
        XCTAssertTrue(String(decoding: fixture, as: UTF8.self).contains(String(decoding: raw, as: UTF8.self)))
    }

    // MARK: Gateway URLs

    func testOnlyTheGatewaysExactShapeIsAdmitted() {
        let admitted = [
            "http://127.0.0.1:54545/d/\(token)/api/v2/stream/session-1",
            "http://127.0.0.1:1/d/\(token)/api/v2/playback/transcode/s/master.m3u8?x=1",
            "http://127.0.0.1:65535/d/\(token)/a",
        ]
        for url in admitted {
            XCTAssertEqual(PlaybackGatewayURL.admit(url)?.absoluteString, url, url)
        }
        let refused = [
            "https://127.0.0.1:54545/d/\(token)/a",                  // not plain HTTP
            "http://localhost:54545/d/\(token)/a",                   // not the loopback address as written
            "http://127.0.0.1/d/\(token)/a",                         // no port
            "http://127.0.0.1:0/d/\(token)/a",
            "http://127.0.0.1:70000/d/\(token)/a",
            "http://127.0.0.2:54545/d/\(token)/a",
            "http://127.0.0.1.example.com:54545/d/\(token)/a",
            "http://user@127.0.0.1:54545/d/\(token)/a",
            "http://127.0.0.1:54545@example.com/d/\(token)/a",
            "http://127.0.0.1:54545/d/\(token)/a#fragment",
            "http://127.0.0.1:54545/d/\(token)/",                    // nothing of the plan's own
            "http://127.0.0.1:54545/d/\(token)",
            "http://127.0.0.1:54545/x/\(token)/a",
            "http://127.0.0.1:54545/d/\(token.uppercased())/a",
            "http://127.0.0.1:54545/d/\(token.dropLast())/a",
            "http://127.0.0.1:54545/d/\(token)0/a",
            "http://127.0.0.1:54545/api/v2/stream/session-1",
            "/api/v2/stream/session-1",
            "https://silo.example/api/v2/stream/session-1",
            "",
        ]
        for url in refused {
            XCTAssertNil(PlaybackGatewayURL.admit(url), url)
        }
    }

    func testAGatewayRequestCarriesNoCredentialAndNeverTakesTheLocalRoute() throws {
        let url = "http://127.0.0.1:54545/d/\(token)/api/v2/stream/session-1"
        let request = try XCTUnwrap(StreamRequest.gateway(rawURL: url, serverURL: "https://silo.example/", capturedAuth: nil))
        XCTAssertTrue(request.isGateway)
        XCTAssertEqual(request.url.absoluteString, url)
        XCTAssertEqual(request.headers, [:], "the gateway sends the media authorization itself")
        XCTAssertEqual(request.serverUrl, "https://silo.example")
        // A plan that says it runs through the gateway may point nowhere else.
        XCTAssertNil(StreamRequest.gateway(rawURL: "https://silo.example/api/v2/stream/session-1",
                                           serverURL: "https://silo.example", capturedAuth: nil))
        XCTAssertNil(StreamRequest.gateway(rawURL: "/api/v2/stream/session-1",
                                           serverURL: "https://silo.example", capturedAuth: nil))
        // Its subtitle files and fonts are the gateway's too, whatever the
        // account's Connection path: nothing else is accepted for them.
        let subtitles = request.subtitleSource
        XCTAssertNil(subtitles.route)
        XCTAssertEqual(subtitles.resolve(url + "/subtitles/3")?.absoluteString, url + "/subtitles/3")
        XCTAssertNil(subtitles.resolve("/api/v2/stream/session-1/subtitles/3"))
        XCTAssertNil(subtitles.resolve("https://silo.example/api/v2/stream/session-1/subtitles/3"))
    }

    func testTheTokensOfAnOpenedPlanAreFoundOnceEach() {
        let other = "fedcba9876543210fedcba9876543210"
        let plan = """
        {"plan_id":"p","stream":{"url":"http://127.0.0.1:5000/d/\(token)/api/v2/stream/s"},
         "subtitle":{"artifact":{"url":"http:\\/\\/127.0.0.1:5000\\/d\\/\(token)\\/api\\/v2\\/stream\\/s\\/subtitles\\/1"}},
         "fonts":"http://127.0.0.1:5000/d/\(other)/fonts","elsewhere":"https://silo.example/d/\(other)/x",
         "short":"http://127.0.0.1:5000/d/abc/x"}
        """
        XCTAssertEqual(PlaybackGatewayURL.tokens(inPlan: Data(plan.utf8)), [token, other])
        XCTAssertEqual(PlaybackGatewayURL.tokens(inPlan: Data(#"{"stream":{"url":"/api/v2/stream/s"}}"#.utf8)), [])
    }

    // MARK: Moving between the direct path and the regular one

    /// The server keeps the plan that was playing eligible when a recovery
    /// moves the media to the other path: the same recipe there is not a
    /// loop. Every other repeat still is.
    func testTheSamePlanOnTheOtherPathIsNotALoop() {
        let attempted = ["key-old", "key-failed"]
        XCTAssertFalse(PlaybackSessionBridge.isReplanLoop(
            "key-failed", attemptedKeys: attempted, failedKey: "key-failed", movesPath: true))
        XCTAssertTrue(PlaybackSessionBridge.isReplanLoop(
            "key-failed", attemptedKeys: attempted, failedKey: "key-failed", movesPath: false))
        XCTAssertTrue(PlaybackSessionBridge.isReplanLoop(
            "key-old", attemptedKeys: attempted, failedKey: "key-failed", movesPath: true),
                      "an earlier failed plan stays excluded")
        XCTAssertFalse(PlaybackSessionBridge.isReplanLoop(
            "key-new", attemptedKeys: attempted, failedKey: "key-failed", movesPath: false))
    }

    /// The server answers a replan that changes only the transport under
    /// the failed plan's own `plan_attempt_key`: the key carries no
    /// transport. The plan on the other path is taken; the same key from a
    /// recovery that stays where it was is still a loop. So is one that
    /// asked for the other path and was answered on the one the plan failed
    /// on.
    func testThePlanOnTheOtherPathComesBackUnderTheFailedPlansKey() {
        func isLoop(
            failed: PlaybackMediaTransport, requested: PlaybackMediaTransport?, answered: PlaybackMediaTransport
        ) -> Bool {
            PlaybackSessionBridge.isReplanLoop(
                "key", attemptedKeys: ["key"], failedKey: "key",
                movesPath: PlaybackSessionBridge.movesPath(failed: failed, requested: requested, answered: answered))
        }
        XCTAssertFalse(isLoop(failed: .direct, requested: .regular, answered: .regular))
        XCTAssertFalse(isLoop(failed: .direct, requested: nil, answered: .regular),
                       "a request that names no transport plans as regular")
        XCTAssertTrue(isLoop(failed: .direct, requested: .direct, answered: .direct))
        XCTAssertTrue(isLoop(failed: .direct, requested: .direct, answered: .regular),
                      "an unrequested fallback cannot reuse the failed plan's key")
        XCTAssertTrue(isLoop(failed: .regular, requested: .regular, answered: .regular))
        XCTAssertFalse(isLoop(failed: .regular, requested: .direct, answered: .direct),
                       "a regular plan a Direct-only device may no longer play moves onto the direct path")
        XCTAssertTrue(isLoop(failed: .regular, requested: .direct, answered: .regular))
        XCTAssertTrue(isLoop(failed: .direct, requested: .regular, answered: .direct),
                      "an answer on the path the recovery asked to leave moved nothing")
    }

    // MARK: A replan the client asks for

    private static let directReplanMessage = "The direct path stopped carrying the plan."

    private func watchDetail() throws -> WatchDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let version = try decoder.decode(FileVersion.self, from: Data(#"{"file_id":42}"#.utf8))
        return WatchDetail(
            contentId: "movie-1", type: "movie", title: "Movie", year: nil, overview: nil,
            versions: [version], subtitles: nil, intro: nil, credits: nil, userData: nil,
            seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil)
    }

    /// `model` playing a Direct plan on the gateway.
    @MainActor
    private func playDirectPlan(on model: PlayerViewModel, using supplied: PlaybackV3Plan? = nil) throws -> PreparedPlaybackV3 {
        var plan = try supplied ?? decision().plan
        plan.mediaTransport = "direct"
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "apple:attempt", planAttemptId: "apple-plan:attempt",
            planAttemptKey: plan.planAttemptKey, outputContextId: nil, serverFeatures: [], plan: plan,
            route: PlaybackPlanRoute(
                id: UUID(), planID: plan.planId, usesGateway: true, mediaTransport: .direct, requiresHTTP11: false))
        model.installPlayingProtocolV3(watchDetail: try watchDetail(), prepared: prepared)
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "auto")
        return prepared
    }

    /// Waits until the replan in flight, and any it started, has settled.
    @MainActor
    private func settled(_ model: PlayerViewModel) async {
        for _ in 0..<300 where model.isLoading && model.error == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The bridge holds no session in these tests, so a recovery gets no
    /// plan and ends with its own message: that message shows the recovery
    /// ran.
    @MainActor
    func testAReplanTheClientAsksForRunsAtOnceWhenNothingElseDoes() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try playDirectPlan(on: model)

        model.handleDirectPlanAction(.replan, planID: "another-plan")
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(model.error, "the player does not hold that plan")

        model.handleDirectPlanAction(.replan, planID: prepared.plan.planId)
        await settled(model)
        XCTAssertEqual(model.error, Self.directReplanMessage)
    }

    /// An ended title keeps its plan behind Next Up. Nothing plays, so an
    /// action must not reload it at its end or cover Next Up with an error,
    /// as the same action does for a title that still plays.
    @MainActor
    func testNoActionIsAnsweredForATitleThatHasEnded() async throws {
        for action in [PlaybackPlanAction.replan, .stop] {
            for ended in [false, true] {
                let model = PlayerViewModel()
                defer { model.cleanup() }
                let prepared = try playDirectPlan(on: model)
                model.hasReachedEndOfFile = ended

                model.handleDirectPlanAction(action, planID: prepared.plan.planId)
                if ended {
                    try? await Task.sleep(for: .milliseconds(200))
                } else {
                    await settled(model)
                }
                XCTAssertEqual(model.error == nil, ended, "\(action), ended: \(ended)")
            }
        }
    }

    /// The client asks once. While another replan is in flight the request
    /// cannot start, and a replan that then keeps the same plan playing,
    /// as a lowering the server never answers does, would leave the player
    /// on the route that failed. The request is answered when it settles.
    @MainActor
    func testAReplanTheClientAsksForDuringAnotherIsAnsweredWhenThatOneKeepsThePlan() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try playDirectPlan(on: model)

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        model.handleDirectPlanAction(.replan, planID: prepared.plan.planId)
        await settled(model)
        XCTAssertEqual(model.error, Self.directReplanMessage)
    }

    /// A plan that replaced the one the client named, or a reopen of it,
    /// ended that open, and the client retired its request with it. A
    /// recovery sent for it now would name the direct path again and get
    /// another recipe.
    @MainActor
    func testAReplanTheClientAskedForIsDroppedWhenItsOpenNoLongerPlays() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try playDirectPlan(on: model)

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        model.handleDirectPlanAction(.replan, planID: prepared.plan.planId)
        var reopened = prepared
        reopened.route = PlaybackPlanRoute(
            id: UUID(), planID: prepared.plan.planId, usesGateway: true, mediaTransport: .direct, requiresHTTP11: false)
        model.installPlayingProtocolV3(watchDetail: try watchDetail(), prepared: reopened)
        await settled(model)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.isLoading)
    }

    /// The queue shared by replans and gateway reloads retires the old
    /// open's action but still sends the viewer's Restore on the new open.
    @MainActor
    func testRestoreSurvivesTheGatewayOpenItWasQueuedOn() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        var reopened = try playDirectPlan(on: model)
        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        model.handleDirectPlanAction(.replan, planID: reopened.plan.planId)
        model.issueBufferingReplan(.init(qualityPreference: "auto", learnedLimit: PlaybackProtocolV3.LearnedLimit.clear))
        XCTAssertTrue(model.owesBufferingLearnedLimitClear)

        reopened.route = PlaybackPlanRoute(
            id: UUID(), planID: reopened.plan.planId, usesGateway: true, mediaTransport: .direct, requiresHTTP11: false)
        model.installPlayingProtocolV3(watchDetail: try watchDetail(), prepared: reopened)
        await settled(model)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.owesBufferingLearnedLimitClear)
    }

    /// Both a gateway reload and a replan use the same completion gate.
    /// A previous load unwinding here must leave Restore queued on its successor.
    @MainActor
    func testLateReplacementCompletionLeavesTheCurrentReplanBusy() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        _ = try playDirectPlan(on: model)
        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        XCTAssertFalse(model.finishProtocolV3Replacement(generation: 0))
        model.issueBufferingReplan(.init(qualityPreference: "auto", learnedLimit: PlaybackProtocolV3.LearnedLimit.clear))
        XCTAssertTrue(model.owesBufferingLearnedLimitClear)
    }

    /// A viewer's switch would normally show its own failure if the bridge
    /// supplied no plan. A Direct stop supersedes that switch.
    @MainActor
    func testDirectStopSurvivesAnUnansweredViewerQualitySwitch() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try playDirectPlan(on: model)
        model.switchQuality("720p")
        XCTAssertTrue(model.isQualitySwitching)
        model.handleDirectPlanAction(.stop, planID: prepared.plan.planId)
        for _ in 0..<300 where model.isQualitySwitching {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isQualitySwitching)
        XCTAssertEqual(model.error, AppLanguage.string(.playerErrorDirectUnavailable))
        XCTAssertEqual(model.retryButtonTitle, AppLanguage.string(.playerErrorSwitchToAutomatic))
        XCTAssertFalse(model.isLoading)
    }

    /// A stop ends playback when it arrives, whatever is in flight, and an
    /// action that waited for that work is not answered after it.
    @MainActor
    func testAStopDuringAReplanInFlightEndsPlayback() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try playDirectPlan(on: model)
        let unavailable = AppLanguage.string(.playerErrorDirectUnavailable)

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        model.handleDirectPlanAction(.replan, planID: prepared.plan.planId)
        model.handleDirectPlanAction(.stop, planID: prepared.plan.planId)
        XCTAssertEqual(model.error, unavailable)
        // The lowering in flight settles without a plan.
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.error, unavailable)
        XCTAssertEqual(model.retryButtonTitle, AppLanguage.string(.playerErrorSwitchToAutomatic))
    }

    // MARK: Direct only chosen while a plan plays

    private static let directOnlyHoldMessage = "The device was set to Direct only."

    /// `model` playing a plan as an account of the test's own, whose
    /// Connection path on this device is `path` until the test ends.
    @MainActor
    private func playPlan(
        on model: PlayerViewModel, gateway: Bool = false, localRoute: LocalRoute? = nil,
        accountSetTo path: DirectConnectionPath = .directOnly, forReceiver: Bool = false,
        awaitingFirstFrame: Bool = false
    ) throws {
        let account = AccountSelection(serverId: "server-\(UUID().uuidString)", localAccountId: "local")
        DirectConnectionPathStore().set(path, for: account)
        addTeardownBlock { DirectConnectionPathStore().set(.automatic, for: account) }
        let owner = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: account.serverId, serverURL: "https://silo.example",
                                            credentialGenerationID: UUID(), localAccountId: account.localAccountId),
            credentialOwner: .persistentServer(serverId: account.serverId), accessToken: "token", profileId: "p",
            profileToken: nil)
        var plan = try decision().plan
        plan.mediaTransport = gateway ? "direct" : "regular"
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "apple:attempt", planAttemptId: "apple-plan:attempt",
            planAttemptKey: plan.planAttemptKey, outputContextId: nil, serverFeatures: [], plan: plan,
            route: PlaybackPlanRoute(
                id: UUID(), planID: plan.planId, usesGateway: gateway, mediaTransport: gateway ? .direct : .regular,
                requiresHTTP11: false),
            isForReceiver: forReceiver)
        model.installPlayingProtocolV3(
            watchDetail: try watchDetail(), prepared: prepared, owner: owner, localRoute: localRoute,
            awaitingFirstFrame: awaitingFirstFrame)
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "auto")
        // Most fixtures skip the first frame that clears the loading indicator.
        model.isLoading = awaitingFirstFrame
    }

    /// The device is set to Direct only while a plan from the saved address
    /// plays. The player hears of it and replans; the bridge holds no
    /// session in these tests, so that replan ends with its own message.
    @MainActor
    func testAPlanFromTheSavedAddressIsReplannedWhenTheDeviceIsSetToDirectOnly() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try playPlan(on: model)

        NotificationCenter.default.post(name: DirectConnections.directOnlyChosen, object: DirectConnections.shared)
        for _ in 0..<300 where model.error == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.error, Self.directOnlyHoldMessage)
    }

    /// A Direct-only device may play a plan on the direct path or on its
    /// Local route, and a choice that was set back holds nothing.
    @MainActor
    func testAPlanTheDeviceMayStillPlayIsLeftAloneWhenItIsSetToDirectOnly() async throws {
        let localRoute = LocalRoute(
            serverID: "server", savedOrigin: "https://silo.example", localOrigin: "https://192.168.1.10:8096",
            generation: 1)
        let cases: [(String, (PlayerViewModel) throws -> Void)] = [
            ("on the direct path", { try self.playPlan(on: $0, gateway: true) }),
            ("on the Local route", { try self.playPlan(on: $0, localRoute: localRoute) }),
            ("on an Automatic device", { try self.playPlan(on: $0, accountSetTo: .automatic) }),
        ]
        for (name, play) in cases {
            let model = PlayerViewModel()
            defer { model.cleanup() }
            try play(model)
            XCTAssertFalse(model.holdPlanToDirectOnly(), name)
            XCTAssertFalse(model.isLoading, name)
            XCTAssertNil(model.error, name)
        }
    }

    /// Picking an AirPlay receiver, and coming back from one, starts the
    /// title again: the server fixes how a session's media URLs sign in.
    @MainActor
    func testTheStreamFollowsAnAirPlayReceiverBothWays() throws {
        func follows(
            playingOnReceiver: Bool, airPlayRoute: Bool, ended: Bool = false, stopped: Bool = false
        ) throws -> Bool {
            let model = PlayerViewModel()
            defer { model.cleanup() }
            model.lastLoadRequest = .init(
                contentId: "title", preferredFileId: nil, preferredAudioTrackIndex: nil,
                preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil, startFromBeginning: false)
            try playPlan(on: model, gateway: !playingOnReceiver, accountSetTo: .automatic, forReceiver: playingOnReceiver)
            model.hasReachedEndOfFile = ended
            if stopped { model.leaveServerEndedSession(reason: .administrator) }
            model.airPlayRouteID = { airPlayRoute ? "tv" : nil }
            return model.followReceiver()
        }
        XCTAssertTrue(try follows(playingOnReceiver: false, airPlayRoute: true))
        XCTAssertTrue(try follows(playingOnReceiver: true, airPlayRoute: false))
        XCTAssertFalse(try follows(playingOnReceiver: true, airPlayRoute: true))
        XCTAssertFalse(try follows(playingOnReceiver: false, airPlayRoute: false))
        XCTAssertFalse(try follows(playingOnReceiver: false, airPlayRoute: true, ended: true))
        XCTAssertFalse(try follows(playingOnReceiver: false, airPlayRoute: true, stopped: true),
                       "a session an administrator ended stays ended")
    }

    @MainActor
    func testChannelDoesNotHandOffOrTeachTheNextFilmThatTheTVIsASpeaker() throws {
        let route = UUID().uuidString
        let request = PlayerViewModel.LoadRequest(
            contentId: "movie-1", preferredFileId: nil, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil, startFromBeginning: false)
        let channel = PlayerViewModel()
        defer { channel.cleanup() }
        let session = LiveChannelSession(channelId: "channel", dependencies: .init(
            tune: LiveTVTuneStub([{ nil }]).tune, isNotFound: { _ in false },
            channel: { _ in nil }, neighbour: { _, _ in nil },
            storedLastChannelId: { nil }, rememberChannel: { _ in }, noteAnswer: { _ in },
            scheduler: LiveTVManualScheduler()
        ))
        channel.prepareLiveChannel(session: session)
        channel.lastLoadRequest = request
        channel.airPlayRouteID = { route }
        XCTAssertFalse(channel.playsOnReceiver)
        try playPlan(on: channel, accountSetTo: .automatic)
        XCTAssertFalse(channel.supportsExternalPlayback)
        XCTAssertFalse(channel.followReceiver())

        // Even a stale receiver plan must not train the shared speaker cache.
        try playPlan(on: channel, accountSetTo: .automatic, forReceiver: true)
        channel.isPlaying = true
        let start = ContinuousClock.now
        channel.leaveReceiverStreamOnSpeaker(at: start)
        channel.leaveReceiverStreamOnSpeaker(at: start + .seconds(5))
        XCTAssertFalse(channel.isLoading)

        let film = PlayerViewModel()
        defer { film.cleanup() }
        film.lastLoadRequest = request
        film.airPlayRouteID = { route }
        XCTAssertTrue(film.playsOnReceiver)
        try playPlan(on: film, gateway: true, accountSetTo: .automatic)
        XCTAssertTrue(film.supportsExternalPlayback)
        XCTAssertTrue(film.followReceiver())
    }

    @MainActor
    func testSpeakerDetectionNeedsFourSecondsOnOneRoute() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try playPlan(on: model, accountSetTo: .automatic, forReceiver: true)
        model.isPlaying = true
        let first = UUID().uuidString, second = UUID().uuidString
        let start = ContinuousClock.now
        model.airPlayRouteID = { first }
        model.leaveReceiverStreamOnSpeaker(at: start)
        model.airPlayRouteID = { second }
        model.leaveReceiverStreamOnSpeaker(at: start + .seconds(5))
        XCTAssertTrue(model.playsOnReceiver)
        model.leaveReceiverStreamOnSpeaker(at: start + .seconds(9))
        XCTAssertFalse(model.playsOnReceiver)
        model.airPlayRouteID = { first }
        XCTAssertTrue(model.playsOnReceiver)
    }

    @MainActor
    func testHandoffKeepsNextUpChoicesThroughTheReplacementFirstFrame() throws {
        for onReceiver in [false, true] {
            let model = PlayerViewModel()
            defer { model.cleanup() }
            model.lastLoadRequest = .init(
                contentId: "movie-1", preferredFileId: nil, preferredAudioTrackIndex: nil,
                preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil, startFromBeginning: false)
            try playPlan(on: model, accountSetTo: .automatic, forReceiver: onReceiver)
            let controller = model.aetherPlaybackController
            let spec = try AetherLoadSpec(offlineURL: URL(fileURLWithPath: "/tmp/movie.mkv"), startPosition: 0, audioOnly: false)
            controller.beginLoad(spec)
            model.duration = 3_600
            model.currentTime = 3_599
            model.isPlaying = true
            if onReceiver {
                model.cancelNextUpAutoPlay()
            } else {
                XCTAssertTrue(model.keepWatchingCurrentEpisode())
            }
            let choices = model.viewerChoices
            XCTAssertTrue(choices.nextUpAutoplayCancelled)
            XCTAssertEqual(choices.nextUpPromptDismissed, !onReceiver)
            model.airPlayRouteID = { onReceiver ? nil : "tv" }
            XCTAssertTrue(model.followReceiver())
            XCTAssertEqual(model.viewerChoices, choices)

            let epoch = controller.beginLoad(spec)
            try playPlan(on: model, accountSetTo: .automatic, forReceiver: !onReceiver, awaitingFirstFrame: true)
            controller.onEvent?(.init(epoch: epoch, event: .firstFrame))
            XCTAssertFalse(model.isLoading)
            XCTAssertTrue(model.isLoadingNextUpOnDeck)
            XCTAssertEqual(model.viewerChoices, choices)
            if PlayerSettings.shared.nextUpPromptSeconds > 0 {
                model.isLoadingNextUpOnDeck = false
                controller.onEvent?(.init(epoch: epoch, event: .playerTime(3_599)))
                XCTAssertEqual(model.viewerChoices, choices)
                model.isLoadingNextUpOnDeck = true
                controller.onEvent?(.init(epoch: epoch, event: .playerTime(3_599)))
                XCTAssertEqual(model.viewerChoices, choices)
                XCTAssertEqual(model.showNextUpScreen, onReceiver && PlayerSettings.shared.showsNextUp)
            }

            model.loadAndPlay(contentId: "movie-2", startFromBeginning: false)
            XCTAssertFalse(model.viewerChoices.nextUpAutoplayCancelled)
            XCTAssertFalse(model.viewerChoices.nextUpPromptDismissed)
        }
    }

    /// The device does not see a receiver's stream arrive, so it must not
    /// lower the quality of one that plays well, nor tell the server of
    /// stalls that only this device's player had.
    @MainActor
    func testAReceiversStreamIsNotJudgedByThisDevicesConnection() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let axes = model.settings.playbackQualityAxes(for: .metered)
        try playPlan(on: model, accountSetTo: .automatic)
        XCTAssertNotNil(model.bufferingQuality.runningSummary)
        try playPlan(on: model, accountSetTo: .automatic, forReceiver: true)
        XCTAssertNil(model.bufferingQuality.runningSummary)
        XCTAssertEqual(model.replanForConnectionChange(axes), .unavailable)
    }

    /// The TV's own remote moves a receiver's clock without a seek here.
    @MainActor
    func testGoingBackOnTheTVMovesThePositionAndAStrayTickDoesNot() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try playPlan(on: model, accountSetTo: .automatic, forReceiver: true)
        XCTAssertFalse(model.receiverWentBack(to: 100), "one tick may be stray")
        XCTAssertTrue(model.receiverWentBack(to: 101))
        XCTAssertFalse(model.receiverWentBack(to: 0), "a clock that starts over is not going on from there")
        XCTAssertFalse(model.receiverWentBack(to: 0))

        try playPlan(on: model, accountSetTo: .automatic)
        XCTAssertFalse(model.receiverWentBack(to: 100))
        XCTAssertFalse(model.receiverWentBack(to: 101), "here only a seek goes back")
    }

    /// The start for the other screen fails, here for want of a server. The
    /// old stream is gone by then, so the viewer needs a way to start again.
    @MainActor
    func testAFailedReceiverHandoffOffersRetry() async throws {
        for playingOnReceiver in [false, true] {
            let model = PlayerViewModel()
            defer { model.cleanup() }
            model.lastLoadRequest = .init(
                contentId: "title", preferredFileId: nil, preferredAudioTrackIndex: nil,
                preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil, startFromBeginning: false)
            try playPlan(on: model, gateway: !playingOnReceiver, accountSetTo: .automatic, forReceiver: playingOnReceiver)
            model.airPlayRouteID = { playingOnReceiver ? nil : "tv" }
            model.cancelNextUpAutoPlay()
            XCTAssertTrue(model.followReceiver())
            for _ in 0..<1_800 where model.error == nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(model.error)
            XCTAssertTrue(model.errorIsRetryable)
            model.retry()
            XCTAssertTrue(model.viewerChoices.nextUpAutoplayCancelled)
        }
    }

    /// iOS keeps what mixes with other apps off the lock screen, and the
    /// remotes leave the session mixing.
    @MainActor
    func testATitleStartedAfterARemoteDoesNotMix() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)

        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let epoch = controller.beginLoad(try AetherLoadSpec(
            offlineURL: URL(fileURLWithPath: "/tmp/none.mkv"), startPosition: 0, audioOnly: false))
        try? await controller.finishLoad(epoch)
        XCTAssertEqual(session.category, .playback)
        XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
    }

    /// A seek that needs a new stream brings that one's timeline first. The
    /// outgoing stream's last tick, placed on it, showed a time far off.
    @MainActor
    func testTheOutgoingStreamsLastTickIsNotPlacedOnTheNextOne() async throws {
        let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "authored", withExtension: "mkv"))
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        var ticks: [Double] = []
        controller.onEvent = { if case .playerTime(let time) = $0.event { ticks.append(time) } }

        let epoch = controller.beginLoad(
            try AetherLoadSpec(offlineURL: video, startPosition: 0, audioOnly: false), shouldPlayWhenReady: false)
        controller.clockTicked(48)
        XCTAssertEqual(ticks, [])
        try await controller.finishLoad(epoch)
        ticks = []
        controller.clockTicked(0.5)
        XCTAssertEqual(ticks, [0.5])
    }

    /// With no other app playing, a device is chosen as one for films.
    @MainActor
    func testTheAirPlayListIsForFilmsWithNoOtherAppPlaying() async throws {
        let session = AVAudioSession.sharedInstance()
        try XCTSkipIf(session.isOtherAudioPlaying)
        let claim = AetherAudioSessionOwnership.Claim(isHoldingAudio: { false })
        try XCTSkipUnless(
            AetherAudioSessionOwnership.canReleaseSharedSession(excluding: claim), "another engine holds the session")
        try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
        await AirPlayRoute(current: { nil }).listOpened()
        XCTAssertEqual(session.mode, .moviePlayback)
        XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
        XCTAssertEqual(session.routeSharingPolicy, .longFormVideo)
    }

    /// Looking at the system's list with a TV already on starts nothing.
    @MainActor
    func testOnlyAnotherAirPlayDeviceCountsAsChosen() async {
        func device(_ id: String, name: String = "TV") -> AirPlayRoute.Device { .init(id: id, name: name) }
        func chooses(from before: AirPlayRoute.Device?, to after: AirPlayRoute.Device?) async -> Bool {
            var now = before
            let route = AirPlayRoute(current: { now })
            await route.listOpened()
            now = after
            return await route.listClosed()
        }
        let fromHere = await chooses(from: nil, to: device("a"))
        XCTAssertTrue(fromHere)
        let another = await chooses(from: device("a"), to: device("b"))
        XCTAssertTrue(another)
        let same = await chooses(from: device("a"), to: device("a"))
        XCTAssertFalse(same)
        let renamed = await chooses(from: device("a"), to: device("a", name: "Den"))
        XCTAssertFalse(renamed)
        let back = await chooses(from: device("a"), to: nil)
        XCTAssertFalse(back)
        let none = await chooses(from: nil, to: nil)
        XCTAssertFalse(none)
    }

    /// A player that closes while an AirPlay TV shows its title leaves the
    /// title playing. Any other goes with its screen.
    @MainActor
    func testATitleOnAnAirPlayTVOutlivesItsPlayer() throws {
        let playback = AirPlayPlayback.shared
        func player(forReceiver: Bool = true) throws -> PlayerViewModel {
            let model = PlayerViewModel()
            model.lastLoadRequest = .init(
                contentId: "title", preferredFileId: nil, preferredAudioTrackIndex: nil,
                preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil, startFromBeginning: false)
            try playPlan(on: model, gateway: !forReceiver, accountSetTo: .automatic, forReceiver: forReceiver)
            addTeardownBlock { @MainActor in
                playback.letGo(of: model)
                model.cleanup()
            }
            return model
        }

        let onTV = try player()
        XCTAssertTrue(playback.keep(onTV, onReceiver: true))
        onTV.playerPresentationDidDisappear()
        XCTAssertFalse(onTV.needsReplacementForPresentation, "it plays on")
        playback.stop()
        XCTAssertNil(playback.player)
        XCTAssertTrue(onTV.needsReplacementForPresentation, "the bar's stop ends it")

        let here = try player(forReceiver: false)
        XCTAssertFalse(playback.keep(here, onReceiver: true))
        let onSpeaker = try player()
        XCTAssertFalse(playback.keep(onSpeaker, onReceiver: false))
        let ended = try player()
        ended.hasReachedEndOfFile = true
        XCTAssertFalse(playback.keep(ended, onReceiver: true))
        let stopped = try player()
        stopped.leaveServerEndedSession(reason: .administrator)
        XCTAssertFalse(playback.keep(stopped, onReceiver: true))
        here.playerPresentationDidDisappear()
        XCTAssertTrue(here.needsReplacementForPresentation)
    }

    /// A locked phone counts the time since the title paused or ended as time
    /// away, so that the profile is asked for again.
    @MainActor
    func testAPausedOrEndedTitleOnTheTVIsTimeAwayFromTheProfile() async throws {
        let playback = AirPlayPlayback.shared
        let note = playback.notePlayback
        defer { playback.notePlayback = note }
        var noted: [Bool] = []
        playback.notePlayback = { noted.append($0) }
        func wait(for count: Int) async {
            for _ in 0..<200 where noted.count < count { try? await Task.sleep(for: .milliseconds(10)) }
        }

        let model = PlayerViewModel()
        try playPlan(on: model, accountSetTo: .automatic, forReceiver: true)
        model.isPlaying = true
        XCTAssertTrue(playback.keep(model, onReceiver: true))
        await wait(for: 1)
        model.isPlaying = false
        await wait(for: 2)
        model.isPlaying = true
        await wait(for: 3)
        playback.stop()
        await wait(for: 4)
        XCTAssertEqual(noted, [true, false, true, false])
    }

    /// The TV let go while no player was open. The title must not start to
    /// play on a phone that shows none of it.
    @MainActor
    func testATitleWhoseTVLeavesWaitsPaused() throws {
        let model = PlayerViewModel()
        defer {
            AirPlayPlayback.shared.letGo(of: model)
            model.cleanup()
        }
        model.lastLoadRequest = .init(
            contentId: "title", preferredFileId: nil, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil, startFromBeginning: false)
        try playPlan(on: model, accountSetTo: .automatic, forReceiver: true)
        model.aetherPlaybackController.playWhenReplacementLoads()
        XCTAssertTrue(AirPlayPlayback.shared.keep(model, onReceiver: true))
        model.airPlayRouteID = { nil }
        XCTAssertTrue(model.followReceiver())
        XCTAssertFalse(model.aetherPlaybackController.shouldPlayWhenReady)
        XCTAssertTrue(AirPlayPlayback.shared.player === model, "the bar still offers it")
    }

    /// A receiver fetches the media itself: the account's credential stays
    /// here, and an address only this device can reach is refused.
    func testAReceiversMediaCarriesNoCredentialAndNeverComesFromThisDevice() throws {
        func url(_ raw: String, server: String = "https://silo.example/") -> String? {
            guard let request = StreamRequest.receiver(rawURL: raw, serverURL: server, capturedAuth: nil) else { return nil }
            XCTAssertTrue(request.headers.isEmpty)
            return request.url.absoluteString
        }
        let path = "/api/v2/playback/transcode/s1/st/token/master.m3u8"
        XCTAssertEqual(url(path), "https://silo.example" + path)
        let node = "https://node.example/stream/transcode/token/master.m3u8"
        XCTAssertEqual(url(node), node, "a media node serves it on its own signed URL")
        XCTAssertNil(url("http://node.example/stream/transcode/token/master.m3u8"), "never https to http")
        XCTAssertNil(url("/playback/transcode/s1/master.m3u8"))
        XCTAssertNil(url("http://127.0.0.1:54545/d/\(token)" + path, server: "http://silo.example"))
    }

    /// The server signs media URLs only for an attempt that does not claim
    /// to send a header, and picks the route from what the receiver plays.
    func testAReceiverStartAsksForServerHLSOnSignedURLs() {
        let features = ApplePlaybackV3Capabilities.startFeatures(
            authorizedMediaOrigins: true, subtitleRenditionsAll: true, forReceiver: true)
        XCTAssertFalse(features.contains(PlaybackProtocolV3.headerAuthenticatedMediaFeature))
        XCTAssertFalse(features.contains(PlaybackProtocolV3.authorizedMediaOriginsFeature))
        XCTAssertTrue(features.contains(PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature))
        let snapshot = ApplePlaybackV3Capabilities.receiverSnapshot()
        XCTAssertEqual(Array(snapshot.context.deliveries.keys), [PlaybackProtocolV3.DeliveryClass.hls])
        XCTAssertEqual(snapshot.updatingOutput(from: ApplePlaybackV3Capabilities.snapshot()), snapshot,
                       "a replan keeps asking for the receiver")
    }

    /// An Apple TV refuses the playlist an HDR title needs for subtitles, so
    /// the title keeps its HDR only while the viewer wants none.
    func testAReceiverGetsHDROrSubtitlesButNotBoth() {
        func claims(hdr: Bool, subtitles: Bool) -> (hdr: Bool, subtitles: Bool) {
            let snapshot = ApplePlaybackV3Capabilities.receiverSnapshot(sourceIsHDR: hdr, wantsSubtitles: subtitles)
            let features = ApplePlaybackV3Capabilities.startFeatures(
                authorizedMediaOrigins: false, subtitleRenditionsAll: true,
                forReceiver: true, receiverSubtitles: snapshot.carriesReceiverSubtitles)
            let inStream = [
                PlaybackProtocolV3.hlsSubtitleRenditionsFeature, PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature,
                PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature
            ].filter(features.contains)
            XCTAssertTrue(inStream.isEmpty || inStream.count == 3)
            return (snapshot.capabilities.hdr, !inStream.isEmpty)
        }
        XCTAssertTrue(claims(hdr: true, subtitles: false) == (true, false))
        XCTAssertTrue(claims(hdr: true, subtitles: true) == (false, true))
        XCTAssertTrue(claims(hdr: false, subtitles: false) == (false, true), "an SDR title can turn them on later")
    }

    /// A title that has ended is not replanned, but one the player ended
    /// itself, by a credits skip, keeps a paused stream that Play, a media
    /// key or a remote command would resume from the saved address. The
    /// stream is closed, so the title comes back only through a load, which
    /// is checked. A title the device may still play keeps its stream.
    @MainActor
    func testAnEndedTitlesStreamIsClosedWhenTheDeviceIsSetToDirectOnly() async throws {
        func endedTitle(_ play: (PlayerViewModel) throws -> Void) throws -> PlayerViewModel {
            let model = PlayerViewModel()
            try play(model)
            model.aetherPlaybackController.beginLoad(
                try AetherLoadSpec(offlineURL: URL(fileURLWithPath: "/tmp/ended.mkv"), startPosition: 0, audioOnly: false),
                shouldPlayWhenReady: false)
            model.hasReachedEndOfFile = true
            return model
        }
        let fromTheSavedAddress = try endedTitle { try self.playPlan(on: $0) }
        defer { fromTheSavedAddress.cleanup() }
        XCTAssertFalse(fromTheSavedAddress.holdPlanToDirectOnly(), "a title that has ended is not replanned")
        XCTAssertFalse(fromTheSavedAddress.isLoading)
        XCTAssertNil(fromTheSavedAddress.aetherPlaybackController.activeSpec, "nothing is left for Play to resume")

        let localRoute = LocalRoute(
            serverID: "server", savedOrigin: "https://silo.example", localOrigin: "https://192.168.1.10:8096",
            generation: 1)
        let kept: [(String, (PlayerViewModel) throws -> Void)] = [
            ("on the direct path", { try self.playPlan(on: $0, gateway: true) }),
            ("on the Local route", { try self.playPlan(on: $0, localRoute: localRoute) }),
            ("on an Automatic device", { try self.playPlan(on: $0, accountSetTo: .automatic) }),
        ]
        for (name, play) in kept {
            let model = try endedTitle(play)
            defer { model.cleanup() }
            XCTAssertFalse(model.holdPlanToDirectOnly(), name)
            XCTAssertNotNil(model.aetherPlaybackController.activeSpec, name)
        }
    }

    /// While another replan is in flight the hold cannot start, and a replan
    /// that then keeps the same plan playing, as a lowering the server never
    /// answers does, would leave the player on the saved address. The plan
    /// is held when that replan settles.
    @MainActor
    func testDirectOnlyChosenDuringAReplanIsHeldWhenThatOneKeepsThePlan() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try playPlan(on: model)

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        XCTAssertFalse(model.holdPlanToDirectOnly(), "the lowering holds the source")
        await settled(model)
        XCTAssertEqual(model.error, Self.directOnlyHoldMessage)
    }

    // MARK: Direct only

    @MainActor
    func testAProbeOnAutomaticCannotAuthorizeALaterSavedAddressOpenOnDirectOnly() throws {
        let account = AccountSelection(serverId: "server-\(UUID().uuidString)", localAccountId: "local")
        let settings = DirectConnectionPathStore()
        defer { settings.set(.automatic, for: account) }
        let owner = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: account.serverId, serverURL: "https://silo.example",
                                            credentialGenerationID: UUID(), localAccountId: account.localAccountId),
            credentialOwner: .persistentServer(serverId: account.serverId), accessToken: "token", profileId: "p",
            profileToken: nil)
        let saved = StreamRequest(
            url: try XCTUnwrap(URL(string: "https://silo.example/api/v2/stream/session-1")),
            headers: [:], serverUrl: owner.account.serverURL, capturedAuth: owner)
        try PlayerViewModel.requirePermittedPlaybackRoute(saved)
        settings.set(.directOnly, for: account)
        XCTAssertThrowsError(try PlayerViewModel.requirePermittedPlaybackRoute(saved)) {
            XCTAssertTrue($0 is DirectOnlyUnavailable)
        }
        let local = LocalRoute(serverID: account.serverId, savedOrigin: owner.account.serverURL,
                               localOrigin: "https://192.168.1.10:8096", generation: 1)
        try PlayerViewModel.requirePermittedPlaybackRoute(saved.routed(over: local))
        let gateway = try XCTUnwrap(StreamRequest.gateway(
            rawURL: "http://127.0.0.1:54545/d/\(token)/api/v2/stream/session-1",
            serverURL: owner.account.serverURL, capturedAuth: owner))
        try PlayerViewModel.requirePermittedPlaybackRoute(gateway)
    }

    @MainActor
    func testSwitchToAutomaticBelongsToTheLoginThatStopped() {
        let stopped = owner
        let scope = AccountScope(serverId: "server", localAccountId: "local", profileId: "p")
        let refreshed = CapturedOrdinaryRequestAuth(
            account: stopped.account, credentialOwner: stopped.credentialOwner, accessToken: "refreshed",
            profileId: stopped.profileId, profileToken: stopped.profileToken)
        XCTAssertTrue(PlayerViewModel.canSwitchToAutomatic(for: stopped, current: refreshed, scope: scope))
        XCTAssertFalse(PlayerViewModel.canSwitchToAutomatic(for: stopped, current: nil, scope: scope))
        XCTAssertFalse(PlayerViewModel.canSwitchToAutomatic(for: stopped, current: owner, scope: scope),
                       "a new login under the same account has a different generation")
        XCTAssertFalse(PlayerViewModel.canSwitchToAutomatic(
            for: stopped, current: stopped,
            scope: AccountScope(serverId: "server", localAccountId: "other", profileId: "p")))
        XCTAssertFalse(PlayerViewModel.canSwitchToAutomatic(
            for: stopped, current: stopped,
            scope: AccountScope(serverId: "other", localAccountId: "local", profileId: "p")))
    }

    @MainActor
    func testLateDownloadUsesOnlyTheCurrentGatewayPlansPublishedSubtitle() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let server = "https://silo.example"
        let session = "11111111-1111-4111-8111-111111111111"
        let original = "/api/v2/stream/\(session)/subtitles/4.vtt?file_id=42"
        let pinned = original + "&downloaded_subtitle_id=9"
        let gateway = "http://127.0.0.1:54545/d/\(token)" + pinned
        func descriptor(_ id: String) -> SidecarSubtitleDescriptor? {
            DownloadedSubtitle(id: id, mediaFileId: 42, format: "srt").synthesizedDescriptor(
                sessionId: session, ordinal: 4, resolveURL: { model.resolveServerUrl($0, serverUrl: server) })
        }

        try playPlan(on: model, accountSetTo: .automatic)
        XCTAssertEqual(descriptor("9")?.url.absoluteString, server + pinned)
        // The next plan is regular while the outgoing stream is still mounted.
        let controller = model.aetherPlaybackController
        controller.holdsGatewayPlan = true
        let stream = try XCTUnwrap(URL(string: "http://127.0.0.1:54545/d/\(token)/api/v2/stream/\(session)"))
        controller.beginLoad(try AetherLoadSpec(directURL: stream, headers: [:], startPosition: 0, audioOnly: false),
                             shouldPlayWhenReady: false)
        XCTAssertNil(descriptor("9"))
        controller.stop()

        let raw = String(decoding: try decision().raw, as: UTF8.self)
        for url in [pinned, server + pinned, gateway] {
            let rewritten = Data(raw.replacingOccurrences(of: original, with: url).utf8)
            _ = try playDirectPlan(on: model, using: APIv2Client.playbackPlan(from: rewritten))
            XCTAssertNil(descriptor("10"), "the plan has no URL for this new download")
            XCTAssertEqual(descriptor("9")?.url.absoluteString, url == gateway ? gateway : nil)
        }
    }

    /// The gateway has no URL for a subtitle stored after its plan, so adding
    /// one asks for a new plan with that row selected. A regular stream takes
    /// the row beside the running video and never replans for it.
    @MainActor
    func testALateDownloadOnTheGatewayAsksForAPlanThatSelectsIt() async throws {
        let row = DownloadedSubtitle(id: "10", mediaFileId: 42, provider: "opensubtitles", language: "en", format: "srt")
        for gateway in [true, false] {
            let model = PlayerViewModel()
            defer { model.cleanup() }
            if gateway { _ = try playDirectPlan(on: model) } else { try playPlan(on: model, accountSetTo: .automatic) }
            model.adoptReplannedVersion(try XCTUnwrap(watchDetail().versions.first))
            var asked = false
            model.replanWillAsk = {
                asked = true
                try await Task.sleep(for: .seconds(60))
            }

            XCTAssertEqual(model.replanOntoStoredSubtitle(row, ordinal: 5), gateway)
            for _ in 0..<100 where !asked { try? await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(asked, gateway)
            XCTAssertEqual(model.selectedSubtitleId, gateway ? SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 5) : nil)
        }
    }

    func testThePathLabelComesFromThePlansOwnRoute() {
        XCTAssertEqual(PlaybackConnectionPathLabel(route: route(gateway: true, transport: .direct), usesLocalRoute: false), .direct)
        XCTAssertEqual(PlaybackConnectionPathLabel(route: route(gateway: false, transport: .regular), usesLocalRoute: true), .local)
        XCTAssertEqual(PlaybackConnectionPathLabel(route: route(gateway: false, transport: .regular), usesLocalRoute: false), .regular)
    }

    func testOnlyADirectOnlyFailureOffersTheSwitchToAutomatic() {
        let refusal = PlaybackV3TerminalFailure(
            reason: "routing_policy_unsatisfied", message: "No route satisfies the routing policy.", retryable: false)
        XCTAssertTrue(DirectOnlyUnavailable.isCause(of: DirectOnlyUnavailable(), onDirectOnlyDevice: true))
        XCTAssertTrue(DirectOnlyUnavailable.isCause(of: refusal, onDirectOnlyDevice: true))
        // The server refuses for its other routing rules too. On an
        // Automatic device the switch would change nothing.
        XCTAssertFalse(DirectOnlyUnavailable.isCause(of: refusal, onDirectOnlyDevice: false))
        XCTAssertFalse(DirectOnlyUnavailable.isCause(
            of: PlaybackV3TerminalFailure(reason: "no_route", message: "No route", retryable: false), onDirectOnlyDevice: true))
        XCTAssertFalse(DirectOnlyUnavailable.isCause(of: PlaybackPlanNotRunnable(), onDirectOnlyDevice: true))
    }

    /// The stored reading of the regular path says nothing about the direct
    /// one. Only the session's own measurement rides on a Direct request.
    func testADirectRequestCarriesOnlyTheSessionsOwnEstimate() {
        let probe = PlaybackProtocolV3.BandwidthEstimateSource.probe
        let observed = PlaybackProtocolV3.BandwidthEstimateSource.observedRebuffer
        XCTAssertTrue(PlaybackMediaTransport.carriesEstimate(on: .regular, source: probe))
        XCTAssertTrue(PlaybackMediaTransport.carriesEstimate(on: nil, source: nil), "no Direct client, no rule")
        XCTAssertFalse(PlaybackMediaTransport.carriesEstimate(on: .direct, source: probe))
        XCTAssertFalse(PlaybackMediaTransport.carriesEstimate(on: .direct, source: nil))
        XCTAssertTrue(PlaybackMediaTransport.carriesEstimate(on: .direct, source: observed))
    }

    /// On an Automatic device a Watch Party and an AirPlay route keep a
    /// start on the regular path. A Direct-only device has no regular path
    /// to give either: every start of its own is asked of the client.
    func testAPartyOrAnAirPlayRouteKeepsAStartOnTheRegularPathUnlessTheDeviceIsDirectOnly() {
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: false, airPlayRoute: false, directOnly: false), .advised)
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: false, airPlayRoute: true, directOnly: false),
                       .fixed(.regular), "a receiver cannot reach the gateway")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: false),
                       .fixed(.regular), "an Automatic device's party stays as it was")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: false, airPlayRoute: true, directOnly: true),
                       .advised, "there is no regular path to give a receiver")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: true),
                       .advised, "nor one to play a party on")
        XCTAssertEqual(PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: true, directOnly: true), .advised)
    }

    /// A channel goes on while its start waits, and a viewer changing
    /// channels waits on every step.
    func testAChannelsStartWaitsForNoDirectPath() {
        func start(airPlay: Bool = false) -> PlaybackTransportChoice {
            .forStart(watchParty: false, airPlayRoute: airPlay, directOnly: false, channel: true)
        }
        XCTAssertEqual(start(), .advisedNow)
        XCTAssertEqual(start(airPlay: true), .advisedNow)
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: false, start: start(airPlay: true)), .advisedNow)
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: false, start: start()), .advisedNow)
    }

    /// A replan the app starts itself keeps the transport of the plan it
    /// replaces. A party whose start is fixed names that instead. On a
    /// Direct-only device a party's start is not fixed, and its replans are
    /// those of any other play.
    func testAPartysReplanNamesTheRegularPathOnlyWhereItsStartDoes() {
        let automaticParty = PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: false)
        let directOnlyParty = PlaybackTransportChoice.forStart(watchParty: true, airPlayRoute: false, directOnly: true)
        XCTAssertNil(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: false, start: .advised),
                     "the plan's own transport")
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: true, start: automaticParty),
                       .fixed(.regular))
        XCTAssertNil(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: true, start: directOnlyParty),
                     "a room's seek or a recovery keeps the plan's own transport")
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: false, start: .advised),
                       .advisedNow, "asked afresh, without the start's wait for a path")
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: true, start: automaticParty),
                       .fixed(.regular))
        XCTAssertEqual(PlaybackTransportChoice.forReplan(viewerAsked: true, watchParty: true, start: directOnlyParty),
                       .advisedNow)
        // An AirPlay start outside a party is fixed too, and its own replans
        // keep the plan's transport as before.
        XCTAssertNil(PlaybackTransportChoice.forReplan(viewerAsked: false, watchParty: false, start: .fixed(.regular)))
    }

    /// A party stays on the saved address, which it can always load from
    /// again. A Direct-only device may not play from there, so its party's
    /// stream takes the Local route, and off it a regular plan is refused.
    func testAPartysStreamTakesTheLocalRouteOnlyOnADirectOnlyDevice() {
        func takesRoute(party: Bool, directOnly: Bool, offered: Bool = true, credentials: Bool = true) -> Bool {
            PlaybackTransportChoice.streamTakesLocalRoute(
                offered: offered, credentialsPerRequest: credentials, watchParty: party, directOnly: directOnly)
        }
        XCTAssertTrue(takesRoute(party: false, directOnly: false))
        XCTAssertFalse(takesRoute(party: true, directOnly: false), "an Automatic device's party stays on the saved address")
        XCTAssertTrue(takesRoute(party: true, directOnly: true))
        XCTAssertFalse(takesRoute(party: true, directOnly: true, offered: false), "the load that retries the saved address")
        XCTAssertFalse(takesRoute(party: true, directOnly: true, credentials: false))

        XCTAssertFalse(DirectOnlyUnavailable.refuses(gatewayPlan: false, onLocalRoute: true, directOnly: true),
                       "a regular plan on the Local route plays")
        XCTAssertTrue(DirectOnlyUnavailable.refuses(gatewayPlan: false, onLocalRoute: false, directOnly: true),
                      "from the saved address it is refused")
        XCTAssertFalse(DirectOnlyUnavailable.refuses(gatewayPlan: true, onLocalRoute: false, directOnly: true))
        XCTAssertFalse(DirectOnlyUnavailable.refuses(gatewayPlan: false, onLocalRoute: false, directOnly: false))
    }

    /// The error screen says what happened and its button switches the
    /// Connection path to Automatic, whatever else the failure allows.
    @MainActor
    func testADirectOnlyFailureShowsItsMessageAndTheSwitchToAutomatic() {
        let message = AppLanguage.string(.playerErrorDirectUnavailable)
        let switchTitle = AppLanguage.string(.playerErrorSwitchToAutomatic)

        let stopped = PlayerViewModel()
        stopped.failUserInitiatedStart(with: DirectOnlyUnavailable())
        XCTAssertEqual(stopped.error, message)
        XCTAssertTrue(stopped.errorIsRetryable)
        XCTAssertEqual(stopped.retryButtonTitle, switchTitle)

        // The server's routing refusal on a device that is not set to
        // Direct only (no account is signed in here) is an ordinary failure.
        let refused = PlayerViewModel()
        refused.failUserInitiatedStart(with: PlaybackV3TerminalFailure(
            reason: "routing_policy_unsatisfied", message: "No route satisfies the routing policy.", retryable: false))
        XCTAssertNotEqual(refused.error, message)
        XCTAssertNotEqual(refused.retryButtonTitle, switchTitle)
        XCTAssertFalse(refused.errorIsRetryable)
    }

    /// A failed autoplay normally goes back to the Up Next screen with a
    /// notice. That screen has no switch, so a Direct-only failure gets the
    /// error screen instead.
    @MainActor
    func testADirectOnlyFailureOfAnAutoplayStartGetsTheErrorScreen() {
        let stopped = PlayerViewModel()
        stopped.failAutoplayStart(with: DirectOnlyUnavailable())
        XCTAssertEqual(stopped.error, AppLanguage.string(.playerErrorDirectUnavailable))
        XCTAssertEqual(stopped.retryButtonTitle, AppLanguage.string(.playerErrorSwitchToAutomatic))

        let other = PlayerViewModel()
        other.failAutoplayStart(with: PlaybackV3TerminalFailure(reason: "no_route", message: "No route", retryable: false))
        XCTAssertNil(other.error)
        XCTAssertNotNil(other.nextUpStartError)
    }

    // MARK: Opening a plan

    private func decision() throws -> (plan: PlaybackV3Plan, raw: Data) {
        let fixture = try APIv2FixtureTestSupport.data(named: "playback_start_opaque_ids", bundleClass: Self.self)
        let raw = try XCTUnwrap(JSONMemberSlice.value(of: "playback_plan", inObject: fixture))
        return (try APIv2Client.playbackPlan(from: raw), raw)
    }

    private var owner: CapturedOrdinaryRequestAuth {
        CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: "server", serverURL: "https://silo.example",
                                            credentialGenerationID: UUID(), localAccountId: "local"),
            credentialOwner: .persistentServer(serverId: "server"), accessToken: "token", profileId: "p", profileToken: nil)
    }

    private func route(gateway: Bool, transport: PlaybackMediaTransport) -> PlaybackPlanRoute {
        PlaybackPlanRoute(id: UUID(), planID: "plan", usesGateway: gateway, mediaTransport: transport, requiresHTTP11: false)
    }

    func testWithNoDirectClientARegularPlanPlaysAsItCame() async throws {
        let (plan, raw) = try decision()
        let opened = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner) { _, _ in nil }
        XCTAssertEqual(opened.plan, plan)
        XCTAssertNil(opened.route)
    }

    /// A Direct plan is never fetched on the app's own stack.
    func testADirectPlanThatCannotBeOpenedIsNotRunnable() async throws {
        let (regular, raw) = try decision()
        var plan = regular
        plan.mediaTransport = "direct"
        for open in [
            { _, _ in nil } as (Data, CapturedOrdinaryRequestAuth) async throws -> OpenedPlaybackPlan?,
            { _, _ in throw DirectConnectionsClosed() },
            { _, _ in throw PlaybackPlanNotRunnable() },
        ] {
            do {
                _ = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner, open: open)
                XCTFail("expected the plan to be refused")
            } catch {
                XCTAssertTrue(error is PlaybackPlanNotRunnable, "\(error)")
            }
        }
    }

    /// The server gives a Remote start one attempt. Sending it again for the
    /// regular path would be refused, so it keeps its session for a replan.
    func testARemoteStartKeepsItsSessionWhenItsDirectPlanCannotBeOpened() async throws {
        let (regular, raw) = try decision()
        var plan = regular
        plan.mediaTransport = "direct"
        func open(remote: Bool, _ failure: Error) async throws -> (plan: PlaybackV3Plan, route: PlaybackPlanRoute?, directPlanNotRunnable: Bool) {
            try await PlaybackSessionBridge.openStartPlan(plan, raw: raw, owner: owner, remote: remote) { _, _ in throw failure }
        }
        let kept = try await open(remote: true, PlaybackPlanNotRunnable())
        XCTAssertTrue(kept.directPlanNotRunnable)
        XCTAssertNil(kept.route)
        XCTAssertEqual(kept.plan, plan)
        do {
            _ = try await open(remote: false, PlaybackPlanNotRunnable())
            XCTFail("an ordinary start sends a new attempt")
        } catch is PlaybackPlanNotRunnable {}
        do {
            _ = try await open(remote: true, DirectOnlyUnavailable())
            XCTFail("a Direct-only device has no regular path to replan onto")
        } catch is DirectOnlyUnavailable {}
    }

    /// A caller that walked away while the plan opened is not a plan the
    /// direct path refused.
    func testACancelledOpenIsACancellation() async throws {
        let (plan, raw) = try decision()
        do {
            _ = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner) { _, _ in throw CancellationError() }
            XCTFail("expected the cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// The Direct connections client keeps one live open per session.
    func testOpeningAnotherPlanOfTheSessionEndsTheEarlierGatewayOpen() {
        let direct = route(gateway: true, transport: .direct)
        let next = route(gateway: true, transport: .direct)
        let regular = route(gateway: false, transport: .regular)
        XCTAssertTrue(PlaybackSessionBridge.openEnded(of: direct, byOpening: next, sameSession: true))
        XCTAssertTrue(PlaybackSessionBridge.openEnded(of: direct, byOpening: regular, sameSession: true))
        XCTAssertFalse(PlaybackSessionBridge.openEnded(of: direct, byOpening: next, sameSession: false))
        XCTAssertFalse(PlaybackSessionBridge.openEnded(of: direct, byOpening: nil, sameSession: true),
                       "a plan that was never opened ends nothing")
        XCTAssertFalse(PlaybackSessionBridge.openEnded(of: regular, byOpening: next, sameSession: true),
                       "a regular plan has no gateway URL to lose")
        XCTAssertFalse(PlaybackSessionBridge.openEnded(of: nil, byOpening: next, sameSession: true))
    }

    func testAnErrorThatQuotesAGatewayURLLosesItsToken() {
        let url = "http://127.0.0.1:54545/d/\(token)/api/v2/stream/s/subtitles/1.ass"
        XCTAssertEqual(PlaybackGatewayURL.redacted(url), "http://127.0.0.1:54545/d/<redacted>/api/v2/stream/s/subtitles/1.ass")
        XCTAssertEqual(PlaybackGatewayURL.redacted("/api/v2/stream/s"), "/api/v2/stream/s")
        XCTAssertEqual(PlaybackGatewayURL.redacted("https://silo.example/d/\(token)/x"), "https://silo.example/d/\(token)/x",
                       "only a gateway URL holds a token")
    }

    func testADirectOnlyStopIsPassedOn() async throws {
        let (plan, raw) = try decision()
        do {
            _ = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner) { _, _ in throw DirectOnlyUnavailable() }
            XCTFail("expected the stop")
        } catch {
            XCTAssertTrue(error is DirectOnlyUnavailable, "\(error)")
        }
    }

    func testARegularPlanSurvivesAClientThatFailed() async throws {
        let (plan, raw) = try decision()
        let opened = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner) { _, _ in
            throw DirectConnectionsClosed()
        }
        XCTAssertEqual(opened.plan, plan)
        XCTAssertNil(opened.route)
    }

    func testAPlanLeftOnTheAppsStackPlaysAsTheServerSentIt() async throws {
        let (plan, raw) = try decision()
        let route = route(gateway: false, transport: .regular)
        let opened = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner) { _, _ in
            OpenedPlaybackPlan(plan: Data("ignored".utf8), route: route)
        }
        XCTAssertEqual(opened.plan, plan)
        XCTAssertEqual(opened.route, route)
    }

    func testAGatewayPlanPlaysThePlanTheClientReturned() async throws {
        let (plan, raw) = try decision()
        let gatewayURL = "http://127.0.0.1:54545/d/\(token)/api/v2/stream/11111111-1111-4111-8111-111111111111"
        let rewritten = Data(String(decoding: raw, as: UTF8.self)
            .replacingOccurrences(of: "\"/api/v2/stream/11111111-1111-4111-8111-111111111111\"", with: "\"\(gatewayURL)\"").utf8)
        let route = route(gateway: true, transport: .direct)
        let opened = try await PlaybackSessionBridge.openPlan(plan, raw: raw, owner: owner) { received, _ in
            XCTAssertEqual(received, raw, "the client gets the plan exactly as received")
            return OpenedPlaybackPlan(plan: rewritten, route: route)
        }
        XCTAssertEqual(opened.plan.stream.url, gatewayURL)
        XCTAssertEqual(opened.plan.planId, plan.planId)
        XCTAssertEqual(opened.route, route)
    }
}
