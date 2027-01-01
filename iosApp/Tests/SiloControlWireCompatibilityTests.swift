import XCTest
@testable import Silo

/// v2 wire compatibility guards.
///
/// The AetherEngine migration removed the HDR toggle from this build but left
/// `SiloControlProtocol.version` at 2 and kept advertising `[1, 2]`, so a
/// rolling phone/TV update still negotiates v2 against peers that predate the
/// removal. Those peers require the `supportsHDRToggle` state key (Android's
/// `SiloCastPlaybackState.supportsHDRToggle` is a non-null `Boolean` with no
/// kotlinx default) and can still send `set_hdr_enabled`. Either mismatch is a
/// hard decode error, and `FramedJSONSession` tears the whole connection down
/// on decode errors — so these are session-fatal, not cosmetic.
final class SiloControlWireCompatibilityTests: XCTestCase {

    func testAChannelsSpeedRestrictionReachesTheController() throws {
        var channel = SiloControlPlaybackState.compatFixture()
        XCTAssertTrue(channel.allowsSpeedChanges(receiverSupportsSpeed: true))
        XCTAssertFalse(channel.allowsSpeedChanges(receiverSupportsSpeed: false))
        channel.supportsPlaybackSpeed = false
        let encoded = try JSONEncoder().encode(channel)
        let decoded = try JSONDecoder().decode(SiloControlPlaybackState.self, from: encoded)
        XCTAssertEqual(decoded.supportsPlaybackSpeed, false)
        XCTAssertFalse(decoded.allowsSpeedChanges(receiverSupportsSpeed: true))
    }

    // MARK: - State: encoding for old peers

    /// The key an old v2 peer requires must be on the wire, and false, because
    /// this build genuinely has no HDR toggle to offer.
    func testEncodedStateCarriesSupportsHDRToggleForOldPeers() throws {
        let data = try JSONEncoder().encode(SiloControlMessage.state(.compatFixture()))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let state = try XCTUnwrap(json["state"] as? [String: Any])

        XCTAssertEqual(state["supportsHDRToggle"] as? Bool, false,
                       "old v2 peers decode supportsHDRToggle as a required non-optional Bool")
    }

    /// Guards the whole set of state keys an old v2 peer declares without a
    /// default. Losing any one of them breaks the same way `supportsHDRToggle`
    /// did, silently, at rolling-update time.
    func testEncodedStateCarriesEveryFieldOldPeersRequire() throws {
        let data = try JSONEncoder().encode(SiloControlMessage.state(.compatFixture()))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let state = try XCTUnwrap(json["state"] as? [String: Any])

        let required = [
            "title", "isPlaying", "isLoading", "isBuffering", "currentTime", "duration",
            "audioTracks", "subtitleTracks", "qualityOptions", "activeQualityId",
            "isQualitySwitching", "playbackSpeed", "videoGravity", "hdrEnabled",
            "supportsVideoGravity", "supportsHDRToggle", "volume", "isMuted",
            "hasNextEpisode",
        ]
        for key in required {
            XCTAssertNotNil(state[key], "v2 peers require the '\(key)' state key")
        }
    }

    // MARK: - State: decoding from old peers

    /// The mirror case: an old TV that never learned the field is not what
    /// breaks — but a peer that omits it must still decode here, so the
    /// tolerance is genuinely two-way and this build never regresses into
    /// requiring a field it doesn't use.
    func testStateDecodesWhenSupportsHDRToggleIsAbsent() throws {
        let message = try JSONDecoder().decode(
            SiloControlMessage.self,
            from: Data(Self.stateJSON(extraKeys: "").utf8)
        )
        guard case .state(let state) = message else {
            return XCTFail("Expected a state message")
        }
        XCTAssertEqual(state.title, "Movie")
        XCTAssertNil(state.supportsHDRToggle)
    }

