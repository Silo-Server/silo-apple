import XCTest
import Foundation
@testable import Silo

/// Contract coverage for the offline manifest → player metadata mapping in
/// `OfflinePlaybackBuilder`.
///
/// The manifest's `index` is the ordinal within its own audio list, while
/// `AudioTrack.index` means a source stream identifier. AetherEngine probes
/// the delivered file and maps the ordinal at load time. These tests lock down
/// the stored-manifest boundary and decode through the same
/// `.convertFromSnakeCase` strategy the API client uses.
final class OfflinePlaybackMappingTests: XCTestCase {

    @MainActor
    func testRetryAfterStartOverUsesTheDownloadClockOnlyOnceShown() {
        let request = PlayerViewModel.LoadRequest(
            contentId: "episode", preferredFileId: 42, preferredAudioTrackIndex: 1,
            preferredSubtitleTrackIndex: -1, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: true, offlineDownloadId: "download"
        )
        let unshown = request.retryStart(currentTime: 300, unshownStart: (nil, false))
        XCTAssertNil(unshown.progressPosition)
        XCTAssertNil(unshown.resumePosition)
        XCTAssertEqual(OfflinePlaybackBuilder.resolvedResumePosition(
            startFromBeginning: unshown.request.startFromBeginning, explicitPosition: unshown.resumePosition,
            storedPosition: 240, duration: 600, allowNearEndResume: unshown.allowNearEndResume
        ), 0)

        for clock in [91.5, 598] {
            let retry = unshown.request.retryStart(currentTime: clock, unshownStart: nil)
            XCTAssertEqual(retry.request.offlineDownloadId, "download")
            XCTAssertEqual(retry.request.preferredAudioTrackIndex, 1)
            XCTAssertEqual(retry.request.preferredSubtitleTrackIndex, -1)
            XCTAssertEqual(retry.progressPosition, clock)
            XCTAssertEqual(OfflinePlaybackBuilder.resolvedResumePosition(
                startFromBeginning: retry.request.startFromBeginning, explicitPosition: retry.resumePosition,
                storedPosition: 240, duration: 600, allowNearEndResume: retry.allowNearEndResume
            ), clock)
        }
    }

    @MainActor
    func testRetryBeforeAdoptionKeepsTheRequestedResumeAndIgnoresTheOutgoingClock() {
        let request = PlayerViewModel.LoadRequest(
            contentId: "next", preferredFileId: nil, preferredAudioTrackIndex: nil,
            preferredSubtitleTrackIndex: nil, preferredSidecarSubtitleTrackId: nil,
            startFromBeginning: false
        )
        for position in [nil, 42.0] {
            let retry = request.retryStart(currentTime: 300, unshownStart: (position, false))
            XCTAssertNil(retry.progressPosition)
            XCTAssertEqual(retry.resumePosition, position)
            XCTAssertFalse(retry.allowNearEndResume)
        }
    }

    // MARK: - Factories

    private func manifest(
        audioTracksJSON: String? = nil,
        selectedAudioTrackIndex: Int? = nil,
        targetBitrateKbps: Int? = nil,
        fileSize: Int64? = 1_000_000_000,
        durationSeconds: Double? = 1358.176,
        markerSegmentsJSON: String? = nil,
        extraFields: [String] = []
    ) throws -> OfflineManifest {
        var fields = [
            "\"download_id\": \"d1\"",
            "\"content_id\": \"c1\"",
            "\"type\": \"episode\"",
            "\"title\": \"Test Episode\"",
            "\"quality\": \"original\"",
            "\"media_file_id\": \"42\"",
            "\"container\": \"mkv\"",
            "\"codec_video\": \"hevc\"",
            "\"codec_audio\": \"eac3\""
        ]
        if let fileSize { fields.append("\"file_size\": \(fileSize)") }
        if let durationSeconds { fields.append("\"duration_seconds\": \(durationSeconds)") }
        if let audioTracksJSON { fields.append("\"audio_tracks\": \(audioTracksJSON)") }
        if let selectedAudioTrackIndex {
            fields.append("\"selected_audio_track_index\": \(selectedAudioTrackIndex)")
        }
        if let markerSegmentsJSON {
            fields.append("\"credits\": {\"start\": 1100, \"end\": 1200}")
            fields.append("\"marker_segments\": \(markerSegmentsJSON)")
        }
        if let targetBitrateKbps {
            fields.append("\"target_bitrate_kbps\": \(targetBitrateKbps)")
        }
        fields += extraFields
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(
            OfflineManifest.self,
            from: Data("{\(fields.joined(separator: ","))}".utf8)
        )
    }

    private func prepared(_ manifest: OfflineManifest) -> PreparedPlayback {
        OfflinePlaybackBuilder.makePreparedPlayback(
            leafContentId: "leaf",
            manifest: manifest,
            mediaURL: URL(fileURLWithPath: "/tmp/media.mkv"),
            subtitleURLs: [],
            resumePosition: nil
        )
    }

