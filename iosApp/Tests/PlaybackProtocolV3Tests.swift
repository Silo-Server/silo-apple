import AetherEngine
import AVFoundation
import Foundation
import XCTest
@testable import Silo

/// Minimal cross-task observation point for the cancellation-shield tests.
actor PlaybackTestActorBox<Value: Sendable> {
    private(set) var value: Value?

    func set(_ newValue: Value) { value = newValue }
}

@MainActor
final class PlaybackProtocolV3Tests: XCTestCase {
    func testSequencedSampleRejectsAnUnorderedOrUnusableSample() throws {
        _ = try PlaybackSequencedSample(sequence: 1, position: 0, isPaused: false)
        for (sequence, position) in [(0, 10.0), (-1, 10.0), (1, -1.0), (1, .infinity), (1, .nan)] as [(Int64, Double)] {
            XCTAssertThrowsError(try PlaybackSequencedSample(sequence: sequence, position: position, isPaused: false)) { error in
                guard case PlaybackSequencedError.invalidSample = error else { return XCTFail("Unexpected \(error)") }
            }
        }
    }

    /// The ticket travels only in the handshake subprotocols. Plain-http
    /// servers upgrade over ws like https servers upgrade over wss (D11).
    func testControlTicketHandshakeFollowsTheServerSchemeAndCarriesOnlyTheTicket() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let ticket = try decoder.decode(APIv2PlaybackControlTicket.self, from: Data(
            #"{"ticket":"abc-123","expires_in":30,"max_connection_seconds":600,"protocol":"silo.playback-control.v2"}"#.utf8))
        let session = UUID().uuidString.lowercased()

        let secure = try ticket.handshake(serverURL: "https://silo.example/base/", sessionID: session)
        XCTAssertEqual(secure.request.url?.absoluteString, "wss://silo.example/base/api/v2/playback/sessions/\(session)/control/ws")
        XCTAssertEqual(secure.request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"),
                       "silo.playback-control.v2, silo.ticket.abc-123")
        XCTAssertEqual(secure.maxConnectionSeconds, 600)

        let lan = try ticket.handshake(serverURL: "http://192.168.1.20:8096", sessionID: session)
        XCTAssertEqual(lan.request.url?.absoluteString, "ws://192.168.1.20:8096/api/v2/playback/sessions/\(session)/control/ws")
        XCTAssertNil(lan.request.url?.query)
        XCTAssertNil(lan.request.value(forHTTPHeaderField: "Authorization"))

        for server in ["ftp://silo.example", "https://user:pw@silo.example", "https://silo.example?token=x"] {
            XCTAssertThrowsError(try ticket.handshake(serverURL: server, sessionID: session), server)
        }
        XCTAssertThrowsError(try ticket.handshake(serverURL: "https://silo.example", sessionID: "../other"))
        let unusable = [
            #"{"ticket":"abc","expires_in":30,"max_connection_seconds":600,"protocol":"silo.events.v2"}"#,
            #"{"ticket":"abc","expires_in":0,"max_connection_seconds":600,"protocol":"silo.playback-control.v2"}"#,
            #"{"ticket":"abc","expires_in":30,"max_connection_seconds":18446744074,"protocol":"silo.playback-control.v2"}"#,
            #"{"ticket":"abc","expires_in":30,"max_connection_seconds":86401,"protocol":"silo.playback-control.v2"}"#,
            #"{"ticket":"a b,c","expires_in":30,"max_connection_seconds":600,"protocol":"silo.playback-control.v2"}"#,
        ]
        for body in unusable {
            let refused = try decoder.decode(APIv2PlaybackControlTicket.self, from: Data(body.utf8))
            XCTAssertThrowsError(try refused.handshake(serverURL: "https://silo.example", sessionID: session), body) { error in
                guard case PlaybackSequencedError.invalidResponse = error else { return XCTFail("Unexpected \(error)") }
            }
        }
    }

    func testNativeEmbeddedDecisionUsesExactStreamWithoutMountingFallbackURL() throws {
        let plan = makePlan(
            container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11)
        )
        XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(plan))
        let spec = try AetherLoadSpec(
            validating: plan, sessionID: "session-v3", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/movie.mkv")
        )
        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)
        XCTAssertTrue(spec.externalSubtitleAppTrackIDs.isEmpty)
        let tracks = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan)
        XCTAssertEqual(tracks.first?.ffIndex, 11)
        XCTAssertEqual(tracks.first?.srcId, 7)
        let request = PlayerViewModel.LoadRequest(contentId: "movie", preferredFileId: nil, preferredAudioTrackIndex: nil,
                                                  preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
                                                  startFromBeginning: false)
        let intent = PlayerViewModel.protocolV3PendingTrackIntent(plan: plan, request: request)
        XCTAssertEqual(intent.embeddedSubtitleIndex, 11)
        XCTAssertNil(intent.sidecarSubtitleTrackId)
        XCTAssertNil(PlayerViewModel.protocolV3SidecarRestoreIntent(
            snapshot: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7),
            selectedSubtitleIndex: 7, subtitleMode: "render", isEmbedded: true
        ))
    }

    private static let hlsRendition = PlaybackV3HLSSubtitleRendition(
        groupId: "subs", name: "Subtitles", format: "vtt", mimeType: "text/vtt"
    )

    private func makeHLSRenditionPlan(
        delivery: String = "server_transcode_hls",
        source: String = "embedded",
        embeddedSubtitle: PlaybackV3EmbeddedSubtitle? = nil
    ) -> PlaybackV3Plan {
        makePlan(
            delivery: delivery, streamProtocol: "hls", container: "hls", selectedSubtitleIndex: 7,
            subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: source),
                                makeInventoryItem(combinedIndex: 8, source: "embedded")],
            embeddedSubtitle: embeddedSubtitle,
            hlsRendition: Self.hlsRendition
        )
    }

    func testHLSSubtitleRenditionFeatureIsAdvertisedForVideoOnly() {
        XCTAssertTrue(ApplePlaybackV3Capabilities.features.contains(PlaybackProtocolV3.hlsSubtitleRenditionsFeature))
        XCTAssertFalse(ApplePlaybackV3Capabilities.audiobookFeatures.contains(PlaybackProtocolV3.hlsSubtitleRenditionsFeature))
    }

    func testServerDecisionDecodesHLSSubtitleRendition() throws {
        let object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        var plan = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
        subtitle["hls_rendition"] = ["group_id": "subs", "name": "Subtitles", "format": "vtt", "mime_type": "text/vtt"]
        plan["subtitle"] = subtitle
        let decoded = try PlaybackV3FixtureTestSupport.v2Plan(plan)
        XCTAssertEqual(decoded.subtitle.hlsRendition, Self.hlsRendition)
        XCTAssertNil(try PlaybackV3FixtureTestSupport.v2Plan(
            try XCTUnwrap(object["playback_plan"] as? [String: Any])
        ).subtitle.hlsRendition, "plans without a rendition keep decoding as before")
    }

    /// The selected row is an inventory sidecar, but the stream carries it:
    /// nothing may mount its URL, and the row resolves to the stream's
    /// legible option instead of being cleared.
    func testHLSSubtitleRenditionPlanMountsNoSidecarAndKeepsTheRowSelectable() throws {
        let plan = makeHLSRenditionPlan()
        XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(plan))
        let spec = try AetherLoadSpec(
            validating: plan, sessionID: "session-v3", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/master.m3u8")
        )
        let rowID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)
        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)
        XCTAssertTrue(spec.externalSubtitleAppTrackIDs.isEmpty)
        XCTAssertEqual(spec.hlsSubtitleRenditions, [rowID: HLSSubtitleRenditionSlot(name: "Subtitles", index: 1)])
        XCTAssertTrue(spec.options.nativeRemoteHLS)

        let request = PlayerViewModel.LoadRequest(contentId: "movie", preferredFileId: nil, preferredAudioTrackIndex: nil,
                                                  preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: rowID,
                                                  startFromBeginning: false)
        XCTAssertEqual(PlayerViewModel.protocolV3PendingTrackIntent(plan: plan, request: request).sidecarSubtitleTrackId, rowID)

        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        controller.beginLoad(spec)
        XCTAssertTrue(controller.containsSubtitle(appTrackID: rowID),
                      "an absent row would make the view model mount the inventory sidecar")
        XCTAssertTrue(controller.isHLSSubtitleRendition(appTrackID: rowID))
        XCTAssertFalse(controller.isHLSSubtitleRendition(appTrackID: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 8)))
        // AVPlayer has not published the legible group yet.
        XCTAssertNil(controller.aetherSubtitleID(forAppID: rowID))
        controller.selectSubtitleTrack(id: rowID)
        XCTAssertNil(controller.engine.activeSubtitleTrackIndex)
        XCTAssertTrue(controller.hasPendingHLSSubtitleRenditionSelection)
        // Off while the pick waits cancels it, so the option is not selected
        // when AVPlayer publishes it.
        controller.selectSubtitleTrack(id: nil)
        XCTAssertFalse(controller.hasPendingHLSSubtitleRenditionSelection)
    }

    func testHLSRemuxSubtitleRenditionFeatureIsAdvertisedForVideoOnly() {
        XCTAssertTrue(ApplePlaybackV3Capabilities.features.contains(PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature))
        XCTAssertTrue(ApplePlaybackV3Capabilities.features.contains(PlaybackProtocolV3.hlsSubtitleRenditionsFeature),
                      "the server ignores the remux token without the one it extends")
        XCTAssertFalse(ApplePlaybackV3Capabilities.audiobookFeatures.contains(PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature))
    }

    /// A copy remux carries its selected embedded text track in the stream the
    /// way a transcode does, so nothing mounts the whole-file sidecar.
    func testHLSRemuxSubtitleRenditionPlanMountsNoSidecar() throws {
        let plan = makeHLSRenditionPlan(delivery: "server_remux_hls")
        XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(plan))
        let spec = try AetherLoadSpec(
            validating: plan, sessionID: "session-v3", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/master.m3u8")
        )
        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)
        XCTAssertTrue(spec.externalSubtitleAppTrackIDs.isEmpty)
        XCTAssertFalse(spec.declaresEmbeddedTrackExtract)
        XCTAssertEqual(spec.hlsSubtitleRenditions.keys.sorted(), [SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)])
        XCTAssertTrue(spec.options.nativeRemoteHLS)
    }

    func testHLSSubtitleRenditionRejectsContradictoryPlans() {
        for plan in [
            makeHLSRenditionPlan(source: "external"),
            makePlan(
                delivery: "server_remux_progressive", streamProtocol: "http_progressive", container: "mp4",
                selectedSubtitleIndex: 7, subtitleMode: "render",
                subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
                hlsRendition: Self.hlsRendition
            ),
        ] {
            XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(plan)) { error in
                guard case ApplePlaybackV3PlanError.invalidHLSSubtitleRendition = error else {
                    return XCTFail("Expected invalidHLSSubtitleRendition, got \(error)")
                }
            }
        }
        // A plan naming both routes is refused by whichever check runs first.
        XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(
            makeHLSRenditionPlan(embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 3))
        ))
    }

    /// Another embedded text track on a transcode goes to the server, which
    /// carries it in the stream; mounting its sidecar would extract the whole
    /// source file first.
    func testEmbeddedTextPickOnTranscodeReplansInsteadOfMountingItsSidecar() {
        let transcode = makeHLSRenditionPlan()
        let other = ProtocolV3SubtitleSelection.track("file:42:subtitle:8")
        XCTAssertFalse(other.canApplyLocally(to: transcode, isMounted: false, serverCarriesSubtitleRenditions: true))
        XCTAssertTrue(other.canApplyLocally(to: transcode, isMounted: true, serverCarriesSubtitleRenditions: true))
        XCTAssertTrue(ProtocolV3SubtitleSelection.off.canApplyLocally(to: transcode, isMounted: false, serverCarriesSubtitleRenditions: true))
        // A server that never carries renditions answers a replan with the
        // same sidecar, so the client keeps mounting it locally.
        XCTAssertTrue(other.canApplyLocally(to: transcode, isMounted: false))

        let external = makePlan(
            delivery: "server_transcode_hls", streamProtocol: "hls", container: "hls", subtitleMode: "off",
            subtitleInventory: [makeInventoryItem(combinedIndex: 0, source: "external")]
        )
        XCTAssertTrue(ProtocolV3SubtitleSelection.track("file:42:subtitle:0").canApplyLocally(to: external, isMounted: false))

        let original = makePlan(
            container: "mkv", subtitleMode: "off",
            subtitleInventory: [makeInventoryItem(combinedIndex: 8, source: "embedded")]
        )
        XCTAssertTrue(other.canApplyLocally(to: original, isMounted: false))
    }

    /// A remux replans for another embedded text track only when the attempt
    /// negotiated remux renditions; otherwise the server would answer with the
    /// same sidecar, so the client keeps mounting it locally.
    func testEmbeddedTextPickOnRemuxReplansOnlyWhenRemuxRenditionsWereNegotiated() {
        let remux = makeHLSRenditionPlan(delivery: "server_remux_hls")
        let other = ProtocolV3SubtitleSelection.track("file:42:subtitle:8")
        XCTAssertFalse(other.canApplyLocally(to: remux, isMounted: false, serverCarriesSubtitleRenditions: true,
                                             serverCarriesRemuxSubtitleRenditions: true))
        XCTAssertTrue(other.canApplyLocally(to: remux, isMounted: true, serverCarriesSubtitleRenditions: true,
                                            serverCarriesRemuxSubtitleRenditions: true))
        XCTAssertTrue(other.canApplyLocally(to: remux, isMounted: false, serverCarriesSubtitleRenditions: true))
        XCTAssertTrue(other.canApplyLocally(to: remux, isMounted: false, serverCarriesRemuxSubtitleRenditions: true))
    }

    func testInventoryRowsDecodeStreamIdentityAndFallBackToTheSidecarURL() throws {
        let object = try PlaybackV3FixtureTestSupport.v2DecisionObject(bundleClass: Self.self)
        let original = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var plan = original
        var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
        var inventory = try XCTUnwrap(subtitle["inventory"] as? [[String: Any]])
        inventory[1]["stream_index"] = 3
        inventory[1]["container_track_id"] = "4"
        inventory[1]["native_selectable"] = true
        subtitle["inventory"] = inventory
        plan["subtitle"] = subtitle
        let row = try PlaybackV3FixtureTestSupport.v2Plan(plan).subtitle.inventory[1]
        XCTAssertEqual(row.streamIndex, 3)
        XCTAssertEqual(row.containerTrackId, "4")
        XCTAssertEqual(row.nativeSelectable, true)
        XCTAssertEqual(row.embeddedStreamIndex, 3, "the published index outranks the URL's")

        // A server without the fields still names each embedded stream on its
        // sidecar URL; external, downloaded and URL-less rows name none.
        let older = try PlaybackV3FixtureTestSupport.v2Plan(original).subtitle.inventory
        XCTAssertNil(older[1].streamIndex)
        XCTAssertNil(older[1].containerTrackId)
        XCTAssertNil(older[1].nativeSelectable)
        XCTAssertEqual(older.map(\.embeddedStreamIndex), [nil, 0, 1, nil, nil])
    }

    /// Counting catalog tracks against inventory rows is the last resort: a
    /// catalog that disagrees with the server would move the pick to another
    /// stream, or to none, which mounts the whole-file server extract.
    func testEmbeddedRowsUseTheirOwnStreamIdentityBeforeCountingCatalogTracks() throws {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac", subtitleTracks: [
            makeSubtitle(index: 11, codec: "srt", external: false, path: nil),
            makeSubtitle(index: 12, codec: "srt", external: false, path: nil),
            makeSubtitle(index: 13, codec: "srt", external: false, path: nil),
        ])
        let inventory = [
            makeInventoryItem(combinedIndex: 7, source: "embedded", streamIndex: 12),
            makeInventoryItem(combinedIndex: 8, source: "embedded", urlQuery: "file_id=42&embedded_stream_index=14"),
            makeInventoryItem(combinedIndex: 9, source: "embedded"),
        ]
        let plan = makePlan(container: "mkv", subtitleInventory: inventory)
        XCTAssertEqual(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan, version: version).map(\.ffIndex),
                       [12, 14, 13])
        XCTAssertEqual(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).map(\.ffIndex), [12, 14, nil])

        XCTAssertEqual(ApplePlaybackV3PlanAdapter.ffmpegSubtitleStreamIndex(
            serverCombinedIndex: 8, in: version, inventory: inventory), 14)
        XCTAssertEqual(ApplePlaybackV3PlanAdapter.ffmpegSubtitleStreamIndex(
            serverCombinedIndex: 9, in: version, inventory: inventory), 13)
        for (stream, combined) in [(12, 7), (14, 8), (13, 9), (11, nil)] as [(Int, Int?)] {
            XCTAssertEqual(ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: stream, in: version, inventory: inventory), combined, "stream \(stream)")
        }

        // A local switch on the open file reads the row, even from a picker
        // row built without a catalog version.
        let row = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).first)
        let choice = try XCTUnwrap(ProtocolV3SubtitleSelection(track: row, plan: plan))
        XCTAssertEqual(choice.embeddedStreamIndex(for: row, in: plan), 12)
    }

    // MARK: Every embedded text track as a rendition (hls_subtitle_renditions_all_v1)

    private static let renditionsAllFixture = "hls-subtitle-renditions-all-decision_response"

    /// The server fixture's plan, edited through `edit` before decoding.
    private func renditionsAllPlan(_ edit: (inout [String: Any]) throws -> Void = { _ in }) throws -> PlaybackV3Plan {
        var plan = try XCTUnwrap(try fixtureObject(named: Self.renditionsAllFixture)["playback_plan"] as? [String: Any])
        try edit(&plan)
        return try HTTPClient.makeJSONDecoder().decode(
            PlaybackV3Plan.self, from: JSONSerialization.data(withJSONObject: plan))
    }

    /// The fixture's plan after the viewer switched to the English rendition
    /// and the server kept the stream: only the subtitle decision changes.
    private func renditionsAllSwitchedToEnglish(_ edit: (inout [String: Any]) throws -> Void = { _ in }) throws -> PlaybackV3Plan {
        try renditionsAllPlan { plan in
            plan["plan_id"] = "plan:switched"
            plan["plan_attempt_key"] = "v3:switched"
            plan["selected_tracks"] = ["audio": ["id": "file:42:audio:0", "index": 0],
                                       "subtitle": ["id": "file:42:subtitle:0", "index": 0]]
            var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
            subtitle["track_id"] = "file:42:subtitle:0"
            subtitle["hls_rendition"] = ["group_id": "subs", "name": "English", "format": "vtt",
                                         "mime_type": "text/vtt", "index": 1]
            plan["subtitle"] = subtitle
            try edit(&plan)
        }
    }

    func testRenditionsAllFeatureIsSentOnlyWhenNegotiated() {
        XCTAssertFalse(ApplePlaybackV3Capabilities.features.contains(PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature),
                       "a server that does not advertise it never sees it")
        XCTAssertFalse(ApplePlaybackV3Capabilities.audiobookFeatures.contains(PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature))
        XCTAssertEqual(ApplePlaybackV3Capabilities.startFeatures(authorizedMediaOrigins: false, subtitleRenditionsAll: false),
                       ApplePlaybackV3Capabilities.features)
        let negotiated = ApplePlaybackV3Capabilities.startFeatures(authorizedMediaOrigins: false, subtitleRenditionsAll: true)
        XCTAssertEqual(negotiated.filter { $0 != PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature },
                       ApplePlaybackV3Capabilities.features)
        XCTAssertTrue(negotiated.contains(PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature))
        // The token extends both rendition features, which every video start sends.
        XCTAssertTrue(negotiated.contains(PlaybackProtocolV3.hlsSubtitleRenditionsFeature))
        XCTAssertTrue(negotiated.contains(PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature))
    }

    /// Every listed row is a legible option of the stream; the plan's own
    /// rendition is the one it starts on, and none mounts a sidecar.
    func testServerRenditionsAllDecisionListsEveryRowAsALegibleOption() throws {
        let decision = try PlaybackV3FixtureTestSupport.decode(
            PlaybackV3DecisionResponse.self, named: Self.renditionsAllFixture, bundleClass: Self.self)
        XCTAssertTrue(decision.serverFeatures.contains(PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature))
        guard case .playable(let plan, _) = decision.validatedForApple() else {
            return XCTFail("the fixture decision must be playable")
        }
        XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(plan))
        XCTAssertEqual(plan.subtitle.hlsRendition?.index, 2)
        XCTAssertEqual(plan.subtitle.inventory.map(\.hlsRendition),
                       [PlaybackV3InventoryHLSRendition(groupId: "subs", name: "English", index: 1),
                        PlaybackV3InventoryHLSRendition(groupId: "subs", name: "Español", index: 2)])
        XCTAssertEqual(plan.subtitle.inventory.map(\.containerTrackId), ["4", "5"])

        let english = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 0)
        let spanish = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 1)
        let spec = try AetherLoadSpec(
            validating: plan, sessionID: "session-v3", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/master.m3u8")
        )
        XCTAssertEqual(spec.hlsSubtitleRenditions, [english: HLSSubtitleRenditionSlot(name: "English", index: 1),
                                                    spanish: HLSSubtitleRenditionSlot(name: "Español", index: 2)])
        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)

        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        controller.beginLoad(spec)
        for row in [english, spanish] {
            XCTAssertTrue(controller.isHLSSubtitleRendition(appTrackID: row))
            XCTAssertTrue(controller.containsSubtitle(appTrackID: row), "a listed row never mounts its sidecar")
        }
        controller.selectSubtitleTrack(id: english)
        XCTAssertTrue(controller.hasPendingHLSSubtitleRenditionSelection)
        controller.selectSubtitleTrack(id: nil)
        XCTAssertFalse(controller.hasPendingHLSSubtitleRenditionSelection)

        // The v2 surface spells the file ids as opaque strings.
        var object = try fixtureObject(named: Self.renditionsAllFixture)
        var v2Plan = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var source = try XCTUnwrap(v2Plan["source"] as? [String: Any])
        source["media_file_id"] = "42"
        v2Plan["source"] = source
        v2Plan["requested_media_file_id"] = "42"
        v2Plan["effective_media_file_id"] = "42"
        object["playback_plan"] = v2Plan
        XCTAssertEqual(try PlaybackV3FixtureTestSupport.v2Plan(v2Plan).subtitle.inventory.map(\.hlsRendition?.index), [1, 2])
    }

    func testRenditionDecisionMustAgreeWithItsRow() throws {
        let plan = try renditionsAllPlan { plan in
            var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
            subtitle["hls_rendition"] = ["group_id": "subs", "name": "English", "format": "vtt",
                                         "mime_type": "text/vtt", "index": 1]
            plan["subtitle"] = subtitle
        }
        XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(plan)) { error in
            guard case ApplePlaybackV3PlanError.invalidHLSSubtitleRendition = error else {
                return XCTFail("Expected invalidHLSSubtitleRendition, got \(error)")
            }
        }
        // A decision that omits the index names its row by NAME alone.
        XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(try renditionsAllPlan { plan in
            var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
            subtitle["hls_rendition"] = ["group_id": "subs", "name": "Español", "format": "vtt", "mime_type": "text/vtt"]
            plan["subtitle"] = subtitle
        }))
    }

    private func renditionsAllController() throws -> AetherPlaybackController {
        let spec = try AetherLoadSpec(
            validating: try renditionsAllPlan(), sessionID: "session-v3", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/master.m3u8")
        )
        let controller = try AetherPlaybackController()
        controller.beginLoad(spec)
        return controller
    }

    /// The rendition deselect turns automatic media selection off on Aether's
    /// native player, which later streams reuse, so the player's own value
    /// comes back with the release.
    func testAutomaticMediaSelectionComesBackWhenTheRenditionStreamGoes() {
        let player = AVPlayer()
        var hold = AetherPlaybackController.AutomaticMediaSelectionHold()
        hold.suspend(on: player)
        hold.suspend(on: player)
        XCTAssertFalse(player.appliesMediaSelectionCriteriaAutomatically)
        hold.release()
        XCTAssertTrue(player.appliesMediaSelectionCriteriaAutomatically,
                      "a second deselect on the same player keeps the value from before the first")
        hold.release()
        XCTAssertTrue(player.appliesMediaSelectionCriteriaAutomatically, "a second release changes nothing")

        let next = AVPlayer()
        next.appliesMediaSelectionCriteriaAutomatically = false
        hold.suspend(on: player)
        hold.suspend(on: next)
        XCTAssertTrue(player.appliesMediaSelectionCriteriaAutomatically, "moving to another player releases the first")
        hold.release()
        XCTAssertFalse(next.appliesMediaSelectionCriteriaAutomatically, "a player that had it off keeps it off")
    }

    /// Off on a stream whose renditions are all AUTOSELECT=YES is held, so the
    /// controller keeps AVPlayer from showing one by itself; a pick ends it.
    func testRenditionStreamHoldsOffUntilATrackIsPicked() throws {
        let controller = try renditionsAllController()
        defer { controller.stop() }
        XCTAssertTrue(controller.hasHLSSubtitleRenditions)
        controller.selectSubtitleTrack(id: nil)
        XCTAssertTrue(controller.holdsHLSSubtitleRenditionsOff)
        controller.selectSubtitleTrack(id: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 1))
        XCTAssertFalse(controller.holdsHLSSubtitleRenditionsOff)
    }

    /// A listed row other than the one showing can be the secondary subtitle,
    /// from its inventory sidecar, without becoming that row's primary route.
    func testRenditionRowsOtherThanTheShowingOnePlayAsSecondarySidecars() throws {
        let controller = try renditionsAllController()
        defer { controller.stop() }
        let english = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 0)
        let spanish = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 1)
        controller.selectSubtitleTrack(id: spanish)
        XCTAssertTrue(controller.isShowingHLSSubtitleRendition(appTrackID: spanish), "the pick waits for its option")
        XCTAssertFalse(controller.isShowingHLSSubtitleRendition(appTrackID: english))

        controller.registerHLSRenditionSecondarySidecar(
            ExternalSubtitleTrack(url: URL(string: "https://example.test/stream/s/subtitles/0.vtt")!, language: "en"),
            appTrackID: english
        )
        XCTAssertNil(controller.aetherSubtitleID(forAppID: english),
                     "the row's primary route stays its rendition, not the sidecar")
        let sidecar = try XCTUnwrap(controller.engine.subtitleTracks.first { $0.isExternal }?.id)
        XCTAssertEqual(controller.appSubtitleID(forAetherID: sidecar), english)
        // The sidecar's cues are on the movie timeline, unlike the rendition.
        XCTAssertTrue(controller.subtitleUsesMovieTimeline(appTrackID: english, slot: .secondary))
        XCTAssertFalse(controller.subtitleUsesMovieTimeline(appTrackID: english, slot: .primary))
    }

    /// A row selects the option carrying its playlist NAME; the 1-based index
    /// answers until the names are read, or when the item exposes none.
    func testRenditionRowsResolveToLegibleOptionsByNameThenIndex() {
        let english: Int64 = 10, spanish: Int64 = 11
        let slots = [english: HLSSubtitleRenditionSlot(name: "English", index: 1),
                     spanish: HLSSubtitleRenditionSlot(name: "Español", index: 2)]
        let options = [200_000, 200_001]
        let resolve = { (names: [String?]?) in
            AetherPlaybackController.hlsSubtitleRenditionEngineIDs(
                slots: slots, playlistNames: names, legibleOptionTrackIDs: options)
        }
        XCTAssertEqual(resolve(nil), [english: 200_000, spanish: 200_001])
        XCTAssertEqual(resolve(["Español", "English"]), [english: 200_001, spanish: 200_000],
                       "AVFoundation may list options in another order")
        XCTAssertEqual(resolve([nil, nil]), [english: 200_000, spanish: 200_001])
        XCTAssertEqual(resolve(["English"]), [english: 200_000, spanish: 200_001],
                       "names that cannot be lined up with the options are ignored")
        XCTAssertEqual(resolve(["Español", nil]), [spanish: 200_000],
                       "an index fallback never takes an option another row matched by NAME")
        XCTAssertEqual(AetherPlaybackController.hlsSubtitleRenditionEngineIDs(
            slots: slots, playlistNames: nil, legibleOptionTrackIDs: [200_000]), [english: 200_000],
            "a row past the published options stays unresolved")
        XCTAssertEqual(AetherPlaybackController.hlsSubtitleRenditionEngineIDs(
            slots: [english: .init(name: "English", index: 1), spanish: .init(name: "English", index: 1)],
            playlistNames: ["English", "English (2)"], legibleOptionTrackIDs: options).count, 1,
            "two rows never share one option")
        XCTAssertEqual(AetherPlaybackController.legibleOptionTrackIDs(in: [
            TrackInfo(id: 200_001, name: "Spanish", codec: "webvtt", language: "es", isDefault: false,
                      isNativelyRenderedSubtitle: true),
            TrackInfo(id: 100_000, name: "Sidecar", codec: "srt", language: nil, isDefault: false, isExternal: true),
            TrackInfo(id: 200_000, name: "English", codec: "webvtt", language: "en", isDefault: false,
                      isNativelyRenderedSubtitle: true),
        ]), [200_000, 200_001])
    }

    /// The server keeps the stream for a switch among its renditions: same
    /// session, stream, timeline origin, expiry, media, audio and renditions.
    func testSameTransportPlanIsRecognizedOnlyWhenTheStreamIsKept() throws {
        let prior = try renditionsAllPlan()
        let sessionId = "11111111-1111-4111-8111-111111111111"
        let next = try renditionsAllSwitchedToEnglish()
        XCTAssertTrue(ApplePlaybackV3PlanAdapter.keepsHLSTransport(
            prior: prior, priorSessionId: sessionId, next: next, nextSessionId: sessionId))
        XCTAssertEqual(ApplePlaybackV3PlanAdapter.sameTransportSubtitleSelection(in: next), .track("file:42:subtitle:0"))
        XCTAssertFalse(ApplePlaybackV3PlanAdapter.keepsHLSTransport(
            prior: prior, priorSessionId: "another-session", next: next, nextSessionId: sessionId))

        let changes: [(String, (inout [String: Any]) throws -> Void)] = [
            ("a new transport has a new expiry", { $0["expires_at"] = "2030-01-01T00:05:00Z" }),
            ("another stream", { plan in
                var stream = try XCTUnwrap(plan["stream"] as? [String: Any])
                stream["url"] = "/playback/transcode/22222222-2222-4222-8222-222222222222/master.m3u8"
                plan["stream"] = stream
            }),
            ("a restarted generation", { plan in
                var timeline = try XCTUnwrap(plan["timeline"] as? [String: Any])
                timeline["stream_origin_seconds"] = 600
                plan["timeline"] = timeline
            }),
            ("another rendition set", { plan in
                var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
                var inventory = try XCTUnwrap(subtitle["inventory"] as? [[String: Any]])
                inventory[1]["hls_rendition"] = nil
                subtitle["inventory"] = inventory
                plan["subtitle"] = subtitle
            }),
        ]
        for (reason, change) in changes {
            XCTAssertFalse(ApplePlaybackV3PlanAdapter.keepsHLSTransport(
                prior: prior, priorSessionId: sessionId,
                next: try renditionsAllSwitchedToEnglish(change), nextSessionId: sessionId), reason)
        }

        // Off is applied on the stream too; a sidecar answer needs a load.
        let off = try renditionsAllPlan { plan in
            plan["selected_tracks"] = ["audio": ["id": "file:42:audio:0", "index": 0]]
            var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
            subtitle["mode"] = "off"
            subtitle["track_id"] = nil
            subtitle["hls_rendition"] = nil
            plan["subtitle"] = subtitle
        }
        XCTAssertTrue(ApplePlaybackV3PlanAdapter.keepsHLSTransport(
            prior: prior, priorSessionId: sessionId, next: off, nextSessionId: sessionId))
        XCTAssertEqual(ApplePlaybackV3PlanAdapter.sameTransportSubtitleSelection(in: off), .off)
        let sidecar = try renditionsAllPlan { plan in
            var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
            subtitle["hls_rendition"] = nil
            subtitle["artifact"] = ["url": "/stream/s/subtitles/1.vtt", "format": "vtt",
                                    "mime_type": "text/vtt", "timing_origin_seconds": 0]
            plan["subtitle"] = subtitle
        }
        XCTAssertNil(ApplePlaybackV3PlanAdapter.sameTransportSubtitleSelection(in: sidecar))
    }

    /// A local switch among the stream's renditions, or to Off, is reported;
    /// one that changes nothing, or a plan without listed rows, is not.
    func testOnlySwitchesAmongStreamRenditionsAreReported() throws {
        let plan = try renditionsAllPlan()
        XCTAssertTrue(ProtocolV3SubtitleSelection.track("file:42:subtitle:0").switchesAmongStreamRenditions(of: plan))
        XCTAssertFalse(ProtocolV3SubtitleSelection.track("file:42:subtitle:1").switchesAmongStreamRenditions(of: plan))
        XCTAssertTrue(ProtocolV3SubtitleSelection.off.switchesAmongStreamRenditions(of: plan))

        let off = try renditionsAllPlan { plan in
            plan["selected_tracks"] = ["audio": ["id": "file:42:audio:0", "index": 0]]
            var subtitle = try XCTUnwrap(plan["subtitle"] as? [String: Any])
            subtitle["mode"] = "off"
            subtitle["track_id"] = nil
            subtitle["hls_rendition"] = nil
            plan["subtitle"] = subtitle
        }
        XCTAssertFalse(ProtocolV3SubtitleSelection.off.switchesAmongStreamRenditions(of: off))
        XCTAssertTrue(ProtocolV3SubtitleSelection.track("file:42:subtitle:1").switchesAmongStreamRenditions(of: off))
        XCTAssertFalse(ProtocolV3SubtitleSelection.track("file:42:subtitle:0")
            .switchesAmongStreamRenditions(of: makeHLSRenditionPlan()), "a single rendition is not a set to switch in")

        // A pick made while a report is out is queued whether or not it
        // differs from the plan that report started from.
        XCTAssertTrue(ProtocolV3SubtitleSelection.track("file:42:subtitle:1").isStreamRenditionChoice(in: plan))
        XCTAssertTrue(ProtocolV3SubtitleSelection.off.isStreamRenditionChoice(in: off))
        XCTAssertFalse(ProtocolV3SubtitleSelection.off.isStreamRenditionChoice(in: makeHLSRenditionPlan()))
    }

    /// A subtitle pick made while a report is out, local or live AI, is newer
    /// than a subtitle change queued behind that report. A queued audio
    /// change still runs.
    func testASubtitlePickDropsOnlyAQueuedSubtitleChange() {
        typealias Change = PlayerViewModel.QueuedProtocolV3TrackChange
        let after = PlayerViewModel.queuedTrackChangeAfterSubtitlePick
        XCTAssertNil(after(Change(classification: "subtitle_track_changed", message: "",
                                  target: .subtitle(trackId: 7, combinedIndex: 3))))
        XCTAssertNil(after(Change(classification: "subtitle_track_changed", message: "",
                                  target: .subtitle(trackId: nil, combinedIndex: nil))),
                     "a queued Off is a subtitle change too")
        var joined = PlayerViewModel.ReplannedSubtitlePick(
            generation: 1,
            rollback: .init(selectedSubtitleId: 1, selectedSecondarySubtitleId: nil, pendingSubtitleFfIndex: nil,
                            pendingSidecarSubtitleTrackId: nil, pendingServerRenderedSubtitleTrackId: nil,
                            hasExplicitSubtitleChoice: true, subtitlePickedDuringPlayback: true),
            preference: nil)
        joined.audioPick = .audio(trackId: 2, selectionIndex: 1)
        let kept = after(Change(classification: "subtitle_track_changed", message: "",
                                target: .subtitle(trackId: 7, combinedIndex: 3), subtitlePick: joined))
        XCTAssertEqual(kept?.classification, "audio_track_changed",
                       "an audio pick that joined the dropped subtitle change still runs")
        XCTAssertNil(kept?.subtitlePick)
        guard case .audio(let trackId, _)? = kept?.target else { return XCTFail("expected the joined audio pick") }
        XCTAssertEqual(trackId, 2)
        XCTAssertEqual(after(Change(classification: "audio_track_changed", message: "",
                                    target: .audio(trackId: 2, selectionIndex: 1)))?.classification,
                       "audio_track_changed")
        XCTAssertNil(after(nil))
    }

    /// Subtitle picks queued behind a replan go back, if refused, to what
    /// the server is actually playing, and save the preference of that pick.
    func testARefusedQueuedSubtitlePickGoesBackToWhatThePlanPlays() {
        typealias Change = PlayerViewModel.QueuedProtocolV3TrackChange
        typealias Pick = PlayerViewModel.ReplannedSubtitlePick
        func rollback(_ id: Int64?) -> PlayerViewModel.SubtitleSelectionRollback {
            .init(selectedSubtitleId: id, selectedSecondarySubtitleId: nil, pendingSubtitleFfIndex: nil,
                  pendingSidecarSubtitleTrackId: nil, pendingServerRenderedSubtitleTrackId: nil,
                  hasExplicitSubtitleChoice: true, subtitlePickedDuringPlayback: true)
        }
        func write(_ key: String) -> PlayerViewModel.SubtitlePreferenceWrite {
            .init(prefKey: key, request: TrackSelectionPersistence.subtitleOffRequest())
        }
        // The viewer was on track 1, then picked A (2) and B (3) while A's
        // replan was out.
        let a = Pick(generation: 1, rollback: rollback(1), preference: write("a"))
        let b = Pick(generation: 2, rollback: rollback(2), preference: write("b"))

        // A adopted: B's refusal goes back to A and saves A.
        let afterAdopted = PlayerViewModel.queuedSubtitlePick(b, after: a, adopted: true)
        XCTAssertEqual(afterAdopted.rollback.selectedSubtitleId, 2)
        XCTAssertEqual(afterAdopted.rollbackPreference?.prefKey, "a")

        // A refused: B's refusal goes back to track 1, which still plays.
        let afterRefused = PlayerViewModel.queuedSubtitlePick(b, after: a, adopted: false)
        XCTAssertEqual(afterRefused.rollback.selectedSubtitleId, 1)
        XCTAssertNil(afterRefused.rollbackPreference)

        // B queued, then replaced by C before it ran: C goes back to what B
        // would have.
        let queuedB = Change(classification: "subtitle_track_changed", message: "",
                             target: .subtitle(trackId: 3, combinedIndex: 3), subtitlePick: afterAdopted)
        let c = PlayerViewModel.subtitlePick(
            Pick(generation: 3, rollback: rollback(3), preference: write("c")), queuedOver: queuedB)
        XCTAssertEqual(c.rollback.selectedSubtitleId, 2)
        XCTAssertEqual(c.rollbackPreference?.prefKey, "a")

        // A subtitle pick that replaced a queued audio pick carries it, so a
        // refusal still asks for that audio.
        let queuedAudio = Change(classification: "audio_track_changed", message: "",
                                 target: .audio(trackId: 9, selectionIndex: 1))
        let overAudio = PlayerViewModel.subtitlePick(b, queuedOver: queuedAudio)
        guard case .audio(let trackId, let selectionIndex)? = overAudio.audioPick else {
            return XCTFail("the replaced audio pick was dropped")
        }
        XCTAssertEqual(trackId, 9)
        XCTAssertEqual(selectionIndex, 1)
        XCTAssertEqual(overAudio.rollback.selectedSubtitleId, 2)

        // An audio pick after a queued subtitle pick joins it instead of
        // dropping it.
        let joined = PlayerViewModel.subtitleChange(queuedB, joinedBy: .audio(trackId: 9, selectionIndex: 1))
        XCTAssertEqual(joined?.classification, "subtitle_track_changed")
        XCTAssertEqual(joined?.subtitlePick?.rollbackPreference?.prefKey, "a")
        guard case .audio(let joinedTrackId, _)? = joined?.subtitlePick?.audioPick else {
            return XCTFail("the audio pick didn't join the queued subtitle pick")
        }
        XCTAssertEqual(joinedTrackId, 9)
        XCTAssertNil(PlayerViewModel.subtitleChange(queuedAudio, joinedBy: .audio(trackId: 4, selectionIndex: 0)))
        XCTAssertNil(PlayerViewModel.subtitleChange(nil, joinedBy: .audio(trackId: 4, selectionIndex: 0)))
    }

    func testNativePickerIdentityRemainsResolvableForSecondaryAfterPrimaryClears() throws {
        let nativePlan = makePlan(
            container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11)
        )
        let spec = try AetherLoadSpec(
            validating: nativePlan, sessionID: "session-v3", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/movie.mkv")
        )
        let row = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: nativePlan).first)
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        controller.beginLoad(spec)
        // AI-live primary selection clears only Aether's primary slot. The
        // native picker identity must remain usable by the secondary slot.
        controller.selectSubtitleTrack(id: nil)
        XCTAssertTrue(controller.containsSubtitle(appTrackID: row.trackId))
        XCTAssertEqual(controller.aetherSubtitleID(forAppID: row.trackId), 11)
        XCTAssertEqual(controller.appSubtitleID(forAetherID: 11), row.trackId)
        XCTAssertFalse(controller.subtitleUsesMovieTimeline(appTrackID: row.trackId, slot: .secondary))
        XCTAssertTrue(spec.options.externalSubtitles.isEmpty)
        XCTAssertTrue(spec.externalSubtitleAppTrackIDs.isEmpty)

        // The next load replaces native identity, including when the same
        // combined ordinal now resolves to a different container stream.
        let replacement = makePlan(
            container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 12)
        )
        controller.beginLoad(try AetherLoadSpec(
            validating: replacement, sessionID: "session-next", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/movie.mkv")
        ))
        XCTAssertEqual(controller.aetherSubtitleID(forAppID: row.trackId), 12)
        XCTAssertEqual(controller.appSubtitleID(forAetherID: 11), 11)

        controller.beginLoad(try AetherLoadSpec(
            validating: makePlan(), sessionID: "session-off", matchContentEnabled: false,
            sourceURLOverride: URL(string: "https://example.test/movie.mkv")
        ))
        XCTAssertFalse(controller.containsSubtitle(appTrackID: row.trackId))
        XCTAssertNil(controller.aetherSubtitleID(forAppID: row.trackId))
    }

    func testNativeResumeIdentityDoesNotOverrideLaterLocalSelection() {
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11))
        XCTAssertEqual(PlayerViewModel.selectedEmbeddedSubtitleIndexForResume(plan: plan,
            selectedTrackID: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)), 11)
        XCTAssertNil(PlayerViewModel.selectedEmbeddedSubtitleIndexForResume(plan: plan,
            selectedTrackID: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 8)))
        XCTAssertNil(PlayerViewModel.selectedEmbeddedSubtitleIndexForResume(plan: plan, selectedTrackID: nil))
        let off = makePlan(container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "off",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11))
        XCTAssertNil(PlayerViewModel.selectedEmbeddedSubtitleIndexForResume(plan: off,
            selectedTrackID: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7)))
    }

    func testAppleTVHDRequestsBurnInForEmbeddedPGSOnPackagedVideoEvenWithAnInventoryURL() {
        let pgs = makeInventoryItem(combinedIndex: 2, source: "embedded", codec: "hdmv_pgs_subtitle", streamIndex: 5)
        let selection = ProtocolV3SubtitleSelection.track(pgs.trackId)
        for delivery in ["server_remux_progressive", "server_remux_hls", "server_transcode_hls"] {
            let plan = makePlan(delivery: delivery, subtitleInventory: [pgs])
            XCTAssertFalse(selection.canApplyLocally(to: plan, isMounted: false, isAppleTVHD: true), delivery)
            XCTAssertFalse(selection.canApplyLocally(to: plan, isMounted: true, isAppleTVHD: true), delivery)
            XCTAssertTrue(selection.canApplyLocally(to: plan, isMounted: true, isAppleTVHD: false), delivery)
            XCTAssertEqual(selection.replanIndex(in: plan), 2)
        }
        let original = makePlan(delivery: "original_http", container: "mkv", subtitleInventory: [pgs])
        XCTAssertTrue(selection.canApplyLocally(to: original, isMounted: true, isAppleTVHD: true))
    }

    func testSubtitleSwitchCanUseSidecarWithoutReplacingAnyVideoDelivery() throws {
        for delivery in ["original_http", "server_remux_progressive", "server_remux_hls", "server_transcode_hls"] {
            let plan = makePlan(delivery: delivery, selectedSubtitleIndex: 0, subtitleMode: "render",
                subtitleInventory: [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                                    makeInventoryItem(combinedIndex: 3, source: "external")])
            let row = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).last)
            let selection = try XCTUnwrap(ProtocolV3SubtitleSelection(track: row, plan: plan))
            XCTAssertTrue(selection.canApplyLocally(to: plan, isMounted: false), delivery)
            XCTAssertEqual(selection.appTrackID(in: plan), row.trackId)
            XCTAssertTrue(ProtocolV3SubtitleSelection.off.canApplyLocally(to: plan, isMounted: false))
        }
    }

    func testSubtitleSwitchRequiresNewVideoWhenCurrentSubtitlesAreBurnedIn() throws {
        let plan = makePlan(selectedSubtitleIndex: 0, subtitleMode: "burn_in",
            subtitleInventory: [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                                makeInventoryItem(combinedIndex: 3, source: "external")])
        let row = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).last)
        let selection = try XCTUnwrap(ProtocolV3SubtitleSelection(track: row, plan: plan))
        XCTAssertFalse(selection.canApplyLocally(to: plan, isMounted: true))
        XCTAssertFalse(ProtocolV3SubtitleSelection.off.canApplyLocally(to: plan, isMounted: false))
    }

    func testSubtitleWithoutSidecarRequiresMountedNativeTrackOrServerReplan() throws {
        let plan = makePlan(subtitleInventory: [
            makeInventoryItem(combinedIndex: 3, source: "embedded", delivery: "burn_in_only")
        ])
        let row = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).first)
        let selection = try XCTUnwrap(ProtocolV3SubtitleSelection(track: row, plan: plan))
        XCTAssertFalse(selection.canApplyLocally(to: plan, isMounted: false))
        XCTAssertTrue(selection.canApplyLocally(to: plan, isMounted: true))
    }

    func testLocalSubtitleChoiceSurvivesInventoryAndReanchorPlanPublication() throws {
        let inventory = [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                         makeInventoryItem(combinedIndex: 3, source: "external")]
        let plan = makePlan(selectedSubtitleIndex: 0, subtitleMode: "render", subtitleInventory: inventory)
        let target = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).last)
        let selection = try XCTUnwrap(ProtocolV3SubtitleSelection(track: target, plan: plan))
        // A seek reanchor retains the server's prior selection. The renderer
        // and picker must keep the newer choice, including explicit Off.
        let reanchored = makePlan(delivery: "server_transcode_hls", selectedSubtitleIndex: 0,
            subtitleMode: "render", subtitleInventory: inventory)
        for published in [plan, reanchored, reanchored] {
            let rows = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: published, localSelection: selection)
            XCTAssertEqual(rows.filter(\.isSelected).map(\.trackId), [target.trackId])
            XCTAssertFalse(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: published, localSelection: .off)
                .contains(where: \.isSelected))
        }
    }

    func testLocalSelectionDoesNotAssignPreviousNativeStreamToNewSubtitle() throws {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac", subtitleTracks: [
            makeSubtitle(index: 11, codec: "srt", external: false, path: nil),
            makeSubtitle(index: 12, codec: "srt", external: false, path: nil)
        ])
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 0, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                                makeInventoryItem(combinedIndex: 1, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11))
        let rows = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan, version: version,
            localSelection: .track("file:42:subtitle:1"))
        XCTAssertEqual(rows.first?.ffIndex, 11)
        XCTAssertEqual(rows.last?.ffIndex, 12)
        XCTAssertTrue(rows.last?.isSelected == true)
    }

    /// Subtitle mode Off with "show forced subtitles" starts on the forced
    /// track in the audio language, as web and Android do. An explicit Off
    /// carried by the request still starts with no subtitle.
    func testInitialIntentForModeOffKeepsTheForcedTrackForTheAudioLanguage() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac", subtitleTracks: [
            makeSubtitle(index: 11, codec: "srt", external: false, path: nil),
            makeSubtitle(index: 12, codec: "srt", external: false, path: nil, forced: true),
            makeSubtitle(index: 13, codec: "srt", external: false, path: nil, forced: true, language: "ja"),
        ])
        func intent(showForced: Bool, audio: String?, explicitCombinedIndex: Int? = nil) -> Int? {
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: nil, explicitCombinedIndex: explicitCombinedIndex,
                preferredLanguage: "en", mode: .off, showForced: showForced,
                trackSignature: nil, currentAudioLanguage: audio
            ).ffmpegStreamIndex
        }
        XCTAssertEqual(intent(showForced: true, audio: "eng"), 12)
        XCTAssertEqual(intent(showForced: true, audio: "ja"), 13)
        XCTAssertNil(intent(showForced: false, audio: "en"))
        XCTAssertNil(intent(showForced: true, audio: "fr"), "no forced track in the audio language")
        XCTAssertNil(intent(showForced: true, audio: nil))
        XCTAssertNil(intent(showForced: true, audio: "en", explicitCombinedIndex: -1), "an explicit Off stays off")
    }

    /// A detail page passes the catalog's selection index. For a sidecar the
    /// catalog numbers it after the file's streams, so the start must send the
    /// sidecar's combined ordinal (externals first) rather than look for a
    /// stream with that number and start with subtitles off (#910).
    func testInitialIntentMapsAnExplicitSidecarPickToItsCombinedIndex() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac", subtitleTracks: [
            makeSubtitle(index: 2, codec: "subrip", external: false, path: nil),
            makeSubtitle(index: 3, codec: "subrip", external: false, path: nil),
            makeSubtitle(index: 4, codec: "srt", external: true, path: "Show.S01E01.pl.srt", language: "pl"),
            makeSubtitle(index: 5, codec: "srt", external: true, path: "Show.S01E01.en.srt"),
        ])
        func intent(_ explicit: Int) -> PlaybackSessionBridge.InitialProtocolV3SubtitleIntent {
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: explicit, explicitCombinedIndex: nil,
                preferredLanguage: "en", mode: .always, showForced: false,
                trackSignature: nil, currentAudioLanguage: "en"
            )
        }
        XCTAssertEqual(intent(5).combinedIndex, 1)
        XCTAssertNil(intent(5).ffmpegStreamIndex, "a sidecar is not a stream in the file")
        XCTAssertEqual(intent(4).combinedIndex, 0)
        XCTAssertEqual(intent(3).combinedIndex, 3, "an embedded pick still maps after the two sidecars")
        XCTAssertEqual(intent(3).ffmpegStreamIndex, 3)
    }

    /// The next-episode fixture: video at stream 0, English audio at stream 1
    /// (ordinal 0), and English full, Spanish and English forced subtitles.
    /// The effective audio index is an ordinal, so the start must read the
    /// audio language from ordinal 0, not from a track whose stream index is
    /// 0. Auto with the audio already in the subtitle language then starts on
    /// the forced track, as a fresh start and the post-load pass do.
    func testAutoStartUsesTheAudioOrdinalToKeepForcedOnlyForMatchingAudio() {
        let version = makeVersion(
            container: "mkv", videoCodec: "h264", audioCodec: "aac",
            audioTracks: [makeAudio(index: 1, codec: "aac", isDefault: true, language: "eng")],
            subtitleTracks: [
                makeSubtitle(index: 2, codec: "srt", external: false, path: nil, language: "eng"),
                makeSubtitle(index: 3, codec: "srt", external: false, path: nil, language: "spa"),
                makeSubtitle(index: 4, codec: "srt", external: false, path: nil, forced: true, language: "eng"),
            ],
            effectiveAudioTrackIndex: 0
        )
        XCTAssertEqual(PlaybackSessionBridge.startAudioLanguage(version: version, audioOrdinal: 0), "eng")
        XCTAssertEqual(PlaybackSessionBridge.startAudioLanguage(version: version, audioOrdinal: nil), "eng")
        XCTAssertNil(PlaybackSessionBridge.startAudioLanguage(version: version, audioOrdinal: 5))

        let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: version, explicitFFmpegIndex: nil, explicitCombinedIndex: nil,
            preferredLanguage: "en", mode: .auto, showForced: true, trackSignature: nil,
            currentAudioLanguage: PlaybackSessionBridge.startAudioLanguage(
                version: version, audioOrdinal: version.effectiveAudioTrackIndex
            )
        )
        XCTAssertEqual(intent.ffmpegStreamIndex, 4)
    }

    func testStartAudioTrackIndexOmitsAutomaticServerSelection() {
        XCTAssertNil(PlaybackSessionBridge.startAudioTrackIndex(explicitAudioTrackIndex: nil))
        XCTAssertNil(PlaybackSessionBridge.startAudioTrackIndex(explicitAudioTrackIndex: nil, unsettledAudioTrackIndex: nil))
        XCTAssertEqual(PlaybackSessionBridge.startAudioTrackIndex(explicitAudioTrackIndex: nil, unsettledAudioTrackIndex: 1), 1)
        XCTAssertEqual(PlaybackSessionBridge.startAudioTrackIndex(explicitAudioTrackIndex: 2, unsettledAudioTrackIndex: 1), 2)
    }

    func testStartAudioLanguageFallsBackToTheServersEffectiveLanguage() {
        let unlabelled = makeVersion(
            container: "mkv", videoCodec: "h264", audioCodec: "aac",
            effectiveAudioTrackIndex: 0, effectiveAudioLanguage: "ja"
        )
        XCTAssertEqual(PlaybackSessionBridge.startAudioLanguage(version: unlabelled, audioOrdinal: 0), "ja")
        XCTAssertEqual(PlaybackSessionBridge.startAudioLanguage(version: unlabelled, audioOrdinal: nil), "ja")
        XCTAssertNil(PlaybackSessionBridge.startAudioLanguage(version: nil, audioOrdinal: 0))

        // The track is listed but carries no language: the server's language
        // for that same track stands in, and not for a different one.
        let blankTrack = makeVersion(
            container: "mkv", videoCodec: "h264", audioCodec: "aac",
            audioTracks: [
                makeAudio(index: 1, codec: "aac", isDefault: true, language: " "),
                makeAudio(index: 2, codec: "aac", isDefault: false, language: ""),
            ],
            effectiveAudioTrackIndex: 0, effectiveAudioLanguage: "ja"
        )
        XCTAssertEqual(PlaybackSessionBridge.startAudioLanguage(version: blankTrack, audioOrdinal: 0), "ja")
        XCTAssertNil(PlaybackSessionBridge.startAudioLanguage(version: blankTrack, audioOrdinal: 1))
    }

    func testLocalSelectionCannotSelectReusedOrdinalFromAnotherFile() {
        let selection = ProtocolV3SubtitleSelection.track("file:other:subtitle:3")
        let plan = makePlan(subtitleInventory: [makeInventoryItem(combinedIndex: 3, source: "external")])
        XCTAssertNil(selection.appTrackID(in: plan))
        XCTAssertFalse(selection.canApplyLocally(to: plan, isMounted: true))
    }

    func testLocalEmbeddedSwitchUsesFFmpegIndexOnlyForSupportedOriginalFile() throws {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac", subtitleTracks: [
            makeSubtitle(index: 11, codec: "srt", external: false, path: nil),
            makeSubtitle(index: 12, codec: "srt", external: false, path: nil)
        ])
        let inventory = [makeInventoryItem(combinedIndex: 7, source: "embedded"),
                         makeInventoryItem(combinedIndex: 8, source: "embedded")]
        for delivery in ["original_http", "server_remux_progressive", "server_remux_hls", "server_transcode_hls"] {
            let plan = makePlan(delivery: delivery, container: "mkv", subtitleInventory: inventory)
            let track = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan, version: version).last)
            let choice = try XCTUnwrap(ProtocolV3SubtitleSelection(track: track, plan: plan))
            XCTAssertEqual(choice.embeddedStreamIndex(for: track, in: plan), delivery == "original_http" ? 12 : nil)
            let unknownStream = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan).last)
            XCTAssertNil(choice.embeddedStreamIndex(for: unknownStream, in: plan))
        }
        for (container, source, mode) in [("mp4", "embedded", "off"), ("mkv", "external", "off"),
                                           ("mkv", "embedded", "burn_in")] {
            let plan = makePlan(container: container, subtitleMode: mode,
                subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: source)])
            let track = try XCTUnwrap(ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan, version: version).first)
            let choice = try XCTUnwrap(ProtocolV3SubtitleSelection(track: track, plan: plan))
            XCTAssertNil(choice.embeddedStreamIndex(for: track, in: plan))
        }
    }

    func testRetryUsesLocalSubtitleChoiceAfterTransientStateIsLost() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 0, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                                makeInventoryItem(combinedIndex: 3, source: "external")])
        let original = PlayerViewModel.LoadRequest(
            libraryId: 9, contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: 1,
            preferredSubtitleTrackIndex: 11, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false, preferredProtocolV3SubtitleIndex: 0,
            preferredQualityOverride: "1080p"
        )
        for selection in [ProtocolV3SubtitleSelection.off, .track("file:42:subtitle:3")] {
            let retry = original.adoptingLocalProtocolV3SubtitleSelection(selection, plan: plan)
            XCTAssertEqual(retry.libraryId, 9)
            XCTAssertEqual(retry.preferredAudioTrackIndex, 1)
            XCTAssertEqual(retry.preferredQualityOverride, "1080p")
            XCTAssertEqual(retry.preferredProtocolV3SubtitleIndex, selection == .off ? -1 : 3)
            let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: retry.preferredSubtitleTrackIndex,
                explicitCombinedIndex: retry.preferredProtocolV3SubtitleIndex,
                preferredLanguage: "en", mode: .always, showForced: true,
                trackSignature: nil, currentAudioLanguage: "en"
            )
            XCTAssertEqual(intent.combinedIndex, selection == .off ? nil : 3)
            XCTAssertNil(intent.ffmpegStreamIndex)
        }
    }

    func testFailedSeekCandidatesKeepLocalRetryIntentBeforeCommit() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        let inventory = [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                         makeInventoryItem(combinedIndex: 3, source: "external")]
        for selection in [ProtocolV3SubtitleSelection.off, .track("file:42:subtitle:3")] {
            var retry = PlayerViewModel.LoadRequest(
                contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: 0,
                preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
                startFromBeginning: false
            )
            // A reanchor and promoted fallback may fail before either load
            // commits. Each adoption must save local intent immediately,
            // while the candidate's pending tracks still follow its plan.
            for delivery in ["server_remux_hls", "server_transcode_hls"] {
                let plan = makePlan(delivery: delivery, selectedAudioIndex: 1,
                    selectedSubtitleIndex: 0, subtitleMode: "render", subtitleInventory: inventory)
                let adopted = retry.adoptingProtocolV3Intent(
                    plan: plan, selectedVersion: version
                )
                retry = adopted.adoptingLocalProtocolV3SubtitleSelection(selection, plan: plan)
                let pending = PlayerViewModel.protocolV3PendingTrackIntent(plan: plan, request: adopted)
                XCTAssertEqual(pending.sidecarSubtitleTrackId, SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 0))
                XCTAssertEqual(retry.preferredAudioTrackIndex, 1)
                XCTAssertNil(retry.preferredQualityOverride, "an automatic quality is not adopted")
                XCTAssertEqual(retry.preferredProtocolV3SubtitleIndex, selection == .off ? -1 : 3)
            }
            // Terminal cleanup no longer has a renderer override to consult.
            let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: retry.preferredSubtitleTrackIndex,
                explicitCombinedIndex: retry.preferredProtocolV3SubtitleIndex,
                preferredLanguage: "en", mode: .always, showForced: true,
                trackSignature: nil, currentAudioLanguage: "en"
            )
            XCTAssertEqual(intent.combinedIndex, selection == .off ? nil : 3)
        }
    }

    func testRenewalRequestsNewerDownloadedSidecarInsteadOfPreviousEmbeddedTrack() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        let localID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 8)
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: 11, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false, preferredProtocolV3SubtitleIndex: 7
        )
        // A download completes after the embedded plan was adopted. Recovery
        // resolves its sidecar id from the current selection, before teardown.
        let recovery = original.copyForRecovery(
            preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: -1, preferredSidecarSubtitleTrackId: localID,
            offlineDownloadId: nil
        )
        XCTAssertEqual(recovery.preferredProtocolV3SubtitleIndex, 8)
        let initialIntent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: version, explicitFFmpegIndex: recovery.preferredSubtitleTrackIndex,
            explicitCombinedIndex: recovery.preferredProtocolV3SubtitleIndex,
            preferredLanguage: nil, mode: nil, showForced: false,
            trackSignature: nil, currentAudioLanguage: nil
        )
        XCTAssertEqual(initialIntent.combinedIndex, 8)
        XCTAssertNil(initialIntent.ffmpegStreamIndex)
        // Session creation rebuilds inventory, including the completed download,
        // and honors the requested combined ordinal.
        let refreshedPlan = makePlan(
            container: "mkv", selectedSubtitleIndex: initialIntent.combinedIndex,
            subtitleMode: "render", subtitleInventory: [
                makeInventoryItem(combinedIndex: 7, source: "embedded"),
                makeInventoryItem(combinedIndex: 8, source: "downloaded")
            ]
        )
        let adopted = recovery.adoptingProtocolV3Intent(
            plan: refreshedPlan, selectedVersion: version
        )
        XCTAssertEqual(adopted.preferredSidecarSubtitleTrackId, localID)
        XCTAssertNil(adopted.preferredSubtitleTrackIndex)
        let intent = PlayerViewModel.protocolV3PendingTrackIntent(plan: refreshedPlan, request: adopted)
        XCTAssertEqual(intent.sidecarSubtitleTrackId, localID)
        XCTAssertNil(intent.embeddedSubtitleIndex)
    }

    func testRenewalKeepsServerSubtitlesOffAfterLocalDisable() {
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: 11, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false, preferredProtocolV3SubtitleIndex: 7
        )
        // Off and AI-live both disable the server subtitle and carry no sidecar.
        let recovery = original.copyForRecovery(
            preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: -1, preferredSidecarSubtitleTrackId: nil,
            offlineDownloadId: nil, serverSubtitlesDisabled: true
        )
        XCTAssertNil(recovery.preferredProtocolV3SubtitleIndex)
        let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac"),
            explicitFFmpegIndex: recovery.preferredSubtitleTrackIndex,
            explicitCombinedIndex: recovery.preferredProtocolV3SubtitleIndex,
            preferredLanguage: "en", mode: nil, showForced: false,
            trackSignature: nil, currentAudioLanguage: nil
        )
        XCTAssertNil(intent.combinedIndex)
        XCTAssertNil(intent.ffmpegStreamIndex)
    }

    func testResumeDistinguishesOffFromPendingStartupSelection() {
        let sidecar = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 8)
        XCTAssertTrue(PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: SubtitleTrackIdSpace.makeAILiveTrackId(0), hasExplicitChoice: true,
            pendingEmbeddedIndex: 11, pendingSidecarID: sidecar))
        XCTAssertFalse(PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: nil, hasExplicitChoice: true,
            pendingEmbeddedIndex: 11, pendingSidecarID: nil))
        XCTAssertFalse(PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: nil, hasExplicitChoice: true,
            pendingEmbeddedIndex: -1, pendingSidecarID: sidecar))
        XCTAssertTrue(PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: nil, hasExplicitChoice: true,
            pendingEmbeddedIndex: -1, pendingSidecarID: nil))
        XCTAssertTrue(PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: nil, hasExplicitChoice: true,
            pendingEmbeddedIndex: nil, pendingSidecarID: nil))
        XCTAssertFalse(PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: nil, hasExplicitChoice: false,
            pendingEmbeddedIndex: nil, pendingSidecarID: nil))
    }

    /// An Off the viewer chose survives adopting the server's off plan, so a
    /// retry starts fully off. Without an explicit choice an off plan stays
    /// automatic, and a server mode Off with forced subtitles on starts on the
    /// forced track in the audio language again.
    func testAdoptingAnOffPlanKeepsAnExplicitOffForRetry() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac", subtitleTracks: [
            makeSubtitle(index: 11, codec: "srt", external: false, path: nil),
            makeSubtitle(index: 12, codec: "srt", external: false, path: nil, forced: true),
        ])
        let plan = makePlan(container: "mkv", subtitleMode: "off")
        let request = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        func retryStart(keepsExplicitOff: Bool) -> Int? {
            let retry = request.adoptingProtocolV3Intent(
                plan: plan, selectedVersion: version,
                keepsExplicitOff: keepsExplicitOff
            )
            return PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: retry.preferredSubtitleTrackIndex,
                explicitCombinedIndex: retry.preferredProtocolV3SubtitleIndex,
                preferredLanguage: "en", mode: .off, showForced: true,
                trackSignature: nil, currentAudioLanguage: "eng"
            ).ffmpegStreamIndex
        }
        XCTAssertNil(retryStart(keepsExplicitOff: true))
        XCTAssertEqual(retryStart(keepsExplicitOff: false), 12)
    }

    func testRenewalPreservesBurnInBeforeItsPickerSelectionPublishes() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        let plan = makePlan(selectedSubtitleIndex: 7, subtitleMode: "burn_in",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded", delivery: "burn_in_only")])
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false, preferredProtocolV3SubtitleIndex: 7
        ).adoptingProtocolV3Intent(plan: plan, selectedVersion: version)
        let pending = PlayerViewModel.protocolV3PendingTrackIntent(plan: plan, request: original)
        XCTAssertEqual(pending.embeddedSubtitleIndex, -1)
        XCTAssertNil(pending.sidecarSubtitleTrackId)
        XCTAssertEqual(pending.serverRenderedSubtitleTrackId, SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7))
        let disabled = PlayerViewModel.serverSubtitlesDisabledForResume(
            selectedTrackID: nil, hasExplicitChoice: true,
            pendingEmbeddedIndex: pending.embeddedSubtitleIndex,
            pendingSidecarID: pending.sidecarSubtitleTrackId,
            pendingServerRenderedID: pending.serverRenderedSubtitleTrackId
        )
        XCTAssertFalse(disabled)
        let recovery = original.copyForRecovery(
            preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: -1, preferredSidecarSubtitleTrackId: nil,
            offlineDownloadId: nil, serverSubtitlesDisabled: disabled
        )
        XCTAssertEqual(recovery.preferredProtocolV3SubtitleIndex, 7)
        let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: version, explicitFFmpegIndex: recovery.preferredSubtitleTrackIndex,
            explicitCombinedIndex: recovery.preferredProtocolV3SubtitleIndex,
            preferredLanguage: nil, mode: nil, showForced: false,
            trackSignature: nil, currentAudioLanguage: nil
        )
        XCTAssertEqual(intent.combinedIndex, 7)
        XCTAssertNil(intent.ffmpegStreamIndex)
    }

    func testTeardownClearsSubtitleLoadingWithoutAnEngineEvent() async {
        let model = PlayerViewModel()
        model.isLoadingSubtitles = true
        model.cleanup()
        XCTAssertFalse(model.isLoadingSubtitles)
        await model.waitForCleanupCompletion()
    }

    func testRenewalReplacesPlanSidecarWithItsNativeEmbeddedIdentity() {
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11))
        let request = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: -1,
            preferredSidecarSubtitleTrackId: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 7),
            startFromBeginning: false
        )
        let adopted = request.adoptingProtocolV3Intent(
            plan: plan,
            selectedVersion: makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        )
        XCTAssertNil(adopted.preferredSidecarSubtitleTrackId)
        XCTAssertEqual(adopted.preferredSubtitleTrackIndex, 11)
        XCTAssertEqual(adopted.preferredProtocolV3SubtitleIndex, 7)
        let intent = PlayerViewModel.protocolV3PendingTrackIntent(plan: plan, request: adopted)
        XCTAssertNil(intent.sidecarSubtitleTrackId)
        XCTAssertEqual(intent.embeddedSubtitleIndex, 11)
    }

    func testNativeEmbeddedDecisionRejectsRepackagedSourceAndInvalidIdentity() {
        for (delivery, index) in [("server_remux_progressive", 11), ("original_http", -1)] {
            let plan = makePlan(
                delivery: delivery, container: "mkv", selectedSubtitleIndex: 7, subtitleMode: "render",
                subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded")],
                embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: index)
            )
            XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(plan))
        }
    }

    func testNativeEmbeddedDecisionRejectsContradictoryTrackIdentities() {
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 7,
            decisionSubtitleTrackId: "file:42:subtitle:8", subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 7, source: "embedded"),
                                makeInventoryItem(combinedIndex: 8, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 11))
        XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(plan)) { error in
            guard case ApplePlaybackV3PlanError.invalidEmbeddedSubtitle = error else {
                return XCTFail("Expected invalidEmbeddedSubtitle, got \(error)")
            }
        }
    }

    func testNativeCapabilityUsesCanonicalContainerAndCodecNames() {
        let native = ApplePlaybackV3Capabilities.nativeEmbeddedSubtitleCapabilities(containers: ["mkv", "matroska"])
        XCTAssertEqual(native.count, 1)
        XCTAssertEqual(native.first?.container, "mkv")
        XCTAssertEqual(native.first?.trackIdentity, "ffmpeg_stream_index")
        XCTAssertEqual(native.first?.assStyling, true)
        XCTAssertEqual(native.first?.fontAttachments, true)
        XCTAssertFalse(native.first?.codecs.contains("xsub") ?? true)
        XCTAssertEqual(ApplePlaybackV3Capabilities.normalizedSubtitleCodec("srt"), "subrip")
    }

    func testNativeCapabilityClaimsOnlyPGSInTransportStreams() throws {
        let native = ApplePlaybackV3Capabilities.nativeEmbeddedSubtitleCapabilities(
            containers: ["ts", "m2ts", "mpegts", "mts"])
        XCTAssertEqual(native.map(\.container), ["ts", "m2ts"])
        XCTAssertTrue(native.allSatisfy { $0.codecs == ["hdmv_pgs_subtitle"] && $0.trackIdentity == "ffmpeg_stream_index" })

        for container in ["ts", "m2ts"] {
            for (codec, native) in [("pgs", true), ("dvb_subtitle", false)] {
                let row = PlaybackV3SubtitleInventoryItem(
                    trackId: "file:42:subtitle:7", combinedIndex: 7, source: "embedded", codec: codec,
                    language: "en", label: "English", forced: false, default: false, hearingImpaired: false,
                    delivery: "sidecar", url: "/api/v2/stream/session-v3/subtitles/7", fontBundleUrl: nil)
                let plan = makePlan(container: container, selectedSubtitleIndex: 7, subtitleMode: "render",
                    subtitleInventory: [row], embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 3))
                if native {
                    XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(plan), "\(container) \(codec)")
                } else {
                    XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(plan), "\(container) \(codec)")
                }
            }
        }
    }

    func testSubtitleClocksKeepAbsoluteSidecarsAlignedAfterReanchor() {
        XCTAssertEqual(AetherSubtitleOverlay.renderClock(movieTime: 605, engineTime: 5,
                                                        usesMovieTimeline: true, delaySeconds: 0.5), 604.5)
        XCTAssertEqual(AetherSubtitleOverlay.renderClock(movieTime: 605, engineTime: 5,
                                                        usesMovieTimeline: false, delaySeconds: 0.5), 4.5)
    }

    func testServerGoldenDecisionDecodesAndPublishesCompleteSubtitleInventory() throws {
        let response = try PlaybackV3FixtureTestSupport.v2Decision(bundleClass: Self.self)

        guard case .playable(let plan, let sessionId) = response.validatedForApple() else {
            return XCTFail("Expected the recovered server fixture to be playable")
        }
        XCTAssertEqual(sessionId, "11111111-1111-4111-8111-111111111111")
        XCTAssertFalse(plan.planAttemptKey.isEmpty)
        XCTAssertEqual(plan.source.durationSeconds, 7_200)
        XCTAssertEqual(plan.availableQualities.map(\.label), ["original"])
        XCTAssertEqual(plan.subtitle.inventory.map(\.combinedIndex), [0, 1, 2, 3, 4])
        XCTAssertEqual(plan.subtitle.inventory[3].delivery, "burn_in_only")
        XCTAssertNil(plan.subtitle.inventory[3].url)
        let qualityOptions = ApplePlaybackQuality.playbackOptions(
            serverQualities: plan.availableQualities
        )
        // The fixture's lone "original" entry is not shown; Auto plays it.
        XCTAssertEqual(qualityOptions.map(\.id), ["auto"])

        let session = ApplePlaybackV3PlanAdapter.playbackSession(
            plan: plan,
            sessionId: sessionId,
            selectedVersion: makeVersion(
                container: "mp4",
                videoCodec: "h264",
                audioCodec: "aac"
            ),
            serverFeatures: response.serverFeatures
        )
        XCTAssertEqual(session.position, 12.5)
        XCTAssertEqual(session.durationSeconds, 7_200)
        // Starting with subtitles off must not hide selectable sidecars.
        XCTAssertEqual(session.subtitleUrls?.count, 4)
        let authoredASS = try XCTUnwrap(session.subtitleUrls?.first(where: { $0.index == 1 }))
        XCTAssertEqual(authoredASS.default, false)
        XCTAssertEqual(authoredASS.hearingImpaired, false)
        XCTAssertEqual(
            authoredASS.fontBundleUrl,
            "/api/v2/stream/11111111-1111-4111-8111-111111111111/subtitles/1/fonts?file_id=42&embedded_stream_index=0"
        )
    }

    func testAuthorizedMediaOriginsIsNegotiatedPerAttemptAndNeverByAudio() {
        // Not a static claim: the capability report and the audiobook surface
        // must never carry it, and the video start request only adds it when
        // the server advertised it.
        XCTAssertFalse(
            ApplePlaybackV3Capabilities.features
                .contains(PlaybackProtocolV3.authorizedMediaOriginsFeature)
        )
        XCTAssertFalse(
            ApplePlaybackV3Capabilities.audiobookFeatures
                .contains(PlaybackProtocolV3.authorizedMediaOriginsFeature)
        )
        XCTAssertEqual(
            ApplePlaybackV3Capabilities.startFeatures(authorizedMediaOrigins: false),
            ApplePlaybackV3Capabilities.features
        )

        let negotiated = ApplePlaybackV3Capabilities.startFeatures(authorizedMediaOrigins: true)
        XCTAssertTrue(negotiated.contains(PlaybackProtocolV3.authorizedMediaOriginsFeature))
        // Meaningful only alongside header-authenticated media.
        XCTAssertTrue(negotiated.contains(PlaybackProtocolV3.headerAuthenticatedMediaFeature))
        XCTAssertEqual(
            negotiated.filter { $0 != PlaybackProtocolV3.authorizedMediaOriginsFeature },
            ApplePlaybackV3Capabilities.features
        )
    }

    func testRecoveredServerRequestFixturesDecode() throws {
        let start = try PlaybackV3FixtureTestSupport.decode(
            PlaybackV3StartRequest.self,
            named: "start_request",
            bundleClass: Self.self
        )
        XCTAssertEqual(start.progressPersistence, "client")
        XCTAssertEqual(start.startPosition, 12.5)
        XCTAssertEqual(start.clientCapabilities.videoEvidence, PlaybackProtocolV3.Evidence.exact)
        XCTAssertEqual(start.clientPlaybackContext.device.platform, "android")
        XCTAssertEqual(start.clientPlaybackContext.output.outputContextId, "7")
        XCTAssertEqual(Set(start.clientPlaybackContext.deliveries.keys), ["original_http"])

        let replan = try fixtureObject(named: "replan_request")
        let decision = try PlaybackV3FixtureTestSupport.v2Decision(bundleClass: Self.self)
        let plan = try XCTUnwrap(decision.playbackPlan)
        XCTAssertTrue(decision.serverFeatures.contains(PlaybackProtocolV3.neutralContractFeature))
        XCTAssertTrue(decision.serverFeatures.contains(PlaybackProtocolV3.headerAuthenticatedMediaFeature))
        XCTAssertEqual(replan["failed_plan_id"] as? String, plan.planId)
        XCTAssertEqual(replan["plan_attempt_key"] as? String, plan.planAttemptKey)
        XCTAssertEqual(replan["attempted_plan_keys"] as? [String], [plan.planAttemptKey])
        XCTAssertNil(replan["engine"])
        XCTAssertNil(replan["output_route_generation"])

        let routeEvent = try fixtureObject(named: "route_event")
        XCTAssertEqual(routeEvent["output_context_id"] as? String, "7")
        XCTAssertEqual(routeEvent["plan_id"] as? String, plan.planId)
        XCTAssertEqual(routeEvent["plan_attempt_key"] as? String, plan.planAttemptKey)

        let subtitleFixture = try fixtureObject(named: "subtitle_inventory")
        let inventory = try XCTUnwrap(subtitleFixture["inventory"] as? [[String: Any]])
        XCTAssertEqual(inventory.compactMap { $0["combined_index"] as? Int }, [0, 1, 2, 3, 4])

        let attemptKeys = try fixtureArray(named: "attempt_keys")
        XCTAssertFalse(attemptKeys.isEmpty)
        for vector in attemptKeys {
            let serverKey = try XCTUnwrap(vector["server_plan_attempt_key"] as? String)
            XCTAssertEqual(vector["replan_echo"] as? String, serverKey)
            XCTAssertEqual(vector["attempted_plan_keys"] as? [String], [serverKey])
            XCTAssertEqual(
                vector["expected_server_action"] as? String,
                "reject_already_attempted_plan"
            )
        }
    }

    func testPlanAttemptKeyIsOpaqueAndEchoedVerbatim() throws {
        let serverKey = "v3:server-owned-token"
        let plan = makePlan(planAttemptKey: serverKey)
        let prepared = PreparedPlaybackV3(
            playbackAttemptId: "apple:attempt",
            planAttemptId: "apple-plan:attempt",
            planAttemptKey: plan.planAttemptKey,
            outputContextId: "apple:output",
            serverFeatures: [PlaybackProtocolV3.planFeature],
            plan: plan
        )
        XCTAssertEqual(prepared.planAttemptKey, serverKey)

        let request = makeReplanRequest(
            planAttemptKey: prepared.planAttemptKey,
            operation: PlaybackProtocolV3.ReplanOperation.failureRecovery,
            failure: PlaybackV3Failure(
                classification: "decoder_failed",
                message: "fixture",
                decoderName: nil
            )
        )
        let object = try encodedObject(request)
        XCTAssertEqual(object["plan_attempt_key"] as? String, serverKey)
        XCTAssertNil(object["engine"])
        XCTAssertNil(object["output_route_generation"])
    }

    func testReplansPreserveUnspecifiedSubtitlesAndCarryExplicitLocalChoices() throws {
        let plan = makePlan(selectedSubtitleIndex: 0, subtitleMode: "render", subtitleInventory: [
            makeInventoryItem(combinedIndex: 0, source: "embedded"),
            makeInventoryItem(combinedIndex: 3, source: "external")
        ])
        let localTrack = ProtocolV3SubtitleSelection.track("file:42:subtitle:3")
        for (operation, classification) in [
            (PlaybackProtocolV3.ReplanOperation.trackChange, "audio_track_changed"),
            (PlaybackProtocolV3.ReplanOperation.qualityChange, "quality_changed"),
            (PlaybackProtocolV3.ReplanOperation.outputChange, "output_route_changed"),
            (PlaybackProtocolV3.ReplanOperation.failureRecovery, "decoder_failed")
        ] {
            XCTAssertEqual(PlaybackSessionBridge.subtitleForProtocolV3Replan(
                plan: plan, operation: operation, classification: classification, subtitleTrackIndex: nil
            ), plan.selectedTracks.subtitle, "An omitted override must preserve subtitles: \(classification)")
            XCTAssertNil(PlaybackSessionBridge.subtitleForProtocolV3Replan(
                plan: plan, operation: operation, classification: classification,
                subtitleTrackIndex: ProtocolV3SubtitleSelection.off.replanIndex(in: plan)
            ), "Explicit Off must survive \(classification)")
            XCTAssertEqual(PlaybackSessionBridge.subtitleForProtocolV3Replan(
                plan: plan, operation: operation, classification: classification,
                subtitleTrackIndex: localTrack.replanIndex(in: plan)
            ), PlaybackV3TrackIdentity(id: "file:42:subtitle:3", index: 3))
        }
        XCTAssertNil(PlaybackSessionBridge.subtitleForProtocolV3Replan(
            plan: plan, operation: PlaybackProtocolV3.ReplanOperation.trackChange,
            classification: "subtitle_track_changed", subtitleTrackIndex: nil
        ), "A direct subtitle Off request retains its existing nil spelling")
    }

    func testSeekReanchorKeepsFrozenSubtitleRecipeDespiteLocalOverride() {
        let plan = makePlan(selectedSubtitleIndex: 0, subtitleMode: "render")
        for index: Int? in [nil, -1, 3] {
            XCTAssertEqual(PlaybackSessionBridge.subtitleForProtocolV3Replan(
                plan: plan, operation: PlaybackProtocolV3.ReplanOperation.seekReanchor,
                classification: "seek_reanchor", subtitleTrackIndex: index
            ), plan.selectedTracks.subtitle)
        }
    }

    func testIntentReplansCarryNoFailureAndUseNeutralOperations() throws {
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(forClassification: "audio_track_changed"),
            PlaybackProtocolV3.ReplanOperation.trackChange
        )
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(forClassification: "subtitle_track_changed"),
            PlaybackProtocolV3.ReplanOperation.trackChange
        )
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(forClassification: "quality_changed"),
            PlaybackProtocolV3.ReplanOperation.qualityChange
        )
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(forClassification: "decoder_failed"),
            PlaybackProtocolV3.ReplanOperation.failureRecovery
        )
        XCTAssertNil(
            PlaybackSessionBridge.replanFailure(
                operation: PlaybackProtocolV3.ReplanOperation.seekReanchor,
                classification: "seek_reanchor",
                message: "intent"
            )
        )
        XCTAssertEqual(
            PlaybackSessionBridge.replanFailure(
                operation: PlaybackProtocolV3.ReplanOperation.failureRecovery,
                classification: "decoder_failed",
                message: "broken"
            )?.classification,
            "decoder_failed"
        )

        let request = makeReplanRequest(
            planAttemptKey: "v3:intent",
            operation: PlaybackProtocolV3.ReplanOperation.qualityChange,
            failure: nil
        )
        let object = try encodedObject(request)
        XCTAssertEqual(object["operation"] as? String, "quality_change")
        XCTAssertNil(object["failure"])
        XCTAssertEqual(object["attempted_plan_keys"] as? [String], [])
    }

    func testOutputRouteChangeUsesTheIntentOperationWhenTheServerOffersIt() throws {
        let advertised = [
            PlaybackProtocolV3.planFeature,
            PlaybackProtocolV3.outputChangeFeature
        ]
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(
                forClassification: "output_route_changed",
                serverFeatures: advertised
            ),
            PlaybackProtocolV3.ReplanOperation.outputChange,
            "an output-route change is an intent replan, so the previous route stays eligible"
        )
        // "Clients must keep the active route when this feature is absent": a
        // server without `output_change_v1` rejects the operation outright, so
        // the historical failure-recovery spelling remains the only option.
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(
                forClassification: "output_route_changed",
                serverFeatures: [PlaybackProtocolV3.planFeature]
            ),
            PlaybackProtocolV3.ReplanOperation.failureRecovery
        )
        // The feature must never redirect an unrelated classification.
        XCTAssertEqual(
            PlaybackSessionBridge.replanOperation(
                forClassification: "decoder_failed",
                serverFeatures: advertised
            ),
            PlaybackProtocolV3.ReplanOperation.failureRecovery
        )
        XCTAssertTrue(
            ApplePlaybackV3Capabilities.features.contains(
                PlaybackProtocolV3.outputChangeFeature
            ),
            "the client must advertise the operation it intends to send"
        )
        // The server rejects an `output_change` that carries a failure block.
        XCTAssertNil(
            PlaybackSessionBridge.replanFailure(
                operation: PlaybackProtocolV3.ReplanOperation.outputChange,
                classification: "output_route_changed",
                message: "route changed"
            )
        )
        let request = makeReplanRequest(
            planAttemptKey: "v3:output",
            operation: PlaybackProtocolV3.ReplanOperation.outputChange,
            failure: nil
        )
        let object = try encodedObject(request)
        XCTAssertEqual(object["operation"] as? String, "output_change")
        XCTAssertNil(object["failure"])
    }

    func testSubtitleOrdinalsComeFromTheInventoryWheneverOneExists() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 2, codec: "ass", external: false, path: nil),
                makeSubtitle(index: 5, codec: "pgs", external: false, path: nil),
                makeSubtitle(index: nil, codec: "srt", external: true, path: "movie.en.srt")
            ]
        )
        // The catalog knows one external sidecar; the server also carries two
        // downloaded subtitles it never exposes, so the real embedded base is 3,
        // not the 1 that counting the catalog produces.
        let inventory = [
            makeInventoryItem(combinedIndex: 0, source: "external"),
            makeInventoryItem(combinedIndex: 1, source: "downloaded"),
            makeInventoryItem(combinedIndex: 2, source: "downloaded"),
            makeInventoryItem(combinedIndex: 3, source: "embedded"),
            makeInventoryItem(combinedIndex: 4, source: "embedded", delivery: "burn_in_only")
        ]

        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: 2,
                in: version,
                inventory: inventory
            ),
            3
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: 5,
                in: version,
                inventory: inventory
            ),
            4,
            "a burn-in-only track keeps its ordinal and must stay addressable"
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.ffmpegSubtitleStreamIndex(
                serverCombinedIndex: 4,
                in: version,
                inventory: inventory
            ),
            5
        )
        XCTAssertNil(
            ApplePlaybackV3PlanAdapter.ffmpegSubtitleStreamIndex(
                serverCombinedIndex: 1,
                in: version,
                inventory: inventory
            ),
            "a downloaded ordinal has no embedded FFmpeg stream index"
        )
        // A sidecar player track already echoes the server's combined ordinal,
        // so it is passed through rather than re-mapped.
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                for: makePlayerSubtitle(
                    trackId: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 2),
                    isExternal: true,
                    ffIndex: nil,
                    srcId: 2
                ),
                in: version,
                inventory: inventory
            ),
            2
        )
        // Before any plan exists there is no inventory, and the counted
        // derivation is the only identity available for the start request.
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: 2,
                in: version,
                inventory: []
            ),
            1
        )
    }

    func testCancelledStartReclaimsTheSessionItStillAllocated() async {
        let reclaimed = PlaybackTestActorBox<String>()
        let requestStarted = XCTestExpectation(description: "shielded request started")
        // The request stays in flight until the caller has given up.
        let (response, respond) = AsyncStream<Void>.makeStream()

        let caller = Task<String, Error> {
            try await PlaybackCancellationShield.run {
                requestStarted.fulfill()
                for await _ in response { break }
                // The POST landed despite the caller's cancellation.
                return "session-allocated"
            } reclaim: { allocated in
                await reclaimed.set(allocated)
            }
        }

        await fulfillment(of: [requestStarted], timeout: 5)
        caller.cancel()
        // A caller that waited for the request would hang; answer it after
        // a bound so that case fails instead.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(5))
            respond.finish()
        }

        do {
            _ = try await caller.value
            XCTFail("a cancelled caller must not receive the shielded outcome")
        } catch {
            XCTAssertTrue(
                error is CancellationError,
                "the caller must give up promptly so its start timeout still fires"
            )
        }
        watchdog.cancel()
        respond.finish()

        // The shielded request keeps running and retires what it allocated.
        let retired = await eventually { await reclaimed.value == "session-allocated" }
        XCTAssertTrue(retired, "the abandoned allocation must be reclaimed")
    }

    func testReplanAgainstUncommittedStartKeepsTheSharedSession() {
        // Up-next Play: the prior session was already stopped (nil), the start
        // allocated S1, and a caption-policy replan for S1 arrives before the
        // start commits. Rolling the start back must not DELETE S1.
        XCTAssertFalse(
            PlaybackSessionBridge.shouldRetireRolledBackCandidate(
                candidateSessionId: "S1",
                priorSessionId: nil,
                retainingSessionId: "S1"
            )
        )
        // A genuinely superseded candidate is still retired.
        XCTAssertTrue(
            PlaybackSessionBridge.shouldRetireRolledBackCandidate(
                candidateSessionId: "S1",
                priorSessionId: nil,
                retainingSessionId: "S2"
            )
        )
        XCTAssertTrue(
            PlaybackSessionBridge.shouldRetireRolledBackCandidate(
                candidateSessionId: "S1",
                priorSessionId: "S0",
                retainingSessionId: nil
            )
        )
        // The committed prior session is never the bridge's to retire here.
        XCTAssertFalse(
            PlaybackSessionBridge.shouldRetireRolledBackCandidate(
                candidateSessionId: "S0",
                priorSessionId: "S0",
                retainingSessionId: nil
            )
        )
    }

    func testUncancelledStartDeliversToTheCallerAndNeverReclaims() async throws {
        let reclaimed = PlaybackTestActorBox<String>()
        let value = try await PlaybackCancellationShield.run {
            "session-allocated"
        } reclaim: { allocated in
            await reclaimed.set(allocated)
        }

        XCTAssertEqual(value, "session-allocated")
        try? await Task.sleep(nanoseconds: 50_000_000)
        let observed = await reclaimed.value
        XCTAssertNil(observed, "a delivered outcome has exactly one owner")
    }

    func testOutputRouteReplanRequiresChangedOutputContextIdentity() {
        XCTAssertFalse(
            PlaybackSessionBridge.isMaterialOutputRouteChange(
                activeOutputContextId: "apple:bedroom",
                observedOutputContextId: "apple:bedroom"
            ),
            "player-owned AVAudioSession configuration notifications must not invalidate the plan"
        )
        XCTAssertTrue(
            PlaybackSessionBridge.isMaterialOutputRouteChange(
                activeOutputContextId: "apple:bedroom",
                observedOutputContextId: "apple:airplay"
            ),
            "a genuinely different output identity must request a new plan"
        )
        XCTAssertFalse(
            PlaybackSessionBridge.isMaterialOutputRouteChange(
                activeOutputContextId: nil,
                observedOutputContextId: nil
            )
        )
        XCTAssertTrue(
            PlaybackSessionBridge.isMaterialOutputRouteChange(
                activeOutputContextId: nil,
                observedOutputContextId: "apple:bedroom"
            )
        )
    }

    func testDeclaredDolbyVisionClientTransformsAreAcceptedOnOriginalHTTP() throws {
        for name in ["client_dv7_to_dv81", "client_dv7_to_hdr10"] {
            XCTAssertNoThrow(
                try ApplePlaybackV3PlanAdapter.validate(
                    makePlan(
                        container: "mkv",
                        videoCodec: "hevc",
                        dynamicRange: "dolby_vision",
                        transformations: [
                            .init(
                                name: name,
                                executor: "client",
                                recipeVersion: "1",
                                validatedClaims: []
                            )
                        ]
                    )
                ),
                "\(name) is declared in the capability snapshot and must stay executable"
            )
        }
    }

    func testCapabilitySnapshotDeclaresTheDolbyVisionClientTransforms() throws {
        XCTAssertTrue(
            ApplePlaybackV3Capabilities.features.contains(
                PlaybackProtocolV3.clientTransformFeature
            ),
            "the server rejects the whole request if a client executor entry lacks this flag"
        )
        XCTAssertEqual(
            ApplePlaybackV3Capabilities.clientTransformations.map(\.name),
            ["client_dv7_to_dv81", "client_dv7_to_hdr10"]
        )
        XCTAssertEqual(
            Set(ApplePlaybackV3Capabilities.clientTransformations.map(\.executor)),
            ["client"]
        )
        XCTAssertEqual(
            ApplePlaybackV3Capabilities.clientTransformations.first?.validatedClaims,
            [
                "profile7_rpu_converted_to_profile81",
                "hdr10_base_layer_preserved",
                "enhancement_layer_discarded"
            ]
        )
        XCTAssertEqual(
            ApplePlaybackV3Capabilities.clientTransformations.last?.validatedClaims,
            [
                "dolby_vision_metadata_removed",
                "hdr10_base_layer_preserved",
                "enhancement_layer_discarded"
            ]
        )

        let snapshot = ApplePlaybackV3Capabilities.snapshot()
        let original = try XCTUnwrap(
            snapshot.context.deliveries[PlaybackProtocolV3.DeliveryClass.originalHTTP]
        )
        XCTAssertEqual(original.transformations, ApplePlaybackV3Capabilities.clientTransformations)
        for deliveryClass in [
            PlaybackProtocolV3.DeliveryClass.progressive,
            PlaybackProtocolV3.DeliveryClass.hls
        ] {
            XCTAssertEqual(
                snapshot.context.deliveries[deliveryClass]?.transformations,
                [],
                "\(deliveryClass) is server-produced and carries no client recipe"
            )
        }
    }

    func testUnsupportedPlanRequirementsAreRejected() {
        let clientTransform = makePlan(transformations: [
            .init(
                name: "client_owned_recipe",
                executor: "client",
                recipeVersion: "1",
                validatedClaims: []
            )
        ])
        XCTAssertThrowsError(try ApplePlaybackV3PlanAdapter.validate(clientTransform)) { error in
            XCTAssertEqual(
                error as? ApplePlaybackV3PlanError,
                .unsupportedClientTransformation("client_owned_recipe")
            )
        }

        // Mutually exclusive: one plan may name at most one client recipe.
        XCTAssertThrowsError(
            try ApplePlaybackV3PlanAdapter.validate(
                makePlan(transformations: [
                    .init(
                        name: "client_dv7_to_dv81",
                        executor: "client",
                        recipeVersion: "1",
                        validatedClaims: []
                    ),
                    .init(
                        name: "client_dv7_to_hdr10",
                        executor: "client",
                        recipeVersion: "1",
                        validatedClaims: []
                    )
                ])
            )
        ) { error in
            XCTAssertEqual(
                error as? ApplePlaybackV3PlanError,
                .invalidClientTransformation("multiple mutually exclusive client transformations")
            )
        }

        // A packaged delivery is server-produced; there is no original
        // bitstream left for Aether to transform.
        XCTAssertThrowsError(
            try ApplePlaybackV3PlanAdapter.validate(
                makePlan(
                    delivery: "server_remux_hls",
                    streamProtocol: "hls",
                    transformations: [
                        .init(
                            name: "client_dv7_to_dv81",
                            executor: "client",
                            recipeVersion: "1",
                            validatedClaims: []
                        )
                    ]
                )
            )
        ) { error in
            XCTAssertEqual(
                error as? ApplePlaybackV3PlanError,
                .invalidClientTransformation(
                    "client transformations require the original_http delivery"
                )
            )
        }

        XCTAssertThrowsError(
            try ApplePlaybackV3PlanAdapter.validate(
                makePlan(runtimeCorrections: ["removed_engine_correction"])
            )
        )
        XCTAssertThrowsError(
            try ApplePlaybackV3PlanAdapter.validate(
                makePlan(streamProtocol: "dash")
            )
        )
    }

    func testServerToneMapTransformationIsAcceptedAsPackagedHLS() {
        let plan = makePlan(
            delivery: PlaybackProtocolV3.PlanDelivery.transcodeHLS,
            streamProtocol: "hls",
            sourceDynamicRange: "hdr10",
            dynamicRange: "sdr",
            transformations: [
                PlaybackV3Transformation(
                    name: "hdr_to_sdr_tonemap",
                    executor: "server",
                    recipeVersion: "1",
                    validatedClaims: ["hdr_metadata_removed", "sdr_bt709_output"]
                )
            ]
        )

        XCTAssertEqual(plan.source.dynamicRange, "hdr10")
        XCTAssertEqual(plan.effectiveRecipe.dynamicRange, "sdr")
        XCTAssertNoThrow(try ApplePlaybackV3PlanAdapter.validate(plan))
    }

    func testSubtitleIdentityUsesDenseServerCombinedOrdinals() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 2, codec: "ass", external: false, path: nil),
                makeSubtitle(index: 5, codec: "pgs", external: false, path: nil),
                makeSubtitle(index: nil, codec: "srt", external: true, path: "movie.en.srt")
            ]
        )

        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: 2,
                in: version
            ),
            1
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: 5,
                in: version
            ),
            2
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                for: makePlayerSubtitle(
                    trackId: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 0),
                    isExternal: true,
                    ffIndex: nil,
                    srcId: 0
                ),
                in: version
            ),
            0
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                for: makePlayerSubtitle(
                    trackId: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 1),
                    isExternal: false,
                    ffIndex: nil,
                    srcId: 1
                ),
                in: version
            ),
            1,
            "a server inventory row keeps its combined ordinal even when its source is embedded"
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                for: makePlayerSubtitle(
                    trackId: 12,
                    isExternal: false,
                    ffIndex: 5,
                    srcId: 1
                ),
                in: version
            ),
            2
        )
        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.ffmpegSubtitleStreamIndex(
                serverCombinedIndex: 2,
                in: version
            ),
            5
        )
        XCTAssertNil(
            ApplePlaybackV3PlanAdapter.ffmpegSubtitleStreamIndex(
                serverCombinedIndex: 0,
                in: version
            ),
            "an external combined ordinal has no embedded FFmpeg stream index"
        )
    }

    func testAdoptedPlanBecomesDurableRenewalIntent() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 2, codec: "ass", external: false, path: nil),
                makeSubtitle(index: 5, codec: "pgs", external: false, path: nil),
                makeSubtitle(index: nil, codec: "srt", external: true, path: "movie.en.srt")
            ]
        )
        let selectedSubtitle = PlaybackV3SubtitleInventoryItem(
            trackId: "file:42:subtitle:2",
            combinedIndex: 2,
            source: "embedded",
            codec: "pgs",
            language: "en",
            label: "English PGS",
            forced: false,
            default: false,
            hearingImpaired: false,
            delivery: "sidecar",
            url: "/api/v2/stream/session-v3/subtitles/2.sup",
            fontBundleUrl: nil
        )
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie-1",
            preferredFileId: 7,
            preferredAudioTrackIndex: 0,
            preferredSubtitleTrackIndex: nil,
            preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: true
        )
        let plan = makePlan(
            selectedAudioIndex: 3,
            selectedSubtitleIndex: 2,
            subtitleMode: "render",
            subtitleInventory: [selectedSubtitle]
        )

        let renewal = original.adoptingProtocolV3Intent(
            plan: plan,
            selectedVersion: version
        )

        XCTAssertEqual(renewal.preferredFileId, 42)
        XCTAssertEqual(renewal.preferredAudioTrackIndex, 3)
        XCTAssertNil(renewal.preferredSubtitleTrackIndex)
        XCTAssertEqual(renewal.preferredProtocolV3SubtitleIndex, 2)
        XCTAssertEqual(
            renewal.preferredSidecarSubtitleTrackId,
            SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 2)
        )
        XCTAssertNil(renewal.preferredQualityOverride, "an automatic quality is not adopted")
        XCTAssertFalse(renewal.startFromBeginning)
    }

    /// A renewal keeps only the viewer's own pick. An automatic quality, such
    /// as a cellular 1080p / 6 Mbps pair whose nearest local rung is larger,
    /// is derived again from the pair, so recovery asks for the exact cap.
    func testARenewalRecoversAnAutomaticPairWithItsExactCap() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        let pair = AppleQualityAxes(resolution: "1080p", bitrateKbps: 6_000)
        let request = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        // The connection-change replan sends the pair as stored.
        XCTAssertEqual(ApplePlaybackQuality.protocolV3Selection(axes: pair).bandwidthCapKbps, 6_000)

        let renewal = request.adoptingProtocolV3Intent(plan: makePlan(), selectedVersion: version)
        XCTAssertNil(renewal.preferredQualityOverride)
        let recovery = PlaybackSessionBridge.startQuality(
            preferredQualityOverride: renewal.preferredQualityOverride,
            settingsQuality: pair
        )
        XCTAssertEqual(recovery.bandwidthCapKbps, 6_000)

        var picked = request
        picked.preferredQualityOverride = "720p"
        XCTAssertEqual(
            picked.adoptingProtocolV3Intent(plan: makePlan(), selectedVersion: version).preferredQualityOverride,
            "720p",
            "the viewer's pick holds for reloads of the title"
        )
    }

    /// A viewer's switch is written into the candidate's recovery intent when
    /// it is adopted, before it loads, so a failed load promoted to recovery
    /// and any later renewal keep the new quality rather than the old one.
    func testAViewerSwitchIsPartOfTheCandidatesRecoveryIntent() {
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        let request = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false, preferredQualityOverride: "1080p"
        )

        // The server's 1080p Medium. The local ladder has a rung of that name
        // at 12 Mbps, which the next start must not ask for instead.
        let pick = ApplePlaybackV3QualitySelection(
            clientQualityId: "1080p-medium", serverPreference: "1080p-medium",
            bandwidthCapKbps: 6_000, isServerOwned: true
        )
        let candidate = request.adoptingProtocolV3Intent(
            plan: makePlan(), selectedVersion: version, viewerQuality: pick
        )
        XCTAssertEqual(candidate.preferredQualityOverride, "1080p-medium")
        let renewal = candidate.adoptingProtocolV3Intent(plan: makePlan(), selectedVersion: version)
        XCTAssertEqual(renewal.preferredQualityOverride, "1080p-medium", "a later renewal keeps it")
        let start = PlaybackSessionBridge.startQuality(
            preferredQualityOverride: renewal.preferredQualityOverride,
            viewerQuality: renewal.viewerQuality,
            settingsQuality: .auto
        )
        XCTAssertEqual(start.preferredQuality, "1080p-medium")
        XCTAssertTrue(start.usesServerQualityPreference, "sent as the server named it")
        XCTAssertEqual(start.bandwidthCapKbps, 6_000)

        let automatic = request.adoptingProtocolV3Intent(plan: makePlan(), selectedVersion: version)
        XCTAssertEqual(automatic.preferredQualityOverride, "1080p", "an automatic replan leaves the viewer's quality alone")
    }

    func testAdoptedSubtitleOffPlanClearsDurableSubtitleIntent() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 5, codec: "pgs", external: false, path: nil)
            ]
        )
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie-1",
            preferredFileId: 7,
            preferredAudioTrackIndex: 0,
            preferredSubtitleTrackIndex: 5,
            preferredSidecarSubtitleTrackId: SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 2),
            startFromBeginning: true,
            preferredProtocolV3SubtitleIndex: 2
        )

        let renewal = original.adoptingProtocolV3Intent(
            plan: makePlan(selectedAudioIndex: 3),
            selectedVersion: version
        )

        XCTAssertEqual(renewal.preferredFileId, 42)
        XCTAssertEqual(renewal.preferredAudioTrackIndex, 3)
        XCTAssertNil(renewal.preferredSubtitleTrackIndex)
        XCTAssertNil(renewal.preferredProtocolV3SubtitleIndex)
        XCTAssertNil(renewal.preferredSidecarSubtitleTrackId)
        XCTAssertNil(renewal.preferredQualityOverride, "an automatic quality is not adopted")
        XCTAssertFalse(renewal.startFromBeginning)
    }

    func testInitialAutoSubtitleIntentPrefersEmbeddedInCombinedOrdinalSpace() {
        // Watch detail lists embedded tracks before externals; the V3 combined
        // ordinal space and the plan inventory list externals first. The pick
        // used to be the first external track (ordinal 0); the embedded
        // full-dialogue track now wins (silo-server #1849), and its index must
        // still be the combined ordinal. The post-load resolver over the plan
        // inventory must land on the same ordinal, or it replans (a full engine
        // reload) on every episode start.
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 3, codec: "subrip", external: false, path: nil),
                makeSubtitle(index: 4, codec: "subrip", external: false, path: nil, hearingImpaired: true),
                makeSubtitle(index: nil, codec: "srt", external: true, path: "a.en.srt"),
                makeSubtitle(index: nil, codec: "srt", external: true, path: "b.en.srt")
            ]
        )
        let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: version,
            explicitFFmpegIndex: nil,
            explicitCombinedIndex: nil,
            preferredLanguage: "en",
            mode: .always,
            showForced: false,
            trackSignature: nil,
            currentAudioLanguage: "ja"
        )
        XCTAssertEqual(
            intent,
            PlaybackSessionBridge.InitialProtocolV3SubtitleIntent(ffmpegStreamIndex: 3, combinedIndex: 2),
            "the embedded English track (stream 3) is combined ordinal 2 and must win over both externals"
        )

        let inventory = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(
            plan: makePlan(
                container: "mkv",
                subtitleInventory: [
                    makeInventoryItem(combinedIndex: 0, source: "external"),
                    makeInventoryItem(combinedIndex: 1, source: "external"),
                    makeInventoryItem(combinedIndex: 2, source: "embedded"),
                    makeInventoryItem(combinedIndex: 3, source: "downloaded")
                ]
            ),
            version: version
        )
        let postLoad = SubtitleAutoResolver.resolve(.init(
            preferredLanguage: "en",
            mode: .always,
            showForced: false,
            trackSignature: nil,
            availableSubtitles: inventory,
            currentAudioLanguage: "ja"
        ))
        guard case .select(let postLoadPick) = postLoad else {
            return XCTFail("post-load resolver must select a track, got \(postLoad)")
        }
        XCTAssertEqual(postLoadPick.srcId, 2, "the post-load pick must be the same combined ordinal")
        XCTAssertEqual(inventory.map(\.isDownloaded), [false, false, false, true])

        // The same preference over the plan inventory must land on the same ordinal.
        let indexed = SubtitleTrackCandidates.indexedPlayerTracks(from: version.subtitleTracks ?? [])
        XCTAssertEqual(indexed.map(\.ordinal), [0, 1, 2, 3], "ordinals follow the combined order, not catalog offsets")
        let candidates = indexed.map(\.track)
        XCTAssertEqual(candidates.map(\.isExternal), [true, true, false, false])
        XCTAssertEqual(candidates.map(\.srcId), [0, 1, nil, nil])
        XCTAssertEqual(candidates.map(\.ffIndex), [nil, nil, 3, 4])
    }

    func testInitialAutoSubtitleIntentKeepsEmbeddedStreamZero() {
        // `index,omitempty` drops a zero stream index on the wire; an embedded
        // row with no index is stream 0 and must stay a candidate.
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: nil, codec: "subrip", external: false, path: nil)
            ]
        )
        XCTAssertEqual(
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version,
                explicitFFmpegIndex: nil,
                explicitCombinedIndex: nil,
                preferredLanguage: "en",
                mode: .always,
                showForced: false,
                trackSignature: nil,
                currentAudioLanguage: "ja"
            ),
            PlaybackSessionBridge.InitialProtocolV3SubtitleIntent(ffmpegStreamIndex: 0, combinedIndex: 0)
        )
    }

    func testInitialAutoSubtitleIntentIsFrozenIntoProtocolV3Plan() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: nil, codec: "srt", external: true, path: "movie.en.srt"),
                makeSubtitle(index: 2, codec: "subrip", external: false, path: nil),
                makeSubtitle(
                    index: 4,
                    codec: "hdmv_pgs_subtitle",
                    external: false,
                    path: nil,
                    forced: true,
                    isDefault: true
                )
            ]
        )

        XCTAssertEqual(
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version,
                explicitFFmpegIndex: nil,
                explicitCombinedIndex: nil,
                preferredLanguage: nil,
                mode: nil,
                showForced: false,
                trackSignature: nil,
                currentAudioLanguage: nil
            ),
            PlaybackSessionBridge.InitialProtocolV3SubtitleIntent(
                ffmpegStreamIndex: 4,
                combinedIndex: 2
            )
        )

        let accessibilityVersion = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 2, codec: "subrip", external: false, path: nil),
                makeSubtitle(
                    index: 4,
                    codec: "subrip",
                    external: false,
                    path: nil,
                    hearingImpaired: true
                )
            ]
        )
        XCTAssertEqual(
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: accessibilityVersion,
                explicitFFmpegIndex: nil,
                explicitCombinedIndex: nil,
                preferredLanguage: "en",
                mode: .always,
                showForced: false,
                preferAccessibilityTracks: true,
                disableWhenNoLanguageMatch: true,
                trackSignature: nil,
                currentAudioLanguage: "ja"
            ),
            PlaybackSessionBridge.InitialProtocolV3SubtitleIntent(
                ffmpegStreamIndex: 4,
                combinedIndex: 1
            )
        )
        XCTAssertEqual(
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version,
                explicitFFmpegIndex: -1,
                explicitCombinedIndex: nil,
                preferredLanguage: nil,
                mode: nil,
                showForced: false,
                trackSignature: nil,
                currentAudioLanguage: nil
            ),
            PlaybackSessionBridge.InitialProtocolV3SubtitleIntent(
                ffmpegStreamIndex: nil,
                combinedIndex: nil
            )
        )
    }

    /// The attested profile for macOS and unknown models. Hardware codecs and
    /// HDR come from the platform probes, so only the parts that do not
    /// depend on the test host are pinned here.
    func testPlatformAttestedCapabilitiesAreNeutralAndOutputScoped() throws {
        let snapshot = ApplePlaybackV3Capabilities.snapshot(videoCapabilityMode: .platformAttested)
        XCTAssertEqual(snapshot.context.protocolVersion, 3)
        #if os(tvOS)
        XCTAssertEqual(snapshot.context.device.platform, "tvos")
        #else
        XCTAssertEqual(snapshot.context.device.platform, "ios")
        #endif
        XCTAssertEqual(
            Set(snapshot.context.deliveries.keys),
            [
                PlaybackProtocolV3.DeliveryClass.originalHTTP,
                PlaybackProtocolV3.DeliveryClass.progressive,
                PlaybackProtocolV3.DeliveryClass.hls
            ]
        )
        XCTAssertEqual(
            snapshot.capabilities.videoEvidence,
            PlaybackProtocolV3.Evidence.platformAttested
        )
        XCTAssertEqual(
            snapshot.capabilities.audioEvidence,
            PlaybackProtocolV3.Evidence.declared
        )
        XCTAssertTrue(
            ApplePlaybackV3Capabilities.features.contains(
                PlaybackProtocolV3.softwareVideoDecodeFeature
            )
        )
        XCTAssertEqual(
            Set(snapshot.capabilities.videoDecode.filter { !$0.hardware }.map(\.codec)),
            Set(["h264", "av1", "vp9", "mpeg2video", "vc1"])
        )
        XCTAssertEqual(snapshot.capabilities.videoDecode.first?.profiles, [])
        XCTAssertEqual(snapshot.capabilities.videoDecode.first?.levels, [])
        XCTAssertEqual(
            snapshot.context.deliveries[PlaybackProtocolV3.DeliveryClass.progressive]?.videoCodecs,
            AppleDecodeCapabilities.packagedVideoCodecs
        )
        XCTAssertTrue(snapshot.outputContextId?.hasPrefix("apple:") == true)
        XCTAssertTrue(snapshot.outputDiagnosticsLogFields.contains("hdrOutputEligible="))
        XCTAssertTrue(snapshot.outputDiagnosticsLogFields.contains("dvModes="))
        XCTAssertFalse(snapshot.outputDiagnosticsLogFields.contains("output."))

        let hdrDetails = try XCTUnwrap(snapshot.capabilities.hdrDetails)
        for (name, delivery) in snapshot.context.deliveries {
            XCTAssertEqual(delivery.hdrDetails, hdrDetails, "delivery \(name) disagrees on HDR")
            XCTAssertEqual(delivery.audioPassthroughCodecs, [])
        }
        let original = try XCTUnwrap(
            snapshot.context.deliveries[PlaybackProtocolV3.DeliveryClass.originalHTTP]
        )
        XCTAssertTrue(original.subtitles.embeddedBitmap)
        XCTAssertFalse(original.subtitles.sidecarBitmap)
        XCTAssertTrue(original.subtitles.assStyling)
        XCTAssertTrue(original.subtitles.fontAttachments)
        for delivery in snapshot.context.deliveries.values {
            XCTAssertEqual(delivery.features, [])
            XCTAssertFalse(delivery.authHeaderRefresh)
        }
    }

    func testServerPackagedDeliveriesUseConservativeCodecClaims() throws {
        let snapshot = ApplePlaybackV3Capabilities.snapshot()
        for deliveryClass in [
            PlaybackProtocolV3.DeliveryClass.progressive,
            PlaybackProtocolV3.DeliveryClass.hls
        ] {
            let delivery = try XCTUnwrap(snapshot.context.deliveries[deliveryClass])
            XCTAssertEqual(delivery.videoCodecs, AppleDecodeCapabilities.packagedVideoCodecs)
        }
    }

    func testWatchPartySourceLockSurvivesAPIv2WireProjection() throws {
        let snapshot = ApplePlaybackV3Capabilities.snapshot()
        let request = PlaybackV3StartRequest(
            protocolVersion: 3,
            clientFeatures: ApplePlaybackV3Capabilities.features,
            fileId: 42,
            profileId: "profile-1",
            playbackAttemptId: "apple-party:test",
            qualityPreference: "auto",
            subtitleFidelityPreference: "preserve",
            progressPersistence: nil,
            startPosition: 123.5,
            audioTrackId: nil,
            audioTrackIndex: nil,
            subtitleTrackId: nil,
            subtitleTrackIndex: nil,
            metered: false,
            bandwidthEstimateKbps: nil,
            bandwidthCapKbps: nil,
            clientCapabilities: snapshot.capabilities,
            clientPlaybackContext: snapshot.context,
            allowAlternateVersions: false
        )
        let object = try encodedObject(APIv2PlaybackStartBody(request, installationID: "installation"))
        XCTAssertEqual(object["allow_alternate_versions"] as? Bool, false)
        XCTAssertEqual(object["file_id"] as? String, "42")
        XCTAssertEqual(object["start_position"] as? Double, 123.5)
    }

    func testWatchPartyRequiresAvailableExactSourceAndAuthoritativePosition() {
        XCTAssertNoThrow(try PlaybackSessionBridge.validateFixedSource(
            requestedFileId: 42, availableFileIds: [10, 42], position: 0
        ))
        XCTAssertThrowsError(try PlaybackSessionBridge.validateFixedSource(
            requestedFileId: 42, availableFileIds: [10], position: 5
        ))
        let invalidPositions: [Double?] = [nil, -Double.infinity, Double.nan, -1]
        for position in invalidPositions {
            XCTAssertThrowsError(try PlaybackSessionBridge.validateFixedSource(
                requestedFileId: 42, availableFileIds: [42], position: position
            ))
        }
    }

    func testWatchPartyRecoveryRetainsSourceLock() {
        var request = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        request.libraryId = 8
        request.allowAlternateVersions = false
        let recovered = request.copyForRecovery(
            preferredFileId: 42, preferredAudioTrackIndex: 2,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            offlineDownloadId: nil
        )
        XCTAssertEqual(recovered.allowAlternateVersions, false)
        XCTAssertEqual(recovered.preferredFileId, 42)
        XCTAssertEqual(recovered.libraryId, 8)
    }

    func testWatchPartyGuestPlayPausePermissionNeverAllowsSeek() {
        XCTAssertTrue(WatchPartyPlaybackAction.play.isPermitted(canPlayPause: true, canSeek: false))
        XCTAssertTrue(WatchPartyPlaybackAction.pause.isPermitted(canPlayPause: true, canSeek: false))
        XCTAssertFalse(WatchPartyPlaybackAction.seek(10).isPermitted(canPlayPause: true, canSeek: false))
        XCTAssertFalse(WatchPartyPlaybackAction.play.isPermitted(canPlayPause: false, canSeek: false))
        XCTAssertTrue(WatchPartyPlaybackAction.seek(10).isPermitted(canPlayPause: true, canSeek: true))
    }

    func testWatchPartyDriftBelowTheHardSeekBandConvergesByRate() {
        XCTAssertFalse(WatchPartyCorrection.seeks(drift: .nan))
        for drift in [0.3, 0.5, 1, 3, 4.9, -0.5, -2, -4.9] {
            XCTAssertFalse(WatchPartyCorrection.seeks(drift: drift), "drift \(drift) seeked")
        }
        for drift in [0.5, 1, 3, 4.9, -0.5, -2, -4.9] {
            let rate = WatchPartyCorrection.nudge(drift: drift, currentRate: 1)
            XCTAssertEqual(rate > 1, drift > 0, "drift \(drift) moved the wrong way at \(rate)")
        }
        XCTAssertTrue(WatchPartyCorrection.seeks(drift: 5.1))
        XCTAssertTrue(WatchPartyCorrection.seeks(drift: -5.1))
    }

    #if os(tvOS)
    func testTimelineSelectCannotPauseTheRoomWithoutSeekPermission() {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        player.duration = 100
        player.chapters = [.init(index: 0, title: nil, time: 0)]
        var requests: [WatchPartyPlaybackAction] = []
        adapter.onUserTransport = { action, _, _ in requests.append(action); return true }
        adapter.canSeek = false
        for canPlayPause in [false, true] {
            adapter.canPlayPause = canPlayPause
            XCTAssertFalse(player.offersChapterJumps)
            XCTAssertNil(player.openTimelineSelection())
            XCTAssertFalse(player.isScrubbing)
            XCTAssertTrue(requests.isEmpty)
        }

        adapter.canSeek = true
        XCTAssertTrue(player.offersChapterJumps)
        XCTAssertNotNil(player.openTimelineSelection())
        XCTAssertTrue(player.isScrubbing)
        XCTAssertEqual(requests, [.pause])
    }
    #endif

    func testWatchPartyScrubResumeIsPartOfTheSeekRequest() {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        adapter.canSeek = true
        var requests: [(WatchPartyPlaybackAction, Bool)] = []
        adapter.onUserTransport = { action, _, paused in requests.append((action, paused)); return true }
        player.duration = 100
        player.beginScrub(fraction: 0.5)
        player.endScrub(resumePlayback: true)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.0, .seek(50))
        XCTAssertEqual(requests.first?.1, false)
        XCTAssertFalse(player.isScrubbing)
    }

    func testWatchPartySeekRequestHoldsItsTargetAndSkipsBuildOnIt() async throws {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        adapter.canSeek = true
        var seeks: [WatchPartyPlaybackAction] = []
        adapter.onUserTransport = { action, _, _ in seeks.append(action); return true }
        player.currentTime = 23
        player.duration = 600
        // The room runs the seek a lead later; the timeline holds the target.
        player.seekTo(seconds: 50)
        XCTAssertEqual(seeks, [.seek(50)])
        XCTAssertEqual(player.currentTime, 50)
        // A skip pressed before the room's seek arrives builds on the target,
        // not on the position the room is about to move away from.
        player.skipForward(10)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(seeks, [.seek(50), .seek(60)])
        XCTAssertEqual(player.currentTime, 60)
        // Progress saves where the engine plays, not a target the room has
        // not run and may never run.
        XCTAssertEqual(player.progressReportPosition, player.watchPartyPlaybackSnapshot.sourceTime)
        XCTAssertNotEqual(player.progressReportPosition, 60)
    }

    func testWatchPartyHeldSeekEndsWhenItsRoomSeekIsReplacedOrTheConnectionDrops() {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        adapter.canSeek = true
        adapter.onUserTransport = { _, _, _ in true }
        player.currentTime = 23
        player.duration = 600
        let engine = player.watchPartyPlaybackSnapshot.sourceTime
        player.seekTo(seconds: 50)
        XCTAssertEqual(player.currentTime, 50)
        // A correction the room sent before its seek leaves the request held,
        // and so does the room's seek for an earlier skip in a burst.
        adapter.roomCommandStarts(seekingTo: nil)
        adapter.roomSeekArrived(at: 30)
        adapter.roomCommandStarts(seekingTo: 30)
        adapter.roomCommandStarts(seekingTo: nil)
        XCTAssertEqual(player.currentTime, 50)
        // The room's seek to 50 arrives. When it runs it answers the request.
        adapter.roomSeekArrived(at: 50)
        adapter.roomCommandStarts(seekingTo: 50)
        XCTAssertEqual(player.currentTime, 50)
        // The host pauses before that seek runs: the pause replaces it, so
        // the seek never runs here and the timeline returns to the engine.
        adapter.roomCommandStarts(seekingTo: nil)
        XCTAssertEqual(player.currentTime, engine)
        XCTAssertEqual(player.progressReportPosition, engine)
        // A lost connection releases a held request too.
        player.seekTo(seconds: 80)
        XCTAssertEqual(player.currentTime, 80)
        adapter.releaseHeldSeek()
        XCTAssertEqual(player.currentTime, engine)
    }

    func testWatchPartySeekRequestTheSessionDropsDoesNotHoldTheTimeline() async throws {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        adapter.canSeek = true
        var seeks: [WatchPartyPlaybackAction] = []
        // Disconnected or not attached yet: the session drops the request.
        adapter.onUserTransport = { action, _, _ in seeks.append(action); return false }
        player.currentTime = 23
        player.duration = 600
        XCTAssertEqual(adapter.submit(.seek(40)), .dropped)
        player.seekTo(seconds: 50)
        XCTAssertEqual(player.currentTime, 23)
        XCTAssertEqual(player.progressReportPosition, 23)
        // The next skip builds on the engine's position, not the dropped target.
        player.skipForward(10)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(seeks, [.seek(40), .seek(50), .seek(33)])
        XCTAssertEqual(player.currentTime, 23)
    }

    func testWatchPartyGuestSeekCannotMutateLocalPlayhead() {
        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        player.currentTime = 23
        player.duration = 100
        var requests = 0
        adapter.onUserTransport = { _, _, _ in requests += 1; return true }
        player.seekTo(seconds: 50)
        player.beginHoldSeek(forward: true)
        XCTAssertEqual(player.currentTime, 23)
        XCTAssertEqual(requests, 0)
        XCTAssertFalse(player.isHoldSeeking)
    }

    func testTerminalStartRouteEventIsSessionlessAndAttemptScoped() {
        let snapshot = ApplePlaybackV3Capabilities.audiobookSnapshot()
        let event = PlaybackSessionBridge.terminalStartRouteEvent(
            playbackAttemptId: "apple:attempt-terminal",
            snapshot: snapshot,
            terminal: PlaybackV3Terminal(
                reason: "adaptation_unavailable",
                message: "No executable route is available.",
                retryable: false
            )
        )

        XCTAssertEqual(event.protocolVersion, 3)
        XCTAssertEqual(event.playbackAttemptId, "apple:attempt-terminal")
        XCTAssertEqual(event.event, "terminal")
        XCTAssertEqual(event.fallbackReason, "adaptation_unavailable")
        XCTAssertEqual(event.outputContextId, snapshot.outputContextId)
        XCTAssertNil(event.sessionId)
        XCTAssertNil(event.planId)
        XCTAssertNil(event.planAttemptId)
        XCTAssertNil(event.planAttemptKey)
        XCTAssertEqual(event.appliedQuirkIds, [])
        XCTAssertEqual(event.diagnostics["error_cause"], "No executable route is available.")
    }

    func testMissingPlaybackSessionIsAV2NotFoundOrAChangedInstallation() throws {
        func problem(_ status: Int, _ type: String) throws -> Error {
            APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(
                #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"t","status":\#(status),"detail":"d"}"#.utf8)))
        }
        XCTAssertTrue(PlaybackSessionBridge.isPlaybackSessionMissing(try problem(404, "not_found")))
        XCTAssertTrue(PlaybackSessionBridge.isPlaybackSessionMissing(try problem(409, "installation_changed")))
        XCTAssertFalse(PlaybackSessionBridge.isPlaybackSessionMissing(try problem(409, "progress_conflict")))
        XCTAssertFalse(PlaybackSessionBridge.isPlaybackSessionMissing(try problem(503, "dependency_unavailable")))
        // A v1-only server's plain 404 is update-required, not a lost session.
        XCTAssertFalse(PlaybackSessionBridge.isPlaybackSessionMissing(APIv2Error.serverUpdateRequired))
        XCTAssertFalse(PlaybackSessionBridge.isPlaybackSessionMissing(HTTPError.http(statusCode: 404, body: "Not found")))
    }

    func testAServerEndedSessionIsGoneNotMissingAndNamesWhy() throws {
        func problem(_ status: Int, _ type: String) throws -> Error {
            APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(
                #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"t","status":\#(status),"detail":"d"}"#.utf8)))
        }
        let cases: [(type: String, reason: PlaybackServerEndReason)] = [
            ("playback_session_ended", .administrator),
            ("playback_session_paused_timeout", .pausedTimeout)
        ]
        for (type, reason) in cases {
            let ended = try problem(410, type)
            XCTAssertEqual(PlaybackSessionBridge.serverEndReason(ended), reason, type)
            // A 410 means leave, never renew into a fresh session.
            XCTAssertFalse(PlaybackSessionBridge.isPlaybackSessionMissing(ended), type)
        }
        XCTAssertNil(PlaybackSessionBridge.serverEndReason(try problem(404, "not_found")))
        XCTAssertNil(PlaybackSessionBridge.serverEndReason(try problem(404, "playback_session_paused_timeout")))
        XCTAssertNil(PlaybackSessionBridge.serverEndReason(try problem(410, "gone")))
        XCTAssertNil(PlaybackSessionBridge.serverEndReason(HTTPError.http(statusCode: 410, body: "Gone")))
    }

    func testHDRAttestationDoesNotInventHDR10PlusOrMacDolbyVision() {
        let details = ApplePlaybackV3Capabilities.hdrDetails(
            hdr10: true,
            hlg: true,
            dolbyVision: false
        )
        XCTAssertTrue(details.hdr10)
        XCTAssertTrue(details.hlg)
        XCTAssertFalse(details.hdr10Plus)
        XCTAssertEqual(details.dolbyVisionProfiles, [])
    }

    func testEmptySubtitleInventoryStartsDownloadedIdentityAtZero() {
        XCTAssertEqual(PlayerViewModel.protocolV3DownloadedSubtitleOrdinals([]),
                       DownloadedSubtitleOrdinals(published: [:], next: 0))
    }

    /// Published downloaded rows keep the inventory's ordinal, read from the
    /// URL pin; burn-in-only tracks still count toward the next ordinal.
    func testSubtitleInventoryPublishesDownloadedOrdinalsByRowID() {
        func downloaded(_ index: Int, row: Int) -> PlaybackV3SubtitleInventoryItem {
            PlaybackV3SubtitleInventoryItem(
                trackId: "file:42:subtitle:\(index)", combinedIndex: index, source: "downloaded",
                codec: "srt", language: "en", label: nil, forced: false, default: false,
                hearingImpaired: false, delivery: "sidecar",
                url: "/api/v2/stream/s/subtitles/\(index).vtt?file_id=42&downloaded_subtitle_id=\(row)",
                fontBundleUrl: nil
            )
        }
        let ordinals = PlayerViewModel.protocolV3DownloadedSubtitleOrdinals([
            makeInventoryItem(combinedIndex: 0, source: "external"),
            makeInventoryItem(combinedIndex: 1, source: "embedded", delivery: "burn_in_only"),
            downloaded(2, row: 11),
            downloaded(3, row: 12),
        ])
        XCTAssertEqual(ordinals, DownloadedSubtitleOrdinals(published: ["11": 2, "12": 3], next: 4))
    }

    /// An audio switch re-runs the automatic subtitle pass while its own
    /// replan is still loading. A pick the new plan lacks (a burned-in track
    /// to replace or remove) must be held for that replan's exit, not dropped.
    func testAutomaticSubtitlePickDuringAReplanIsHeldUntilItCommits() {
        typealias Action = PlayerViewModel.AutomaticProtocolV3SubtitlePlanAction
        func action(pick: Int?, plan: Int?, committed: Bool, replanning: Bool) -> Action {
            PlayerViewModel.automaticProtocolV3SubtitlePlanAction(
                pickCombinedIndex: pick, planCombinedIndex: plan,
                loadCommitted: committed, replanInFlight: replanning
            )
        }
        // Replace the burned-in track, or turn it off, mid audio replan.
        XCTAssertEqual(action(pick: 5, plan: 3, committed: true, replanning: true), .holdUntilCommitted)
        XCTAssertEqual(action(pick: nil, plan: 3, committed: false, replanning: true), .holdUntilCommitted)
        // The start's own uncommitted load, as before.
        XCTAssertEqual(action(pick: 5, plan: 3, committed: false, replanning: false), .holdUntilCommitted)
        XCTAssertEqual(action(pick: 5, plan: 3, committed: true, replanning: false), .replan)
        XCTAssertEqual(action(pick: 3, plan: 3, committed: true, replanning: true), .keepPlan)
        XCTAssertEqual(action(pick: nil, plan: nil, committed: false, replanning: true), .keepPlan)
    }

    func testBurnInSelectionSurvivesInventoryBeforeAndAfterLoadEstablishes() async {
        let model = PlayerViewModel()
        let plan = makePlan(selectedSubtitleIndex: 3, subtitleMode: "burn_in",
            subtitleInventory: [makeInventoryItem(combinedIndex: 3, source: "embedded")])
        let rows = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan)
        let selectedID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)
        let request = PlayerViewModel.LoadRequest(
            contentId: "movie", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: -1, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        model.armAdoptedProtocolV3TrackIntent(plan: plan, request: request)
        model.subtitleTracks = rows
        // Inventory can publish repeatedly before finishLoad returns. Each
        // publication starts from the plan's selected row, then applies pending
        // renderer intent. The final pass must not mistake local-Off for Off.
        for established in [false, false, true, true] {
            model.selectedSubtitleId = rows.first(where: \.isSelected)?.trackId
            model.applyPendingSubtitleSelections(
                aetherSubtitleTracks: [], publishedSubtitleTracks: rows,
                loadIsEstablished: established
            )
            XCTAssertEqual(model.selectedSubtitleId, selectedID,
                           "Lost burn-in selection with established=\(established)")
            XCTAssertNil(model.aetherEngine.activeSubtitleTrackIndex)
            XCTAssertFalse(PlayerViewModel.serverSubtitlesDisabledForResume(
                selectedTrackID: model.selectedSubtitleId, hasExplicitChoice: true,
                pendingEmbeddedIndex: nil, pendingSidecarID: nil
            ))
        }
        // A subsequent explicit Off plan must still clear the menu selection.
        let off = makePlan(subtitleMode: "off")
        model.armAdoptedProtocolV3TrackIntent(plan: off, request: request)
        model.applyPendingSubtitleSelections(
            aetherSubtitleTracks: [], publishedSubtitleTracks: [], loadIsEstablished: true
        )
        XCTAssertNil(model.selectedSubtitleId)
        model.cleanup()
        await model.waitForCleanupCompletion()
    }

    /// silo-apple#337 C10: every access-token rotation on a header-authenticated
    /// original file reloads the same plan. Aether's load clears its subtitle
    /// selection and the plan's pending pick was spent on the first load, so
    /// the picker kept Spanish checked while cues stopped mid-playback.
    func testSamePlanReloadSelectsThePlanSubtitleAgain() async {
        let model = PlayerViewModel()
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 1, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 0, source: "embedded"),
                                makeInventoryItem(combinedIndex: 1, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 4))
        let rows = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan)
        let planRow = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 1)
        let engineRow = makePlayerSubtitle(trackId: planRow, isExternal: false, ffIndex: 4, srcId: nil)
        let request = PlayerViewModel.LoadRequest(
            contentId: "episode", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        // The first load spends the plan's pick.
        model.armAdoptedProtocolV3TrackIntent(plan: plan, request: request)
        model.subtitleTracks = rows
        model.selectedSubtitleId = planRow
        model.applyPendingSubtitleSelections(
            aetherSubtitleTracks: [engineRow], publishedSubtitleTracks: rows, loadIsEstablished: true
        )

        let rearmed = model.armProtocolV3SubtitleIntentForSamePlanReload(plan: plan, request: request)
        XCTAssertEqual(rearmed?.embeddedSubtitleIndex, 4, "The reload must select the plan's stream again")
        model.applyPendingSubtitleSelections(
            aetherSubtitleTracks: [engineRow], publishedSubtitleTracks: rows, loadIsEstablished: true
        )
        XCTAssertEqual(model.selectedSubtitleId, planRow)

        // A plan that mounts a sidecar artifact re-arms that artifact instead.
        let sidecarPlan = makePlan(container: "mkv", selectedSubtitleIndex: 3, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 3, source: "external")])
        let version = makeVersion(container: "mkv", videoCodec: "h264", audioCodec: "aac")
        model.selectedSubtitleId = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)
        let sidecar = model.armProtocolV3SubtitleIntentForSamePlanReload(
            plan: sidecarPlan,
            request: request.adoptingProtocolV3Intent(
                plan: sidecarPlan, selectedVersion: version
            )
        )
        XCTAssertEqual(sidecar?.sidecarSubtitleTrackId, SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3))
        XCTAssertNil(sidecar?.embeddedSubtitleIndex)
        model.cleanup()
        await model.waitForCleanupCompletion()
    }

    /// The same reload must not swap a subtitle the plan does not own for the
    /// plan's: those selections are restored by their own paths.
    func testSamePlanReloadLeavesSubtitlesThePlanDoesNotOwn() async {
        let plan = makePlan(container: "mkv", selectedSubtitleIndex: 1, subtitleMode: "render",
            subtitleInventory: [makeInventoryItem(combinedIndex: 1, source: "embedded")],
            embeddedSubtitle: PlaybackV3EmbeddedSubtitle(streamIndex: 4))
        let planRow = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 1)
        let live = SubtitleTrackIdSpace.makeAILiveTrackId(0)
        let owned = { (selected: Int64?, local: Bool) in
            PlayerViewModel.protocolV3SubtitleSelectionIsPlanOwned(
                plan: plan, selectedSubtitleID: selected, hasLocalSelection: local
            )
        }
        XCTAssertTrue(owned(planRow, false))
        XCTAssertFalse(owned(planRow, true), "A local pick is restored by its own path")
        XCTAssertFalse(owned(live, false), "A live AI track is rendered outside the engine")
        XCTAssertFalse(owned(SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 9), false),
                       "A sidecar this session created is not in the plan")
        let off = makePlan(subtitleMode: "off")
        XCTAssertTrue(PlayerViewModel.protocolV3SubtitleSelectionIsPlanOwned(
            plan: off, selectedSubtitleID: nil, hasLocalSelection: false))
        XCTAssertFalse(PlayerViewModel.protocolV3SubtitleSelectionIsPlanOwned(
            plan: off, selectedSubtitleID: live, hasLocalSelection: false))

        // A credential reload while a live AI track is showing keeps it.
        let model = PlayerViewModel()
        let rows = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan)
        let request = PlayerViewModel.LoadRequest(
            contentId: "episode", preferredFileId: 42, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        model.subtitleTracks = rows
        model.selectedSubtitleId = live
        XCTAssertNil(model.armProtocolV3SubtitleIntentForSamePlanReload(plan: plan, request: request))
        model.applyPendingSubtitleSelections(
            aetherSubtitleTracks: [makePlayerSubtitle(trackId: planRow, isExternal: false, ffIndex: 4, srcId: nil)],
            publishedSubtitleTracks: rows, loadIsEstablished: true
        )
        XCTAssertEqual(model.selectedSubtitleId, live)
        model.cleanup()
        await model.waitForCleanupCompletion()
    }

    func testV3ReplanRestoresServerRenderedSubtitleAsDisplayOnlySelection() {
        let sidecarId = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)

        XCTAssertEqual(
            PlayerViewModel.protocolV3SidecarRestoreIntent(
                snapshot: sidecarId,
                selectedSubtitleIndex: 3,
                subtitleMode: "render"
            ),
            .renderLocally(sidecarId)
        )
        XCTAssertEqual(
            PlayerViewModel.protocolV3SidecarRestoreIntent(
                snapshot: sidecarId,
                selectedSubtitleIndex: 3,
                subtitleMode: "burn_in"
            ),
            .serverRendered(sidecarId)
        )
        XCTAssertNil(PlayerViewModel.protocolV3SidecarRestoreIntent(
            snapshot: sidecarId,
            selectedSubtitleIndex: 3,
            subtitleMode: "off"
        ))
        XCTAssertNil(PlayerViewModel.protocolV3SidecarRestoreIntent(
            snapshot: sidecarId,
            selectedSubtitleIndex: 4,
            subtitleMode: "burn_in"
        ))
        XCTAssertNil(PlayerViewModel.protocolV3SidecarRestoreIntent(
            snapshot: sidecarId,
            selectedSubtitleIndex: 4,
            subtitleMode: "render"
        ))
    }

    /// The one resolver every V3 subtitle consumer shares. Order matches the
    /// Android `resolvedSelectedSubtitleIndex`, with the Apple-only
    /// `subtitle.track_id` fallback strictly last.
    func testSelectedSubtitleInventoryItemResolutionOrder() {
        let inventory = [
            makeInventoryItem(combinedIndex: 0, source: "external"),
            makeInventoryItem(combinedIndex: 1, source: "embedded"),
            makeInventoryItem(combinedIndex: 2, source: "embedded"),
        ]

        // The ordinal wins even when the identity names another row.
        let byIndex = makePlan(
            selectedSubtitleIdentity: PlaybackV3TrackIdentity(
                id: "file:42:subtitle:0",
                index: 2
            ),
            subtitleMode: "render",
            subtitleInventory: inventory
        )
        XCTAssertEqual(byIndex.selectedSubtitleInventoryItem?.combinedIndex, 2)
        XCTAssertEqual(byIndex.selectedSubtitleCombinedIndex, 2)

        // No ordinal: the stable server identity resolves the row.
        let byIdentity = makePlan(
            selectedSubtitleIdentity: PlaybackV3TrackIdentity(
                id: "file:42:subtitle:1",
                index: nil
            ),
            subtitleMode: "render",
            subtitleInventory: inventory
        )
        XCTAssertEqual(byIdentity.selectedSubtitleInventoryItem?.combinedIndex, 1)
        XCTAssertEqual(byIdentity.selectedSubtitleCombinedIndex, 1)

        // Transitional plan: only the decision's own track id is available.
        let byDecisionTrackId = makePlan(
            decisionSubtitleTrackId: "file:42:subtitle:2",
            subtitleMode: "render",
            subtitleInventory: inventory
        )
        XCTAssertEqual(byDecisionTrackId.selectedSubtitleInventoryItem?.combinedIndex, 2)

        // Nothing names a published row.
        let unresolved = makePlan(
            selectedSubtitleIdentity: PlaybackV3TrackIdentity(
                id: "file:42:subtitle:9",
                index: nil
            ),
            subtitleMode: "render",
            subtitleInventory: inventory
        )
        XCTAssertNil(unresolved.selectedSubtitleInventoryItem)
        XCTAssertNil(unresolved.selectedSubtitleCombinedIndex)
    }

    /// A plan that names its subtitle by identity alone still marks that row
    /// selected — otherwise the picker reads "Off" over visible captions and
    /// the next replan drops them for real. `off` still selects nothing.
    func testSubtitlePickerSelectsResolvedRowWithoutASelectedOrdinal() {
        let inventory = [
            makeInventoryItem(combinedIndex: 0, source: "external"),
            makeInventoryItem(combinedIndex: 1, source: "embedded"),
        ]
        let identity = PlaybackV3TrackIdentity(id: "file:42:subtitle:1", index: nil)

        let rendered = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(
            plan: makePlan(
                selectedSubtitleIdentity: identity,
                subtitleMode: "render",
                subtitleInventory: inventory
            )
        )
        XCTAssertEqual(rendered.filter(\.isSelected).map(\.srcId), [1])

        let off = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(
            plan: makePlan(
                selectedSubtitleIdentity: identity,
                subtitleMode: "off",
                subtitleInventory: inventory
            )
        )
        XCTAssertTrue(off.allSatisfy { !$0.isSelected })
    }

    func testV3AudioPickerFallsBackToCatalogInventoryWhenAetherPublishesNone() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "eac3",
            audioTracks: [
                makeAudio(index: 2, codec: "eac3", isDefault: true),
                makeAudio(index: 5, codec: "aac", isDefault: false),
            ]
        )

        let tracks = ApplePlaybackV3PlanAdapter.audioPickerTracks(
            aetherTracks: [],
            plan: makePlan(selectedAudioIndex: 1),
            version: version
        )

        XCTAssertEqual(tracks.map(\.trackId), [0, 1])
        XCTAssertEqual(tracks.map(\.ffIndex), [2, 5])
        XCTAssertEqual(tracks.map(\.srcId), [0, 1])
        XCTAssertEqual(tracks.filter(\.isSelected).map(\.trackId), [1])
    }

    /// Direct play runs through Aether's own demux, whose audio tracks are
    /// the file's, so they stay authoritative there.
    func testV3AudioPickerKeepsAetherInventoryWhenAvailable() {
        let aetherTrack = PlayerTrack(
            trackId: 7,
            kind: .audio,
            title: "Engine track",
            lang: "en",
            codec: "flac",
            audioChannelCount: 2,
            bitrate: nil,
            isDefault: true,
            isForced: false,
            isHearingImpaired: false,
            isExternal: false,
            isSelected: true,
            ffIndex: 7,
            srcId: 0
        )
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "eac3",
            audioTracks: [makeAudio(index: 2, codec: "eac3", isDefault: true)]
        )

        XCTAssertEqual(
            ApplePlaybackV3PlanAdapter.audioPickerTracks(
                aetherTracks: [aetherTrack],
                plan: makePlan(delivery: PlaybackProtocolV3.PlanDelivery.originalHTTP, selectedAudioIndex: 0),
                version: version
            ),
            [aetherTrack]
        )
    }

    /// A server remux or transcode carries only the one stream the plan
    /// selected: on server HLS the remote-HLS bypass publishes AVPlayer's
    /// packaged rendition as an audio track (ids from 400000), and the
    /// progressive remux demuxes to a single track at ordinal 0. That row
    /// must not replace the file's tracks or leak its ordinal into a pick: a
    /// replan from a progressive remux of the file's second track sent the
    /// first (bedroom Apple TV: English became Portuguese).
    func testV3AudioPickerUsesTheFilesTracksWhereTheServerMapsOneStream() {
        let bypassRendition = PlayerTrack(
            trackId: 400_000,
            kind: .audio,
            title: "EN (aac)",
            lang: "en",
            codec: "aac",
            audioChannelCount: 2,
            bitrate: nil,
            isDefault: true,
            isForced: false,
            isHearingImpaired: false,
            isExternal: false,
            isSelected: true,
            ffIndex: 400_000,
            srcId: 0
        )
        let version = makeVersion(
            container: "mkv",
            videoCodec: "hevc",
            audioCodec: "truehd",
            audioTracks: [
                makeAudio(index: 1, codec: "truehd", isDefault: true),
                makeAudio(index: 2, codec: "ac3", isDefault: false),
            ]
        )

        for (delivery, streamProtocol) in [
            (PlaybackProtocolV3.PlanDelivery.remuxProgressive, "http_progressive"),
            (PlaybackProtocolV3.PlanDelivery.remuxHLS, "hls"),
            (PlaybackProtocolV3.PlanDelivery.transcodeHLS, "hls"),
        ] {
            let plan = makePlan(delivery: delivery, streamProtocol: streamProtocol, selectedAudioIndex: 1)

            let tracks = ApplePlaybackV3PlanAdapter.audioPickerTracks(
                aetherTracks: [bypassRendition],
                plan: plan,
                version: version
            )
            XCTAssertEqual(tracks.map(\.trackId), [0, 1], delivery)
            XCTAssertEqual(tracks.map(\.srcId), [0, 1], delivery)
            XCTAssertEqual(tracks.map(\.ffIndex), [1, 2], delivery)
            XCTAssertEqual(tracks.filter(\.isSelected).map(\.trackId), [1], delivery)

            // Without a catalog version there is nothing server-addressable
            // to offer, so the rendition is withheld rather than shown.
            XCTAssertEqual(
                ApplePlaybackV3PlanAdapter.audioPickerTracks(
                    aetherTracks: [bypassRendition],
                    plan: plan,
                    version: nil
                ),
                [],
                delivery
            )
        }
    }

    /// `convert` mounts an artifact exactly like `render` does, so every gate
    /// that arms the local selection must accept it. Treating it as "not
    /// locally rendered" arms explicit Off over a mounted artifact.
    func testConvertModeArmsTheLocallyMountedSubtitle() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: 5, codec: "ass", external: false, path: nil)
            ]
        )
        let plan = makePlan(
            selectedAudioIndex: 0,
            selectedSubtitleIndex: 0,
            subtitleMode: "convert",
            subtitleInventory: [
                makeInventoryItem(combinedIndex: 0, source: "embedded")
            ]
        )
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie-1",
            preferredFileId: 42,
            preferredAudioTrackIndex: 0,
            preferredSubtitleTrackIndex: nil,
            preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: true
        )
        let adopted = original.adoptingProtocolV3Intent(
            plan: plan,
            selectedVersion: version
        )
        let intent = PlayerViewModel.protocolV3PendingTrackIntent(
            plan: plan,
            request: adopted
        )

        XCTAssertEqual(
            adopted.preferredSidecarSubtitleTrackId,
            SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 0)
        )
        XCTAssertEqual(intent.sidecarSubtitleTrackId, adopted.preferredSidecarSubtitleTrackId)
        XCTAssertNotEqual(
            intent.embeddedSubtitleIndex,
            -1,
            "a converted artifact is mounted, so the intent must not arm explicit Off"
        )

        let sidecarId = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 0)
        XCTAssertEqual(
            PlayerViewModel.protocolV3SidecarRestoreIntent(
                snapshot: sidecarId,
                selectedSubtitleIndex: 0,
                subtitleMode: "convert"
            ),
            .renderLocally(sidecarId)
        )
    }

    /// An embedded picker row has to carry its real FFmpeg stream index or the
    /// persisted pick falls through to the explicit-Off sentinel.
    func testEmbeddedPickerRowsCarryTheirFFmpegStreamIndex() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "aac",
            subtitleTracks: [
                makeSubtitle(index: nil, codec: "srt", external: true, path: "/movie.en.srt"),
                makeSubtitle(index: 2, codec: "subrip", external: false, path: nil),
                makeSubtitle(index: 5, codec: "pgs", external: false, path: nil),
            ]
        )
        let plan = makePlan(
            selectedSubtitleIndex: 1,
            subtitleMode: "render",
            subtitleInventory: [
                makeInventoryItem(combinedIndex: 0, source: "external"),
                makeInventoryItem(combinedIndex: 1, source: "embedded"),
                makeInventoryItem(combinedIndex: 2, source: "embedded", delivery: "burn_in_only"),
            ]
        )

        let tracks = ApplePlaybackV3PlanAdapter.subtitlePickerTracks(
            plan: plan,
            version: version
        )
        XCTAssertEqual(tracks.map(\.ffIndex), [nil, 2, 5])
        XCTAssertEqual(tracks.map(\.isExternal), [true, false, false])
        // The published id space is unchanged: rows stay sidecar-space and
        // still resolve back to their combined ordinal.
        XCTAssertEqual(
            tracks.map {
                ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                    for: $0,
                    in: version,
                    inventory: plan.subtitle.inventory
                )
            },
            [0, 1, 2]
        )

        // Without a version there is nothing to translate against.
        XCTAssertTrue(
            ApplePlaybackV3PlanAdapter.subtitlePickerTracks(plan: plan)
                .allSatisfy { $0.ffIndex == nil }
        )
    }

    func testV3AudioIntentOverridesBackendDefaultAfterReplan() {
        let version = makeVersion(
            container: "mkv",
            videoCodec: "h264",
            audioCodec: "truehd",
            audioTracks: [
                makeAudio(index: 0, codec: "truehd", isDefault: true),
                makeAudio(index: 1, codec: "ac3", isDefault: false)
            ]
        )
        let original = PlayerViewModel.LoadRequest(
            contentId: "movie-1",
            preferredFileId: 42,
            preferredAudioTrackIndex: 0,
            preferredSubtitleTrackIndex: -1,
            preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        let adopted = original.adoptingProtocolV3Intent(
            plan: makePlan(selectedAudioIndex: 1),
            selectedVersion: version
        )

        let intent = PlayerViewModel.protocolV3PendingTrackIntent(
            plan: makePlan(selectedAudioIndex: 1),
            request: adopted
        )

        XCTAssertEqual(adopted.preferredAudioTrackIndex, 1)
        XCTAssertEqual(intent.audioIndex, 1)
        XCTAssertEqual(intent.embeddedSubtitleIndex, -1)
        XCTAssertNil(intent.sidecarSubtitleTrackId)
    }

    func testAudiobookFeaturesDoNotClaimSeekReanchor() {
        XCTAssertFalse(
            ApplePlaybackV3Capabilities.audiobookFeatures.contains(
                PlaybackProtocolV3.seekReanchorFeature
            )
        )
        // Video starts claim the paused-timeout answer; audiobooks never do.
        XCTAssertTrue(
            ApplePlaybackV3Capabilities.startFeatures(authorizedMediaOrigins: false).contains(
                PlaybackProtocolV3.pausedTimeoutFeature
            )
        )
        XCTAssertFalse(
            ApplePlaybackV3Capabilities.audiobookFeatures.contains(
                PlaybackProtocolV3.pausedTimeoutFeature
            )
        )
        XCTAssertTrue(
            ApplePlaybackV3Capabilities.audiobookFeatures.contains(
                PlaybackProtocolV3.planFeature
            )
        )
        XCTAssertTrue(
            ApplePlaybackV3Capabilities.audiobookFeatures.contains(
                PlaybackProtocolV3.headerAuthenticatedMediaFeature
            )
        )
        XCTAssertFalse(
            ApplePlaybackV3Capabilities.audiobookFeatures.contains(
                PlaybackProtocolV3.softwareVideoDecodeFeature
            )
        )
    }

    func testAudiobookSnapshotOnlyAdvertisesAudioOnlyAetherRoutes() throws {
        let snapshot = ApplePlaybackV3Capabilities.audiobookSnapshot(
            videoCapabilityMode: .aetherDeclared
        )
        XCTAssertEqual(snapshot.capabilities.videoEvidence, PlaybackProtocolV3.Evidence.declared)
        XCTAssertEqual(snapshot.capabilities.codecsVideo, [])
        XCTAssertEqual(snapshot.capabilities.codecsVideoHardware, [])
        XCTAssertEqual(snapshot.capabilities.videoDecode, [])
        XCTAssertEqual(
            snapshot.capabilities.codecsAudio,
            ["aac", "ac3", "eac3", "alac", "mp3", "flac", "pcm", "pcm_s16le", "pcm_s24le"]
        )
        XCTAssertEqual(
            snapshot.capabilities.containers,
            ["mp4", "mp3", "m4a", "m4b", "aac", "flac", "wav"]
        )
        XCTAssertFalse(snapshot.capabilities.codecsAudio.contains("dts"))
        XCTAssertFalse(snapshot.capabilities.codecsAudio.contains("truehd"))
        XCTAssertFalse(snapshot.capabilities.codecsAudio.contains("vorbis"))
        XCTAssertFalse(snapshot.capabilities.containers.contains("mkv"))
        XCTAssertFalse(snapshot.capabilities.containers.contains("matroska"))
        XCTAssertTrue(snapshot.capabilities.containers.contains("mp4"))
        XCTAssertTrue(snapshot.capabilities.containers.contains("m4b"))
        XCTAssertTrue(snapshot.capabilities.containers.contains("flac"))

        for delivery in snapshot.context.deliveries.values {
            XCTAssertEqual(delivery.videoCodecs, [])
            XCTAssertEqual(delivery.audioPassthroughCodecs, [])
            XCTAssertEqual(delivery.transformations, [])
        }
        let original = try XCTUnwrap(
            snapshot.context.deliveries[PlaybackProtocolV3.DeliveryClass.originalHTTP]
        )
        XCTAssertEqual(original.features, [])
        XCTAssertFalse(original.authHeaderRefresh)
        XCTAssertFalse(original.audioDecodeCodecs.contains("dts"))
        XCTAssertFalse(original.audioDecodeCodecs.contains("truehd"))
        XCTAssertFalse(original.audioDecodeCodecs.contains("vorbis"))
    }

    func testAnOlderServersOriginalEntryIsNotShownAndIsNoChoice() {
        func quality(_ label: String, height: Int?, original: Bool = false) -> PlaybackV3AvailableQuality {
            PlaybackV3AvailableQuality(label: label, displayName: original ? "Original" : nil, height: height,
                                       bitrateKbps: 8000, preservesSource: original)
        }
        let originalOnly = ApplePlaybackQuality.playbackOptions(serverQualities: [quality("original", height: 2160, original: true)])
        XCTAssertEqual(originalOnly.map(\.id), ["auto"], "Auto is the way back to the source")
        XCTAssertFalse(ApplePlaybackQuality.hasChoice(among: originalOnly))
        XCTAssertFalse(ApplePlaybackQuality.hasChoice(among: ApplePlaybackQuality.playbackOptions(serverQualities: [])))

        let withRung = ApplePlaybackQuality.playbackOptions(
            serverQualities: [quality("original", height: 2160, original: true), quality("1080p", height: 1080)])
        XCTAssertEqual(withRung.map(\.id), ["auto", "1080p"])
        XCTAssertTrue(ApplePlaybackQuality.hasChoice(among: withRung), "one fixed rung beside Auto is a choice")
        XCTAssertEqual(withRung.first?.subtitle, "Original file when possible")
    }

    func testALegacyOriginalQualityIsRequestedAsAuto() {
        let originalEntry = PlaybackV3AvailableQuality(
            label: "original", displayName: "Original", height: 2160, bitrateKbps: 40_000, preservesSource: true
        )
        for legacy in ["original", "Original", "source", "max"] {
            XCTAssertEqual(PlaybackSessionBridge.protocolV3QualityPreference(legacy), "auto", legacy)
            let selection = ApplePlaybackQuality.protocolV3Selection(
                requestedQualityId: legacy,
                availableQualities: [originalEntry],
                autoBandwidthCapKbps: 6_000
            )
            XCTAssertEqual(selection.clientQualityId, "auto", legacy)
            XCTAssertEqual(selection.serverPreference, "auto", legacy)
            // Read as Auto, which keeps the saved cap rather than the old
            // entry's source bitrate.
            XCTAssertEqual(selection.bandwidthCapKbps, 6_000, legacy)
            XCTAssertEqual(
                ApplePlaybackQuality.protocolV3QualityId(legacy),
                "auto",
                legacy
            )
        }
        XCTAssertEqual(PlaybackSessionBridge.protocolV3QualityPreference("1080p-high"), "1080p")
        XCTAssertEqual(PlaybackSessionBridge.protocolV3QualityPreference(nil), "auto")
    }

    func testAudioOnlyAndUnknownServerQualityRungsRemainUsable() {
        let options = ApplePlaybackQuality.playbackOptions(
            serverQualities: [
                PlaybackV3AvailableQuality(
                    label: "audio_high",
                    displayName: nil,
                    height: nil,
                    bitrateKbps: 320,
                    preservesSource: false
                )
            ]
        )
        XCTAssertEqual(options.map(\.id), ["auto", "audio_high"])
        XCTAssertEqual(options.last?.resolution, "")
        XCTAssertEqual(options.last?.bitrateKbps, 320)
    }

    func testServerQualityDisplayNameWinsForCompoundRungs() {
        let serverQualities = [
            PlaybackV3AvailableQuality(
                label: "1080p-medium",
                displayName: "1080p Medium",
                height: 1_080,
                bitrateKbps: 6_000,
                preservesSource: false
            )
        ]
        let options = ApplePlaybackQuality.playbackOptions(
            serverQualities: serverQualities
        )

        XCTAssertEqual(options.last?.id, "1080p-medium")
        XCTAssertEqual(options.last?.label, "1080p Medium")
        XCTAssertEqual(options.last?.subtitle, "Maximum bitrate: 6 Mbps")

        let selection = ApplePlaybackQuality.protocolV3Selection(
            requestedQualityId: "1080p-medium",
            availableQualities: serverQualities,
            autoBandwidthCapKbps: 2_000
        )
        XCTAssertEqual(selection.clientQualityId, "1080p-medium")
        XCTAssertEqual(selection.serverPreference, "1080p-medium")
        XCTAssertEqual(selection.bandwidthCapKbps, 6_000)
        XCTAssertTrue(selection.isServerOwned)

        let settingsFallback = ApplePlaybackQuality.protocolV3Selection(
            requestedQualityId: "1080p-medium",
            availableQualities: [],
            autoBandwidthCapKbps: 2_000
        )
        XCTAssertEqual(settingsFallback.serverPreference, "1080p")
        XCTAssertEqual(settingsFallback.bandwidthCapKbps, 12_000)
        XCTAssertFalse(settingsFallback.isServerOwned)
    }

    func testPlannedQualityMenuKeepsServerOrderAndShowsBitrateForCappedRungs() {
        // A plan that offers a lower-resolution version ("1080p") beside
        // transcode rungs of the 4K source.
        let options = ApplePlaybackQuality.playbackOptions(
            serverQualities: [
                PlaybackV3AvailableQuality(
                    label: "original",
                    displayName: "Original",
                    height: 2_160,
                    bitrateKbps: 60_000,
                    preservesSource: true
                ),
                PlaybackV3AvailableQuality(
                    label: "1080p",
                    displayName: "1080p",
                    height: 1_080,
                    bitrateKbps: 9_500,
                    preservesSource: false
                ),
                PlaybackV3AvailableQuality(
                    label: "1080p-high",
                    displayName: "1080p High",
                    height: 1_080,
                    bitrateKbps: 20_000,
                    preservesSource: false
                ),
                PlaybackV3AvailableQuality(
                    label: "720p-low",
                    displayName: "720p Low",
                    height: 720,
                    bitrateKbps: 2_500,
                    preservesSource: false
                )
            ]
        )

        XCTAssertEqual(options.map(\.id), ["auto", "1080p", "1080p-high", "720p-low"])
        XCTAssertEqual(options.map(\.label), ["Auto", "1080p", "1080p High", "720p Low"])
        XCTAssertEqual(options.map(\.bitrateText), [nil, "9.5 Mbps", "20 Mbps", "2.5 Mbps"])
        XCTAssertEqual(options[2].labelWithBitrate, "1080p High (20 Mbps)")
        XCTAssertEqual(options[0].labelWithBitrate, "Auto")
    }

    func testEmptyServerQualityCatalogOnlyOffersAuto() {
        let options = ApplePlaybackQuality.playbackOptions(
            serverQualities: []
        )
        XCTAssertEqual(options.map(\.id), [ApplePlaybackQuality.autoId])
    }

    /// The session's quality id is its preference: compound and unknown
    /// rungs survive, and a fixed preference the plan lists no rung for (a
    /// saved 1080p whose source plays as-is) stays fixed rather than reading
    /// as Auto.
    func testTheSessionQualityIdKeepsFixedPreferences() {
        XCTAssertEqual(ApplePlaybackQuality.protocolV3QualityId("1080p-8"), "1080p-8")
        XCTAssertEqual(ApplePlaybackQuality.protocolV3QualityId("audio_high"), "audio_high")
        XCTAssertEqual(ApplePlaybackQuality.protocolV3QualityId("1080p-high"), "1080p-high")
        XCTAssertEqual(ApplePlaybackQuality.protocolV3QualityId(nil), "auto")
    }

    func testPlanRuntimeDistinguishesUnknownFromFeatureAbsence() throws {
        let catalog = makeVersion(container: "mp4", videoCodec: "h264", audioCodec: "aac")
        let authoritative = ApplePlaybackV3PlanAdapter.playbackSession(
            plan: makePlan(sourceDurationSeconds: 5_400),
            sessionId: "session-v3",
            selectedVersion: catalog,
            serverFeatures: [PlaybackProtocolV3.planSourceDurationFeature]
        )
        XCTAssertEqual(authoritative.durationSeconds, 5_400)

        let explicitlyUnknown = ApplePlaybackV3PlanAdapter.playbackSession(
            plan: makePlan(sourceDurationSeconds: nil),
            sessionId: "session-v3",
            selectedVersion: catalog,
            serverFeatures: [PlaybackProtocolV3.planSourceDurationFeature]
        )
        XCTAssertNil(explicitlyUnknown.durationSeconds)

        let fallback = ApplePlaybackV3PlanAdapter.playbackSession(
            plan: makePlan(sourceDurationSeconds: nil),
            sessionId: "session-v3",
            selectedVersion: catalog,
            serverFeatures: []
        )
        XCTAssertEqual(fallback.durationSeconds, 120)

        let json = """
        {
          "media_file_id": 42,
          "container": "mp4",
          "hdr10_plus": false,
          "dv_enhancement_layer": "none"
        }
        """
        let source = try PlaybackV3FixtureTestSupport.decoder.decode(
            PlaybackV3SourceDescriptor.self,
            from: Data(json.utf8)
        )
        XCTAssertNil(source.durationSeconds)
    }

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func fixtureObject(named name: String) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: PlaybackV3FixtureTestSupport.fixtureURL(
                named: name,
                bundleClass: Self.self
            )))
                as? [String: Any]
        )
    }

    private func fixtureArray(named name: String) throws -> [[String: Any]] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: PlaybackV3FixtureTestSupport.fixtureURL(
                named: name,
                bundleClass: Self.self
            )))
                as? [[String: Any]]
        )
    }

    private func encodedObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any]
        )
    }

    private func makeReplanRequest(
        planAttemptKey: String,
        operation: String,
        failure: PlaybackV3Failure?
    ) -> PlaybackV3ReplanRequest {
        let snapshot = ApplePlaybackV3Capabilities.snapshot()
        return PlaybackV3ReplanRequest(
            protocolVersion: 3,
            clientFeatures: ApplePlaybackV3Capabilities.features,
            operation: operation,
            playbackAttemptId: "apple:attempt",
            replanRequestId: "apple-replan:request",
            failedPlanId: "plan:fixture",
            planAttemptId: "apple-plan:attempt",
            planAttemptKey: planAttemptKey,
            attemptedPlanKeys: operation == PlaybackProtocolV3.ReplanOperation.failureRecovery
                ? [planAttemptKey]
                : [],
            attemptCount: 1,
            qualityPreference: "auto",
            positionSeconds: 42.5,
            metered: false,
            bandwidthEstimateKbps: nil,
            bandwidthCapKbps: nil,
            selectedTracks: PlaybackV3SelectedTracks(
                audio: PlaybackV3TrackIdentity(id: "file:42:audio:0", index: 0),
                subtitle: nil
            ),
            failure: failure,
            localMutations: [],
            clientCapabilities: snapshot.capabilities,
            clientPlaybackContext: snapshot.context
        )
    }

    private func makePlan(
        planId: String = "plan:fixture",
        planAttemptKey: String = "v3:opaque-fixture",
        delivery: String = "original_http",
        streamProtocol: String = "http_progressive",
        container: String = "mp4",
        videoCodec: String = "h264",
        audioCodec: String = "aac",
        width: Int = 1_920,
        height: Int = 1_080,
        bitrateKbps: Int = 8_000,
        sourceDynamicRange: String? = nil,
        dynamicRange: String = "sdr",
        selectedAudioIndex: Int = 0,
        selectedSubtitleIndex: Int? = nil,
        /// Replaces the identity derived from `selectedSubtitleIndex`, so a
        /// test can publish a stable id with no ordinal.
        selectedSubtitleIdentity: PlaybackV3TrackIdentity? = nil,
        /// Replaces `subtitle.track_id`, the transitional Apple-only fallback.
        decisionSubtitleTrackId: String? = nil,
        subtitleMode: String = "off",
        subtitleInventory: [PlaybackV3SubtitleInventoryItem] = [],
        embeddedSubtitle: PlaybackV3EmbeddedSubtitle? = nil,
        hlsRendition: PlaybackV3HLSSubtitleRendition? = nil,
        transformations: [PlaybackV3Transformation] = [],
        appliedQuirks: [PlaybackV3AppliedQuirk] = [],
        runtimeCorrections: [String] = [],
        playerStart: Double = 4.5,
        timelineOffset: Double = 0,
        sourceDurationSeconds: Double? = 5_400
    ) -> PlaybackV3Plan {
        let sourceDynamicRange = sourceDynamicRange ?? dynamicRange
        return PlaybackV3Plan(
            protocolVersion: 3,
            planId: planId,
            sessionId: "session-v3",
            expiresAt: "2030-01-01T00:00:00Z",
            delivery: delivery,
            planAttemptKey: planAttemptKey,
            stream: PlaybackV3Stream(
                url: "/api/v2/stream/session-v3",
                protocol: streamProtocol,
                container: container,
                mimeType: streamProtocol == "hls"
                    ? "application/vnd.apple.mpegurl"
                    : "video/mp4",
                headers: [:],
                headerRefresh: "session",
                headerRefreshUrl: nil
            ),
            timeline: PlaybackV3Timeline(
                sourceStartSeconds: playerStart,
                streamOriginSeconds: 0,
                playerStartSeconds: playerStart,
                timelineOffsetSeconds: timelineOffset,
                seekWindowStartSeconds: nil,
                seekWindowEndSeconds: nil,
                canSeekAnywhere: true,
                seekRestoration: "player_position"
            ),
            selectedTracks: PlaybackV3SelectedTracks(
                audio: PlaybackV3TrackIdentity(
                    id: "file:42:audio:\(selectedAudioIndex)",
                    index: selectedAudioIndex
                ),
                subtitle: selectedSubtitleIdentity ?? selectedSubtitleIndex.map {
                    PlaybackV3TrackIdentity(id: "file:42:subtitle:\($0)", index: $0)
                }
            ),
            effectiveRecipe: PlaybackV3EffectiveRecipe(
                videoCodec: videoCodec,
                audioCodec: audioCodec,
                width: width,
                height: height,
                frameRate: 23.976,
                bitrateKbps: bitrateKbps,
                dynamicRange: dynamicRange,
                audioChannels: 2,
                audioLayout: "stereo"
            ),
            claims: PlaybackV3ValidationClaims(
                video: PlaybackV3VideoClaims(
                    hdr10: dynamicRange == "hdr10",
                    hdr10Plus: false,
                    hlg: false,
                    dolbyVision: dynamicRange == "dolby_vision",
                    dolbyVisionReason: nil
                ),
                audio: PlaybackV3AudioClaims(
                    codec: audioCodec,
                    passthrough: false,
                    atmosPreserved: false,
                    dtsVariant: nil,
                    reason: "client_decode_supported"
                ),
                subtitles: PlaybackV3SubtitleClaims(
                    assStylingPreserved: false,
                    bitmapOverlay: false,
                    bitmapSidecar: false,
                    reason: nil
                )
            ),
            subtitle: PlaybackV3SubtitleDecision(
                mode: subtitleMode,
                trackId: decisionSubtitleTrackId
                    ?? selectedSubtitleIndex.map { "file:42:subtitle:\($0)" },
                artifact: nil,
                embedded: embeddedSubtitle,
                hlsRendition: hlsRendition,
                inventory: subtitleInventory
            ),
            transformations: transformations,
            appliedQuirks: appliedQuirks,
            runtimeCorrections: runtimeCorrections,
            degradationWarnings: [],
            decisionReason: "validated_original_playback",
            requestedMediaFileId: 42,
            effectiveMediaFileId: 42,
            source: PlaybackV3SourceDescriptor(
                mediaFileId: 42,
                durationSeconds: sourceDurationSeconds,
                container: container,
                videoCodec: videoCodec,
                videoProfile: "high",
                videoLevel: 41,
                bitDepth: sourceDynamicRange == "sdr" ? 8 : 10,
                colorRange: "tv",
                width: width,
                height: height,
                frameRate: 23.976,
                bitrateKbps: bitrateKbps,
                dynamicRange: sourceDynamicRange,
                hdr10Plus: false,
                dolbyVisionProfile: sourceDynamicRange == "dolby_vision" ? 7 : nil,
                dvBlCompatId: nil,
                dvEnhancementLayer: "none",
                audioCodec: audioCodec,
                audioChannels: 2,
                audioLayout: "stereo",
                videoCopyUnsafe: false
            ),
            subtitleFidelityPolicy: "allow_simplified_rendering",
            availableQualities: [
                PlaybackV3AvailableQuality(
                    label: "original",
                    displayName: nil,
                    height: height,
                    bitrateKbps: bitrateKbps,
                    preservesSource: true
                )
            ]
        )
    }

    private func makeVersion(
        container: String,
        videoCodec: String,
        audioCodec: String,
        audioTracks: [AudioTrack]? = nil,
        subtitleTracks: [SubtitleTrack]? = nil,
        effectiveAudioTrackIndex: Int? = nil,
        effectiveAudioLanguage: String? = nil
    ) -> FileVersion {
        FileVersion(
            fileId: 42,
            fileName: "fixture.\(container)",
            resolution: "1920x1080",
            codecVideo: videoCodec,
            codecAudio: audioCodec,
            hdr: false,
            container: container,
            fileSize: 1_000,
            duration: 120,
            bitrate: 8_000_000,
            videoTracks: nil,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            chapters: nil,
            effectiveAudioTrackIndex: effectiveAudioTrackIndex,
            effectiveAudioLanguage: effectiveAudioLanguage
        )
    }

    private func makeAudio(
        index: Int,
        codec: String,
        isDefault: Bool,
        language: String = "en"
    ) -> AudioTrack {
        AudioTrack(
            index: index,
            codec: codec,
            channels: 6,
            channelLayout: "5.1",
            bitrate: 640_000,
            sampleRate: 48_000,
            language: language,
            title: codec.uppercased(),
            embeddedTitle: nil,
            isDefault: isDefault
        )
    }

    private func makeSubtitle(
        index: Int?,
        codec: String,
        external: Bool,
        path: String?,
        forced: Bool = false,
        isDefault: Bool = false,
        hearingImpaired: Bool = false,
        language: String = "en"
    ) -> SubtitleTrack {
        SubtitleTrack(
            index: index,
            codec: codec,
            language: language,
            title: codec.uppercased(),
            embeddedTitle: nil,
            forced: forced,
            hearingImpaired: hearingImpaired,
            isDefault: isDefault,
            external: external,
            externalPath: path
        )
    }

    private func makeInventoryItem(
        combinedIndex: Int,
        source: String,
        delivery: String = "sidecar",
        codec: String = "srt",
        streamIndex: Int? = nil,
        urlQuery: String? = nil
    ) -> PlaybackV3SubtitleInventoryItem {
        var item = PlaybackV3SubtitleInventoryItem(
            trackId: "file:42:subtitle:\(combinedIndex)",
            combinedIndex: combinedIndex,
            source: source,
            codec: codec,
            language: "en",
            label: "English",
            forced: false,
            default: false,
            hearingImpaired: false,
            delivery: delivery,
            url: delivery == "sidecar"
                ? "/api/v2/stream/session-v3/subtitles/\(combinedIndex)" + (urlQuery.map { "?" + $0 } ?? "")
                : nil,
            fontBundleUrl: nil
        )
        item.streamIndex = streamIndex
        return item
    }

    private func makePlayerSubtitle(
        trackId: Int64,
        isExternal: Bool,
        ffIndex: Int?,
        srcId: Int?
    ) -> PlayerTrack {
        PlayerTrack(
            trackId: trackId,
            kind: .sub,
            title: "English",
            lang: "en",
            codec: "srt",
            audioChannelCount: nil,
            bitrate: nil,
            isDefault: false,
            isForced: false,
            isHearingImpaired: false,
            isExternal: isExternal,
            isSelected: true,
            ffIndex: ffIndex,
            srcId: srcId
        )
    }
}