    /// An old TV that still advertises the toggle must decode too — the value
    /// is carried, not rejected, even though nothing on this side reads it.
    func testStateDecodesWhenOldPeerAdvertisesTheToggle() throws {
        let message = try JSONDecoder().decode(
            SiloControlMessage.self,
            from: Data(Self.stateJSON(extraKeys: #""supportsHDRToggle":true,"#).utf8)
        )
        guard case .state(let state) = message else {
            return XCTFail("Expected a state message")
        }
        XCTAssertEqual(state.supportsHDRToggle, true)
    }

    // MARK: - Commands: retired names from old peers

    /// The exact frame an old v2 phone sends when the user hits its HDR
    /// toggle. It decodes as unsupported instead of throwing, which would drop
    /// the connection. Any other name this build does not know takes the same
    /// path.
    func testRetiredSetHDREnabledCommandDecodesAsUnsupportedInsteadOfThrowing() throws {
        let data = Data(
            #"{"type":"control","v":2,"control":{"name":"set_hdr_enabled","enabled":true}}"#.utf8
        )
        let message = try JSONDecoder().decode(SiloControlMessage.self, from: data)
        XCTAssertEqual(message, .unsupportedControl(name: "set_hdr_enabled"))
    }

    func testUnsupportedControlRoundTrips() throws {
        let message = SiloControlMessage.unsupportedControl(name: "set_hdr_enabled")
        let data = try JSONEncoder().encode(message)
        XCTAssertEqual(try JSONDecoder().decode(SiloControlMessage.self, from: data), message)
    }

    /// A malformed command — no `name` at all — is still a real decode error.
    /// Tolerance is scoped to unknown names, not to junk.
    func testCommandWithoutNameStillFailsToDecode() {
        let data = Data(#"{"type":"control","v":2,"control":{"enabled":true}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(SiloControlMessage.self, from: data))
    }

    // MARK: - Messages: unknown types from newer peers

    /// A newer peer's message type decodes as unsupported instead of throwing,
    /// which would drop the connection.
    func testUnknownMessageTypeDecodesAsUnsupported() throws {
        let data = Data(
            #"{"type":"controllers","v":2,"controllers":{"list":[{"deviceName":"Kitchen"}]}}"#.utf8
        )
        let message = try JSONDecoder().decode(SiloControlMessage.self, from: data)
        XCTAssertEqual(message, .unsupported(type: "controllers"))
    }

    func testUnsupportedMessageRoundTrips() throws {
        let message = SiloControlMessage.unsupported(type: "controllers")
        let data = try JSONEncoder().encode(message)
        XCTAssertEqual(try JSONDecoder().decode(SiloControlMessage.self, from: data), message)
    }

    /// A known type with a malformed payload is still a real decode error.
    /// Tolerance is scoped to unknown types, not to junk.
    func testKnownMessageTypeWithBadPayloadStillFailsToDecode() {
        let data = Data(#"{"type":"error","v":2,"error":{"code":42}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(SiloControlMessage.self, from: data))
    }

    func testMessageWithoutTypeStillFailsToDecode() {
        let data = Data(#"{"v":2}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(SiloControlMessage.self, from: data))
    }

    // MARK: - Commands: argument round trip

    /// `SiloControlCommand` decodes by hand, so every argument field must
    /// survive an encode/decode round trip.
    func testKnownCommandsRoundTripEveryArgument() throws {
        let commands: [SiloControlCommand] = [
            .play,
            .pause,
            .playPause,
            .stop,
            .playNext,
            .goLive,
            .seek(seconds: 42.5),
            .selectAudioTrack(7),
            .selectSubtitleTrack(nil),
            .selectSubtitleTrack(3),
            .setPlaybackSpeed(1.75),
            .setQuality("1080p"),
            .setVideoGravity("fill"),
            .setSubtitleSyncMs(-250),
            .setSubtitlePosition("bottom"),
            .setVolume(0.6),
            .setMuted(true),
        ]
        for command in commands {
            let data = try JSONEncoder().encode(SiloControlMessage.control(command))
            let decoded = try JSONDecoder().decode(SiloControlMessage.self, from: data)
            XCTAssertEqual(decoded, .control(command), "round trip failed for \(command.name)")
        }
    }

    /// The wire names old peers match on are part of the contract, not an
    /// implementation detail.
    func testCommandWireNamesAreUnchanged() throws {
        let data = try JSONEncoder().encode(SiloControlMessage.control(.setVideoGravity("fill")))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let control = try XCTUnwrap(json["control"] as? [String: Any])
        XCTAssertEqual(control["name"] as? String, "set_video_gravity")
        XCTAssertEqual(control["value"] as? String, "fill")
    }

    // MARK: - Handoff

    func testRemoteIdentityHandoffMessagesRoundTrip() throws {
        let offer = SiloControlHandoffOffer(
            requestId: "request-1",
            serverId: "server-1",
            serverURL: "https://silo.example",
            serverName: "Home",
            profileId: "profile-1",
            profileName: "Alex",
            resumeToken: "tok", replaceConfirmed: true, replacingContentId: "oak"
        )
        let challenge = SiloControlHandoffChallenge(
            requestId: "request-1",
            userCode: "ABCD-EFGH",
            matchCode: "WXYZ",
            expiresAt: "2026-07-09T20:00:00Z"
        )
        let ready = SiloControlHandoffReady(
            requestId: "request-1",
            serverId: "server-1",
            profileId: "profile-1",
            sessionExpiresAt: "2026-07-10T20:00:00Z",
            reused: false
        )
        let cancel = SiloControlHandoffCancel(
            requestId: "request-1",
            reason: "denied",
            message: "The handoff was denied.",
            nowPlaying: SiloControlNowPlayingSummary(
                contentId: "c1", title: "Dune", subtitle: nil,
                profileName: "Alex", controllerName: "iPhone"
            )
        )
        let approved = SiloControlHandoffApproved(requestId: "request-1")

        for message in [SiloControlMessage.handoffOffer(offer), .handoffChallenge(challenge), .handoffReady(ready),
                        .handoffCancel(cancel), .handoffApproved(approved)] {
            let data = try JSONEncoder().encode(message)
            XCTAssertEqual(try JSONDecoder().decode(SiloControlMessage.self, from: data), message)
        }
        XCTAssertTrue(SiloControlFeature.receiverFeatures.contains(SiloControlFeature.handoffApproved))
        XCTAssertTrue(SiloControlFeature.phoneFeatures.contains(SiloControlFeature.handoffApproved))
    }

    // MARK: - Launch: the picked-version pin

    /// Older phones, and Android phones, send a launch without `pinsVersion`;
    /// it must still decode (as a default play) or the session drops.
    func testLaunchDecodesWithAndWithoutThePickedVersionPin() throws {
        let rows: [(extraKeys: String, pins: Bool?)] = [
            ("", nil),
            (#","pinsVersion":true"#, true),
        ]
        for row in rows {
            let json = #"{"type":"launch","v":2,"launch":{"serverId":"s1","playback":{"#
                + #""contentId":"c1","fileId":42,"startFromBeginning":false"#
                + row.extraKeys + "}}}"
            let message = try JSONDecoder().decode(SiloControlMessage.self, from: Data(json.utf8))
            guard case .launch(let launch) = message else {
                return XCTFail("Expected a launch message")
            }
            XCTAssertEqual(launch.playback.fileId, 42)
            XCTAssertEqual(launch.playback.pinsVersion, row.pins)
        }
    }

    // MARK: - Channels (`live_tv_v1`)

    // The same JSON examples are tested by silo-android and silo-roku.
    func testLaunchChannelMatchesTheContract() throws {
        let example = #"{"type":"launch_channel","v":2,"launchChannel":{"serverId":"srv-1","channelId":"ch-5","requestId":"6f1c1c0e-7a55-4a6e-9d0e-0b6f3a1f2c11"}}"#
        let message = try JSONDecoder().decode(SiloControlMessage.self, from: Data(example.utf8))
        XCTAssertEqual(message, .launchChannel(SiloControlChannelLaunch(
            serverId: "srv-1", channelId: "ch-5", requestId: "6f1c1c0e-7a55-4a6e-9d0e-0b6f3a1f2c11"
        )))
        try assertEncodes(message, as: example)
        try assertEncodes(.control(.goLive), as: #"{"type":"control","v":2,"control":{"name":"go_live"}}"#)
        try assertEncodes(.error(SiloControlErrorMessage(code: SiloControlChannelError.streamLimit, message: "Full")),
                          as: #"{"type":"error","v":2,"error":{"code":"stream_limit","message":"Full"}}"#)
    }

    func testChannelStateMatchesTheContract() throws {
        let example = #"{"id":"ch-5","kind":"live","canPause":true,"seekStart":12.0,"livePosition":1812.0,"requestId":"6f1c1c0e-7a55-4a6e-9d0e-0b6f3a1f2c11"}"#
        let message = try JSONDecoder().decode(
            SiloControlMessage.self, from: Data(Self.stateJSON(extraKeys: "\"channel\":\(example),").utf8)
        )
        guard case .state(let state) = message else { return XCTFail("Expected a state message") }
        let channel = SiloControlChannelState(
            id: "ch-5", kind: SiloControlChannelState.Kind.live, canPause: true, seekStart: 12, livePosition: 1812,
            requestId: "6f1c1c0e-7a55-4a6e-9d0e-0b6f3a1f2c11"
        )
        XCTAssertEqual(state.channel, channel)

        // What the channel cannot do, and a title without one, leave no key behind.
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            SiloControlChannelState(id: "ch-5", kind: SiloControlChannelState.Kind.scheduled, canPause: true)
        )) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(sent).keys), ["id", "kind", "canPause"])
        let title = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SiloControlPlaybackState.compatFixture()))
        XCTAssertNil(try XCTUnwrap(title as? [String: Any])["channel"])
    }

    private func assertEncodes(_ message: SiloControlMessage, as example: String, line: UInt = #line) throws {
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(example.utf8)) as? NSDictionary
        XCTAssertEqual(sent, expected, line: line)
    }

    // MARK: - Fixtures

    private static func stateJSON(extraKeys: String) -> String {
        """
        {"type":"state","v":2,"state":{
        "contentId":"c1","title":"Movie","isPlaying":true,"isLoading":false,
        "isBuffering":false,"currentTime":10.0,"duration":100.0,
        "audioTracks":[],"subtitleTracks":[],"qualityOptions":[],
        "activeQualityId":"auto","isQualitySwitching":false,"playbackSpeed":1.0,
        "videoGravity":"fit","hdrEnabled":false,"supportsVideoGravity":true,
        \(extraKeys)
        "volume":1.0,"isMuted":false,"hasNextEpisode":false}}
        """
    }
}

private extension SiloControlPlaybackState {
    static func compatFixture() -> SiloControlPlaybackState {
        SiloControlPlaybackState(
            contentId: "c1", sessionId: "s1", title: "Movie", subtitle: nil,
            isPlaying: true, isLoading: false, isBuffering: false,
            currentTime: 10, duration: 100,
            audioTracks: [], subtitleTracks: [],
            selectedAudioTrackId: nil, selectedSubtitleTrackId: nil,
            qualityOptions: [], activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: "fit", hdrEnabled: false,
            supportsVideoGravity: true,
            volume: 1.0, isMuted: false, hasNextEpisode: false, nextEpisodeTitle: nil,
            error: nil)
    }
}
