import AetherEngine
import AVFoundation
import Foundation
import XCTest
@testable import Silo

@MainActor
final class MediaAuthorizationPlaybackTests: XCTestCase {
    private enum Rotation: String {
        case none
        case mediaChallenge
        case progressRequest
    }

    private struct AuthorizationHarness {
        let store: TokenStore
        let http: HTTPClient
        let stub: APIv2TestStub
        let owner: CapturedOrdinaryRequestAuth
        let serverURL: String
    }

    private static let progressPath = "/api/v2/playback/\(RotatingMediaOrigin.sessionID)/progress"
    private static let refreshPath = "/api/v2/auth/refresh"

    private static func postProgress(_ http: HTTPClient, position: Double) async throws -> HTTPRawResponse {
        let body = try JSONSerialization.data(withJSONObject: ["position": position])
        return try await http.requestData(method: "POST", path: progressPath, body: body)
    }
    private static let refreshedTokens = #"{"access_token":"synthetic-rotated","refresh_token":"synthetic-refresh-rotated","expires_in":3600}"#

    func testSyntheticHLSContinuesWhenLaterSegmentsAreReleased() async throws {
        try await assertPlaybackContinues(rotation: .none)
    }

    func testBearerRotationContinuesOnTheSamePlayerAndItem() async throws {
        try await assertPlaybackContinues(rotation: .mediaChallenge)
    }

    func testProgressTokenRotationContinuesWithoutMedia401OrItemReplacement() async throws {
        try await assertPlaybackContinues(rotation: .progressRequest)
    }

    /// A Direct-only device's subtitle and font requests take the Local
    /// route with the stream. The saved address's credentials are then
    /// admitted for the route's address and for no other.
    func testADirectOnlyDevicesSubtitleCredentialsAreAdmittedForTheLocalRouteAndNoOtherAddress() async throws {
        let saved = "https://saved.example", local = "https://192.168.1.20:8443"
        let media = try XCTUnwrap(URL(string: saved + "/api/v2/stream/session-one"))
        let auth = try await authorizationHarness(sourceURL: media)
        let route = LocalRoute(serverID: auth.owner.account.serverId, savedOrigin: saved, localOrigin: local, generation: 1)
        let stream = StreamRequest(url: media, headers: [:], serverUrl: auth.serverURL, capturedAuth: auth.owner)
            .routed(over: route)
        XCTAssertEqual(stream.localRoute, route)
        let path = "/api/v2/stream/session-one/subtitles/3/fonts"
        let onRoute = try XCTUnwrap(URL(string: local + path)), onSavedAddress = try XCTUnwrap(URL(string: saved + path))

        func resolver(directOnly: Bool) throws -> HTTPRequestAuthorization.Resolver {
            try PlaybackMediaAuthorization.makeSubtitleResolver(
                source: stream.subtitleSource(directOnly: directOnly), sessionID: "session-one",
                expectedAuth: auth.owner, baseHeaders: [:], http: auth.http)
        }
        func assertCredentials(for url: URL, from resolver: HTTPRequestAuthorization.Resolver,
                               line: UInt = #line) async throws {
            let headers = try await resolver(url, nil)
            XCTAssertEqual(headers["Authorization"]?.hasPrefix("Bearer "), true, line: line)
            XCTAssertEqual(headers["X-Profile-Id"], "synthetic-profile", line: line)
        }
        func assertNoCredentials(for url: URL, from resolver: HTTPRequestAuthorization.Resolver,
                                 line: UInt = #line) async {
            do {
                _ = try await resolver(url, nil)
                XCTFail("credentials were handed out", line: line)
            } catch {
                XCTAssertEqual(error as? PlaybackMediaAuthorization.ValidationError, .outsideSessionScope, line: line)
            }
        }

        let directOnly = try resolver(directOnly: true)
        try await assertCredentials(for: onRoute, from: directOnly)
        await assertNoCredentials(for: onSavedAddress, from: directOnly)
        // Another private address is not the route.
        await assertNoCredentials(for: try XCTUnwrap(URL(string: "https://192.168.1.21:8443" + path)), from: directOnly)

        // An Automatic account's stay with the saved address, as before.
        let automatic = try resolver(directOnly: false)
        try await assertCredentials(for: onSavedAddress, from: automatic)
        await assertNoCredentials(for: onRoute, from: automatic)

        // The route has to be the owner's own: of its server, and of its
        // saved address. No other source gets a resolver.
        let foreignRoutes = [
            LocalRoute(serverID: "another-server", savedOrigin: saved, localOrigin: local, generation: 1),
            LocalRoute(serverID: auth.owner.account.serverId, savedOrigin: "https://other.example", localOrigin: local,
                       generation: 1),
        ]
        let foreignSources = foreignRoutes.map { StreamRequest.SubtitleSource(serverURL: auth.serverURL, route: $0) }
            + [StreamRequest.SubtitleSource(serverURL: "https://elsewhere.example", route: nil)]
        for source in foreignSources {
            XCTAssertThrowsError(try PlaybackMediaAuthorization.makeSubtitleResolver(
                source: source, sessionID: "session-one", expectedAuth: auth.owner, baseHeaders: [:],
                http: auth.http)) { error in
                XCTAssertEqual(error as? PlaybackMediaAuthorization.ValidationError, .credentialOwnerMismatch)
            }
        }
    }

