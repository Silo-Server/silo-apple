import Network
import XCTest
@testable import Silo

final class SiloControlTests: XCTestCase {
    /// The channel can be one that the next profile does not see. Two accounts
    /// on one server can have the same profile ID.
    @MainActor func testWhatIsKnownOfAChannelGoesWithItsProfile() async throws {
        for next in [AccountScope(serverId: "server", localAccountId: "one", profileId: "pip"),
                     AccountScope(serverId: "server", localAccountId: "two", profileId: "ada")] {
            try await checkWhatIsKnownOfAChannel(goesWhen: next)
        }
    }

    @MainActor private func checkWhatIsKnownOfAChannel(goesWhen next: AccountScope) async throws {
        let first = AccountScope(serverId: "server", localAccountId: "one", profileId: "ada")
        var viewer = first, asked: [AccountScope] = []
        let info = SiloControlChannelInfo(read: { id in
            asked.append(viewer)
            guard viewer == first else { throw LiveTVFixtures.problem("not_found", status: 404) }
            return LiveTVOnNowPage(items: [LiveTVOnNowItem(channel: LiveTVChannel(id: id, name: "News"))],
                                   lineupRevision: "1", serverTime: Date(), timezone: "UTC")
        }, viewer: { viewer })
        info.follow("ch-5")
        for _ in 0..<200 where info.item == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(info.item?.id, "ch-5")
        viewer = next
        XCTAssertNil(info.item, "gone at once")
        info.follow("ch-5")
        for _ in 0..<200 where asked.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(asked, [first, next])
        XCTAssertNil(info.item)
    }

    /// A TV that cannot say where live is does not claim to be there.
    func testLiveIsOnlyWhatTheTVSaysIsLive() {
        func channel(_ live: Double?) -> SiloControlChannelState {
            SiloControlChannelState(id: "one", kind: SiloControlChannelState.Kind.live, canPause: true, seekStart: 0, livePosition: live, requestId: nil)
        }
        XCTAssertTrue(channel(100).isLive(at: 98, isPlaying: true))
        XCTAssertFalse(channel(100).isLive(at: 98, isPlaying: false))
        XCTAssertFalse(channel(100).isLive(at: 60, isPlaying: true))
        XCTAssertFalse(channel(nil).isLive(at: 60, isPlaying: true))
    }

    func testGenericAppleTVUsesBonjourNameAndTracksRenames() throws {
        let type = SiloControlProtocol.serviceType
        func target(_ instance: String) throws -> SiloControlTarget {
            try XCTUnwrap(SiloControlBrowser.makeTarget(
                txt: ["id": "tv", "name": "Apple TV", "server": "home"],
                endpoint: .service(name: instance, type: type, domain: "local.", interface: nil),
                serviceType: type
            ))
        }
        let den = try target("Den")
        XCTAssertEqual(den.name, "Apple TV")
        XCTAssertEqual(den.pickerTitle, "Den")
        XCTAssertEqual(den.deviceLabel, "Apple TV")
        XCTAssertEqual(SiloControlClient.unreachableMessage(for: den), "Couldn't reach Den.")
        let renamed = try target("Bedroom")
        XCTAssertEqual(den.id, renamed.id)
        XCTAssertNotEqual(den, renamed)
        let generic = try target("Apple TV")
        XCTAssertEqual(generic.name, "Apple TV")
        XCTAssertNil(generic.deviceLabel)
    }

    func testDuplicateTVNamesGetDistinctShortSuffixes() {
        let targets = ["a1234", "b1234", "c5678"].map {
            SiloControlTarget(id: $0, name: "Den", endpoint: .hostPort(host: "localhost", port: 1234),
                              serverId: "home", serverName: nil, protocolVersion: 2)
        }
        XCTAssertNil(targets[0].distinguishingSuffix(in: [targets[0]]))
        XCTAssertEqual(targets.compactMap { $0.distinguishingSuffix(in: targets) }, ["a1234", "b1234", "5678"])
    }

    func testNamedTVKeepsFriendlyNameOverOpaqueServiceInstance() throws {
        let type = SiloControlProtocol.serviceType
        let target = try XCTUnwrap(SiloControlBrowser.makeTarget(
            txt: ["name": "Den TV", "server": "home"],
            endpoint: .service(name: "SiloCast-12345678", type: type, domain: "local.", interface: nil),
            serviceType: type
        ))
        XCTAssertEqual(target.pickerTitle, "Den TV")
        XCTAssertNil(target.deviceLabel)
    }

    private func roundTrip(_ message: SiloControlMessage) throws -> SiloControlMessage {
        let data = try JSONEncoder().encode(message)
        return try JSONDecoder().decode(SiloControlMessage.self, from: data)
    }

    func testPingPongRoundTrip() throws {
        XCTAssertEqual(try roundTrip(.ping), .ping)
        XCTAssertEqual(try roundTrip(.pong), .pong)
    }

    func testProtocolNegotiatesHighestCommonVersion() {
        XCTAssertEqual(SiloControlProtocol.negotiatedVersion(with: [1]), 1)
        XCTAssertEqual(SiloControlProtocol.negotiatedVersion(with: [1, 2]), 2)
        XCTAssertNil(SiloControlProtocol.negotiatedVersion(with: [3]))
    }

    /// The phone approves only the request the TV challenged with: same
    /// match code, opened for remote playback, ending in a temporary session.
    /// A full device sign-in with the same code is never approved here.
    @MainActor func testHandoffApprovesOnlyATemporaryRemotePlaybackRequest() {
        let challenge = SiloControlHandoffChallenge(requestId: "request-1", userCode: "ABCD-1234",
            matchCode: "42", expiresAt: "2026-01-02T03:14:05Z")
        func lookup(match: String = "42", purpose: String = "remote_playback", temporary: Bool = true) -> DeviceLookupResponse {
            DeviceLookupResponse(matchCode: match, deviceName: "TV", devicePlatform: "tvos", status: "pending",
                clientPurpose: purpose, temporary: temporary)
        }
        XCTAssertTrue(SiloControlClient.isRemotePlaybackHandoff(lookup(), answering: challenge))
        XCTAssertFalse(SiloControlClient.isRemotePlaybackHandoff(lookup(match: "43"), answering: challenge))
        XCTAssertFalse(SiloControlClient.isRemotePlaybackHandoff(lookup(purpose: "device_login"), answering: challenge))
        XCTAssertFalse(SiloControlClient.isRemotePlaybackHandoff(lookup(temporary: false), answering: challenge))
    }

    func testHandoffOfferDecodesWithoutDisplayMetadata() throws {
        let data = Data(
            #"{"type":"handoff_offer","v":2,"handoffOffer":{"requestId":"request-1","serverId":"server-1","serverURL":"https://silo.example","profileId":"profile-1"}}"#
                .utf8
        )
        guard case .handoffOffer(let offer) = try JSONDecoder().decode(SiloControlMessage.self, from: data) else {
            return XCTFail("Expected a handoff offer")
        }
        XCTAssertNil(offer.serverName)
        XCTAssertNil(offer.profileName)
    }

    func testHandoffOfferCarriesIdentityAndEndpointsOptionally() throws {
        let offer = SiloControlHandoffOffer(
            requestId: "request-1",
            serverId: "server-1",
            serverURL: "https://silo.overlay.example",
            serverName: "Home",
            profileId: "profile-1",
            profileName: "Alex",
            serverIdentity: "96c1bd08-b839-4d47-980e-57d4e7a44cfa",
            serverEndpoints: [
                ServerEndpoint(url: "https://silo.example", kind: .public),
                ServerEndpoint(url: "https://silo.overlay.example", kind: .provider, provider: "tailscale", displayName: "Tailscale"),
            ]
        )
        XCTAssertEqual(try roundTrip(.handoffOffer(offer)), .handoffOffer(offer))

        let hello = SiloControlHello(
            role: .tv, deviceName: "TV", deviceId: "tv-1", serverId: "server-1", serverName: "Home",
            supportedVersions: [1, 2], serverIdentity: "96c1bd08-b839-4d47-980e-57d4e7a44cfa"
        )
        XCTAssertEqual(try roundTrip(.hello(hello)), .hello(hello))

        // The keys stay off the wire when unset, so a v2 peer that predates
        // them never sees an unexpected value.
        let legacyOffer = SiloControlHandoffOffer(
            requestId: "r", serverId: "s", serverURL: "https://silo.example",
            serverName: nil, profileId: "p", profileName: nil
        )
        let data = try JSONEncoder().encode(SiloControlMessage.handoffOffer(legacyOffer))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let body = try XCTUnwrap(json["handoffOffer"] as? [String: Any])
        XCTAssertNil(body["serverIdentity"])
        XCTAssertNil(body["serverEndpoints"])
    }

