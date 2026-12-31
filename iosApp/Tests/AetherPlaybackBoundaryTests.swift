import AetherEngine
#if os(iOS)
import AVFoundation
#endif
import Foundation
import XCTest
@testable import Silo

@MainActor
final class AetherPlaybackBoundaryTests: XCTestCase {
    func testExplicitV3AudioSelectionOverridesProfileLanguageForInitialLoad() {
        let languages = AetherInitialAudioPreference.languages(
            selectedOrdinal: 0,
            tracks: [
                makeAudioTrack(language: "pt", isDefault: true),
                makeAudioTrack(language: "en", isDefault: false),
            ],
            fallbackLanguage: "en"
        )

        XCTAssertEqual(languages, ["pt"])
    }

    func testUnlabeledExplicitAudioSelectionDoesNotFallBackToProfileLanguage() {
        let languages = AetherInitialAudioPreference.languages(
            selectedOrdinal: 0,
            tracks: [makeAudioTrack(language: nil, isDefault: false)],
            fallbackLanguage: "en"
        )

        XCTAssertEqual(languages, [])
    }

    func testUnavailableExplicitAudioInventoryDoesNotResurrectProfileLanguage() {
        for tracks in [
            [AudioTrack](),
            [makeAudioTrack(language: "pt", isDefault: true)],
        ] {
            let languages = AetherInitialAudioPreference.languages(
                selectedOrdinal: 1,
                tracks: tracks,
                fallbackLanguage: "en"
            )

            XCTAssertEqual(languages, [])
        }
    }

    func testWhitespaceOnlyExplicitAudioLanguageDoesNotBecomeAnAetherHint() {
        let languages = AetherInitialAudioPreference.languages(
            selectedOrdinal: 0,
            tracks: [makeAudioTrack(language: "  ", isDefault: false)],
            fallbackLanguage: "en"
        )

        XCTAssertEqual(languages, [])
    }

    func testProfileAudioLanguageRemainsFallbackWithoutExplicitSelection() {
        let languages = AetherInitialAudioPreference.languages(
            selectedOrdinal: nil,
            tracks: [makeAudioTrack(language: "pt", isDefault: true)],
            fallbackLanguage: " en "
        )

        XCTAssertEqual(languages, ["en"])
    }

    func testOriginalLanguageSentinelIsNotAnAetherHint() {
        for sentinel in ["x-silo-original", "original"] {
            let languages = AetherInitialAudioPreference.languages(
                selectedOrdinal: nil,
                tracks: [
                    makeAudioTrack(language: "ger", isDefault: true),
                    makeAudioTrack(language: "kor", isDefault: false),
                ],
                fallbackLanguage: sentinel
            )

            XCTAssertEqual(languages, [], sentinel)
        }
    }

    func testNonDefaultSameLanguageAudioRequiresAnExactFirstOpenProbe() {
        let tracks = [
            makeAudioTrack(language: "eng", isDefault: true),
            makeAudioTrack(language: "eng", isDefault: false),
        ]

        XCTAssertFalse(AetherInitialAudioPreference.requiresExactStreamProbe(
            selectedOrdinal: 0,
            tracks: tracks
        ))
        XCTAssertTrue(AetherInitialAudioPreference.requiresExactStreamProbe(
            selectedOrdinal: 1,
            tracks: tracks
        ))
    }

    private func makeAudioTrack(language: String?, isDefault: Bool) -> AudioTrack {
        AudioTrack(
            index: nil,
            codec: "eac3",
            channels: 6,
            channelLayout: "5.1(side)",
            bitrate: 640,
            sampleRate: 48_000,
            language: language,
            title: nil,
            embeddedTitle: nil,
            isDefault: isDefault
        )
    }

    func testHeaderAuthenticatedStreamResolutionStaysOnAPIMediaOrigin() throws {
        let request = try XCTUnwrap(StreamRequest.resolve(
            rawURL: "/api/v2/playback/transcode/session-1/master.m3u8?seek=12",
            serverURL: "https://dev.example.test/",
            additionalHeaders: [
                "authorization": "Bearer stale-wire-token",
                "X-Transport": "preserved",
            ],
            accessToken: "current-token",
            requiresHeaderAuthenticatedMedia: true
        ))

        XCTAssertEqual(
            request.url.absoluteString,
            "https://dev.example.test/api/v2/playback/transcode/session-1/master.m3u8?seek=12"
        )
        XCTAssertEqual(request.headers["Authorization"], "Bearer current-token")
        XCTAssertNil(request.headers["authorization"])
        XCTAssertEqual(request.headers["X-Transport"], "preserved")
    }

    func testExpiredBearerRecoveryRecognizesTypedSourceAndAVPlayer401Failures() {
        XCTAssertTrue(AetherAuthenticationRecoveryPolicy.isExpiredBearerFailure(
            PlaybackErrorInfo(
                kind: .sourceRefused,
                message: "origin refused source",
                underlyingCode: 401
            )
        ))
        XCTAssertTrue(AetherAuthenticationRecoveryPolicy.isExpiredBearerFailure(
            PlaybackErrorInfo(
                kind: .nativeItemFailed,
                message: "localized AVPlayer failure",
                underlyingDomain: NSURLErrorDomain,
                underlyingCode: NSURLErrorUserAuthenticationRequired
            )
        ))
    }

    func testExpiredBearerRecoveryRejectsNonAuthenticationFailures() {
        for failure in [
            PlaybackErrorInfo(
                kind: .sourceRefused,
                message: "forbidden",
                underlyingCode: 403
            ),
            PlaybackErrorInfo(
                kind: .nativeItemFailed,
                message: "timed out",
                underlyingDomain: NSURLErrorDomain,
                underlyingCode: NSURLErrorTimedOut
            ),
            PlaybackErrorInfo(
                kind: .vodSourceFailed,
                message: "read failed",
                underlyingCode: 401
            ),
        ] {
            XCTAssertFalse(AetherAuthenticationRecoveryPolicy.isExpiredBearerFailure(failure))
        }
    }

    func testExpiredBearerRecoveryRequiresAChangedAuthorizationHeader() {
        XCTAssertTrue(AetherAuthenticationRecoveryPolicy.shouldReload(
            failedHeaders: ["authorization": "Bearer old-token"],
            refreshedHeaders: ["Authorization": "Bearer new-token"]
        ))
        XCTAssertFalse(AetherAuthenticationRecoveryPolicy.shouldReload(
            failedHeaders: ["Authorization": "Bearer current-token"],
            refreshedHeaders: ["authorization": "Bearer current-token"]
        ))
        XCTAssertFalse(AetherAuthenticationRecoveryPolicy.shouldReload(
            failedHeaders: ["Authorization": "Bearer old-token"],
            refreshedHeaders: [:]
        ))
    }

    func testMediaWithVideoResolvesCredentialsButAudioOnlyKeepsReloadPath() {
        typealias Delivery = PlaybackProtocolV3.PlanDelivery
        for delivery in [Delivery.originalHTTP, Delivery.remuxProgressive, Delivery.remuxHLS, Delivery.transcodeHLS] {
            XCTAssertTrue(AetherAuthenticationRecoveryPolicy.resolvesRequestCredentials(
                delivery: delivery, hasVideo: true
            ), delivery)
            // Audio-only media keeps its opening headers and the existing
            // reload-after-rotation and 401-reload recovery.
            XCTAssertFalse(AetherAuthenticationRecoveryPolicy.resolvesRequestCredentials(
                delivery: delivery, hasVideo: false
            ), delivery)
        }
    }

    func testPeriodicProgressReloadsOnlyAfterSuccessWithChangedAuthorization() {
        let active = ["Authorization": "Bearer old-token"]
        let refreshed = ["authorization": "Bearer new-token"]

        XCTAssertTrue(AetherAuthenticationRecoveryPolicy.shouldReloadAfterProgress(
            .success,
            activeHeaders: active,
            currentHeaders: refreshed
        ))
        XCTAssertFalse(AetherAuthenticationRecoveryPolicy.shouldReloadAfterProgress(
            .success,
            activeHeaders: refreshed,
            currentHeaders: refreshed
        ))
        XCTAssertFalse(AetherAuthenticationRecoveryPolicy.shouldReloadAfterProgress(
            .missingSession,
            activeHeaders: active,
            currentHeaders: refreshed
        ))
        XCTAssertFalse(AetherAuthenticationRecoveryPolicy.shouldReloadAfterProgress(
            .transientFailure,
            activeHeaders: active,
            currentHeaders: refreshed
        ))
    }