    private func assertPlaybackContinues(rotation: Rotation) async throws {
        let origin = try RotatingMediaOrigin(bundle: Bundle(for: Self.self))
        let url = try await origin.start()
        defer { origin.stop() }
        let auth = try await authorizationHarness(sourceURL: url)
        let controller = try AetherPlaybackController()
        let engine = controller.engine
        defer { controller.stop() }
        var options = LoadOptions()
        options.nativeRemoteHLS = true
        options.httpHeaders = ["Authorization": RotatingMediaOrigin.initialAuthorization]
        options.httpRequestAuthorization = try PlaybackMediaAuthorization.make(
            sourceURL: url,
            serverURL: auth.serverURL,
            sessionID: RotatingMediaOrigin.sessionID,
            expectedAuth: auth.owner,
            baseHeaders: options.httpHeaders,
            http: auth.http
        )
        options.autoplay = false
        options.preserveASSMarkup = true
        let subtitleAuthorization = try PlaybackMediaAuthorization.makeSubtitleAuthorization(
            source: StreamRequest.SubtitleSource(serverURL: auth.serverURL, route: nil),
            sessionID: RotatingMediaOrigin.sessionID,
            expectedAuth: auth.owner, baseHeaders: options.httpHeaders, http: auth.http
        )
        let subtitleURL = try XCTUnwrap(URL(string: auth.serverURL + RotatingMediaOrigin.subtitlePath))
        let spec = try playbackSpec(sourceURL: url, auth: auth, options: options,
                                    subtitleAuthorization: subtitleAuthorization)
        let epoch = controller.beginLoad(spec, shouldPlayWhenReady: false)

        var loadCompleted = false
        var loadError: Error?
        let load = Task {
            do { try await controller.finishLoad(epoch) }
            catch { loadError = error }
            loadCompleted = true
        }
        defer { load.cancel() }
        guard await eventually(timeout: .seconds(20), { loadCompleted }) else {
            return XCTFail("Aether load did not complete within 20 seconds. \(origin.snapshot().description)")
        }
        if let loadError { throw loadError }
        let player = try XCTUnwrap(engine.currentAVPlayer)
        let item = try XCTUnwrap(player.currentItem)
        let subtitleID = try XCTUnwrap(engine.subtitleTracks.first(where: \.isExternal)?.id)
        let originalTrackIDs = engine.subtitleTracks.map(\.id)
        let subtitles = controller.assSubtitles
        let fontRequest = try XCTUnwrap(spec.subtitleFontRequests.values.first)
        // The native HLS load returns before AVFoundation has decoded its
        // initial buffer. Wait for the item to be ready before starting playback.
        guard await eventually(timeout: .seconds(10), { item.status == .readyToPlay }) else {
            return XCTFail("Synthetic HLS item never became ready. \(diagnostics(player, origin: origin))")
        }
        engine.selectSubtitleTrack(index: subtitleID)
        let initialCues = await eventually(timeout: .seconds(5)) { !engine.isLoadingSubtitles && !engine.subtitleCues.isEmpty }
        XCTAssertTrue(initialCues, "The initial ASS selection must succeed before rotation")
        engine.clearSubtitle()
        // This is a media-authorization test, independent of audio rendering.
        // The simulator's CoreAudio device can block startup and extrapolate
        // its clock past the gated buffer before any later bytes arrive.
        for track in item.tracks where track.assetTrack?.mediaType == .audio {
            track.isEnabled = false
        }
        // The gated origin can exhaust the initial buffer. Retain the native
        // waiting policy so the same player resumes when later bytes arrive.
        XCTAssertTrue(player.automaticallyWaitsToMinimizeStalling,
            "Synthetic HLS must retain the native player's default waiting policy")
        engine.play()

        guard await eventually(timeout: .seconds(15), {
            player.currentTime().seconds > 0.25 && origin.snapshot().pendingSegments > 0
        }) else {
            return XCTFail("Synthetic HLS must play while a later request waits at the origin. \(diagnostics(player, origin: origin))")
        }
        let timeBeforeRotation = player.currentTime().seconds
        let before = origin.snapshot()
        XCTAssertEqual(before.rejectedRequests, 0, "Initial synthetic bearer must be accepted")
        XCTAssertEqual(before.acceptedLaterSegments, 0, "Future segments must remain unavailable before rotation")
        XCTAssertLessThan(timeBeforeRotation, Double(RotatingMediaOrigin.firstGatedSegment))
        XCTAssertTrue(auth.stub.requests.isEmpty, "Opening healthy media must not refresh credentials")
        print("MEDIA_AUTH_PLAYBACK before release rotation=\(rotation.rawValue) time=\(timeBeforeRotation)\n\(before.description)")

        if rotation == .progressRequest {
            // Exercise the ordinary API 401/refresh/retry path while playback
            // is already active. The authorizer must see TokenStore's rotation
            // on its next media request without rebuilding the loaded item.
            auth.stub.sequence([
                .json(401, "{}"),
                .json(200, Self.refreshedTokens),
                .json(204, ""),
            ])
            _ = try await Self.postProgress(auth.http, position: timeBeforeRotation)
            XCTAssertEqual(auth.stub.requestedPaths, [Self.progressPath, Self.refreshPath, Self.progressPath])
            let progressRequests = auth.stub.requests.filter { $0.path == Self.progressPath }
            XCTAssertEqual(progressRequests.first?.header("Authorization"), RotatingMediaOrigin.initialAuthorization)
            XCTAssertEqual(progressRequests.last?.header("Authorization"), RotatingMediaOrigin.rotatedAuthorization)
        }

        // This is the only origin state change. The existing engine, player,
        // and item must continue without load(), seek(), or replacement.
        origin.releaseLaterSegments(
            rotatingAuthorization: rotation != .none,
            acceptingPreviouslyIssuedRequests: rotation == .progressRequest
        )
        var retainedPlayerAndItem = true
        // Past the gate by more than two segments: playback is running on
        // media fetched after the release.
        let advancedPast = Double(RotatingMediaOrigin.firstGatedSegment) + 2.5
        let advanced = await eventually(timeout: .seconds(18)) {
            retainedPlayerAndItem = retainedPlayerAndItem
                && engine.currentAVPlayer === player && player.currentItem === item
            return player.currentTime().seconds > advancedPast && player.rate > 0
                && origin.snapshot().acceptedLaterSegments > 0
        }
        let after = origin.snapshot()
        let evidence = "rotation=\(rotation.rawValue) initialTime=\(timeBeforeRotation) "
            + "refreshRequests=\(auth.stub.requests.filter { $0.path == Self.refreshPath }.count) "
            + diagnostics(player, origin: origin)
        print("MEDIA_AUTH_PLAYBACK after release \(evidence)")
        let attachment = XCTAttachment(string: evidence)
        attachment.name = "Media authorization playback: \(rotation.rawValue)"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertTrue(retainedPlayerAndItem, "Auth changes must preserve AVPlayer and AVPlayerItem identity")
        XCTAssertTrue(advanced, "Playback must advance past the pre-rotation buffer on the same item. \(evidence)")
        XCTAssertEqual(auth.stub.requests.filter { $0.path == Self.refreshPath }.count, rotation == .none ? 0 : 1,
            "An expired bearer must use exactly one shared HTTPClient refresh")
        if rotation != .none {
            XCTAssertGreaterThan(after.acceptedRotatedSegments, 0,
                "The origin must receive a later media request with the rotated bearer. \(evidence)")
            let accessToken = await auth.store.getAccessToken()
            XCTAssertEqual(accessToken, RotatingMediaOrigin.rotatedAccessToken)
            if rotation == .mediaChallenge {
                XCTAssertGreaterThan(after.rejectedRequests, 0, "The held old request must exercise reactive refresh")
                _ = try await Self.postProgress(auth.http, position: player.currentTime().seconds)
            } else {
                XCTAssertEqual(after.rejectedRequests, 0, "API rotation must authorize future media before its first attempt")
            }
            let currentHeaders = try await auth.http.mediaRequestHeaders(expectedAuth: auth.owner, baseHeaders: [:])
            XCTAssertFalse(AetherAuthenticationRecoveryPolicy.shouldReloadAfterProgress(
                .success,
                activeHeaders: options.httpHeaders,
                currentHeaders: currentHeaders,
                hasRequestAuthorization: options.httpRequestAuthorization != nil
            ), "A progress-triggered rotation must not reload media that resolves request credentials")
            XCTAssertTrue(engine.currentAVPlayer === player && player.currentItem === item)
        } else {
            XCTAssertEqual(after.rejectedRequests, 0)
            XCTAssertGreaterThan(after.acceptedLaterSegments, 0)
        }

        engine.selectSubtitleTrack(index: subtitleID)
        let hasCues = await eventually(timeout: .seconds(5)) { !engine.isLoadingSubtitles && !engine.subtitleCues.isEmpty }
        XCTAssertTrue(hasCues, "A registered ASS track must download with the current bearer after rotation. \(origin.snapshot().description)")
        await subtitles.step(size: CGSize(width: 320, height: 180), scale: 1, delaySeconds: 0)
        let fontsFinished = await eventually(timeout: .seconds(5)) { !subtitles.isLoadingFonts }
        XCTAssertTrue(fontsFinished)
        XCTAssertNil(subtitles.failureMessage)
        XCTAssertTrue(origin.snapshot().requests.contains { $0.path == RotatingMediaOrigin.fontPath && $0.status == 200 })
        XCTAssertEqual(engine.subtitleTracks.map(\.id), originalTrackIDs)
        XCTAssertTrue(engine.currentAVPlayer === player && player.currentItem === item)

        let lateURL = subtitleURL.deletingLastPathComponent().appendingPathComponent("2.ass")
        let lateAppID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 2)
        controller.addExternalSubtitleTrack(ExternalSubtitleTrack(
            url: lateURL, httpHeaders: spec.refreshableSubtitleHeaders(for: lateURL),
            httpRequestAuthorization: spec.subtitleRequestAuthorization(for: lateURL), formatHint: "ass"
        ), appTrackID: lateAppID, fontRequest: fontRequest)
        controller.selectSecondarySubtitleTrack(id: lateAppID)
        let secondaryCues = await eventually(timeout: .seconds(5)) { !engine.secondarySubtitleCues.isEmpty }
        XCTAssertTrue(secondaryCues, "A subtitle registered after rotation must use the current bearer")
        XCTAssertEqual(Array(engine.subtitleTracks.map(\.id).prefix(originalTrackIDs.count)), originalTrackIDs)
        XCTAssertTrue(engine.currentAVPlayer === player && player.currentItem === item)