    func testServerIdentityMatchesURLCapitalizationAcrossDevices() {
        let phone = ServerRegistry.serverId(for: "https://Media.Example.test")
        let tv = ServerRegistry.serverId(for: "HTTPS://media.example.test/")

        XCTAssertNotEqual(phone, tv, "persisted registry keys remain unchanged")
        XCTAssertTrue(ServerRegistry.serverIdsMatch(phone, tv))
    }

    func testServerIdentityMatchesDefaultPortsButNotDifferentOrigins() {
        let canonical = ServerRegistry.serverId(for: "https://media.example.test/library")
        let explicitDefault = ServerRegistry.serverId(for: "https://MEDIA.example.test:443/library/")
        let otherPort = ServerRegistry.serverId(for: "https://media.example.test:8443/library")
        let otherScheme = ServerRegistry.serverId(for: "http://media.example.test/library")
        let pathCase = ServerRegistry.serverId(for: "https://media.example.test/Library")

        XCTAssertTrue(ServerRegistry.serverIdsMatch(canonical, explicitDefault))
        XCTAssertFalse(ServerRegistry.serverIdsMatch(canonical, otherPort))
        XCTAssertFalse(ServerRegistry.serverIdsMatch(canonical, otherScheme))
        XCTAssertFalse(ServerRegistry.serverIdsMatch(canonical, pathCase))
    }

    func testServerIdentityDecoderRequiresAValidRoundTrippingHTTPURL() {
        let original = "https://Média.example.test:443/silo?mode=A#top"
        let serverId = ServerRegistry.serverId(for: original)

        XCTAssertEqual(ServerRegistry.url(forServerId: serverId), original)
        XCTAssertNil(ServerRegistry.url(forServerId: "not-a-registry-id"))
        XCTAssertNil(ServerRegistry.url(forServerId: ServerRegistry.serverId(for: "file:///tmp/silo")))
        XCTAssertFalse(ServerRegistry.serverIdsMatch(nil, serverId))
        XCTAssertTrue(ServerRegistry.serverIdsMatch("future-format", "future-format"))
        XCTAssertFalse(ServerRegistry.serverIdsMatch("future-format-a", "future-format-b"))
    }
}

extension SiloControlTests {
    @MainActor func testSeekAndPauseDoNotFollowTheNextTitleOrReload() {
        let clock = RemotePlaybackClock()
        let start = Date(timeIntervalSince1970: 1000)
        clock.ingest(.fixture(currentTime: 15, duration: 1800, sessionId: "first"), asOf: start)
        for (content, session) in [("next", "second"), ("next", "reload")] {
            clock.setOptimisticTime(900, asOf: start)
            clock.setOptimisticPlaying(false, asOf: start)
            let received = start.addingTimeInterval(0.07)
            clock.ingest(.fixture(currentTime: 1, duration: 1800, contentId: content, sessionId: session), asOf: received)
            XCTAssertEqual(clock.displayTime(asOf: received), 1)
            XCTAssertTrue(clock.isPlaying(asOf: received))
        }
    }

    @MainActor func testRejectedPauseAndSeekRestoreTheTVClockAtItsPlaybackSpeed() {
        let clock = RemotePlaybackClock()
        let start = Date(timeIntervalSince1970: 1000)
        clock.ingest(.fixture(currentTime: 10, playbackSpeed: 1.5), asOf: start)
        clock.setOptimisticPlaying(false, asOf: start.addingTimeInterval(1))
        let rejected = start.addingTimeInterval(3)
        clock.reject(.pause, asOf: rejected)
        XCTAssertEqual(clock.displayTime(asOf: rejected), 14.5)
        clock.setOptimisticTime(70, asOf: rejected)
        clock.ingest(.fixture(isPlaying: false, currentTime: 19), asOf: start.addingTimeInterval(4))
        let later = start.addingTimeInterval(6)
        clock.reject(.seek, asOf: later)
        XCTAssertEqual(clock.displayTime(asOf: later), 19)
    }

    @MainActor func testClockInterpolatesWhilePlaying() {
        let clock = RemotePlaybackClock()
        let t0 = Date(timeIntervalSince1970: 1000)
        clock.ingest(.fixture(), asOf: t0)
        XCTAssertEqual(clock.displayTime(asOf: t0.addingTimeInterval(3)), 3, accuracy: 0.01)
    }

    @MainActor func testClockClampsToDuration() {
        let clock = RemotePlaybackClock()
        let t0 = Date(timeIntervalSince1970: 1000)
        clock.ingest(.fixture(), asOf: t0)
        XCTAssertEqual(clock.displayTime(asOf: t0.addingTimeInterval(999)), 100, accuracy: 0.01)
    }

    @MainActor func testOptimisticPlayingWinsUntilConfirmed() {
        let clock = RemotePlaybackClock()
        let t0 = Date(timeIntervalSince1970: 1000)
        clock.ingest(.fixture(isPlaying: false), asOf: t0)
        clock.setOptimisticPlaying(true, asOf: t0)
        // Optimistic override wins within the window (evaluated against the
        // injected clock, not the wall clock).
        XCTAssertTrue(clock.isPlaying(asOf: t0))
        clock.ingest(.fixture(isPlaying: true), asOf: t0.addingTimeInterval(0.5))
        XCTAssertTrue(clock.isPlaying(asOf: t0.addingTimeInterval(0.5)))
    }

    @MainActor func testOptimisticSeekHoldsUntilSnapshotCatchesUp() {
        let clock = RemotePlaybackClock()
        let t0 = Date(timeIntervalSince1970: 1000)
        clock.ingest(.fixture(isPlaying: false, currentTime: 10), asOf: t0)
        // Scrub to 1200s; a stale snapshot still reporting ~10s must not snap
        // the scrubber back.
        clock.setOptimisticTime(1200, asOf: t0)
        clock.ingest(.fixture(isPlaying: false, currentTime: 10, duration: 3000),
                     asOf: t0.addingTimeInterval(0.5))
        XCTAssertEqual(clock.displayTime(asOf: t0.addingTimeInterval(0.5)), 1200, accuracy: 0.01)
        // Once the TV confirms the seek, the clock tracks it again.
        clock.ingest(.fixture(isPlaying: false, currentTime: 1200, duration: 3000),
                     asOf: t0.addingTimeInterval(1.0))
        XCTAssertEqual(clock.displayTime(asOf: t0.addingTimeInterval(1.0)), 1200, accuracy: 0.01)
    }
}

extension SiloControlTests {
    func testHeldVolumeSurvivesAStaleReplyMidBurst() {
        var reconciler = RemoteVolumeReconciler()
        let t0 = Date(timeIntervalSince1970: 1000)
        // Two hardware steps before the TV answers either one.
        reconciler.requested(0.5625, at: t0)
        reconciler.requested(0.625, at: t0.addingTimeInterval(0.1))
        // The reply to the first step must not rewind the level, or the next
        // step would recompute 0.625 and the second press would be lost.
        XCTAssertEqual(reconciler.reconcile(inbound: 0.5625, at: t0.addingTimeInterval(0.2)),
                       0.625, accuracy: 0.0001)
        // Once the TV catches up, its value is authoritative again.
        XCTAssertEqual(reconciler.reconcile(inbound: 0.625, at: t0.addingTimeInterval(0.3)),
                       0.625, accuracy: 0.0001)
        XCTAssertEqual(reconciler.reconcile(inbound: 0.2, at: t0.addingTimeInterval(0.4)),
                       0.2, accuracy: 0.0001)
    }