    func testHeaderAuthenticatedStreamRejectsAbsoluteAndNonMediaRoutes() {
        for raw in [
            "https://dev.example.test/api/v2/stream/session-1",
            "https://cdn.example.test/stream/session-1",
            "//cdn.example.test/stream/session-1",
            "/admin/settings",
            "/stream/session-1",
            "/playback/transcode/session-1/master.m3u8",
            "/api/v2/stream/../admin/settings",
            "/api/v2/stream/%2e%2e/admin/settings",
            "/api/v2/stream/session-1?st=legacy-secret",
            "/api/v2/stream/session-1?token=legacy-secret",
            "/api/v2/stream/session-1?access_token=legacy-secret",
            "/api/v2/stream/session-1?credential=legacy-secret",
            "/api/v2/stream/session-1?seek=not-a-number",
            "/api/v2/stream/session-1?seek=-1",
            "/api/v2/stream/session-1?seek=12&seek=13",
            "/api/v2/stream/session-1#token=legacy-secret",
            "file:///private/movie.mkv",
        ] {
            XCTAssertNil(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "private-token",
                requiresHeaderAuthenticatedMedia: true
            ), "unexpectedly accepted \(raw)")
        }
    }

    func testHeaderAuthenticatedStreamAcceptsSubtitleArtifactIdentifiers() throws {
        for raw in [
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=631745",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=631745&downloaded_subtitle_id=8",
            "/api/v2/stream/session-1/subtitles/2/fonts?file_id=631745",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=631745&embedded_stream_index=0",
            "/api/v2/stream/session-1/subtitles/2/fonts?file_id=631745&embedded_stream_index=3",
            "/api/v2/stream/session-1/subtitles/2.srt?file_id=631745&external_subtitle_key=" + String(repeating: "a1", count: 32),
        ] {
            let request = try XCTUnwrap(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "current-token",
                requiresHeaderAuthenticatedMedia: true
            ), "unexpectedly rejected \(raw)")
            XCTAssertEqual(
                request.url.absoluteString,
                "https://dev.example.test" + raw
            )
            XCTAssertEqual(request.headers["Authorization"], "Bearer current-token")
        }
    }

    func testHeaderAuthenticatedStreamRejectsSubtitleIdentifiersOnMediaAndMalformedValues() {
        for raw in [
            // Media routes keep the seek-only rule.
            "/api/v2/stream/session-1?file_id=631745",
            "/api/v2/stream/session-1/master.m3u8?file_id=631745",
            "/api/v2/playback/transcode/session-1/master.m3u8?downloaded_subtitle_id=8",
            "/api/v2/stream/session-1/master.m3u8?embedded_stream_index=0",
            "/api/v2/stream/session-1?external_subtitle_key=" + String(repeating: "a1", count: 32),
            "/api/v2/stream/session-1/subtitles/2.vtt?embedded_stream_index=-1",
            "/api/v2/stream/session-1/subtitles/2.vtt?embedded_stream_index=1.5",
            "/api/v2/stream/session-1/subtitles/2.vtt?embedded_stream_index=",
            "/api/v2/stream/session-1/subtitles/2.vtt?embedded_stream_index=999999999999999999999999",
            "/api/v2/stream/session-1/subtitles/2.vtt?embedded_stream_index=0&embedded_stream_index=1",
            "/api/v2/stream/session-1/subtitles/2.vtt?embedded_stream_index=0&downloaded_subtitle_id=8",
            "/api/v2/stream/session-1/subtitles/2.vtt?external_subtitle_key=" + String(repeating: "a", count: 63),
            "/api/v2/stream/session-1/subtitles/2.vtt?external_subtitle_key=" + String(repeating: "g", count: 64),
            "/api/v2/stream/session-1/subtitles/2.vtt?external_subtitle_key=" + String(repeating: "a", count: 64) + "&embedded_stream_index=0",
            // Unknown names stay rejected on the subtitle artifact family.
            "/api/v2/stream/session-1/subtitles/2.vtt?st=legacy-secret",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=631745&token=legacy-secret",
            // Non-negative integers only, and no duplicates.
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=-1",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=abc",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=1.5",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=",
            "/api/v2/stream/session-1/subtitles/2.vtt?downloaded_subtitle_id=-8",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=1&file_id=2",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=1#token=legacy-secret",
        ] {
            XCTAssertNil(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "private-token",
                requiresHeaderAuthenticatedMedia: true
            ), "unexpectedly accepted \(raw)")
        }
    }

    // MARK: - authorized_media_origins_v1

    private static let proxyOrigin = "https://proxy.example.test:8443"

    func testAuthorizedOriginsStillAcceptRelativeAPIMediaURLs() throws {
        for raw in [
            "/api/v2/stream/v3/session-1",
            "/api/v2/stream/v3/session-1/master.m3u8?seek=12",
            "/api/v2/playback/transcode/session-1/master.m3u8",
            "/api/v2/stream/session-1/subtitles/2.vtt?file_id=631745",
        ] {
            let request = try XCTUnwrap(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "current-token",
                requiresHeaderAuthenticatedMedia: true,
                authorizedMediaOriginSessionId: "session-1"
            ), "unexpectedly rejected \(raw)")
            XCTAssertEqual(request.url.absoluteString, "https://dev.example.test" + raw)
            XCTAssertEqual(request.headers["Authorization"], "Bearer current-token")
        }
    }

    func testAuthorizedOriginsAcceptProxyMediaFamilyVerbatim() throws {
        for raw in [
            "\(Self.proxyOrigin)/stream/v3/session-1",
            "\(Self.proxyOrigin)/stream/v3/session-1?seek=12.5",
            "\(Self.proxyOrigin)/stream/v3/session-1/master.m3u8",
            "\(Self.proxyOrigin)/stream/v3/session-1/master.m3u8?seek=0",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment/seg-00042.m4s",
        ] {
            let request = try XCTUnwrap(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: ["X-Transport": "preserved"],
                accessToken: "current-token",
                requiresHeaderAuthenticatedMedia: true,
                authorizedMediaOriginSessionId: "session-1"
            ), "unexpectedly rejected \(raw)")
            // Used exactly as handed: no API prefix, no rewriting.
            XCTAssertEqual(request.url.absoluteString, raw)
            XCTAssertEqual(request.headers["Authorization"], "Bearer current-token")
            XCTAssertEqual(request.headers["X-Transport"], "preserved")
            XCTAssertEqual(request.serverUrl, "https://dev.example.test")
        }
    }

    func testAuthorizedOriginsAcceptHTTPProxyWhenServerIsHTTP() throws {
        let raw = "http://proxy.example.test:8080/stream/v3/session-1"
        let request = try XCTUnwrap(StreamRequest.resolve(
            rawURL: raw,
            serverURL: "http://dev.example.test",
            additionalHeaders: ["X-Transport": "preserved"],
            accessToken: "current-token",
            requiresHeaderAuthenticatedMedia: true,
            authorizedMediaOriginSessionId: "session-1"
        ), "unexpectedly rejected \(raw) with an http server")
        XCTAssertEqual(request.url.absoluteString, raw)
        XCTAssertEqual(request.headers["Authorization"], "Bearer current-token")
        XCTAssertEqual(request.headers["X-Transport"], "preserved")
    }

    func testAuthorizedOriginsRejectHTTPProxyWhenServerIsHTTPS() {
        let raw = "http://proxy.example.test:8080/stream/v3/session-1"
        XCTAssertNil(StreamRequest.resolve(
            rawURL: raw,
            serverURL: "https://dev.example.test",
            additionalHeaders: [:],
            accessToken: "current-token",
            requiresHeaderAuthenticatedMedia: true,
            authorizedMediaOriginSessionId: "session-1"
        ), "an https deployment must never downgrade the bearer to an http proxy origin")
    }

    func testProxyMediaURLsAreRejectedWithoutNegotiatedOrigins() {
        for raw in [
            "\(Self.proxyOrigin)/stream/v3/session-1",
            "\(Self.proxyOrigin)/stream/v3/session-1/master.m3u8",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment/seg-1.m4s",
        ] {
            XCTAssertNil(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "private-token",
                requiresHeaderAuthenticatedMedia: true
            ), "unexpectedly accepted \(raw) without negotiated origins")

            XCTAssertNil(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "private-token",
                requiresHeaderAuthenticatedMedia: false
            ), "unexpectedly accepted \(raw) in legacy mode")
        }
    }

    func testAuthorizedOriginsRejectEverythingOutsideTheProxyMediaFamily() {
        for raw in [
            // Wrong route family, or the API family spelled absolutely.
            "\(Self.proxyOrigin)/stream/session-1",
            "\(Self.proxyOrigin)/api/v2/stream/v3/session-1",
            "\(Self.proxyOrigin)/playback/transcode/session-1/master.m3u8",
            "\(Self.proxyOrigin)/stream/v3",
            "\(Self.proxyOrigin)/stream/v3/",
            "\(Self.proxyOrigin)/stream/v3/session-1/",
            "\(Self.proxyOrigin)/stream/v3/session-1/index.m3u8",
            "\(Self.proxyOrigin)/stream/v3/session-1/master.m3u8/extra",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment/seg-1/extra",
            "\(Self.proxyOrigin)/stream/v3/session-1/subtitles/0.vtt",
            // Traversal and encoded separators.
            "\(Self.proxyOrigin)/stream/v3/session-1/../../admin/settings",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment/%2e%2e",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment/a%2fb",
            "\(Self.proxyOrigin)/stream/v3/session-1/segment/a%5cb",
            // Credentials, fragments, foreign schemes, scheme-relative.
            "https://user:pass@proxy.example.test/stream/v3/session-1",
            "\(Self.proxyOrigin)/stream/v3/session-1#token=legacy-secret",
            "ftp://proxy.example.test/stream/v3/session-1",
            "//proxy.example.test/stream/v3/session-1",
            // Query allowlist: `seek` only, and subtitle identifiers never
            // travel on an absolute URL.
            "\(Self.proxyOrigin)/stream/v3/session-1?st=legacy-secret",
            "\(Self.proxyOrigin)/stream/v3/session-1?token=legacy-secret",
            "\(Self.proxyOrigin)/stream/v3/session-1?access_token=legacy-secret",
            "\(Self.proxyOrigin)/stream/v3/session-1?file_id=631745",
            "\(Self.proxyOrigin)/stream/v3/session-1?downloaded_subtitle_id=8",
            "\(Self.proxyOrigin)/stream/v3/session-1?seek=12&token=legacy-secret",
            "\(Self.proxyOrigin)/stream/v3/session-1?seek=12&seek=13",
            "\(Self.proxyOrigin)/stream/v3/session-1?seek=not-a-number",
            "\(Self.proxyOrigin)/stream/v3/session-1?seek=-1",
            "\(Self.proxyOrigin)/stream/v3/session-1?seek",
        ] {
            XCTAssertNil(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "private-token",
                requiresHeaderAuthenticatedMedia: true,
                authorizedMediaOriginSessionId: "session-1"
            ), "unexpectedly accepted \(raw)")
        }
    }

    func testAuthorizedOriginsRejectAnotherSessionsGrant() throws {
        let foreign = "\(Self.proxyOrigin)/stream/v3/session-2/master.m3u8"
        XCTAssertNil(StreamRequest.resolve(
            rawURL: foreign,
            serverURL: "https://dev.example.test",
            additionalHeaders: [:],
            accessToken: "current-token",
            requiresHeaderAuthenticatedMedia: true,
            authorizedMediaOriginSessionId: "session-1"
        ))
    }

    func testAuthorizedOriginsRejectEmptySessionId() {
        let raw = "\(Self.proxyOrigin)/stream/v3/session-1/master.m3u8"
        XCTAssertNil(StreamRequest.resolve(
            rawURL: raw,
            serverURL: "https://dev.example.test",
            additionalHeaders: [:],
            accessToken: "current-token",
            requiresHeaderAuthenticatedMedia: true,
            authorizedMediaOriginSessionId: ""
        ), "empty session id must not enable absolute proxy URLs")
    }

    func testAuthorizedOriginsRejectWhitespaceOnlySessionId() {
        let raw = "\(Self.proxyOrigin)/stream/v3/session-1/master.m3u8"
        XCTAssertNil(StreamRequest.resolve(
            rawURL: raw,
            serverURL: "https://dev.example.test",
            additionalHeaders: [:],
            accessToken: "current-token",
            requiresHeaderAuthenticatedMedia: true,
            authorizedMediaOriginSessionId: " "
        ), "whitespace-only session id must not enable absolute proxy URLs")
    }

    func testAuthorizedOriginsDoNotRelaxTheRelativeMediaContract() {
        for raw in [
            "/admin/settings",
            "/stream/v3/session-1",
            "/api/v2/stream/../admin/settings",
            "/api/v2/stream/v3/session-1?st=legacy-secret",
            "/api/v2/stream/v3/session-1#token=legacy-secret",
            "file:///private/movie.mkv",
        ] {
            XCTAssertNil(StreamRequest.resolve(
                rawURL: raw,
                serverURL: "https://dev.example.test",
                additionalHeaders: [:],
                accessToken: "private-token",
                requiresHeaderAuthenticatedMedia: true,
                authorizedMediaOriginSessionId: "session-1"
            ), "unexpectedly accepted \(raw)")
        }
    }

    func testLegacyResolutionStillNeverForwardsBearerAcrossOrigins() {
        XCTAssertNil(StreamRequest.resolve(
            rawURL: "https://cdn.example.test/movie.mkv",
            serverURL: "https://dev.example.test",
            additionalHeaders: ["Authorization": "Bearer private-token"],
            accessToken: "private-token",
            requiresHeaderAuthenticatedMedia: false
        ))

        let offline = StreamRequest.resolve(
            rawURL: "file:///private/movie.mkv",
            serverURL: "https://dev.example.test",
            additionalHeaders: ["Authorization": "Bearer private-token"],
            accessToken: "private-token",
            requiresHeaderAuthenticatedMedia: false
        )
        XCTAssertEqual(offline?.url.absoluteString, "file:///private/movie.mkv")
        XCTAssertEqual(offline?.headers, [:])
    }

    func testV3FixtureMapsToAuthenticatedAetherLoad() throws {
        let response = try PlaybackV3FixtureTestSupport.v2Decision(bundleClass: Self.self)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable fixture")
        }
        let resolvedSource = try XCTUnwrap(URL(string: "https://dev.example.test/media/file"))
        let spec = try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: true,
            sourceURLOverride: resolvedSource,
            requestHeaders: [
                "X-Plan-Header": "preserved",
                "Authorization": "Bearer current-token",
            ],
            resolveURL: { URL(string: $0, relativeTo: URL(string: "https://dev.example.test")) },
            audioSourceStreamIndex: 7,
            preferredAudioLanguages: ["eng"]
        )

        XCTAssertEqual(spec.sourceURL, resolvedSource)
        XCTAssertEqual(spec.timeline.aetherStartPosition, 12.5)
        XCTAssertEqual(spec.options.httpHeaders, [
            "X-Plan-Header": "preserved",
            "Authorization": "Bearer current-token",
        ])
        XCTAssertEqual(spec.options.preferredAudioLanguages, ["eng"])
        XCTAssertEqual(
            spec.options.preferredSubtitleLanguages,
            [],
            "the V3 plan's exact subtitle artifact must not be overridden by engine language policy"
        )
        XCTAssertEqual(spec.options.nativeSubtitlePreferredLanguages, [])
        XCTAssertEqual(spec.audioSourceStreamIndex, 7)
        XCTAssertFalse(spec.options.audioOnly)
        XCTAssertFalse(spec.options.autoplay)
        XCTAssertFalse(spec.options.nativeRemoteHLS)
        XCTAssertTrue(spec.options.progressiveSegmentDelivery)
        XCTAssertEqual(spec.options.probesize, 4 * 1024 * 1024)
        XCTAssertEqual(spec.options.maxAnalyzeDuration, 2_000_000)
        XCTAssertTrue(spec.options.skipsContainerAttachments)
    }

    /// The bounded probe skips sparse tracks a Matroska or MP4 header already
    /// describes. An MPEG-TS or M2TS original states its stream parameters
    /// only in packets, so it keeps the engine's default budget.
    func testBoundedProbeOnlyForContainersWhoseHeaderDescribesTheStreams() throws {
        for (container, bounded) in [("mkv", true), ("mp4", true), ("ts", false), ("m2ts", false)] {
            var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
            var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
            var stream = try XCTUnwrap(planObject["stream"] as? [String: Any])
            stream["container"] = container
            planObject["stream"] = stream
            object["playback_plan"] = planObject
            guard case .playable(let plan, let sessionID) = try PlaybackV3FixtureTestSupport.v2Decision(object)
                .validatedForApple() else {
                return XCTFail("Expected a playable \(container) fixture")
            }
            let spec = try AetherLoadSpec(
                validating: plan,
                sessionID: sessionID,
                matchContentEnabled: true,
                resolveURL: { URL(string: $0, relativeTo: URL(string: "https://dev.example.test")) }
            )
            XCTAssertEqual(spec.options.probesize, bounded ? AetherLoadSpec.networkProbeSizeBytes : nil, container)
            XCTAssertEqual(
                spec.options.maxAnalyzeDuration,
                bounded ? AetherLoadSpec.networkMaxAnalyzeDurationMicros : nil,
                container
            )
        }
    }

    func testServerHLSUsesAetherAuthenticatedRemoteBypass() throws {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        planObject["delivery"] = PlaybackProtocolV3.PlanDelivery.transcodeHLS
        var streamObject = try XCTUnwrap(planObject["stream"] as? [String: Any])
        streamObject["protocol"] = "hls"
        streamObject["container"] = "mpegts"
        streamObject["mime_type"] = "application/vnd.apple.mpegurl"
        streamObject["headers"] = ["Authorization": "Bearer test"]
        planObject["stream"] = streamObject
        object["playback_plan"] = planObject
        let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable HLS fixture")
        }

        let authorization = HTTPRequestAuthorization { _, _ in ["Authorization": "Bearer current"] }
        let spec = try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: true,
            requestAuthorization: authorization,
            resolveURL: { URL(string: $0, relativeTo: URL(string: "https://dev.example.test")) }
        )

        XCTAssertTrue(spec.options.nativeRemoteHLS)
        XCTAssertEqual(spec.options.httpHeaders["Authorization"], "Bearer test")
        XCTAssertTrue(spec.options.httpRequestAuthorization === authorization)
    }

    func testDirectPlayWithVideoResolvesCredentialsPerRequest() throws {
        let resolver: HTTPRequestAuthorization.Resolver = { _, _ in ["Authorization": "Bearer current"] }
        let authorization = HTTPRequestAuthorization(resolver: resolver)
        let videoSpec = try directPlaySpec(videoCodec: "h264", requestAuthorization: authorization,
                                           requestHeaderResolver: resolver)
        XCTAssertFalse(videoSpec.options.nativeRemoteHLS)
        XCTAssertTrue(videoSpec.options.httpRequestAuthorization === authorization)
        XCTAssertNotNil(videoSpec.requestHeaderResolver, "direct play takes rotated headers by push")

        let audioSpec = try directPlaySpec(videoCodec: nil, requestAuthorization: authorization,
                                           requestHeaderResolver: resolver)
        XCTAssertTrue(audioSpec.options.audioOnly)
        XCTAssertNil(audioSpec.options.httpRequestAuthorization)
        XCTAssertNil(audioSpec.requestHeaderResolver, "audio-only keeps the reload-after-rotation path")

        let hlsSpec = try directPlaySpec(videoCodec: "h264", requestAuthorization: authorization,
                                         requestHeaderResolver: resolver,
                                         delivery: PlaybackProtocolV3.PlanDelivery.remuxHLS)
        XCTAssertTrue(hlsSpec.options.nativeRemoteHLS)
        XCTAssertTrue(hlsSpec.options.httpRequestAuthorization === authorization)
        XCTAssertNil(hlsSpec.requestHeaderResolver, "server HLS asks the resolver per request itself")
    }

    /// silo-apple#833: Aether reads direct media with the headers it holds, so
    /// a rotated token reaches it only through the controller. A refusal hands
    /// the refused set back to the resolver, which refreshes the token, and a
    /// slow earlier answer never replaces a later one.
    func testDirectPlayPushesRotatedHeadersInTheOrderAsked() async throws {
        let resolver = ScriptedHeaderResolver()
        let resolve: HTTPRequestAuthorization.Resolver = { _, rejected in
            await resolver.ask(rejected)
        }
        let spec = try directPlaySpec(
            videoCodec: "h264",
            requestAuthorization: HTTPRequestAuthorization(resolver: resolve),
            requestHeaderResolver: resolve
        )
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        controller.beginLoad(spec, shouldPlayWhenReady: false)
        let opened = controller.appliedRequestHeaders
        XCTAssertEqual(opened, spec.options.httpHeaders)

        controller.refreshRequestHeaders()
        controller.refreshRequestHeaders(afterRefusal: true)
        let bothAsked = await eventually { await resolver.pendingCount == 2 }
        XCTAssertTrue(bothAsked)
        let rejected = await resolver.rejected
        XCTAssertEqual(rejected, [nil, opened], "only the refusal passes the set the engine holds")

        await resolver.answer(1, with: ["Authorization": "Bearer rotated"])
        let applied = await eventually { controller.appliedRequestHeaders["Authorization"] == "Bearer rotated" }
        XCTAssertTrue(applied)
        await resolver.answer(0, with: ["Authorization": "Bearer stale"])
        let drained = await eventually { await resolver.pendingCount == 0 }
        XCTAssertTrue(drained)
        await Task.yield()
        XCTAssertEqual(controller.appliedRequestHeaders["Authorization"], "Bearer rotated")
    }

    private actor ScriptedHeaderResolver {
        private(set) var rejected: [[String: String]?] = []
        private var pending: [Int: CheckedContinuation<[String: String], Never>] = [:]
        var pendingCount: Int { pending.count }

        func ask(_ rejectedHeaders: [String: String]?) async -> [String: String] {
            let index = rejected.count
            rejected.append(rejectedHeaders)
            return await withCheckedContinuation { pending[index] = $0 }
        }

        func answer(_ index: Int, with headers: [String: String]) {
            pending.removeValue(forKey: index)?.resume(returning: headers)
        }
    }

    private func directPlaySpec(
        videoCodec: String?,
        requestAuthorization: HTTPRequestAuthorization,
        requestHeaderResolver: HTTPRequestAuthorization.Resolver? = nil,
        delivery: String = PlaybackProtocolV3.PlanDelivery.originalHTTP
    ) throws -> AetherLoadSpec {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        XCTAssertEqual(planObject["delivery"] as? String, PlaybackProtocolV3.PlanDelivery.originalHTTP)
        planObject["delivery"] = delivery
        if delivery != PlaybackProtocolV3.PlanDelivery.originalHTTP {
            var stream = try XCTUnwrap(planObject["stream"] as? [String: Any])
            stream["protocol"] = "hls"
            stream["container"] = "mpegts"
            stream["mime_type"] = "application/vnd.apple.mpegurl"
            planObject["stream"] = stream
        }
        var recipe = try XCTUnwrap(planObject["effective_recipe"] as? [String: Any])
        recipe["video_codec"] = videoCodec ?? NSNull()
        planObject["effective_recipe"] = recipe
        object["playback_plan"] = planObject
        let validation = try PlaybackV3FixtureTestSupport.v2Decision(object).validatedForApple()
        guard case .playable(let plan, let sessionID) = validation else {
            throw UnplayableFixture(description: "Expected a playable direct-play fixture, got \(validation)")
        }
        return try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: true,
            requestAuthorization: requestAuthorization,
            requestHeaderResolver: requestHeaderResolver,
            resolveURL: { URL(string: $0, relativeTo: URL(string: "https://dev.example.test")) }
        )
    }

    /// The Dolby Vision setting has to reach Aether as well as the server's
    /// capability report: an original file is opened by Aether, so with the
    /// setting off it has to present the HDR10 / HLG base layer itself. Each
    /// spec initializer must carry the handling into its `LoadOptions`.
    func testDolbyVisionSettingMapsToAetherHandlingForEveryLoadSpec() throws {
        XCTAssertEqual(
            AetherLoadSpec.dolbyVisionHandling(hdrEnabled: true, dolbyVisionEnabled: true),
            .automatic
        )
        XCTAssertEqual(
            AetherLoadSpec.dolbyVisionHandling(hdrEnabled: true, dolbyVisionEnabled: false),
            .baseLayerOnly
        )
        // The Dolby Vision row reads Off while HDR is off, whatever it stores.
        XCTAssertEqual(
            AetherLoadSpec.dolbyVisionHandling(hdrEnabled: false, dolbyVisionEnabled: true),
            .baseLayerOnly
        )

        let response = try PlaybackV3FixtureTestSupport.v2Decision(bundleClass: Self.self)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable fixture")
        }
        let remote = try XCTUnwrap(URL(string: "https://dev.example.test/media/movie.mkv"))
        let local = URL(fileURLWithPath: "/tmp/silo-offline/movie.mkv")
        for handling in DolbyVisionHandling.allCases {
            let planned = try AetherLoadSpec(
                validating: plan,
                sessionID: sessionID,
                matchContentEnabled: true,
                sourceURLOverride: remote,
                dolbyVisionHandling: handling,
                panelIsInHDRMode: false
            )
            let offline = try AetherLoadSpec(
                offlineURL: local,
                startPosition: 0,
                audioOnly: false,
                dolbyVisionHandling: handling,
                panelIsInHDRMode: false
            )
            let direct = try AetherLoadSpec(
                directURL: remote,
                headers: [:],
                startPosition: 0,
                audioOnly: false,
                dolbyVisionHandling: handling,
                panelIsInHDRMode: false
            )
            XCTAssertEqual(planned.options.dolbyVisionHandling, handling)
            XCTAssertEqual(offline.options.dolbyVisionHandling, handling)
            XCTAssertEqual(direct.options.dolbyVisionHandling, handling)
        }
    }

    func testV3CredentialReloadTranslatesCurrentSourcePositionOntoPlanTimeline() throws {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var timeline = try XCTUnwrap(planObject["timeline"] as? [String: Any])
        timeline["source_start_seconds"] = 42.5
        timeline["stream_origin_seconds"] = 30.0
        timeline["player_start_seconds"] = 12.5
        timeline["timeline_offset_seconds"] = 30.0
        planObject["timeline"] = timeline
        object["playback_plan"] = planObject

        let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable fixture")
        }
        let spec = try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://dev.example.test/api/v2/stream/session"),
            requestHeaders: ["Authorization": "Bearer refreshed-token"],
            resumeSourcePosition: 92.0,
            panelIsInHDRMode: false
        )

        XCTAssertEqual(spec.timeline.aetherStartPosition, 12.5)
        XCTAssertEqual(spec.aetherStartPosition, 62.0)
    }

    /// The engine keeps a file's seek index under this name, so it may only
    /// name the file the plan really plays, at the size the server lists.
    func testSourceIdentityNamesOnlyTheExactFile() throws {
        let object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        guard case .playable(let plan, _) = try PlaybackV3FixtureTestSupport.v2Decision(object).validatedForApple() else {
            return XCTFail("Expected a playable fixture")
        }
        func version(fileId: Int, size: Int64?) -> FileVersion {
            FileVersion(
                fileId: fileId, fileName: nil, resolution: nil, codecVideo: nil, codecAudio: nil, hdr: nil, container: "mkv",
                fileSize: size, duration: nil, bitrate: nil, videoTracks: nil, audioTracks: nil, subtitleTracks: nil, chapters: nil
            )
        }
        let played = plan.effectiveMediaFileId
        XCTAssertEqual(
            AetherLoadSpec.sourceIdentity(serverID: "srv", plan: plan, version: version(fileId: played, size: 9_000)),
            "srv/\(played)/9000")
        XCTAssertNil(AetherLoadSpec.sourceIdentity(serverID: "srv", plan: plan, version: version(fileId: played + 1, size: 9_000)))
        XCTAssertNil(AetherLoadSpec.sourceIdentity(serverID: "srv", plan: plan, version: version(fileId: played, size: nil)))
        XCTAssertNil(AetherLoadSpec.sourceIdentity(serverID: nil, plan: plan, version: version(fileId: played, size: 9_000)))
    }

    func testTheWholeIndexIsAskedForOnlyWhereItSitsAtTheEnd() {
        XCTAssertNotNil(AetherLoadSpec.trailingIndexPrefetchBytes(container: "MKV"))
        XCTAssertNil(AetherLoadSpec.trailingIndexPrefetchBytes(container: "mp4"))
        XCTAssertNil(AetherLoadSpec.trailingIndexPrefetchBytes(container: nil))
    }

    func testProgressiveRemuxStartsAetherAtTheStreamOrigin() throws {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        planObject["delivery"] = PlaybackProtocolV3.PlanDelivery.remuxProgressive
        var timeline = try XCTUnwrap(planObject["timeline"] as? [String: Any])
        timeline["source_start_seconds"] = 1004.8
        timeline["stream_origin_seconds"] = 1002.0
        timeline["player_start_seconds"] = 2.8
        timeline["timeline_offset_seconds"] = 1002.0
        planObject["timeline"] = timeline
        object["playback_plan"] = planObject

        let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable fixture")
        }
        let source = URL(string: "https://dev.example.test/api/v2/stream/session?seek=1004.8")
        for resumeSourcePosition in [nil, 1100.0] {
            let spec = try AetherLoadSpec(
                validating: plan,
                sessionID: sessionID,
                matchContentEnabled: false,
                sourceURLOverride: source,
                requestHeaders: ["Authorization": "Bearer test"],
                resumeSourcePosition: resumeSourcePosition,
                panelIsInHDRMode: false
            )

            // The forward-only stream cannot serve Aether's start seek.
            XCTAssertEqual(spec.aetherStartPosition, 0)
            // Progress still reports the source position the stream begins at.
            XCTAssertEqual(spec.timeline.sourcePosition(forPlayerTime: 0), 1002.0)
            // The fragmented container reports seconds; the engine needs the
            // runtime that remains or its next play() rewinds to zero.
            XCTAssertEqual(spec.options.declaredDurationSeconds, 7200 - 1002.0)
        }
    }

    /// A long pause on a full buffer can cost a progressive remux its place,
    /// so Automatic sets no limit on it.
    func testAutomaticBufferLimitLeavesAProgressiveRemuxReading() throws {
        let automatic = BufferAheadMode.automaticForwardBufferSegments
        for (delivery, requested, expected) in [
            (PlaybackProtocolV3.PlanDelivery.originalHTTP, automatic, automatic),
            (PlaybackProtocolV3.PlanDelivery.remuxProgressive, automatic, Int.max),
            // A chosen depth stays what the viewer chose, and Automatic with
            // Seek Cache off stays at the Minimal window.
            (PlaybackProtocolV3.PlanDelivery.remuxProgressive, 10, 10),
            (PlaybackProtocolV3.PlanDelivery.remuxProgressive, 4, 4),
        ] {
            var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
            var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
            planObject["delivery"] = delivery
            object["playback_plan"] = planObject
            guard case .playable(let plan, let sessionID) = try PlaybackV3FixtureTestSupport.v2Decision(object)
                .validatedForApple() else { return XCTFail("Expected a playable fixture") }
            let spec = try AetherLoadSpec(
                validating: plan,
                sessionID: sessionID,
                matchContentEnabled: false,
                sourceURLOverride: URL(string: "https://dev.example.test/api/v2/stream/session"),
                requestHeaders: ["Authorization": "Bearer test"],
                forwardBufferSegments: requested,
                panelIsInHDRMode: false
            )
            XCTAssertEqual(spec.options.forwardBufferSegments, expected, "\(delivery) \(requested)")
        }
    }

    /// Shows and ordinary films play from memory on Apple TV; what a skip of
    /// 30 seconds would leave plays from storage, unless a developer asks.
    func testFilmsThatFitPlayFromMemory() {
        typealias Policy = MemoryBufferPolicy
        let automatic = BufferAheadMode.automaticForwardBufferSegments
        let small = Policy.tier(isConstrainedDevice: true), large = Policy.tier(isConstrainedDevice: false)
        for (kbps, tier, segments, bigFilms, fits) in [
            (8_000, small, automatic, false, true), (13_000, small, automatic, false, true),
            (13_001, small, automatic, false, false), (17_500, large, automatic, false, true),
            (17_501, large, automatic, false, false), (73_000, small, automatic, true, true),
            // An unknown bitrate, and a depth the viewer chose or Seek Cache off.
            (nil, large, automatic, true, false), (0, large, automatic, true, false),
            (8_000, large, 75, true, false), (8_000, large, 4, true, false), (8_000, large, Int.max, false, false),
        ] as [(Int?, Policy.Tier, Int, Bool, Bool)] {
            var expected = tier.limits
            // A developer accepts that a skip leaves the buffer.
            if bigFilms { expected.minimumAheadSeconds = 0 }
            XCTAssertEqual(
                Policy.limits(kbps: kbps, forwardBufferSegments: segments, tier: tier, includesBigFilms: bigFilms),
                fits ? expected : nil, "\(String(describing: kbps)) kbps, \(segments) segments, big films \(bigFilms)")
        }
        for tier in [small, large] {
            let seconds = Double(tier.limits.aheadBytes) * 8 / Double(tier.maximumKbps * 1_000) / 1.25
            XCTAssertGreaterThanOrEqual(seconds, 48, "a skip of 30 s, 10 s more, and the segments at both ends")
        }
    }

    /// Not a server remux, not a scheduled channel, and not a file whose own
    /// bitrate is higher than the plan's.
    func testOnlyAnOriginalFileOnAppleTVPlaysFromMemory() throws {
        typealias Delivery = PlaybackProtocolV3.PlanDelivery
        for (delivery, isChannel, sourceKbps, fits) in [
            (Delivery.originalHTTP, false, 8_000, true), (Delivery.originalHTTP, false, 30_000, false),
            (Delivery.originalHTTP, true, 8_000, false), (Delivery.remuxProgressive, false, 8_000, false),
        ] {
            var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
            var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
            var recipe = try XCTUnwrap(planObject["effective_recipe"] as? [String: Any])
            recipe["bitrate_kbps"] = 8_000
            planObject["effective_recipe"] = recipe
            var source = try XCTUnwrap(planObject["source"] as? [String: Any])
            source["bitrate_kbps"] = sourceKbps
            planObject["source"] = source
            planObject["delivery"] = delivery
            object["playback_plan"] = planObject
            guard case .playable(let plan, let sessionID) = try PlaybackV3FixtureTestSupport.v2Decision(object)
                .validatedForApple() else { return XCTFail("Expected a playable fixture") }
            let spec = try AetherLoadSpec(
                validating: plan, sessionID: sessionID, matchContentEnabled: false,
                sourceURLOverride: URL(string: "https://dev.example.test/api/v2/stream/session"),
                requestHeaders: ["Authorization": "Bearer test"],
                forwardBufferSegments: BufferAheadMode.automaticForwardBufferSegments, isLiveChannel: isChannel,
                panelIsInHDRMode: false)
            #if os(tvOS)
            XCTAssertEqual(spec.options.segmentMemoryLimits != nil, fits, "\(delivery) channel=\(isChannel) \(sourceKbps) kbps")
            #else
            XCTAssertNil(spec.options.segmentMemoryLimits, delivery)
            #endif
        }
    }

    func testServerSubtitleArtifactsReachLoadSpecThroughProductionResolver() throws {
        let object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        let originalPlan = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        let originalSubtitle = try XCTUnwrap(originalPlan["subtitle"] as? [String: Any])
        let inventory = try XCTUnwrap(originalSubtitle["inventory"] as? [[String: Any]])
        var testedSources = Set<String>()
        for item in inventory where item["url"] != nil {
            let rawURL = try XCTUnwrap(item["url"] as? String)
            let trackID = try XCTUnwrap(item["track_id"] as? String)
            let index = try XCTUnwrap(item["combined_index"] as? Int)
            let format = URLComponents(string: rawURL)!.path.split(separator: ".").last.map(String.init)!
            var subtitle = originalSubtitle
            subtitle["mode"] = "render"
            subtitle["track_id"] = trackID
            subtitle["artifact"] = [
                "url": rawURL, "format": format, "mime_type": "text/plain",
                "timing_origin_seconds": 0,
            ]
            var planObject = originalPlan
            planObject["subtitle"] = subtitle
            var tracks = try XCTUnwrap(planObject["selected_tracks"] as? [String: Any])
            tracks["subtitle"] = ["id": trackID, "index": index]
            planObject["selected_tracks"] = tracks
            var selectedObject = object
            selectedObject["playback_plan"] = planObject
            let response = try PlaybackV3FixtureTestSupport.v2Decision(selectedObject)
            guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
                return XCTFail("Expected fixture subtitle \(trackID) to be playable")
            }
            let spec = try Self.loadSpec(for: plan, sessionID: sessionID)
            let artifact = try XCTUnwrap(spec.options.externalSubtitles.first)
            XCTAssertEqual(artifact.url.absoluteString, "https://dev.example.test" + rawURL)
            XCTAssertEqual(artifact.httpHeaders?["Authorization"], "Bearer current-token")
            if let fontURL = item["font_bundle_url"] as? String {
                let request = try XCTUnwrap(spec.subtitleFontRequests[
                    SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: index)])
                XCTAssertEqual(request.url?.absoluteString, "https://dev.example.test" + fontURL)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer current-token")
            }
            testedSources.insert(try XCTUnwrap(item["source"] as? String))
        }
        XCTAssertTrue(testedSources.contains("embedded"))
        XCTAssertTrue(testedSources.contains("external"))
    }

    func testV3SubtitleArtifactUsesMergedCurrentRequestHeaders() throws {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var selectedTracks = try XCTUnwrap(planObject["selected_tracks"] as? [String: Any])
        selectedTracks["subtitle"] = [
            "id": "file:42:subtitle:0",
            "index": 0,
        ]
        planObject["selected_tracks"] = selectedTracks
        var subtitle = try XCTUnwrap(planObject["subtitle"] as? [String: Any])
        subtitle["mode"] = "render"
        subtitle["track_id"] = "file:42:subtitle:0"
        subtitle["artifact"] = [
            "url": "/api/v2/stream/session/subtitles/0.vtt",
            "mime_type": "text/vtt",
            "format": "vtt",
            "timing_origin_seconds": 0,
        ]
        planObject["subtitle"] = subtitle
        object["playback_plan"] = planObject

        let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable subtitle fixture")
        }
        let currentHeaders = [
            "X-Plan-Header": "preserved",
            "Authorization": "Bearer refreshed-token",
        ]
        let spec = try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: true,
            sourceURLOverride: URL(string: "https://dev.example.test/media")!,
            requestHeaders: currentHeaders,
            resolveURL: {
                StreamRequest.resolve(
                    rawURL: $0,
                    serverURL: "https://dev.example.test",
                    additionalHeaders: [:],
                    accessToken: nil,
                    requiresHeaderAuthenticatedMedia: true
                )?.url
            }
        )

        XCTAssertEqual(spec.options.httpHeaders, currentHeaders)
        XCTAssertEqual(spec.options.externalSubtitles.first?.httpHeaders, currentHeaders)
    }

    func testV3SubtitleSidecarKeepsBearerWhenMediaIsOnAProxyOrigin() throws {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var selectedTracks = try XCTUnwrap(planObject["selected_tracks"] as? [String: Any])
        selectedTracks["subtitle"] = ["id": "file:42:subtitle:0", "index": 0]
        planObject["selected_tracks"] = selectedTracks
        var subtitle = try XCTUnwrap(planObject["subtitle"] as? [String: Any])
        subtitle["mode"] = "render"
        subtitle["track_id"] = "file:42:subtitle:0"
        subtitle["artifact"] = [
            "url": "/api/v2/stream/session/subtitles/0.vtt",
            "mime_type": "text/vtt",
            "format": "vtt",
            "timing_origin_seconds": 0,
        ]
        planObject["subtitle"] = subtitle
        object["playback_plan"] = planObject

        let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
        guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
            return XCTFail("Expected a playable subtitle fixture")
        }
        let currentHeaders = ["Authorization": "Bearer current-token"]
        let proxySource = try XCTUnwrap(
            URL(string: "\(Self.proxyOrigin)/stream/v3/\(sessionID)")
        )
        let subtitleAuthorization = HTTPRequestAuthorization { _, _ in currentHeaders }
        let spec = try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: true,
            sourceURLOverride: proxySource,
            requestHeaders: currentHeaders,
            subtitleRequestAuthorization: subtitleAuthorization,
            resolveURL: {
                StreamRequest.resolve(
                    rawURL: $0,
                    serverURL: "https://dev.example.test",
                    additionalHeaders: [:],
                    accessToken: nil,
                    requiresHeaderAuthenticatedMedia: true
                )?.url
            },
            apiOriginURL: URL(string: "https://dev.example.test")
        )

        let sidecar = try XCTUnwrap(spec.options.externalSubtitles.first)
        XCTAssertEqual(sidecar.url.host, "dev.example.test")
        XCTAssertEqual(sidecar.httpHeaders, currentHeaders)
        XCTAssertTrue(spec.subtitleRequestAuthorization === subtitleAuthorization)
        XCTAssertTrue(sidecar.httpRequestAuthorization === subtitleAuthorization)
        // Sidecars and fonts choose independently: a third-party resource
        // stays unauthenticated even when its paired resource is API-owned.
        for path in ["/api/v2/stream/session/subtitles/1.ass", "/api/v2/stream/session/subtitles/1/fonts",
                     "/api/v2/stream/wrong-session/subtitles/1.ass", "/admin/settings"] {
            let url = try XCTUnwrap(URL(string: "https://dev.example.test:443" + path))
            XCTAssertTrue(spec.subtitleRequestAuthorization(for: url) === subtitleAuthorization)
        }
        for value in ["https://subtitles.example.net/movie.ass", "https://fonts.example.net/bundle",
                      "\(Self.proxyOrigin)/fonts", "file:///tmp/movie.ass"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertNil(spec.subtitleRequestAuthorization(for: url))
            XCTAssertEqual(spec.refreshableSubtitleHeaders(for: url), [:])
        }
    }

    /// A regular plan with a subtitle file and a font bundle, whose stream
    /// took a Local route.
    private struct RoutedSubtitlePlan {
        static let saved = "https://dev.example.test", local = "https://192.168.1.20:8443"
        static let headers = ["Authorization": "Bearer current-token"]

        let plan: PlaybackV3Plan
        let sessionID: String
        let original: StreamRequest
        let stream: StreamRequest
        /// The plan's subtitle file and font bundle, as the server names them.
        let rawURL: String, fontURL: String
        let fontTrackID: Int64
        let authorization = HTTPRequestAuthorization { _, _ in RoutedSubtitlePlan.headers }

        /// The same arguments the player uses for a load on either route.
        @MainActor
        func spec(for stream: StreamRequest, includeSource: Bool = true) throws -> AetherLoadSpec {
            try AetherLoadSpec(
                validating: plan, sessionID: sessionID, matchContentEnabled: false, sourceURLOverride: stream.url,
                requestHeaders: Self.headers, subtitleRequestAuthorization: authorization,
                resolveURL: {
                    StreamRequest.resolve(
                        rawURL: $0, serverURL: Self.saved, additionalHeaders: [:], accessToken: nil,
                        requiresHeaderAuthenticatedMedia: true
                    )?.url
                },
                apiOriginURL: URL(string: Self.saved),
                subtitleSource: includeSource ? stream.subtitleSource : nil,
                panelIsInHDRMode: false)
        }

        /// A subtitle route of the session on the saved address, as the
        /// player resolves one picked after the load.
        func savedAddressURL(_ tail: String) throws -> URL {
            try XCTUnwrap(URL(string: "\(Self.saved)/api/v2/stream/\(sessionID)/subtitles/\(tail)"))
        }
    }

    private func routedSubtitlePlan() throws -> RoutedSubtitlePlan {
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var subtitle = try XCTUnwrap(planObject["subtitle"] as? [String: Any])
        let inventory = try XCTUnwrap(subtitle["inventory"] as? [[String: Any]])
        let item = try XCTUnwrap(inventory.first { $0["url"] != nil && $0["font_bundle_url"] != nil })
        let rawURL = try XCTUnwrap(item["url"] as? String), fontURL = try XCTUnwrap(item["font_bundle_url"] as? String)
        let trackID = try XCTUnwrap(item["track_id"] as? String), index = try XCTUnwrap(item["combined_index"] as? Int)
        subtitle["mode"] = "render"
        subtitle["track_id"] = trackID
        subtitle["artifact"] = [
            "url": rawURL,
            "format": try XCTUnwrap(URLComponents(string: rawURL)?.path.split(separator: ".").last.map(String.init)),
            "mime_type": "text/plain", "timing_origin_seconds": 0,
        ]
        planObject["subtitle"] = subtitle
        var tracks = try XCTUnwrap(planObject["selected_tracks"] as? [String: Any])
        tracks["subtitle"] = ["id": trackID, "index": index]
        planObject["selected_tracks"] = tracks
        object["playback_plan"] = planObject
        var playable: (plan: PlaybackV3Plan, sessionID: String)?
        if case .playable(let plan, let sessionID) = try PlaybackV3FixtureTestSupport.v2Decision(object)
            .validatedForApple() {
            playable = (plan, sessionID)
        }
        let (plan, sessionID) = try XCTUnwrap(playable, "the fixture decodes to a playable plan")

        let saved = RoutedSubtitlePlan.saved
        let serverID = "server-\(UUID().uuidString)"
        let owner = CapturedOrdinaryRequestAuth(
            account: RefreshAccountIdentity(serverId: serverID, serverURL: saved, credentialGenerationID: UUID(),
                                            localAccountId: "local"),
            credentialOwner: .persistentServer(serverId: serverID),
            accessToken: "token", profileId: nil, profileToken: nil)
        let route = LocalRoute(serverID: serverID, savedOrigin: saved, localOrigin: RoutedSubtitlePlan.local, generation: 1)
        let original = StreamRequest(
            url: try XCTUnwrap(URL(string: "\(saved)/api/v2/stream/\(sessionID)")), headers: [:], serverUrl: saved,
            capturedAuth: owner)
        let stream = original.routed(over: route)
        XCTAssertEqual(stream.localRoute, route)
        return RoutedSubtitlePlan(
            plan: plan, sessionID: sessionID, original: original, stream: stream, rawURL: rawURL, fontURL: fontURL,
            fontTrackID: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: index))
    }

    func testSubtitleFileAndFontsFollowTheStreamOntoTheLocalRoute() throws {
        let routed = try routedSubtitlePlan()
        let (saved, local, headers) = (RoutedSubtitlePlan.saved, RoutedSubtitlePlan.local, RoutedSubtitlePlan.headers)
        let later = try routed.savedAddressURL("7")

        let load = try routed.spec(for: routed.stream)
        let sidecar = try XCTUnwrap(load.options.externalSubtitles.first)
        XCTAssertEqual(sidecar.url.absoluteString, local + routed.rawURL)
        XCTAssertEqual(sidecar.httpHeaders, headers)
        XCTAssertTrue(sidecar.httpRequestAuthorization === routed.authorization)
        let fonts = try XCTUnwrap(load.subtitleFontRequests[routed.fontTrackID])
        XCTAssertEqual(fonts.url?.absoluteString, local + routed.fontURL)
        XCTAssertEqual(fonts.value(forHTTPHeaderField: "Authorization"), "Bearer current-token")
        XCTAssertTrue(load.subtitleRequestAuthorization(for: fonts.url) === routed.authorization)
        XCTAssertNil(load.subtitleRequestAuthorization(for: later),
                     "the saved address gets none of the plan's subtitle credentials")
        XCTAssertEqual(load.refreshableSubtitleHeaders(for: later), [:])

        // Loads on the saved address, including those with no explicit
        // subtitle source, still fetch from that address.
        for spec in [try routed.spec(for: routed.original), try routed.spec(for: routed.original, includeSource: false)] {
            XCTAssertEqual(spec.options.externalSubtitles.first?.url.absoluteString, saved + routed.rawURL)
            XCTAssertEqual(spec.options.externalSubtitles.first?.httpHeaders, headers)
            XCTAssertEqual(spec.subtitleFontRequests[routed.fontTrackID]?.url?.absoluteString, saved + routed.fontURL)
            XCTAssertEqual(spec.subtitleResourceURL(later), later)
            XCTAssertTrue(spec.subtitleRequestAuthorization(for: later) === routed.authorization)
            XCTAssertNil(spec.subtitleRequestAuthorization(for: fonts.url))
        }
    }

    func testPickingASubtitleAfterSwitchingToDirectOnlyKeepsTheLocalRouteAndItsCredentials() throws {
        let routed = try routedSubtitlePlan()
        let (local, headers) = (RoutedSubtitlePlan.local, RoutedSubtitlePlan.headers)
        let later = try routed.savedAddressURL("7"), laterFonts = try routed.savedAddressURL("7/fonts")
        let model = PlayerViewModel()
        defer { model.aetherPlaybackController.stop() }
        func track() -> ExternalSubtitleTrack {
            model.makeExternalSubtitleTrack(
                url: later, name: nil, language: nil, isForced: false, isHearingImpaired: false, isDefault: false,
                formatHint: "srt")
        }

        let owner = try XCTUnwrap(routed.stream.capturedAuth)
        let account = AccountSelection(
            serverId: owner.account.serverId, localAccountId: try XCTUnwrap(owner.account.localAccountId))
        let settings = DirectConnectionPathStore()
        defer { settings.set(.automatic, for: account) }
        XCTAssertFalse(DirectConnections.shared.isDirectOnly(for: owner))
        let detail = WatchDetail(
            contentId: "movie-1", type: "movie", title: "Movie", year: nil, overview: nil,
            versions: [], subtitles: nil, intro: nil, credits: nil, userData: nil,
            seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil)
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "apple:attempt", planAttemptId: "apple-plan:attempt",
            planAttemptKey: routed.plan.planAttemptKey, outputContextId: nil, serverFeatures: [], plan: routed.plan)
        model.installPlayingProtocolV3(
            watchDetail: detail, prepared: prepared, owner: owner, localRoute: routed.stream.localRoute)
        model.aetherPlaybackController.beginLoad(try routed.spec(for: routed.stream), shouldPlayWhenReady: false)

        // Direct only leaves the current Local stream open. The picker
        // sees the same load, even though it began on Automatic.
        settings.set(.directOnly, for: account)
        XCTAssertTrue(DirectConnections.shared.isDirectOnly(for: owner))
        XCTAssertFalse(model.holdPlanToDirectOnly())
        XCTAssertEqual(track().url.absoluteString, local + later.path)
        XCTAssertEqual(track().httpHeaders, headers)
        XCTAssertTrue(track().httpRequestAuthorization === routed.authorization)
        var fonts = model.makeSubtitleFontRequest(laterFonts)
        XCTAssertEqual(fonts.url?.absoluteString, local + laterFonts.path)
        XCTAssertEqual(fonts.value(forHTTPHeaderField: "Authorization"), "Bearer current-token")

        // Reloading on the saved address must not reuse the Local route.
        settings.set(.automatic, for: account)
        model.aetherPlaybackController.beginLoad(try routed.spec(for: routed.original), shouldPlayWhenReady: false)
        XCTAssertEqual(track().url, later)
        XCTAssertEqual(track().httpHeaders, headers)
        XCTAssertTrue(track().httpRequestAuthorization === routed.authorization)
        fonts = model.makeSubtitleFontRequest(laterFonts)
        XCTAssertEqual(fonts.url, laterFonts)
        XCTAssertEqual(fonts.value(forHTTPHeaderField: "Authorization"), "Bearer current-token")
    }

    func testV3SubtitleArtifactRejectsOffOriginAndNonMediaURLs() throws {
        let fixtureObject = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)

        for artifactURL in [
            "https://subtitles.example.net/movie.vtt",
            "/admin/settings",
            "/api/v2/stream/session/../admin/settings",
            "/api/v2/stream/session/subtitle.vtt?st=legacy-secret",
            "/api/v2/stream/session/subtitle.vtt?credential=legacy-secret",
        ] {
            var object = fixtureObject
            var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
            var selectedTracks = try XCTUnwrap(planObject["selected_tracks"] as? [String: Any])
            selectedTracks["subtitle"] = ["id": "file:42:subtitle:0", "index": 0]
            planObject["selected_tracks"] = selectedTracks
            var subtitle = try XCTUnwrap(planObject["subtitle"] as? [String: Any])
            subtitle["mode"] = "render"
            subtitle["track_id"] = "file:42:subtitle:0"
            subtitle["artifact"] = [
                "url": artifactURL,
                "mime_type": "text/vtt",
                "format": "vtt",
                "timing_origin_seconds": 0,
            ]
            planObject["subtitle"] = subtitle
            object["playback_plan"] = planObject
            let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
            guard case .playable(let plan, let sessionID) = response.validatedForApple() else {
                return XCTFail("Expected a playable subtitle fixture")
            }

            XCTAssertThrowsError(try AetherLoadSpec(
                validating: plan,
                sessionID: sessionID,
                matchContentEnabled: true,
                sourceURLOverride: URL(string: "https://dev.example.test/api/v2/stream/session")!,
                requestHeaders: ["Authorization": "Bearer current-token"],
                resolveURL: {
                    StreamRequest.resolve(
                        rawURL: $0,
                        serverURL: "https://dev.example.test",
                        additionalHeaders: [:],
                        accessToken: nil,
                        requiresHeaderAuthenticatedMedia: true
                    )?.url
                }
            ), "unexpectedly accepted subtitle artifact \(artifactURL)")
        }
    }

    func testOfflineLoadAcceptsOnlyLocalMediaAndSidecars() throws {
        let media = URL(fileURLWithPath: "/tmp/silo-offline/movie.mkv")
        let subtitle = SubtitleUrl(
            index: 3,
            language: "eng",
            codec: "srt",
            label: "English",
            source: "download",
            forced: false,
            url: URL(fileURLWithPath: "/tmp/silo-offline/movie.en.srt").absoluteString
        )
        let spec = try AetherLoadSpec(
            offlineURL: media,
            startPosition: 91,
            audioOnly: false,
            audioSourceStreamIndex: 7,
            sidecars: [subtitle],
            preferredAudioLanguages: ["eng"],
            forwardBufferSegments: Int.max
        )

        XCTAssertEqual(spec.sourceURL, media)
        XCTAssertEqual(spec.timeline.aetherStartPosition, 91)
        XCTAssertEqual(spec.audioSourceStreamIndex, 7)
        XCTAssertEqual(spec.options.preferredAudioLanguages, ["eng"])
        XCTAssertEqual(spec.options.forwardBufferSegments, Int.max)
        XCTAssertEqual(spec.options.externalSubtitles.count, 1)
        XCTAssertEqual(
            spec.externalSubtitleAppTrackIDs,
            [SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)]
        )
        XCTAssertThrowsError(try AetherLoadSpec(
            offlineURL: URL(string: "https://example.test/movie.mkv")!,
            startPosition: 0,
            audioOnly: false
        ))
    }

    func testDirectLoadResolvesRelativeSubtitleBesideRemoteMedia() throws {
        let media = try XCTUnwrap(URL(string: "https://dev.example.test/media/movie.mkv"))
        let subtitle = SubtitleUrl(
            index: 3,
            language: "eng",
            codec: "srt",
            label: "English",
            source: "server",
            forced: false,
            url: "subtitles/movie.en.srt"
        )
        let spec = try AetherLoadSpec(
            directURL: media,
            headers: ["Authorization": "Bearer test"],
            startPosition: 0,
            audioOnly: false,
            sidecars: [subtitle]
        )

        XCTAssertEqual(
            spec.options.externalSubtitles.first?.url.absoluteString,
            "https://dev.example.test/media/subtitles/movie.en.srt"
        )
        XCTAssertEqual(
            spec.options.externalSubtitles.first?.httpHeaders,
            ["Authorization": "Bearer test"]
        )
        XCTAssertEqual(
            spec.externalSubtitleAppTrackIDs,
            [SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)]
        )
    }

    func testDirectLoadDoesNotForwardBearerToCrossOriginSubtitle() throws {
        let media = try XCTUnwrap(URL(string: "https://dev.example.test/media/movie.mkv"))
        let subtitle = SubtitleUrl(
            index: 4,
            language: "eng",
            codec: "vtt",
            label: "External English",
            source: "provider",
            forced: false,
            url: "https://subtitles.example.net/movie.vtt"
        )
        let spec = try AetherLoadSpec(
            directURL: media,
            headers: ["Authorization": "Bearer silo-token"],
            startPosition: 0,
            audioOnly: false,
            sidecars: [subtitle]
        )

        XCTAssertEqual(spec.options.httpHeaders["Authorization"], "Bearer silo-token")
        XCTAssertEqual(spec.options.externalSubtitles.first?.httpHeaders, [:])
    }

    func testDirectFontBundlesUseOnlySupportedTransports() throws {
        let media = try XCTUnwrap(URL(string: "https://dev.example.test/media/movie.mkv"))
        for (fontURL, accepted) in [
            ("fonts.json", true),
            ("https://dev.example.test/fonts.json", true),
            ("http://fonts.example.test/fonts.json", true),
            ("file:///tmp/fonts.json", true),
            ("ftp://fonts.example.test/fonts.json", false),
            ("data:application/json,[]", false),
        ] {
            let subtitle = SubtitleUrl(index: 3, language: "eng", codec: "ass", label: "English",
                                       source: "server", forced: false, fontBundleUrl: fontURL,
                                       url: "movie.ass")
            let spec = try AetherLoadSpec(directURL: media, headers: [:], startPosition: 0,
                                          audioOnly: false, sidecars: [subtitle])
            XCTAssertEqual(spec.subtitleFontRequests.count, accepted ? 1 : 0, fontURL)
            XCTAssertEqual(spec.options.externalSubtitles.count, 1)
        }
    }

    /// The reproduction for the ordering mismatch: a plan whose subtitle mode
    /// is `off` declares no external track to Aether, so it must publish no
    /// alias either — even when a stale artifact and `track_id` survive on the
    /// decision. An alias here would claim Aether id `base + 0`, which belongs
    /// to whichever sidecar is registered first afterwards (Arabic), so picking
    /// English would render Arabic.
    func testSubtitlesOffPublishesNoDeclaredAliasDespiteStaleArtifact() throws {
        let plan = try sidecarInventoryPlan(
            mode: "off",
            selectedTrackId: "file:42:subtitle:2",
            includeArtifact: true
        )
        let spec = try Self.loadSpec(for: plan.plan, sessionID: plan.sessionID)

        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)
        XCTAssertEqual(spec.externalSubtitleAppTrackIDs.count, spec.options.externalSubtitles.count)
        XCTAssertTrue(spec.externalSubtitleAppTrackIDs.isEmpty)
    }

    /// The full V3 inventory remains available to the picker without becoming
    /// a set of mounted Aether resources. Only a later plan artifact may claim
    /// a declared Aether alias.
    func testV3InventoryIsPickerStateRatherThanMountedAetherTracks() throws {
        let plan = try sidecarInventoryPlan(
            mode: "off",
            selectedTrackId: "file:42:subtitle:2",
            includeArtifact: true
        )
        let spec = try Self.loadSpec(for: plan.plan, sessionID: plan.sessionID)
        let tracks = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan.plan)
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        controller.beginLoad(spec)

        XCTAssertEqual(tracks.count, plan.plan.subtitle.inventory.count)
        XCTAssertEqual(tracks.map(\.srcId), plan.plan.subtitle.inventory.map { $0.combinedIndex })
        XCTAssertTrue(tracks.allSatisfy { !$0.isSelected })
        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)
        for track in tracks {
            XCTAssertFalse(controller.containsSubtitle(appTrackID: track.trackId))
            XCTAssertNil(controller.aetherSubtitleID(forAppID: track.trackId))
        }
    }

    /// The same inventory on the path where the server *did* render the pick:
    /// the declared artifact is the only external track, so exactly one alias
    /// is published and it names the selected track — the ordinal Aether will
    /// assign that declared track during `load`.
    func testDeclaredArtifactPublishesExactlyOneAliasForTheSelectedTrack() throws {
        let plan = try sidecarInventoryPlan(
            mode: "render",
            selectedTrackId: "file:42:subtitle:2",
            includeArtifact: true
        )
        let spec = try Self.loadSpec(for: plan.plan, sessionID: plan.sessionID)
        let englishAppID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 2)

        XCTAssertEqual(spec.options.externalSubtitles.count, 1)
        XCTAssertEqual(spec.externalSubtitleAppTrackIDs, [englishAppID])

        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        controller.beginLoad(spec)
        XCTAssertEqual(
            controller.aetherSubtitleID(forAppID: englishAppID),
            AetherEngine.externalSubtitleTrackIDBase
        )
        XCTAssertTrue(controller.containsSubtitle(appTrackID: englishAppID))
        XCTAssertEqual(
            controller.appSubtitleID(forAetherID: AetherEngine.externalSubtitleTrackIDBase),
            englishAppID
        )
        // No other inventory entry may claim a declared alias.
        for combinedIndex in [0, 1, 3] {
            XCTAssertFalse(controller.containsSubtitle(
                appTrackID: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: combinedIndex)
            ))
        }
    }

    func testDeclaredArtifactAliasFollowsTheSelectedCombinedIndex() throws {
        let plan = try sidecarInventoryPlan(
            mode: "render",
            selectedTrackId: "file:42:subtitle:3",
            includeArtifact: true,
            decisionTrackId: "opaque-selected-track"
        )
        let spec = try Self.loadSpec(for: plan.plan, sessionID: plan.sessionID)

        XCTAssertEqual(
            spec.externalSubtitleAppTrackIDs,
            [SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)]
        )
    }

    /// The four-sidecar inventory from the reported file: ar, da, en, es at
    /// combined indices 0...3 plus an embedded PGS track at 4.
    private func sidecarInventoryPlan(
        mode: String,
        selectedTrackId: String,
        includeArtifact: Bool,
        decisionTrackId: String? = nil
    ) throws -> (plan: PlaybackV3Plan, sessionID: String) {
        let selectedCombinedIndex = try XCTUnwrap(
            Int(selectedTrackId.split(separator: ":").last ?? "")
        )
        var object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var planObject = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var inventory: [[String: Any]] = [
            ("ara", "Arabic"), ("dan", "Danish"), ("eng", "English"), ("spa", "Spanish"),
        ].enumerated().map { combinedIndex, entry in
            [
                "track_id": "file:42:subtitle:\(combinedIndex)",
                "combined_index": combinedIndex,
                "source": "external",
                "codec": "srt",
                "language": entry.0,
                "label": entry.1,
                "forced": false,
                "default": false,
                "hearing_impaired": false,
                "delivery": "sidecar",
                "url": "/api/v2/stream/session/subtitles/\(combinedIndex).srt?file_id=42",
            ]
        }
        inventory.append([
            "track_id": "file:42:subtitle:4",
            "combined_index": 4,
            "source": "embedded",
            "codec": "pgs",
            "language": "jpn",
            "label": "Japanese",
            "forced": false,
            "default": false,
            "hearing_impaired": false,
            "delivery": "burn_in_only",
        ])
        var subtitle: [String: Any] = [
            "mode": mode,
            "track_id": decisionTrackId ?? selectedTrackId,
            "inventory": inventory,
        ]
        if includeArtifact {
            subtitle["artifact"] = [
                "url": "/api/v2/stream/session/subtitles/\(selectedCombinedIndex).srt?file_id=42",
                "mime_type": "application/x-subrip",
                "format": "srt",
                "timing_origin_seconds": 0,
            ]
        }
        planObject["subtitle"] = subtitle
        var selectedTracks = try XCTUnwrap(planObject["selected_tracks"] as? [String: Any])
        selectedTracks["subtitle"] = [
            "id": selectedTrackId,
            "index": selectedCombinedIndex,
        ]
        planObject["selected_tracks"] = selectedTracks
        object["playback_plan"] = planObject

        let response = try PlaybackV3FixtureTestSupport.v2Decision(object)
        let validation = response.validatedForApple()
        guard case .playable(let plan, let sessionID) = validation else {
            // A fixture or validation regression must fail, not skip.
            throw UnplayableFixture(description: "Expected a playable sidecar-inventory fixture, got \(validation)")
        }
        return (plan, sessionID)
    }

    private struct UnplayableFixture: Error, CustomStringConvertible {
        let description: String
    }

    private static func loadSpec(
        for plan: PlaybackV3Plan,
        sessionID: String
    ) throws -> AetherLoadSpec {
        try AetherLoadSpec(
            validating: plan,
            sessionID: sessionID,
            matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://dev.example.test/api/v2/stream/session"),
            requestHeaders: ["Authorization": "Bearer current-token"],
            resolveURL: {
                StreamRequest.resolve(
                    rawURL: $0,
                    serverURL: "https://dev.example.test",
                    additionalHeaders: [:],
                    accessToken: nil,
                    requiresHeaderAuthenticatedMedia: true
                )?.url
            },
            panelIsInHDRMode: false
        )
    }

    func testMissingEmbeddedStreamIsRejectedBeforePlanCommit() throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        XCTAssertThrowsError(try controller.validateEmbeddedSubtitleSelection(11)) { error in
            XCTAssertTrue(error is AetherPlaybackController.EmbeddedSubtitleSelectionError)
        }
    }

    func testEmbeddedSubtitleSwitchUsesOpenedStreamsWithoutReloadOrSidecarLoading() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "authored", withExtension: "mkv"))
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let spec = try AetherLoadSpec(offlineURL: url, startPosition: 0, audioOnly: false, panelIsInHDRMode: false)
        let epoch = controller.beginLoad(spec, shouldPlayWhenReady: false)
        try await controller.finishLoad(epoch)
        let firstID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)
        let secondID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 8)
        // Fresh embedded rows must be discoverable by the secondary picker
        // before primary selection creates an app-to-engine alias. Merely
        // listing them must not select a track or mutate those aliases.
        XCTAssertTrue(controller.containsEmbeddedSubtitleTrack(streamIndex: 2, codec: "ass"))
        XCTAssertTrue(controller.containsEmbeddedSubtitleTrack(streamIndex: 3, codec: "ass"))
        XCTAssertFalse(controller.containsEmbeddedSubtitleTrack(streamIndex: 99, codec: "ass"))
        XCTAssertFalse(controller.containsEmbeddedSubtitleTrack(streamIndex: 2, codec: "subrip"))
        XCTAssertFalse(controller.containsSubtitle(appTrackID: firstID))
        XCTAssertFalse(controller.containsSubtitle(appTrackID: secondID))
        XCTAssertNil(controller.engine.activeSubtitleTrackIndex)
        XCTAssertFalse(controller.registerEmbeddedSubtitleTrack(streamIndex: 99, codec: "ass", appTrackID: firstID))
        XCTAssertFalse(controller.registerEmbeddedSubtitleTrack(streamIndex: 2, codec: "subrip", appTrackID: firstID))
        XCTAssertFalse(controller.containsSubtitle(appTrackID: firstID))

        // Even if the same menu row had an extracted-file alias, prefer the
        // opened stream and remove the stale reverse mapping.
        controller.addExternalSubtitleTrack(ExternalSubtitleTrack(url: URL(fileURLWithPath: "/missing-extraction.ass")),
            appTrackID: secondID)
        let extractedID = try XCTUnwrap(controller.aetherSubtitleID(forAppID: secondID))
        XCTAssertTrue(controller.registerEmbeddedSubtitleTrack(streamIndex: 2, codec: "ass", appTrackID: firstID))
        XCTAssertTrue(controller.registerEmbeddedSubtitleTrack(streamIndex: 3, codec: "ass", appTrackID: secondID))
        XCTAssertEqual(controller.appSubtitleID(forAetherID: extractedID), Int64(extractedID))
        XCTAssertEqual(controller.aetherSubtitleID(forAppID: secondID), 3)
        XCTAssertFalse(controller.subtitleUsesMovieTimeline(appTrackID: secondID, slot: .primary))

        controller.play()
        let player = controller.engine.currentAVPlayer
        let item = controller.engine.currentAVPlayerItem

        // The initial packet harvest must finish before the switch checks start.
        controller.selectSubtitleTrack(id: firstID)
        XCTAssertFalse(controller.engine.isLoadingSubtitles, "Embedded startup must not start a file download")
        try await waitUntil("the fixture's initial embedded cues are ready", timeout: .seconds(10)) {
            controller.engine.subtitleCues.contains { $0.text?.contains("pos(20,30)") == true }
        }
        XCTAssertEqual(controller.engine.activeSubtitleTrackIndex, 2)
        XCTAssertEqual(controller.activeLoadEpoch, epoch)
        XCTAssertTrue(controller.engine.currentAVPlayer === player)
        XCTAssertTrue(controller.engine.currentAVPlayerItem === item)

        controller.selectSubtitleTrack(id: nil)
        XCTAssertNil(controller.engine.activeSubtitleTrackIndex)
        XCTAssertTrue(controller.engine.subtitleCues.isEmpty, "Startup cues must clear before switching")
        XCTAssertFalse(controller.engine.isLoadingSubtitles)
        XCTAssertEqual(controller.activeLoadEpoch, epoch)
        XCTAssertTrue(controller.engine.currentAVPlayer === player)
        XCTAssertTrue(controller.engine.currentAVPlayerItem === item)

        for (appID, streamIndex, marker) in [(firstID, 2, "pos(20,30)"), (secondID, 3, "pos(220,90)"),
                                            (firstID, 2, "pos(20,30)")] {
            let position = controller.engine.clock.currentTime
            controller.selectSubtitleTrack(id: appID)
            XCTAssertFalse(controller.engine.isLoadingSubtitles, "Embedded selection must not start a file download")
            let deadline = Date().addingTimeInterval(3)
            while !controller.engine.subtitleCues.contains(where: { $0.text?.contains(marker) == true }), Date() < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(controller.engine.subtitleCues.contains { $0.text?.contains(marker) == true })
            XCTAssertEqual(controller.engine.activeSubtitleTrackIndex, streamIndex)
            XCTAssertEqual(controller.activeLoadEpoch, epoch)
            XCTAssertTrue(controller.engine.currentAVPlayer === player)
            XCTAssertTrue(controller.engine.currentAVPlayerItem === item)
            XCTAssertGreaterThanOrEqual(controller.engine.clock.currentTime, position)
        }
        controller.selectSubtitleTrack(id: nil)
        XCTAssertNil(controller.engine.activeSubtitleTrackIndex)
        XCTAssertTrue(controller.engine.subtitleCues.isEmpty)
        XCTAssertEqual(controller.activeLoadEpoch, epoch)

        // Reassigning an opened stream to another picker identity must evict
        // the previous alias in both directions, including repeated binding.
        let replacementID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 9)
        for _ in 0..<2 {
            XCTAssertTrue(controller.registerEmbeddedSubtitleTrack(streamIndex: 2, codec: "ass", appTrackID: replacementID))
            XCTAssertFalse(controller.containsSubtitle(appTrackID: firstID))
            XCTAssertNil(controller.aetherSubtitleID(forAppID: firstID))
            XCTAssertEqual(controller.aetherSubtitleID(forAppID: replacementID), 2)
            XCTAssertEqual(controller.appSubtitleID(forAetherID: 2), replacementID)
            XCTAssertEqual(controller.aetherSubtitleID(forAppID: secondID), 3)
            XCTAssertEqual(controller.appSubtitleID(forAetherID: 3), secondID)
        }
    }

    /// After a timing change, the showing sidecar is registered again and
    /// Aether clears its cues to decode the file anew. The cue hold keeps the
    /// renderers on the old cues until the new ones are decoded, so the swap
    /// has no blank gap; picking another track ends the hold at once.
    func testReloadingAShowingSidecarHoldsItsCuesUntilTheNewOnesDecode() async throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cue-hold-\(UUID().uuidString).srt")
        try "1\n00:00:01,000 --> 00:00:03,000\nHeld line\n\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let appID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)
        controller.addExternalSubtitleTrack(ExternalSubtitleTrack(url: url), appTrackID: appID)
        controller.selectSubtitleTrack(id: appID)
        try await waitForCondition { !controller.engine.subtitleCues.isEmpty }

        XCTAssertTrue(controller.reloadExternalSubtitleTrack(appTrackID: appID, primary: true, secondary: false))
        XCTAssertTrue(controller.engine.subtitleCues.isEmpty, "Aether clears the cues while it fetches the file again")
        XCTAssertTrue(controller.cueHold.holds(.primary, trackID: controller.engine.activeSubtitleTrackIndex),
                      "so the renderers hold the ones on screen")
        XCTAssertFalse(controller.cueHold.isHolding(.secondary), "the secondary stream was not reloaded")
        try await waitForCondition { !controller.engine.subtitleCues.isEmpty && !controller.cueHold.isHolding(.primary) }
        XCTAssertFalse(controller.cueHold.isHolding(.primary), "the hold ends once the new cues are decoded")

        XCTAssertTrue(controller.reloadExternalSubtitleTrack(appTrackID: appID, primary: true, secondary: false))
        XCTAssertTrue(controller.cueHold.isHolding(.primary))
        controller.selectSubtitleTrack(id: nil)
        XCTAssertFalse(controller.cueHold.isHolding(.primary), "turning subtitles off must not keep old cues up")
    }

    /// With preferred subtitle languages, a sidecar that is not showing cannot
    /// be registered again when its timing changes, since registering may
    /// select a track on its own. It is registered again when it is next
    /// selected, so Aether fetches the new timing instead of reusing the old
    /// decode.
    func testSidecarWhoseTimingChangedWhileHiddenIsFetchedAgainWhenSelected() throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let media = URL(string: "https://media.example.test/movie.mkv")!
        _ = controller.beginLoad(try AetherLoadSpec(directURL: media, headers: [:], startPosition: 0,
                                                    audioOnly: false, preferredSubtitleLanguages: ["eng"]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stale-\(UUID().uuidString).srt")
        try "1\n00:00:01,000 --> 00:00:03,000\nLine\n\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let appID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)
        controller.addExternalSubtitleTrack(ExternalSubtitleTrack(url: url), appTrackID: appID)
        let firstID = try XCTUnwrap(controller.aetherSubtitleID(forAppID: appID))

        XCTAssertFalse(controller.reloadExternalSubtitleTrack(appTrackID: appID, primary: false, secondary: false))
        XCTAssertEqual(controller.aetherSubtitleID(forAppID: appID), firstID, "nothing is registered while hidden")

        controller.selectSubtitleTrack(id: appID)
        let secondID = try XCTUnwrap(controller.aetherSubtitleID(forAppID: appID))
        XCTAssertNotEqual(secondID, firstID, "selecting it registers the file again")
        XCTAssertEqual(controller.engine.activeSubtitleTrackIndex, secondID)
        XCTAssertFalse(controller.engine.subtitleTracks.contains { $0.id == firstID })
        XCTAssertFalse(controller.cueHold.isHolding(.primary), "another track's cues are not held")

        controller.selectSubtitleTrack(id: nil)
        controller.selectSubtitleTrack(id: appID)
        XCTAssertEqual(controller.aetherSubtitleID(forAppID: appID), secondID, "only once")
    }

    private func waitForCondition(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting")
    }

    func testMovieTimelineUsesExternalTrackStateWithoutRequiringAnAlias() throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let raw = controller.engine.addExternalSubtitleTrack(
            ExternalSubtitleTrack(url: URL(fileURLWithPath: "/tmp/unaliased-subtitle.srt")))
        XCTAssertFalse(controller.containsSubtitle(appTrackID: Int64(raw.id)))
        XCTAssertTrue(controller.subtitleUsesMovieTimeline(appTrackID: Int64(raw.id), slot: .primary))
        XCTAssertTrue(controller.subtitleUsesMovieTimeline(appTrackID: Int64(raw.id), slot: .secondary))
        controller.engine.selectSubtitleTrack(index: raw.id)
        XCTAssertTrue(controller.subtitleUsesMovieTimeline(appTrackID: nil, slot: .primary))
        XCTAssertFalse(controller.subtitleUsesMovieTimeline(appTrackID: nil, slot: .secondary))
        XCTAssertFalse(controller.subtitleUsesMovieTimeline(appTrackID: 3, slot: .primary))
        XCTAssertFalse(controller.subtitleUsesMovieTimeline(
            appTrackID: SubtitleTrackIdSpace.makeAILiveTrackId(0), slot: .primary))
        let alias = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 4)
        controller.addExternalSubtitleTrack(
            ExternalSubtitleTrack(url: URL(fileURLWithPath: "/tmp/aliased-subtitle.srt")), appTrackID: alias)
        XCTAssertTrue(controller.subtitleUsesMovieTimeline(appTrackID: alias, slot: .primary))
    }

    func testControllerConstructsOnlyAetherEngine() throws {
        let controller = try AetherPlaybackController()
        XCTAssertEqual(controller.engine.state, .idle)
        controller.setVolume(0.4)
        controller.setMuted(true)
        controller.setVolume(0.7)
        XCTAssertTrue(controller.isMuted)
        XCTAssertEqual(controller.volume, 0.7, accuracy: 0.001)
        XCTAssertEqual(controller.engine.volume, 0, accuracy: 0.001)
        controller.setMuted(false)
        XCTAssertEqual(controller.engine.volume, 0.7, accuracy: 0.001)

        let appTrackID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 42)
        controller.addExternalSubtitleTrack(
            ExternalSubtitleTrack(url: URL(fileURLWithPath: "/tmp/subtitle.srt")),
            appTrackID: appTrackID
        )
        XCTAssertTrue(controller.containsSubtitle(appTrackID: appTrackID))
        XCTAssertEqual(
            controller.appSubtitleID(forAetherID: AetherEngine.externalSubtitleTrackIDBase),
            appTrackID
        )
        controller.stop()
    }

    func testDynamicSubtitleRegistrationPublishesUsableAliasWithoutReplacingVideoLoad() throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let spec = try AetherLoadSpec(
            directURL: URL(string: "https://example.test/video.mp4")!, headers: [:],
            startPosition: 12, audioOnly: false
        )
        let epoch = controller.beginLoad(spec)
        let appID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)
        var inventoryEvents = 0
        controller.onEvent = { [weak controller] event in
            guard case .inventoryChanged = event.event, let controller else { return }
            inventoryEvents += 1
            XCTAssertTrue(controller.containsSubtitle(appTrackID: appID))
            let engineID = controller.aetherSubtitleID(forAppID: appID)
            XCTAssertTrue(controller.engine.subtitleTracks.contains { $0.id == engineID })
            XCTAssertEqual(controller.activeLoadEpoch, epoch)
        }
        let subtitle = ExternalSubtitleTrack(url: URL(fileURLWithPath: "/tmp/subtitle-registration.srt"))
        controller.addExternalSubtitleTrack(subtitle, appTrackID: appID)
        XCTAssertEqual(inventoryEvents, 1)
        controller.addExternalSubtitleTrack(subtitle, appTrackID: appID)
        XCTAssertEqual(inventoryEvents, 1, "Inventory reconciliation must not register the track twice")
        controller.selectSubtitleTrack(id: nil)
        XCTAssertEqual(controller.activeLoadEpoch, epoch)
        XCTAssertEqual(controller.activeSpec?.sourceURL, spec.sourceURL)
        controller.onEvent = nil
    }

    /// Party HLS mounts every artifact before registering it; any HLS load
    /// does so for the server's extract of an embedded track, which streams
    /// for as long as the server demuxes the file.
    func testServerHLSKeepsSubtitleIdentityAcrossOverlayLoads() async throws {
        for (party, source) in [(true, "external"), (false, "embedded")] {
            try await assertServerHLSOverlayLoadsKeepSubtitleIdentity(party: party, selectedSource: source)
        }
    }

    /// Other audio on an AirPlay receiver is another stream on the same
    /// player. AVPlayer reports the second one playing only if AirPlay stays
    /// allowed between them and playback is started anew.
    func testAReceiverKeepsItsPermissionFromOneStreamToTheNext() async throws {
        let fixture = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var object = try XCTUnwrap(fixture["playback_plan"] as? [String: Any])
        object["delivery"] = PlaybackProtocolV3.PlanDelivery.transcodeHLS
        var stream = try XCTUnwrap(object["stream"] as? [String: Any])
        stream["protocol"] = "hls"
        stream["container"] = "mpegts"
        stream["mime_type"] = "application/vnd.apple.mpegurl"
        stream["headers"] = [String: String]()
        object["stream"] = stream
        let plan = try PlaybackV3FixtureTestSupport.v2Plan(object)
        for forReceiver in [true, false] {
            func spec(_ name: String) throws -> AetherLoadSpec {
                try AetherLoadSpec(
                    validating: plan, sessionID: "session", matchContentEnabled: false,
                    sourceURLOverride: URL(string: "http://127.0.0.1:9/\(name).m3u8")!,
                    panelIsInHDRMode: false, isForReceiver: forReceiver
                )
            }
            let controller = try AetherPlaybackController()
            defer { controller.stop() }
            try await controller.finishLoad(controller.beginLoad(try spec("first")))
            let player = try XCTUnwrap(controller.engine.currentAVPlayer)
            XCTAssertTrue(player.allowsExternalPlayback)
            player.rate = 1

            let outgoing = player.currentItem
            let next = controller.beginLoad(try spec("second"))
            XCTAssertEqual(player.allowsExternalPlayback, forReceiver)
            XCTAssertTrue(controller.shouldPlayWhenReady)
            guard forReceiver else { continue }
            XCTAssertEqual(player.rate, 0)
            XCTAssertTrue(player.currentItem === outgoing, "the TV keeps its picture until the next stream is there")
            try await controller.finishLoad(next)
            XCTAssertTrue(controller.engine.currentAVPlayer === player)
            XCTAssertFalse(player.currentItem === outgoing)
            XCTAssertTrue(player.allowsExternalPlayback)

            // Locking the phone must not take the title off the TV, playing
            // or paused, whatever the device's own setting.
            XCTAssertTrue(controller.engine.backgroundPlaybackEnabled)
            XCTAssertTrue(controller.engine.retainsVideoPipelineWhenBackgrounded)

            // What comes next is played here. AirPlay must be off before the
            // engine serves a byte of it.
            controller.prepareForReplacement()
            XCTAssertTrue(player.allowsExternalPlayback)
            _ = controller.beginLoad(try AetherLoadSpec(
                offlineURL: URL(fileURLWithPath: "/tmp/movie.mkv"), startPosition: 0, audioOnly: false))
            #if os(iOS)
            XCTAssertFalse(player.allowsExternalPlayback, "this device never serves a receiver")
            #endif
            XCTAssertFalse(controller.engine.retainsVideoPipelineWhenBackgrounded)
        }
    }

    private func assertServerHLSOverlayLoadsKeepSubtitleIdentity(party: Bool, selectedSource: String) async throws {
        let fixture = try sidecarInventoryPlan(
            mode: "render", selectedTrackId: "file:42:subtitle:2", includeArtifact: true
        )
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(fixture.plan)
        ) as? [String: Any])
        var subtitle = try XCTUnwrap(object["subtitle"] as? [String: Any])
        var inventory = try XCTUnwrap(subtitle["inventory"] as? [[String: Any]])
        inventory[2]["source"] = selectedSource
        subtitle["inventory"] = inventory
        object["subtitle"] = subtitle
        object["delivery"] = PlaybackProtocolV3.PlanDelivery.transcodeHLS
        var stream = try XCTUnwrap(object["stream"] as? [String: Any])
        stream["protocol"] = "hls"
        stream["container"] = "mpegts"
        stream["mime_type"] = "application/vnd.apple.mpegurl"
        object["stream"] = stream
        let plan = try PlaybackV3FixtureTestSupport.decoder.decode(
            PlaybackV3Plan.self, from: JSONSerialization.data(withJSONObject: object)
        )
        let source = URL(string: "http://127.0.0.1:9/master.m3u8")!
        let spec = try AetherLoadSpec(
            validating: plan, sessionID: fixture.sessionID, matchContentEnabled: false,
            sourceURLOverride: source,
            resolveURL: { URL(string: $0, relativeTo: source)?.absoluteURL },
            panelIsInHDRMode: false
        )
        XCTAssertEqual(spec.declaresEmbeddedTrackExtract, selectedSource == "embedded")
        let controller = try AetherPlaybackController()
        controller.requiresExplicitTransportResume = party
        defer { controller.stop() }
        let appID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 2)

        // A replan must register the selected track again, without accumulating
        // aliases or losing the selection just because media mounts first.
        for _ in 0..<2 {
            let epoch = controller.beginLoad(spec, shouldPlayWhenReady: false)
            try await controller.finishLoad(epoch)
            let engineID = try XCTUnwrap(controller.aetherSubtitleID(forAppID: appID))
            XCTAssertEqual(controller.engine.subtitleTracks.filter(\.isExternal).count, 1)
            XCTAssertTrue(controller.engine.subtitleTracks.contains { $0.id == engineID })
            XCTAssertEqual(controller.appSubtitleID(forAetherID: engineID), appID)
            controller.selectSubtitleTrack(id: appID)
            XCTAssertEqual(controller.engine.activeSubtitleTrackIndex, engineID)
            XCTAssertEqual(controller.activeLoadEpoch, epoch)
            XCTAssertEqual(controller.activeSpec?.sourceURL, source)
        }
    }

    func testReplacementPreparationInvalidatesOutgoingLoadAndAllowsSuccessorEpoch() throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let spec = try AetherLoadSpec(
            directURL: URL(string: "https://dev.example.test/api/v2/stream/session")!,
            headers: [:],
            startPosition: 0,
            audioOnly: false
        )

        let outgoingEpoch = controller.beginLoad(spec)
        XCTAssertEqual(controller.activeLoadEpoch, outgoingEpoch)
        XCTAssertNotNil(controller.activeSpec)
        XCTAssertTrue(controller.shouldPlayWhenReady)

        controller.prepareForReplacement()

        XCTAssertNil(controller.activeLoadEpoch)
        XCTAssertNil(controller.activeSpec)
        XCTAssertEqual(controller.engine.state, .idle)
        XCTAssertTrue(controller.shouldPlayWhenReady)

        let successorEpoch = controller.beginLoad(spec)
        XCTAssertNotEqual(successorEpoch, outgoingEpoch)
        XCTAssertEqual(controller.activeLoadEpoch, successorEpoch)
    }

    func testDisplayStaysAwakeOnlyWhileVideoIsShownOnThisDevice() {
        func prevents(
            _ state: PlaybackState,
            _ route: VideoRoute,
            playWhenReady: Bool = true,
            audioOnly: Bool = false,
            external: Bool = false
        ) -> Bool {
            AetherPlaybackController.shouldPreventDisplaySleep(
                state: state, route: route, playWhenReady: playWhenReady,
                audioOnly: audioOnly, externalPlaybackActive: external
            )
        }

        for route in [VideoRoute.loopback, .remoteBypass, .software] {
            XCTAssertTrue(prevents(.playing, route))
        }
        XCTAssertFalse(prevents(.playing, .audio), "music must let the display sleep")
        XCTAssertFalse(prevents(.playing, .none))

        XCTAssertTrue(prevents(.loading, .none), "an episode boundary must not open a gap")
        XCTAssertTrue(prevents(.seeking, .loopback))
        XCTAssertFalse(prevents(.loading, .none, playWhenReady: false))
        XCTAssertFalse(prevents(.loading, .audio))
        XCTAssertFalse(prevents(.loading, .none, audioOnly: true),
                       "an audio-only load has no picture to keep on screen")

        for state in [PlaybackState.idle, .paused, .ended, .error("failed")] {
            XCTAssertFalse(prevents(state, .loopback), "\(state) must release the display")
        }
        XCTAssertFalse(prevents(.playing, .loopback, external: true),
                       "the picture is on the AirPlay receiver")
    }

    #if os(iOS)
    func testCabledVideoFollowsDisplayConnectionWithBluetoothAudio() {
        XCTAssertFalse(AetherPlaybackController.hasCabledDisplay(screenCount: 1, audioPorts: [.HDMI]))
        XCTAssertTrue(AetherPlaybackController.hasCabledDisplay(screenCount: 2, audioPorts: [.HDMI]))
        XCTAssertTrue(AetherPlaybackController.hasCabledDisplay(screenCount: 2, audioPorts: [.bluetoothA2DP]))
        XCTAssertFalse(AetherPlaybackController.hasCabledDisplay(screenCount: 1, audioPorts: [.bluetoothA2DP]))
        XCTAssertFalse(AetherPlaybackController.hasCabledDisplay(screenCount: 2, audioPorts: [.airPlay]))
    }
    #endif

    func testReplacementExternalPlaybackPolicyOnlyWinsForReceiverSafeSuccessor() {
        XCTAssertTrue(AetherPlaybackController.externalPlaybackAllowed(
            activePolicy: false,
            preservedReplacementPolicy: true,
            preservedPolicyIsReceiverSafe: true
        ))
        XCTAssertFalse(AetherPlaybackController.externalPlaybackAllowed(
            activePolicy: false,
            preservedReplacementPolicy: true,
            preservedPolicyIsReceiverSafe: false
        ))
        XCTAssertFalse(AetherPlaybackController.externalPlaybackAllowed(
            activePolicy: true,
            preservedReplacementPolicy: false,
            preservedPolicyIsReceiverSafe: true
        ))
        XCTAssertTrue(AetherPlaybackController.externalPlaybackAllowed(
            activePolicy: true,
            preservedReplacementPolicy: nil,
            preservedPolicyIsReceiverSafe: false
        ))
    }

    // MARK: - Deferred track selection

    // Aether publishes its track inventory during startup, before it has
    // dispatched the source onto a decode backend. A deferred pick applied
    // there makes the engine rebuild its pipeline on a route it has not chosen
    // yet, which on a software-decode source (VC-1) is rejected for the codec
    // and takes the in-flight load down with it — the player then sits on the
    // spinner forever. The gate is what keeps that pick held.

    func testDeferredTrackSelectionIsHeldUntilTheLoadIsEstablished() {
        XCTAssertEqual(
            DeferredTrackSelectionGate.outcome(
                isLoadEstablished: false,
                engineAlreadyMatches: false
            ),
            .deferUntilEstablished
        )
        XCTAssertEqual(
            DeferredTrackSelectionGate.outcome(
                isLoadEstablished: false,
                engineAlreadyMatches: true
            ),
            .deferUntilEstablished,
            "an unestablished load must not consume the pending pick even when it looks satisfied"
        )
    }

    func testEstablishedLoadSkipsTheEngineCallWhenTheTrackAlreadyMatches() {
        XCTAssertEqual(
            DeferredTrackSelectionGate.outcome(
                isLoadEstablished: true,
                engineAlreadyMatches: true
            ),
            .adoptWithoutEngineCall
        )
    }

    func testEstablishedLoadDrivesTheEngineWhenTheTrackDiffers() {
        XCTAssertEqual(
            DeferredTrackSelectionGate.outcome(
                isLoadEstablished: true,
                engineAlreadyMatches: false
            ),
            .applyToEngine
        )
    }

    // MARK: - Play during in-flight load

    // `beginLoad` installs spec/epoch before `engine.load` returns. That
    // window looks like a background teardown (route `.none`, session not
    // ready). Play in that window must not call `reloadAtCurrentPosition()`,
    // which starts a second `load` and cancels startup.

    func testPlayDuringUncommittedLoadDoesNotRestore() {
        XCTAssertEqual(
            AetherPlayIntent.action(
                hasCommittedActiveLoad: false,
                sessionRequiresRestore: true
            ),
            .ignore
        )
        XCTAssertEqual(
            AetherPlayIntent.action(
                hasCommittedActiveLoad: false,
                sessionRequiresRestore: false
            ),
            .ignore,
            "an uncommitted load must not start transport even when the route looks live"
        )
    }

    func testTransportIntentCanChangeDuringAnUncommittedLoad() throws {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let spec = try AetherLoadSpec(
            directURL: URL(string: "https://dev.example.test/media.mp4")!,
            headers: [:],
            startPosition: 0,
            audioOnly: false
        )

        controller.beginLoad(spec, shouldPlayWhenReady: false)
        XCTAssertFalse(controller.shouldPlayWhenReady)

        // Play is deliberately ignored by the engine until finishLoad, but
        // the user's intent must still be retained for the commit boundary.
        controller.play()
        XCTAssertTrue(controller.shouldPlayWhenReady)

        controller.pause()
        XCTAssertFalse(controller.shouldPlayWhenReady)
    }

    func testPlayAfterCommitRestoresATornDownSession() {
        XCTAssertEqual(
            AetherPlayIntent.action(
                hasCommittedActiveLoad: true,
                sessionRequiresRestore: true
            ),
            .restoreThenPlay
        )
    }

    func testPlayAfterCommitStartsTransportWhenTheSessionIsLive() {
        XCTAssertEqual(
            AetherPlayIntent.action(
                hasCommittedActiveLoad: true,
                sessionRequiresRestore: false
            ),
            .play
        )
    }
}