    /// One 5.1 EAC-3 track, shaped exactly as the server writes it: `index` is
    /// the loop counter over the audio list, not the probed stream index.
    private let singleEAC3Track = """
    [{
      "index": 0,
      "title": "Surround 5.1",
      "language": "eng",
      "codec": "eac3",
      "layout": "5.1(side)",
      "channels": 6,
      "bitrate": 640000,
      "sample_rate": 48000,
      "default": true
    }]
    """

    func testLegacyDownloadQualitySurvivesResaving() throws {
        let legacy = Data("""
        {"downloadId":"d1","contentId":"c1","type":"movie","title":"Old download",
         "mediaFileId":"42","format":"5mbps"}
        """.utf8)
        let restored = try JSONDecoder().decode(OfflineManifest.self, from: legacy)
        XCTAssertEqual(restored.quality, "5mbps")
        let saved = try JSONEncoder().encode(restored)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(fields["quality"] as? String, "5mbps")
        XCTAssertNil(fields["format"])
    }

    func testOfflineNowPlayingProtectsUnwatchedEpisodeStills() {
        let still = URL(fileURLWithPath: "/episode.jpg")
        let series = URL(fileURLWithPath: "/series.jpg")
        func artwork(_ progress: LocalProgressEntry?, type: String = "episode", hide: Bool = true, parent: URL? = nil) -> URL? {
            OfflinePlaybackBuilder.posterFileURL(
                type: type, progress: progress, spoilers: .init(hidesImages: hide, hidesOverviews: false),
                poster: still, seriesPoster: parent
            )
        }

        XCTAssertEqual(artwork(nil, parent: series), series)
        XCTAssertNil(artwork(nil))
        XCTAssertEqual(artwork(nil, hide: false), still)
        XCTAssertEqual(artwork(nil, type: "movie"), still)
        XCTAssertEqual(artwork(.init(position: 5, duration: 60, completed: false, updatedAt: .distantPast)), still)
        XCTAssertEqual(artwork(.init(position: 0, duration: 60, completed: true, updatedAt: .distantPast)), still)
    }

    // MARK: - Markers

    /// Offline playback honours every occurrence, from the server's manifest
    /// and from the copy stored beside the media file.
    func testEveryMarkerOccurrenceReachesOfflinePlayback() throws {
        let fromServer = try manifest(markerSegmentsJSON: """
        [{"kind": "credits", "start_seconds": 1100, "end_seconds": 1200},
         {"kind": "credits", "start_seconds": 1250, "end_seconds": 1358}]
        """)
        let stored = try JSONDecoder().decode(OfflineManifest.self, from: JSONEncoder().encode(fromServer))

        for manifest in [fromServer, stored] {
            let timeline = PlayerMarkerTimeline(version: prepared(manifest).selectedVersion)
            XCTAssertEqual(timeline.ranges(.credits), [
                TimeRange(start: 1100, end: 1200), TimeRange(start: 1250, end: 1358),
            ])
        }
    }

    // MARK: - Audio track identity

    func testManifestOrdinalIsNotForwardedAsAStreamIndex() throws {
        let version = prepared(try manifest(audioTracksJSON: singleEAC3Track)).selectedVersion
        let track = try XCTUnwrap(version.audioTracks?.first)

        // The manifest said `index: 0`. Forwarding it would claim the audio
        // lives on stream 0, which on any normal file is the video stream.
        XCTAssertNil(track.index)
    }

    func testAudioTrackDetailSurvivesTheWire() throws {
        let version = prepared(try manifest(audioTracksJSON: singleEAC3Track)).selectedVersion
        let track = try XCTUnwrap(version.audioTracks?.first)

        XCTAssertEqual(track.codec, "eac3")
        XCTAssertEqual(track.language, "eng")
        XCTAssertEqual(track.channels, 6)
        XCTAssertEqual(track.title, "Surround 5.1")
        // `layout` feeds the detail badge; `sample_rate` only survives
        // `.convertFromSnakeCase` if the coding key
        // is spelled in its converted camelCase form.
        XCTAssertEqual(track.channelLayout, "5.1(side)")
        XCTAssertEqual(track.bitrate, 640_000)
        XCTAssertEqual(track.sampleRate, 48_000)
        XCTAssertEqual(track.isDefault, true)
    }

    func testEmbeddedTitleIsNotFabricated() throws {
        let version = prepared(try manifest(audioTracksJSON: singleEAC3Track)).selectedVersion
        let track = try XCTUnwrap(version.audioTracks?.first)

        // The server collapsed title and embedded title into one field. Echoing
        // the same string back as both would corrupt the audio-pref signature,
        // which compares them separately.
        XCTAssertNil(track.embeddedTitle)
    }

    func testAbsentAudioTracksStayAbsent() throws {
        let version = prepared(try manifest()).selectedVersion

        // Manifests written before the client decoded these fields carry no
        // audio list at all; they must degrade to nil rather than an empty
        // array that would claim the file has no audio.
        XCTAssertNil(version.audioTracks)
    }

    // MARK: - Selected track

    func testSelectedAudioTrackIndexReachesTheSession() throws {
        let session = prepared(try manifest(
            audioTracksJSON: singleEAC3Track,
            selectedAudioTrackIndex: 0
        )).session

        // Ordinal into `version.audioTracks` — the same space the server's
        // `audio_track_index` uses.
        XCTAssertEqual(session.audioTrackIndex, 0)
    }