        // The provider retains this playback's owner; changing profile cannot
        // authorize its old subtitle/font URLs under the replacement identity.
        let resourceRequests = origin.snapshot().requests.filter { $0.path.contains("/subtitles/") }.count
        await auth.store.setProfileId("replacement-profile")
        do {
            _ = try await ASSSubtitleSession.loadFonts(fontRequest, authorization: subtitleAuthorization)
            XCTFail("An old playback's font request must fail after a profile change")
        } catch {}
        XCTAssertEqual(origin.snapshot().requests.filter { $0.path.contains("/subtitles/") }.count, resourceRequests)
    }

    /// Build the real immutable load boundary so this regression exercises
    /// controller registration of declared sidecars and their font requests.
    private func playbackSpec(
        sourceURL: URL, auth: AuthorizationHarness, options: LoadOptions,
        subtitleAuthorization: HTTPRequestAuthorization
    ) throws -> AetherLoadSpec {
        let response = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var plan = try XCTUnwrap(response["playback_plan"] as? [String: Any])
        plan["session_id"] = RotatingMediaOrigin.sessionID
        plan["delivery"] = PlaybackProtocolV3.PlanDelivery.remuxHLS
        plan["stream"] = ["url": sourceURL.absoluteString, "protocol": "hls", "container": "mpegts",
                          "mime_type": "application/vnd.apple.mpegurl", "headers": [:], "header_refresh": "none"] as [String: Any]
        var timeline = try XCTUnwrap(plan["timeline"] as? [String: Any])
        timeline["source_start_seconds"] = 0
        timeline["player_start_seconds"] = 0
        plan["timeline"] = timeline
        plan["selected_tracks"] = ["subtitle": ["id": "file:42:subtitle:1", "index": 1]]
        let subtitlePath = RotatingMediaOrigin.subtitlePath
        let fontPath = RotatingMediaOrigin.fontPath
        plan["subtitle"] = [
            "mode": "render", "track_id": "file:42:subtitle:1",
            "artifact": ["url": subtitlePath, "mime_type": "text/x-ass", "format": "ass", "timing_origin_seconds": 0],
            "inventory": [["track_id": "file:42:subtitle:1", "combined_index": 1, "source": "embedded",
                           "codec": "ass", "language": "eng", "forced": false, "default": false,
                           "hearing_impaired": false, "delivery": "sidecar", "url": subtitlePath,
                           "font_bundle_url": fontPath]],
        ] as [String: Any]
        let decoded = try PlaybackV3FixtureTestSupport.v2Plan(plan)
        return try AetherLoadSpec(
            validating: decoded, sessionID: RotatingMediaOrigin.sessionID, matchContentEnabled: false,
            sourceURLOverride: sourceURL, requestHeaders: options.httpHeaders,
            requestAuthorization: options.httpRequestAuthorization, subtitleRequestAuthorization: subtitleAuthorization,
            resolveURL: { URL(string: auth.serverURL + $0) },
            apiOriginURL: URL(string: auth.serverURL), panelIsInHDRMode: false
        )
    }

    private func authorizationHarness(sourceURL: URL) async throws -> AuthorizationHarness {
        let name = "MediaAuthorizationPlaybackTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let keys = SharedKeychain(service: name, accessGroup: nil)
        let store = TokenStore(keychain: keys, defaults: SharedDefaults(suite: suite, standard: suite))
        addTeardownBlock {
            _ = await store.clearTokens()
            UserDefaults().removePersistentDomain(forName: name)
        }
        var components = try XCTUnwrap(URLComponents(url: sourceURL, resolvingAgainstBaseURL: false))
        components.path = ""
        components.query = nil
        let serverURL = try XCTUnwrap(components.url).absoluteString
        await store.switchActiveServer(serverId: "synthetic-server")
        await store.setServerUrl(serverURL)
        let saved = await store.saveTokens(accessToken: RotatingMediaOrigin.initialAccessToken,
                                           refreshToken: "synthetic-refresh-initial")
        XCTAssertTrue(saved)
        await store.setProfileId("synthetic-profile")
        let profileSaved = await store.setProfileToken("synthetic-profile-proof")
        XCTAssertTrue(profileSaved)
        let captured = await store.captureOrdinaryRequestAuth()
        let stub = APIv2TestStub(fallback: .json(500, #"{"error":"unarranged API request"}"#))
        stub.reply(path: Self.refreshPath, 200, Self.refreshedTokens)
        stub.reply(path: Self.progressPath, 204, "")
        return AuthorizationHarness(store: store, http: HTTPClient(session: stub.makeSession(), tokenStore: store),
                                    stub: stub, owner: try XCTUnwrap(captured), serverURL: serverURL)
    }

    private func diagnostics(_ player: AVPlayer, origin: RotatingMediaOrigin) -> String {
        "time=\(player.currentTime().seconds) rate=\(player.rate) "
            + "itemStatus=\(player.currentItem?.status.rawValue ?? -1) "
            + "itemError=\(String(describing: player.currentItem?.error))\n"
            + origin.snapshot().description
    }
}