    func testHeldVolumeIsReleasedWhenTheWindowLapses() {
        var reconciler = RemoteVolumeReconciler()
        let t0 = Date(timeIntervalSince1970: 1000)
        reconciler.requested(0.9, at: t0)
        // A dropped command, or a change made on the TV itself, must not leave
        // the remote showing a level the TV does not have.
        let lapsed = t0.addingTimeInterval(RemoteVolumeReconciler.window + 0.1)
        XCTAssertEqual(reconciler.reconcile(inbound: 0.3, at: lapsed), 0.3, accuracy: 0.0001)
    }

    func testMuteClearsTheHeldVolume() {
        var reconciler = RemoteVolumeReconciler()
        let t0 = Date(timeIntervalSince1970: 1000)
        reconciler.requested(0.9, at: t0)
        reconciler.clear()
        XCTAssertEqual(reconciler.reconcile(inbound: 0.3, at: t0.addingTimeInterval(0.1)),
                       0.3, accuracy: 0.0001)
    }
}

private extension SiloControlPlaybackState {
    static func fixture(isPlaying: Bool = true, currentTime: Double = 0, duration: Double = 100,
                        playbackSpeed: Double = 1.0, contentId: String = "c", sessionId: String? = nil) -> SiloControlPlaybackState {
        SiloControlPlaybackState(
            contentId: contentId, sessionId: sessionId, title: "T", subtitle: nil,
            isPlaying: isPlaying, isLoading: false, isBuffering: false,
            currentTime: currentTime, duration: duration,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: playbackSpeed, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: false,
            volume: 1.0, isMuted: false, hasNextEpisode: false, nextEpisodeTitle: nil,
            error: nil)
    }
}

// MARK: - Several controllers on one TV (phone side)

final class SiloControlPhoneMultiControllerTests: XCTestCase {
    func testOlderTVsCloseOnlyForATakeoverOrDisconnectSoThePhoneForgetsThem() {
        for reason in [nil, SiloControlCloseReason.timeout, SiloControlCloseReason.replaced] {
            XCTAssertEqual(
                SiloControlClosePolicy.response(reason: reason, tvKeepsOtherControllers: false),
                .letGo(forgetTarget: true)
            )
        }
    }

    func testMultiControllerTVsSayWhyTheyClosed() {
        func response(_ reason: String?) -> SiloControlCloseResponse {
            SiloControlClosePolicy.response(reason: reason, tvKeepsOtherControllers: true)
        }
        XCTAssertEqual(response(SiloControlCloseReason.timeout), .reconnect)
        XCTAssertEqual(response(SiloControlCloseReason.tvDisconnected), .letGo(forgetTarget: true))
        XCTAssertEqual(response(nil), .letGo(forgetTarget: true))
        XCTAssertEqual(response(SiloControlCloseReason.replaced), .letGo(forgetTarget: false))
        XCTAssertEqual(response(SiloControlCloseReason.tooManyControllers), .letGo(forgetTarget: false))
        XCTAssertEqual(response("from_a_newer_tv"), .letGo(forgetTarget: false))
    }

    func testReplacePromptNamesWhoIsWatchingWhat() {
        let pending = SiloControlPendingReplace(
            play: .title(Self.request),
            scope: nil,
            nowPlaying: SiloControlNowPlayingSummary(
                contentId: "e1", title: "Pilot", subtitle: "Severance · S1E1",
                profileName: "Alex", controllerName: nil
            ),
            tvName: "Living Room",
            fallbackMessage: "unused"
        )
        XCTAssertEqual(pending.message, "Alex is watching Severance · S1E1 · Pilot on Living Room. Play yours instead?")
    }

    func testReplacePromptFallsBackToTheTVsWording() {
        let pending = SiloControlPendingReplace(
            play: .title(Self.request), scope: nil, nowPlaying: nil, tvName: "Living Room",
            fallbackMessage: "Someone is watching a title on this TV."
        )
        XCTAssertEqual(pending.message, "Someone is watching a title on this TV.")
    }

    func testResumeTokenIsOfferedOnlyForTheSameTVServerAndProfile() {
        var tokens = SiloControlResumeTokens()
        tokens.store("tok", tvId: "tv1", serverId: "srv", profileId: "alex")
        XCTAssertEqual(tokens.token(tvId: "tv1", serverId: "srv", profileId: "alex"), "tok")
        XCTAssertNil(tokens.token(tvId: "tv2", serverId: "srv", profileId: "alex"))
        XCTAssertNil(tokens.token(tvId: "tv1", serverId: "srv", profileId: "sam"))
        XCTAssertNil(tokens.token(tvId: "tv1", serverId: "other", profileId: "alex"))
    }

    /// A ready from an older TV carries no token and must not erase one.
    func testAMissingTokenKeepsTheStoredOne() {
        var tokens = SiloControlResumeTokens()
        tokens.store("tok", tvId: "tv1", serverId: "srv", profileId: "alex")
        tokens.store(nil, tvId: "tv1", serverId: "srv", profileId: "alex")
        XCTAssertEqual(tokens.token(tvId: "tv1", serverId: "srv", profileId: "alex"), "tok")
    }

    /// The same words silo-android's phone sends, so either TV shows the same "Starting" line.
    func testOfferTitleNamesAnEpisodeBySeriesAndNumber() {
        XCTAssertEqual(
            SiloControlOfferTitle.make(type: "episode", title: "Pilot", seriesTitle: "Severance", seasonNumber: 1, episodeNumber: 2),
            "Severance · S1 · E2"
        )
        XCTAssertEqual(
            SiloControlOfferTitle.make(type: "Episodes", title: "Pilot", seriesTitle: "Severance", seasonNumber: 1, episodeNumber: 2),
            "Severance · S1 · E2"
        )
        XCTAssertEqual(
            SiloControlOfferTitle.make(type: "episode", title: "Pilot", seriesTitle: " ", seasonNumber: 1, episodeNumber: 2),
            "Pilot"
        )
        XCTAssertEqual(
            SiloControlOfferTitle.make(type: "movie", title: "Oak Street", seriesTitle: "Ignored", seasonNumber: nil, episodeNumber: nil),
            "Oak Street"
        )
        XCTAssertEqual(
            SiloControlOfferTitle.make(type: "episode", title: "Final", seriesTitle: "League", seasonNumber: 2026, episodeNumber: 12,
                                       episodeLabels: "air_date", airDate: "2026-11-20"),
            "League · Nov 20, 2026"
        )
        XCTAssertNil(SiloControlOfferTitle.make(type: "movie", title: "  ", seriesTitle: nil, seasonNumber: nil, episodeNumber: nil))
    }