    // MARK: - Air-date labels

    /// The manifest has no air date or labels; the download record stored
    /// them from the request, so a downloaded game plays under its date.
    func testDownloadedGameOfDateLabeledSeriesPlaysUnderItsDate() throws {
        let manifest = try manifest(extraFields: [
            "\"series_title\": \"NBA\"", "\"season_number\": 2026", "\"episode_number\": 296"
        ])
        func playback(labels: String?) -> PreparedPlayback {
            OfflinePlaybackBuilder.makePreparedPlayback(
                leafContentId: "leaf", manifest: manifest,
                mediaURL: URL(fileURLWithPath: "/tmp/media.mkv"), subtitleURLs: [],
                resumePosition: nil, episodeLabels: labels, airDate: "2026-11-20"
            )
        }
        let date = try XCTUnwrap(DetailDateFormatting.abbreviatedDate("2026-11-20"))
        XCTAssertEqual(playback(labels: "air_date").playerMetadata().episodeTag, date)
        XCTAssertEqual(playback(labels: "air_date").displayTitle, "NBA • \(date) • Test Episode")
        XCTAssertNotEqual(playback(labels: nil).playerMetadata().episodeTag, date, "a numbered series keeps its code")
    }

    // MARK: - Series track preference

    func testSeriesTrackPreferenceSeedsDownloadedPlayback() throws {
        let tracks = """
        [{"index": 0, "language": "eng", "codec": "eac3", "default": true},
         {"index": 1, "language": "jpn", "codec": "eac3"}]
        """
        let signature = SubtitleTrackSignature(language: "en", forced: false, hearingImpaired: true)
        let playback = OfflinePlaybackBuilder.makePreparedPlayback(
            leafContentId: "leaf",
            manifest: try manifest(audioTracksJSON: tracks, selectedAudioTrackIndex: 0),
            mediaURL: URL(fileURLWithPath: "/tmp/media.mkv"),
            subtitleURLs: [],
            subtitlePrefs: EffectiveSubtitlePrefs(language: "en", mode: "always", showForced: false, signature: signature),
            audioPref: AudioPrefRequest(audioTrackIndex: 1, audioLanguage: "ja", trackSignature: nil),
            resumePosition: nil
        )

        XCTAssertEqual(playback.session.audioTrackIndex, 1, "the series' Japanese pick replaces the download-time track")
        // The player's subtitle resolver reads these as it does a streamed
        // item's `effective_subtitle_*`.
        XCTAssertEqual(playback.watchDetail.effectiveSubtitleLanguage, "en")
        XCTAssertEqual(playback.watchDetail.effectiveSubtitleMode, "always")
        XCTAssertEqual(playback.watchDetail.effectiveShowForcedSubtitles, false)
        XCTAssertEqual(playback.watchDetail.effectiveSubtitleTrackSignature, signature)
    }

    func testDownloadWithoutAnAudioListStartsFromTheSeriesLanguage() throws {
        let playback = OfflinePlaybackBuilder.makePreparedPlayback(
            leafContentId: "leaf",
            manifest: try manifest(),
            mediaURL: URL(fileURLWithPath: "/tmp/media.mkv"),
            subtitleURLs: [],
            audioPref: AudioPrefRequest(audioTrackIndex: 1, audioLanguage: "ja", trackSignature: nil),
            resumePosition: nil
        )

        XCTAssertNil(playback.session.audioTrackIndex)
        XCTAssertEqual(AetherInitialAudioPreference.languages(for: playback, profileLanguage: "en"), ["ja"])
        XCTAssertEqual(AetherInitialAudioPreference.languages(for: prepared(try manifest()), profileLanguage: "en"),
                       ["en"])
    }

    // MARK: - Bitrate

    func testBitrateIsDerivedFromTheDeliveredFile() throws {
        let version = prepared(try manifest()).selectedVersion

        // 1_000_000_000 bytes * 8 / 1358.176s / 1000 ≈ 5890 kbps.
        XCTAssertEqual(version.bitrate, 5890)
    }

    func testBitrateFallsBackToTargetWhenDurationIsUnusable() throws {
        let version = prepared(try manifest(
            targetBitrateKbps: 4000,
            durationSeconds: 0
        )).selectedVersion

        XCTAssertEqual(version.bitrate, 4000)
    }

    func testUnusableDurationDoesNotTrapOnConversion() throws {
        // A sub-second duration divides into a value `Int(_:)` traps on.
        // Nothing to assert beyond "this returned at all", plus that it did
        // not invent a bitrate from the corrupt pair.
        let version = prepared(try manifest(durationSeconds: 0.000_001)).selectedVersion

        XCTAssertNil(version.bitrate)
    }

    func testBitrateIsAbsentWhenTheManifestCannotSupportIt() throws {
        let version = prepared(try manifest(fileSize: nil, durationSeconds: nil)).selectedVersion

        XCTAssertNil(version.bitrate)
    }
}