    func testOfferTitleTravelsOnTheWireOnlyWhenSet() throws {
        let offer = SiloControlHandoffOffer(
            requestId: "r", serverId: "s", serverURL: "https://silo.example",
            serverName: nil, profileId: "p", profileName: nil, title: "Oak Street"
        )
        let data = try JSONEncoder().encode(SiloControlMessage.handoffOffer(offer))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((json["handoffOffer"] as? [String: Any])?["title"] as? String, "Oak Street")

        var untitled = offer
        untitled.title = nil
        let bare = try JSONEncoder().encode(SiloControlMessage.handoffOffer(untitled))
        let bareJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bare) as? [String: Any])
        XCTAssertNil((bareJSON["handoffOffer"] as? [String: Any])?["title"])
    }

    @MainActor func testHandshakeRecordsTheTVsFeatures() {
        let handshake = SiloControlHandshake()
        XCTAssertFalse(handshake.tvSupports(SiloControlFeature.presence))
        handshake.receive(.hello(SiloControlHello(
            role: .tv, deviceName: "Living Room", deviceId: "tv1", serverId: "srv", serverName: nil,
            supportedVersions: [2], features: [SiloControlFeature.presence]
        )))
        XCTAssertTrue(handshake.tvSupports(SiloControlFeature.presence))
        XCTAssertFalse(handshake.tvSupports(SiloControlFeature.multiController))
    }

    @MainActor func testReplaceRefusalSurfacesWhatIsPlaying() async {
        let handshake = SiloControlHandshake()
        let nowPlaying = SiloControlNowPlayingSummary(
            contentId: "c1", title: "Dune", subtitle: nil, profileName: "Alex", controllerName: nil
        )
        handshake.beginHandoff(requestId: "r1")
        handshake.receive(.handoffCancel(SiloControlHandoffCancel(
            requestId: "r1",
            reason: SiloControlHandoffCancelReason.replaceConfirmationRequired,
            message: "Alex is watching Dune on this TV.",
            nowPlaying: nowPlaying
        )))
        do {
            _ = try await handshake.firstReply(to: "r1", within: .seconds(1))
            XCTFail("expected a replace refusal")
        } catch {
            XCTAssertEqual(
                error as? SiloControlHandoffError,
                .replaceConfirmationRequired(nowPlaying, message: "Alex is watching Dune on this TV.")
            )
        }
    }

    @MainActor func testEndedHandoffRejectsALateReadyWithoutWaitingForTimeout() async {
        let handshake = SiloControlHandshake()
        handshake.beginHandoff(requestId: "old")
        handshake.endHandoff()
        handshake.receive(.handoffReady(SiloControlHandoffReady(
            requestId: "old", serverId: "s", profileId: "p", sessionExpiresAt: "later", reused: true
        )))
        do {
            _ = try await handshake.ready(for: "old", within: .zero)
            XCTFail("a stopped offer cannot become ready")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor func testEmptyRefusalUsesLocalizedCancellation() async {
        let handshake = SiloControlHandshake()
        handshake.beginHandoff(requestId: "offer")
        handshake.receive(.handoffCancel(.init(requestId: "offer", reason: "declined", message: "  ")))
        do {
            _ = try await handshake.firstReply(to: "offer", within: .zero)
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertEqual(error as? SiloControlHandoffError,
                           .cancelled(AppLanguage.string(.castRemoteErrorSetupCancelled)))
        }
    }

    @MainActor func testOtherRefusalsStayPlainCancellations() async {
        let handshake = SiloControlHandshake()
        handshake.beginHandoff(requestId: "r1")
        handshake.receive(.handoffCancel(SiloControlHandoffCancel(
            requestId: "r1", reason: SiloControlHandoffCancelReason.superseded, message: "Sam started playing."
        )))
        do {
            _ = try await handshake.firstReply(to: "r1", within: .seconds(1))
            XCTFail("expected a cancellation")
        } catch {
            XCTAssertEqual(error as? SiloControlHandoffError, .cancelled("Sam started playing."))
        }
    }

    private static let request = SiloControlPlaybackRequest(
        contentId: "c2", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil,
        startFromBeginning: false, resumePosition: nil
    )

    // MARK: - Pending launch transition reconciliation

    func testSameTitleRestartCanCompleteOnNewSessionBeforeLoadingTick() {
        var launch = SiloControlPendingLaunch(contentId: "c", isSwitching: true,
                                              replacingContentId: "c", phase: .starting)
        launch.replacingSessionId = "outgoing"
        XCTAssertNotNil(SiloControlLaunchTransition.reconcile(launch, with: .fixture(sessionId: "outgoing")))
        XCTAssertNil(SiloControlLaunchTransition.reconcile(launch, with: .fixture(sessionId: "replacement")))
    }

    func testLateReceiptsAndOldRevisionsCannotUndoNewerInput() throws {
        var tracker = SiloControlCommandTracker()
        var play = SiloControlCommand.play
        var pause = SiloControlCommand.pause
        tracker.tag(&play, session: "first")
        tracker.tag(&pause, session: "first")
        XCTAssertNil(tracker.take(try XCTUnwrap(play.commandId)))
        XCTAssertEqual(tracker.take(try XCTUnwrap(pause.commandId))?.name, .pause)
        XCTAssertNil(tracker.take(try XCTUnwrap(pause.commandId)))
        XCTAssertTrue(tracker.accept(revision: 8))
        XCTAssertFalse(tracker.accept(revision: 7))
        tracker.resetPlayback()
        XCTAssertFalse(tracker.accept(revision: 8))
        XCTAssertTrue(tracker.accept(revision: 9))
        XCTAssertTrue(tracker.accept(revision: nil))
    }

    func testContextReceiptsRemainIndependentWhileNextStarts() throws {
        var tracker = SiloControlCommandTracker()
        var skip = SiloControlCommand(name: .contextAction, value: "intro")
        var keep = SiloControlCommand(name: .contextAction, value: "keep")
        var next = SiloControlCommand.playNext
        let offers = [SiloControlContextAction(id: "intro", name: "skip_intro"),
                      SiloControlContextAction(id: "keep", name: "keep_watching")]
        _ = tracker.reconcile(offers)
        XCTAssertTrue(tracker.consume(action: "intro"))
        tracker.tag(&skip, session: "s")
        XCTAssertTrue(tracker.consume(action: "keep"))
        tracker.tag(&keep, session: "s")
        let launch = UUID()
        tracker.tag(&next, session: "s", launchId: launch)
        let rejected = try XCTUnwrap(tracker.take(try XCTUnwrap(skip.commandId), accepted: false))
        XCTAssertNil(rejected.launchId)
        XCTAssertEqual(tracker.availableActions, [offers[0]])
        XCTAssertEqual(tracker.take(try XCTUnwrap(keep.commandId))?.name, .contextAction)
        XCTAssertEqual(tracker.take(try XCTUnwrap(next.commandId))?.launchId, launch)
    }

    /// The remote draws a button for each, whatever a TV sends.
    func testAStateWithAThousandActionsLeavesOneOfEachKnownAction() {
        var tracker = SiloControlCommandTracker()
        let real = [SiloControlContextAction(id: "next", name: "play_next", remainingSeconds: 9),
                    SiloControlContextAction(id: "keep", name: "keep_watching")]
        XCTAssertEqual(tracker.reconcile(real), real)
        let known = ["skip_intro", "skip_recap", "skip_credits", "keep_watching", "play_next"]
        let flood = (0..<1_000).map { SiloControlContextAction(id: String($0), name: (known + ["unknown"])[$0 % 6]) }
        XCTAssertEqual(tracker.reconcile(flood)?.map(\.name), known)
        let sameId = known.map { SiloControlContextAction(id: "same", name: $0) }
        XCTAssertEqual(tracker.reconcile(sameId), [sameId[0]])
    }

    func testConsumedPillStaysHiddenThroughQueuedCountdownTicks() {
        var tracker = SiloControlCommandTracker()
        XCTAssertTrue(tracker.consume(action: "skip"))
        XCTAssertFalse(tracker.consume(action: "skip"))
        let tick = [SiloControlContextAction(id: "skip", name: "skip_intro", remainingSeconds: 3)]
        XCTAssertEqual(tracker.reconcile(tick), [])
        let next = [SiloControlContextAction(id: "next", name: "play_next")]
        XCTAssertEqual(tracker.reconcile(next), next)
    }

    func testLaunchTransitionHoldsBeforeStartingAndIgnoresOutgoingTitleFrames() {
        let stateA = SiloControlPlaybackState(
            contentId: "item-a", sessionId: "s-a", title: "Movie A", subtitle: nil,
            isPlaying: true, isLoading: false, isBuffering: false,
            currentTime: 120, duration: 3600,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: false, nextEpisodeTitle: nil, error: nil
        )
        let preparing = SiloControlPendingLaunch(
            contentId: "item-b", title: "Movie B", isSwitching: true,
            replacingContentId: "item-a", phase: .preparing
        )
        XCTAssertEqual(SiloControlLaunchTransition.reconcile(preparing, with: stateA), preparing)

        var starting = preparing
        starting.phase = .starting
        // Stale frame from Item A must not dismiss Item B's switching state.
        XCTAssertEqual(SiloControlLaunchTransition.reconcile(starting, with: stateA), starting)

        // Item B loading frame keeps the switching state active and adopts real metadata.
        let loadingB = SiloControlPlaybackState(
            contentId: "item-b", sessionId: "s-b", title: "Movie B Extended", subtitle: "2026",
            isPlaying: false, isLoading: true, isBuffering: false,
            currentTime: 0, duration: 5400,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: false, nextEpisodeTitle: nil, error: nil
        )
        let afterLoading = SiloControlLaunchTransition.reconcile(starting, with: loadingB)
        XCTAssertEqual(afterLoading?.hasSeenTargetLoading, true)
        XCTAssertEqual(afterLoading?.title, "Movie B Extended")
        XCTAssertEqual(afterLoading?.subtitle, "2026")

        // First playing frame for Item B completes the transition.
        let playingB = SiloControlPlaybackState(
            contentId: "item-b", sessionId: "s-b", title: "Movie B Extended", subtitle: "2026",
            isPlaying: true, isLoading: false, isBuffering: false,
            currentTime: 0.2, duration: 5400,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: false, nextEpisodeTitle: nil, error: nil
        )
        XCTAssertNil(SiloControlLaunchTransition.reconcile(afterLoading!, with: playingB))
    }

    func testLaunchTransitionSameItemReloadWaitsForLoadingAckAndClearsOnError() {
        let playingA = SiloControlPlaybackState(
            contentId: "item-a", sessionId: "s-a", title: "Movie A", subtitle: nil,
            isPlaying: true, isLoading: false, isBuffering: false,
            currentTime: 600, duration: 3600,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: false, nextEpisodeTitle: nil, error: nil
        )
        let reload = SiloControlPendingLaunch(
            contentId: "item-a", title: "Movie A", isSwitching: true,
            replacingContentId: "item-a", phase: .starting
        )
        // Stale pre-reload frame before TV flips `isLoading` keeps the pending state.
        let stillWaiting = SiloControlLaunchTransition.reconcile(reload, with: playingA)
        XCTAssertNotNil(stillWaiting)
        XCTAssertEqual(stillWaiting?.hasSeenTargetLoading, false)

        let erroredA = SiloControlPlaybackState(
            contentId: "item-a", sessionId: nil, title: "Movie A", subtitle: nil,
            isPlaying: false, isLoading: false, isBuffering: false,
            currentTime: 0, duration: 0,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: false, nextEpisodeTitle: nil, error: "Stream failed"
        )
        XCTAssertNil(SiloControlLaunchTransition.reconcile(reload, with: erroredA))
    }

    func testLaunchTransitionPlayNextAdoptsIncomingEpisodeId() {
        let playNext = SiloControlPendingLaunch(
            contentId: nil, title: "Episode 2", isSwitching: true,
            replacingContentId: "ep-1", phase: .starting
        )
        let ep1Playing = SiloControlPlaybackState(
            contentId: "ep-1", sessionId: "s1", title: "Episode 1", subtitle: nil,
            isPlaying: true, isLoading: false, isBuffering: false,
            currentTime: 1800, duration: 2400,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: true, nextEpisodeTitle: "Episode 2", error: nil
        )
        XCTAssertEqual(SiloControlLaunchTransition.reconcile(playNext, with: ep1Playing), playNext)

        let ep2Loading = SiloControlPlaybackState(
            contentId: "ep-2", sessionId: nil, title: "Loading", subtitle: nil,
            isPlaying: false, isLoading: true, isBuffering: false,
            currentTime: 0, duration: 0,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true, volume: 1.0, isMuted: false,
            hasNextEpisode: false, nextEpisodeTitle: nil, error: nil
        )
        let adopted = SiloControlLaunchTransition.reconcile(playNext, with: ep2Loading)
        XCTAssertEqual(adopted?.contentId, "ep-2")
        // Placeholder "Loading" must not overwrite the known next episode title.
        XCTAssertEqual(adopted?.title, "Episode 2")
        XCTAssertEqual(adopted?.hasSeenTargetLoading, true)
    }

    func testMetadataSeedPreservesEpisodeSpoilerProvenancePerSlot() throws {
        let hideSpoilers = EpisodeSpoilerSettings(hidesImages: true, hidesOverviews: false)
        let decoder = HTTPClient.makeJSONDecoder()
        let episodeJSON = #"""
            {
                "content_id": "ep-42",
                "type": "episode",
                "title": "The Reveal",
                "status": "available",
                "genres": [],
                "keywords": [],
                "cast": [],
                "crew": [],
                "versions": [],
                "subtitles": [],
                "series_title": "Mystery Show",
                "season_number": 2,
                "episode_number": 5,
                "poster_url": "https://img.example/ep42-still.jpg",
                "poster_is_episode_still": true,
                "backdrop_url": "https://img.example/ep42-backdrop.jpg",
                "backdrop_is_episode_still": false,
                "series_poster_url": "https://img.example/series-poster.jpg"
            }
            """#
        let wire = try decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(episodeJSON.utf8))
        let unwatchedEpisode = try ItemDetail(catalog: wire)
        let seed = SiloControlPendingLaunch.MetadataSeed.from(unwatchedEpisode)

        XCTAssertEqual(seed.posterSlot?.hidesSpoiler(with: hideSpoilers), true)
        XCTAssertEqual(seed.posterSlot?.hidesSpoiler(with: .off), false)
        // Backdrop explicitly marked non-still and series poster tile stay visible.
        XCTAssertEqual(seed.backdropSlot?.hidesSpoiler(with: hideSpoilers), false)
        XCTAssertEqual(seed.tilePosterSlot?.url, "https://img.example/series-poster.jpg")
        XCTAssertEqual(seed.tilePosterSlot?.hidesSpoiler(with: hideSpoilers), false)

        // A watched episode still is never hidden.
        let watchedSlot = SiloControlArtworkSlot(
            url: "https://img.example/ep42-still.jpg",
            isEpisode: true,
            watchState: EpisodeWatchState(played: true),
            isEpisodeStill: true
        )
        XCTAssertFalse(watchedSlot.hidesSpoiler(with: hideSpoilers))

        // Movie artwork is never hidden.
        let movieSlot = SiloControlArtworkSlot(
            url: "https://img.example/movie.jpg",
            isEpisode: false,
            watchState: nil,
            isEpisodeStill: false
        )
        XCTAssertFalse(movieSlot.hidesSpoiler(with: hideSpoilers))
    }

    private func remoteSelection(
        _ seed: SiloControlPendingLaunch.MetadataSeed
    ) -> SiloControlRemoteArtworkSelection {
        .resolve(
            pending: nil,
            resolvedPoster: seed.posterSlot,
            resolvedBackdrop: seed.backdropSlot,
            resolvedTilePoster: seed.tilePosterSlot,
            resolvedAspectRatio: seed.posterAspectRatio,
            resolvedMatchesContent: true
        )
    }

    func testRemoteForegroundPrefersSeriesPosterForEpisodesAndPosterForMovies() throws {
        let hideSpoilers = EpisodeSpoilerSettings(hidesImages: true, hidesOverviews: false)
        let decoder = HTTPClient.makeJSONDecoder()

        let episodeWithBackdropJSON = #"""
            {
                "content_id": "ep-10",
                "type": "episode",
                "title": "My Wonderful Life",
                "status": "available",
                "genres": [],
                "keywords": [],
                "cast": [],
                "crew": [],
                "versions": [],
                "subtitles": [],
                "series_title": "Scrubs (2026)",
                "season_number": 2,
                "episode_number": 10,
                "poster_url": "https://img.example/ep10-still.jpg",
                "poster_is_episode_still": true,
                "backdrop_url": "https://img.example/scrubs-backdrop.jpg",
                "backdrop_is_episode_still": false,
                "series_poster_url": "https://img.example/scrubs-poster.jpg"
            }
            """#
        let episodeDetail = try ItemDetail(
            catalog: try decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(episodeWithBackdropJSON.utf8))
        )
        let episodeSeed = SiloControlPendingLaunch.MetadataSeed.from(episodeDetail)
        let episodeForeground = remoteSelection(episodeSeed).foreground
        XCTAssertEqual(episodeForeground?.url, "https://img.example/scrubs-poster.jpg")
        XCTAssertEqual(episodeForeground?.hidesSpoiler(with: hideSpoilers), false)
        XCTAssertEqual(remoteSelection(episodeSeed).foregroundAspectRatio, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(remoteSelection(episodeSeed).background?.url, "https://img.example/scrubs-backdrop.jpg")

        // When an episode has no backdrop anywhere, fall back to its still with spoiler protection.
        let stillOnlyJSON = #"""
            {
                "content_id": "ep-11",
                "type": "episode",
                "title": "Still Only",
                "status": "available",
                "genres": [],
                "keywords": [],
                "cast": [],
                "crew": [],
                "versions": [],
                "subtitles": [],
                "poster_url": "https://img.example/ep11-still.jpg",
                "poster_is_episode_still": true
            }
            """#
        let stillOnlyDetail = try ItemDetail(
            catalog: try decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(stillOnlyJSON.utf8))
        )
        let stillOnlySeed = SiloControlPendingLaunch.MetadataSeed.from(stillOnlyDetail)
        let stillOnlyForeground = remoteSelection(stillOnlySeed).foreground
        XCTAssertEqual(stillOnlyForeground?.url, "https://img.example/ep11-still.jpg")
        XCTAssertEqual(stillOnlyForeground?.hidesSpoiler(with: hideSpoilers), true)

        // When `backdrop_url` is itself an episode still, prefer `series_backdrop_url` (or parent series backdrop).
        let stillBackdropJSON = #"""
            {
                "content_id": "ep-12",
                "type": "episode",
                "title": "Legacy Still Backdrop",
                "status": "available",
                "genres": [],
                "keywords": [],
                "cast": [],
                "crew": [],
                "versions": [],
                "subtitles": [],
                "poster_url": "https://img.example/ep12-still.jpg",
                "poster_is_episode_still": true,
                "backdrop_url": "https://img.example/ep12-still.jpg",
                "backdrop_is_episode_still": true,
                "series_backdrop_url": "https://img.example/series-backdrop.jpg"
            }
            """#
        let stillBackdropDetail = try ItemDetail(
            catalog: try decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(stillBackdropJSON.utf8))
        )
        let stillBackdropSeed = SiloControlPendingLaunch.MetadataSeed.from(stillBackdropDetail)
        XCTAssertEqual(stillBackdropSeed.backdropSlot?.url, "https://img.example/series-backdrop.jpg")
        XCTAssertEqual(stillBackdropSeed.backdropSlot?.hidesSpoiler(with: hideSpoilers), false)

        // A parent series backdrop supplied out-of-band also promotes an episode's backdrop and 16:9 ratio.
        let parentFallbackJSON = #"""
            {
                "content_id": "ep-13",
                "type": "episode",
                "title": "Parent Backdrop Only",
                "status": "available",
                "genres": [],
                "keywords": [],
                "cast": [],
                "crew": [],
                "versions": [],
                "subtitles": []
            }
            """#
        let parentFallbackDetail = try ItemDetail(
            catalog: try decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(parentFallbackJSON.utf8))
        )
        let parentFallbackSeed = SiloControlPendingLaunch.MetadataSeed.from(
            parentFallbackDetail,
            seriesBackdropURL: "https://img.example/parent-series-backdrop.jpg"
        )
        XCTAssertEqual(parentFallbackSeed.backdropSlot?.url, "https://img.example/parent-series-backdrop.jpg")
        XCTAssertEqual(parentFallbackSeed.posterAspectRatio, 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(
            remoteSelection(parentFallbackSeed).foreground?.url,
            "https://img.example/parent-series-backdrop.jpg"
        )

        // Movies keep their 2:3 poster in the foreground and fall back to backdrop only when poster is absent.
        let movieJSON = #"""
            {
                "content_id": "mov-1",
                "type": "movie",
                "title": "The Movie",
                "status": "available",
                "genres": [],
                "keywords": [],
                "cast": [],
                "crew": [],
                "versions": [],
                "subtitles": [],
                "poster_url": "https://img.example/movie-poster.jpg",
                "backdrop_url": "https://img.example/movie-backdrop.jpg"
            }
            """#
        let movieDetail = try ItemDetail(
            catalog: try decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(movieJSON.utf8))
        )
        let movieSeed = SiloControlPendingLaunch.MetadataSeed.from(movieDetail)
        XCTAssertEqual(
            remoteSelection(movieSeed).foreground?.url,
            "https://img.example/movie-poster.jpg"
        )
        XCTAssertEqual(movieSeed.posterAspectRatio, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(
            SiloControlRemoteArtworkSelection.resolve(
                pending: nil, resolvedPoster: nil, resolvedBackdrop: movieSeed.backdropSlot,
                resolvedTilePoster: nil, resolvedAspectRatio: 16.0 / 9.0, resolvedMatchesContent: true
            ).foreground?.url,
            "https://img.example/movie-backdrop.jpg"
        )
    }

    /// When a pending launch has no artwork of its own (defaulting to a 2:3
    /// ratio) and the artwork resolver asynchronously loads a 16:9 parent
    /// series backdrop, the foreground aspect ratio must come from the resolver
    /// that supplied the selected image rather than the stale pending fallback.
    func testRemoteArtworkSelectionUsesAspectRatioFromWinningSource() {
        let pendingEpisodeWithoutArt = SiloControlPendingLaunch(
            contentId: "ep-no-art",
            posterSlot: nil,
            backdropSlot: nil,
            posterAspectRatio: 2.0 / 3.0,
            isSwitching: false,
            replacingContentId: nil,
            phase: .starting
        )
        let seriesBackdrop = SiloControlArtworkSlot(
            url: "https://img.example/series-backdrop.jpg",
            isEpisode: true,
            watchState: nil,
            isEpisodeStill: false
        )
        let upgradedEpisode = SiloControlRemoteArtworkSelection.resolve(
            pending: pendingEpisodeWithoutArt,
            resolvedPoster: nil,
            resolvedBackdrop: seriesBackdrop,
            resolvedTilePoster: nil,
            resolvedAspectRatio: 16.0 / 9.0,
            resolvedMatchesContent: true
        )
        XCTAssertEqual(upgradedEpisode.foreground?.url, seriesBackdrop.url)
        XCTAssertEqual(upgradedEpisode.foregroundAspectRatio, 16.0 / 9.0, accuracy: 0.001)

        // When a pending episode only carries an episode still and the resolver
        // finishes fetching the series backdrop for the same content, prefer the
        // series backdrop immediately instead of letting the still mask it.
        let episodeStill = SiloControlArtworkSlot(
            url: "https://img.example/episode-still.jpg",
            isEpisode: true,
            watchState: nil,
            isEpisodeStill: true
        )
        let pendingEpisodeWithStill = SiloControlPendingLaunch(
            contentId: "ep-still",
            posterSlot: episodeStill,
            backdropSlot: episodeStill,
            posterAspectRatio: 16.0 / 9.0,
            isSwitching: false,
            replacingContentId: nil,
            phase: .starting
        )
        let upgradedStillEpisode = SiloControlRemoteArtworkSelection.resolve(
            pending: pendingEpisodeWithStill,
            resolvedPoster: episodeStill,
            resolvedBackdrop: seriesBackdrop,
            resolvedTilePoster: nil,
            resolvedAspectRatio: 16.0 / 9.0,
            resolvedMatchesContent: true
        )
        XCTAssertEqual(upgradedStillEpisode.foreground?.url, seriesBackdrop.url)
        XCTAssertEqual(upgradedStillEpisode.background?.url, seriesBackdrop.url)
        XCTAssertEqual(upgradedStillEpisode.foreground?.isEpisodeStill, false)
        XCTAssertEqual(upgradedStillEpisode.foregroundAspectRatio, 16.0 / 9.0, accuracy: 0.001)

        // The series poster replaces the pending still once it resolves, but
        // only for the title on screen.
        let seriesPoster = SiloControlArtworkSlot(
            url: "https://img.example/series-poster.jpg",
            isEpisode: true,
            watchState: nil,
            isEpisodeStill: false
        )
        for matches in [true, false] {
            let selection = SiloControlRemoteArtworkSelection.resolve(
                pending: pendingEpisodeWithStill,
                resolvedPoster: episodeStill,
                resolvedBackdrop: seriesBackdrop,
                resolvedTilePoster: seriesPoster,
                resolvedAspectRatio: 16.0 / 9.0,
                resolvedMatchesContent: matches
            )
            XCTAssertEqual(selection.foreground?.url, matches ? seriesPoster.url : episodeStill.url)
            XCTAssertEqual(selection.foregroundAspectRatio, matches ? 2.0 / 3.0 : 16.0 / 9.0, accuracy: 0.001)
        }

        // Unknown provenance (isEpisodeStill == nil) on a pending episode
        // backdrop also upgrades once a non-still series backdrop resolves.
        let unknownProvenanceEpisode = SiloControlArtworkSlot(
            url: "https://img.example/episode-unknown.jpg",
            isEpisode: true,
            watchState: nil,
            isEpisodeStill: nil
        )
        let pendingUnknownEpisode = SiloControlPendingLaunch(
            contentId: "ep-unknown",
            posterSlot: unknownProvenanceEpisode,
            backdropSlot: unknownProvenanceEpisode,
            posterAspectRatio: 16.0 / 9.0,
            isSwitching: false,
            replacingContentId: nil,
            phase: .starting
        )
        let upgradedUnknownEpisode = SiloControlRemoteArtworkSelection.resolve(
            pending: pendingUnknownEpisode,
            resolvedPoster: unknownProvenanceEpisode,
            resolvedBackdrop: seriesBackdrop,
            resolvedTilePoster: nil,
            resolvedAspectRatio: 16.0 / 9.0,
            resolvedMatchesContent: true
        )
        XCTAssertEqual(upgradedUnknownEpisode.foreground?.url, seriesBackdrop.url)
        XCTAssertEqual(upgradedUnknownEpisode.background?.url, seriesBackdrop.url)
        XCTAssertEqual(upgradedUnknownEpisode.foreground?.isEpisodeStill, false)

        // When a pending movie only has a 16:9 backdrop and the resolver supplies
        // the 2:3 movie poster, the poster wins and uses the resolver's 2:3 ratio.
        let movieBackdrop = SiloControlArtworkSlot(
            url: "https://img.example/movie-backdrop.jpg",
            isEpisode: false,
            watchState: nil,
            isEpisodeStill: false
        )
        let moviePoster = SiloControlArtworkSlot(
            url: "https://img.example/movie-poster.jpg",
            isEpisode: false,
            watchState: nil,
            isEpisodeStill: false
        )
        let pendingMovieBackdropOnly = SiloControlPendingLaunch(
            contentId: "mov-backdrop",
            posterSlot: nil,
            backdropSlot: movieBackdrop,
            posterAspectRatio: 16.0 / 9.0,
            isSwitching: false,
            replacingContentId: nil,
            phase: .starting
        )
        let upgradedMovie = SiloControlRemoteArtworkSelection.resolve(
            pending: pendingMovieBackdropOnly,
            resolvedPoster: moviePoster,
            resolvedBackdrop: movieBackdrop,
            resolvedTilePoster: nil,
            resolvedAspectRatio: 2.0 / 3.0,
            resolvedMatchesContent: true
        )
        XCTAssertEqual(upgradedMovie.foreground?.url, moviePoster.url)
        XCTAssertEqual(upgradedMovie.foregroundAspectRatio, 2.0 / 3.0, accuracy: 0.001)

        // When pending itself supplies a 1:1 audiobook cover while the resolver
        // hasn't caught up, keep pending's 1:1 ratio.
        let audiobookCover = SiloControlArtworkSlot(
            url: "https://img.example/book-cover.jpg",
            isEpisode: false,
            watchState: nil,
            isEpisodeStill: false
        )
        let pendingBook = SiloControlPendingLaunch(
            contentId: "book-1",
            posterSlot: audiobookCover,
            backdropSlot: nil,
            posterAspectRatio: 1.0,
            isSwitching: false,
            replacingContentId: nil,
            phase: .preparing
        )
        let selectedBook = SiloControlRemoteArtworkSelection.resolve(
            pending: pendingBook,
            resolvedPoster: nil,
            resolvedBackdrop: nil,
            resolvedTilePoster: nil,
            resolvedAspectRatio: 2.0 / 3.0,
            resolvedMatchesContent: false
        )
        XCTAssertEqual(selectedBook.foreground?.url, audiobookCover.url)
        XCTAssertEqual(selectedBook.foregroundAspectRatio, 1.0, accuracy: 0.001)
    }
}

/// Finding and dialing a Roku (silo-roku `docs/silocontrol.md` sections 4.4,
/// 5.1 and 5.3).
final class SiloControlRokuTargetTests: XCTestCase {
    private let endpoint = NWEndpoint.hostPort(host: "192.168.1.20", port: 52817)

    private func rokuTXT(_ extra: [String: String] = [:]) -> [String: String] {
        ["v": "2", "name": "Den Roku", "id": "roku-1", "server": "c2VydmVy", "serverName": "Home", "playing": "0"]
            .merging(extra) { $1 }
    }

    func testARokuIsDialedAsItsTXTSays() throws {
        let plain = try XCTUnwrap(SiloControlBrowser.makeTarget(txt: rokuTXT(), endpoint: endpoint,
            serviceType: SiloControlProtocol.rokuServiceType))
        XCTAssertEqual(plain.transport, .plain)
        XCTAssertEqual(plain.name, "Den Roku")
        XCTAssertNil(plain.keyId)

        let sealed = try XCTUnwrap(SiloControlBrowser.makeTarget(txt: rokuTXT(["sec": "sealed", "kid": "BE45CB26"]),
            endpoint: endpoint, serviceType: SiloControlProtocol.rokuServiceType))
        XCTAssertEqual(sealed.transport, .sealed)
        XCTAssertEqual(sealed.keyId, "be45cb26")

        XCTAssertNil(SiloControlBrowser.makeTarget(txt: rokuTXT(["sec": "sealed"]), endpoint: endpoint,
            serviceType: SiloControlProtocol.rokuServiceType), "sealed without a key ID")
        XCTAssertNil(SiloControlBrowser.makeTarget(txt: rokuTXT(["sec": "quantum"]), endpoint: endpoint,
            serviceType: SiloControlProtocol.rokuServiceType), "a level this build can't speak")
    }

    /// Nothing in a `_silocast._tcp` TXT record moves a TV off TLS.
    func testATLSTVStaysOnTLSWhateverItsTXTSays() throws {
        let target = try XCTUnwrap(SiloControlBrowser.makeTarget(txt: rokuTXT(["sec": "plain"]), endpoint: endpoint,
            serviceType: SiloControlProtocol.serviceType))
        XCTAssertEqual(target.transport, .tls)
    }

    func testRokusAndOtherTVsShareOneListByName() {
        func target(_ id: String, _ name: String, _ transport: SiloControlTransport) -> SiloControlTarget {
            SiloControlTarget(id: id, name: name, endpoint: endpoint, serverId: "s", serverName: nil,
                protocolVersion: 2, transport: transport)
        }
        let merged = SiloControlBrowser.merged([
            SiloControlProtocol.serviceType: [target("a", "Living Room", .tls)],
            SiloControlProtocol.rokuServiceType: [target("b", "Bedroom", .plain), target("a", "Living Room", .plain)],
        ])
        XCTAssertEqual(merged.map(\.id), ["b", "a"])
        XCTAssertEqual(merged.last?.transport, .tls, "a device listed under both types keeps TLS")
    }

    func testTheRemoteFollowsAMoveOnlyToTheOneTVThatCanBeItsDestination() {
        func target(_ id: String, _ name: String = "Apple TV", playing: Bool = true,
                    _ transport: SiloControlTransport = .tls) -> SiloControlTarget {
            SiloControlTarget(id: id, name: name, endpoint: endpoint, serverId: "s", serverName: nil,
                protocolVersion: 2, isPlaying: playing, transport: transport)
        }
        func moved(_ name: String = "Apple TV", platform: String = "tvos") -> SiloRemoteDevice {
            SiloRemoteDevice(id: "opaque", name: name, platform: platform, sessionId: "new", contentId: "movie", fileId: "42",
                             position: 0, paused: false, groupId: nil, leader: nil)
        }
        func match(_ device: SiloRemoteDevice, _ targets: SiloControlTarget...) -> String? {
            SiloControlBrowser.match(device, in: targets, leaving: "source")?.id
        }
        // Three TVs share the name every Apple TV reports. Only one plays.
        XCTAssertEqual(match(moved(), target("source"), target("b"), target("c", playing: false)), "b")
        XCTAssertNil(match(moved(), target("source"), target("b"), target("c")), "either could be it")
        XCTAssertNil(match(moved(), target("source"), target("c", playing: false)), "the destination is not listed yet")
        XCTAssertNil(match(moved("Den"), target("b")))
        XCTAssertNil(match(moved("Den", platform: "roku"), target("b", "Den")))
        XCTAssertEqual(match(moved("Den", platform: "roku"), target("b", "Den"), target("r", "Den", .plain)), "r")
    }

    func testReadsAPlainPairingLink() throws {
        let link = try XCTUnwrap(SiloControlPairingLink(url: URL(string:
            "silo://cast?v=2&host=192.168.1.20&port=52817&id=roku-1&name=Den%20Roku&server=c2VydmVy&security=plain&future=1")!))
        XCTAssertEqual(link.transport, .plain)
        XCTAssertNil(link.key)
        let target = link.target
        XCTAssertEqual(target.id, "roku-1")
        XCTAssertEqual(target.name, "Den Roku")
        XCTAssertEqual(target.serverId, "c2VydmVy")
        XCTAssertEqual(target.endpoint, .hostPort(host: .ipv4(IPv4Address("192.168.1.20")!), port: 52817))
        XCTAssertEqual(target.transport, .plain)
    }

    func testReadsASealedPairingLinksKey() throws {
        let link = try XCTUnwrap(SiloControlPairingLink(url: URL(string:
            "silo://cast?v=2&host=10.0.0.5&port=52818&id=roku-1&name=Den&server=c2VydmVy&security=sealed&key=AAAQEAYEAUDAOCAJBIFQYDIOB4")!))
        XCTAssertEqual(link.transport, .sealed)
        XCTAssertEqual(link.key?.count, 16)
        XCTAssertEqual(link.target.keyId, "be45cb26")
    }

    func testRefusesLinksARokuNeverShows() {
        func link(_ query: String) -> SiloControlPairingLink? {
            SiloControlPairingLink(url: URL(string: "silo://cast?v=2&id=roku-1&server=s&\(query)")!)
        }
        XCTAssertNotNil(link("host=172.16.0.9&port=52817"))
        XCTAssertNotNil(link("host=169.254.3.4&port=52817"))
        XCTAssertNil(link("host=8.8.8.8&port=52817"), "a public address")
        XCTAssertNil(link("host=roku.example&port=52817"), "a host name")
        XCTAssertNil(link("host=172.32.0.1&port=52817"), "outside 172.16/12")
        XCTAssertNil(link("host=192.168.1.20&port=0"))
        XCTAssertNil(link("host=192.168.1.20&port=52817&security=sealed"), "sealed without a key")
        XCTAssertNil(link("host=192.168.1.20&port=52817&security=sealed&key=AAAA"), "a short key")
        XCTAssertNil(SiloControlPairingLink(url: URL(string: "silo://item/abc?host=192.168.1.20&port=1&id=r&server=s")!))
    }

    /// A Roku takes the server's combined subtitle ordinal (external tracks
    /// first); the phone picks by FFmpeg stream index.
    func testARokuLaunchCarriesTheServersSubtitleOrdinal() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let version = try decoder.decode(FileVersion.self, from: Data("""
        {
          "file_id": 7,
          "audio_tracks": [{ "index": 1, "codec": "aac" }, { "index": 2, "codec": "ac3" }],
          "subtitle_tracks": [
            { "index": 3, "codec": "subrip", "language": "eng" },
            { "index": 6, "codec": "srt", "language": "fra", "external": true, "external_path": "movie.fr.srt" },
            { "index": 5, "codec": "ass", "language": "spa" }
          ]
        }
        """.utf8))
        func launch(subtitle: Int?, audio: Int? = 1) -> SiloControlPlaybackRequest {
            SiloControlPlaybackRequest(contentId: "c", fileId: 7, audioTrackIndex: audio, subtitleTrackIndex: subtitle,
                startFromBeginning: false, resumePosition: 42, pinsVersion: true)
        }

        let converted = SiloControlRokuLaunch.playback(launch(subtitle: 5), version: version)
        XCTAssertEqual(converted.subtitleTrackIndex, 2, "after one external and one earlier embedded track")
        XCTAssertEqual(converted.audioTrackIndex, 1, "the audio position is already the server's ordinal")
        XCTAssertEqual(converted.resumePosition, 42)
        XCTAssertEqual(converted.pinsVersion, true)
        XCTAssertEqual(SiloControlRokuLaunch.playback(launch(subtitle: 3), version: version).subtitleTrackIndex, 1)
        XCTAssertEqual(SiloControlRokuLaunch.playback(launch(subtitle: 6), version: version).subtitleTrackIndex, 0, "an external one")
        XCTAssertEqual(SiloControlRokuLaunch.playback(launch(subtitle: -1), version: version).subtitleTrackIndex, -1, "off")
        XCTAssertNil(SiloControlRokuLaunch.playback(launch(subtitle: nil), version: version).subtitleTrackIndex)
        XCTAssertNil(SiloControlRokuLaunch.playback(launch(subtitle: 9), version: version).subtitleTrackIndex,
            "a stream the version doesn't list")
        XCTAssertNil(SiloControlRokuLaunch.playback(launch(subtitle: 5), version: nil).subtitleTrackIndex,
            "no track list to convert against")
    }

    /// A plain advertisement with a paired Roku's ID can't move it to plain
    /// TCP; only a new pairing link drops the key. Never a TLS TV.
    func testAPairedRokuStaysSealedWhenAdvertisedPlain() {
        func target(_ transport: SiloControlTransport) -> SiloControlTarget {
            SiloControlTarget(id: "roku-1", name: "Den Roku", endpoint: endpoint, serverId: "s", serverName: nil,
                protocolVersion: 2, transport: transport)
        }
        let key = Data(repeating: 7, count: SiloControlSealed.keyBytes)

        let pinned = SiloControlPairingKeys.pinned(target(.plain), key: key)
        XCTAssertEqual(pinned.transport, .sealed)
        XCTAssertEqual(pinned.keyId, SiloControlSealed.keyId(key))
        XCTAssertEqual(SiloControlPairingKeys.pinned(target(.plain), key: nil), target(.plain), "never paired")
        XCTAssertEqual(SiloControlPairingKeys.pinned(target(.tls), key: key), target(.tls))
    }

    /// The track list read for a Roku subtitle pick belongs to the server
    /// and profile the launch started under; a launch whose scope changed
    /// during the read stops instead of using it.
    @MainActor
    func testARokuLaunchStopsWhenTheScopeChangesDuringItsDetailRead() async throws {
        let request = SiloControlPlaybackRequest(contentId: "roku-scope-\(UUID().uuidString)", fileId: 7,
            audioTrackIndex: 1, subtitleTrackIndex: 5, startFromBeginning: false, resumePosition: nil,
            pinsVersion: true)
        var scopeChanged = false
        var reads = 0
        let fetch: (String) async -> ItemDetail? = { _ in
            reads += 1
            scopeChanged = true
            return nil
        }
        do {
            _ = try await SiloControlClient.rokuPlayback(request, fetchDetail: fetch, ensureIdentity: {
                if scopeChanged { throw SiloControlHandoffError.identityChanged }
            })
            XCTFail("a launch whose scope changed mid-read must not continue")
        } catch SiloControlHandoffError.identityChanged {
        }
        XCTAssertEqual(reads, 1)

        let unchanged = try await SiloControlClient.rokuPlayback(request, fetchDetail: { _ in nil }, ensureIdentity: {})
        XCTAssertNil(unchanged.subtitleTrackIndex, "no track list to convert against")
    }

    func testOnlyARokuAsksToHaveSiloOpened() {
        let roku = SiloControlTarget(id: "r", name: "Den Roku", endpoint: endpoint, serverId: "s", serverName: nil,
            protocolVersion: 2, transport: .plain)
        let appleTV = SiloControlTarget(id: "a", name: "Living Room", endpoint: endpoint, serverId: "s",
            serverName: nil, protocolVersion: 2)
        XCTAssertEqual(SiloControlClient.unreachableMessage(for: roku), "Couldn't reach Den Roku. Open Silo on your Roku.")
        XCTAssertEqual(SiloControlClient.unreachableMessage(for: appleTV), "Couldn't reach Living Room.")
    }
}
