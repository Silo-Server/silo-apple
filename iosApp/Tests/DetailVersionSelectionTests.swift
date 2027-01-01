import XCTest
import Foundation
@testable import Silo

final class DetailVersionSelectionTests: XCTestCase {
    func testPlaybackSpeedsRespectTheTransportAndKeepIntermediateRates() {
        let video = PlaybackSpeedOptions.choices(current: 1.1, maximum: 2)
        XCTAssertEqual(video.filter { $0 >= 1 && $0 <= 1.25 }, [1, 1.1, 1.25])
        XCTAssertEqual(video.last, 2)
        XCTAssertEqual(PlaybackSpeedOptions.choices(current: 3, maximum: 2).last, 2)
        XCTAssertEqual(PlaybackSpeedOptions.choices(current: 1, maximum: 3).last, 3)
    }


    func testDeviceSettingsDoNotForwardServerSubtitleSeedAsManualChoice() {
        XCTAssertNil(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: nil,
            signature: nil,
            mode: SubtitleMode.off.rawValue,
            showForced: false,
            usesDeviceSettings: true
        ))
        XCTAssertEqual(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: nil,
            signature: nil,
            mode: SubtitleMode.off.rawValue,
            showForced: false,
            usesDeviceSettings: false
        ), -1)
    }

    /// A subtitle picked in the iPhone and iPad detail selector stays when the
    /// viewer returns from the player, as on tvOS. Server mode Off with show
    /// forced on reseeds to Auto (the forced track), so an explicit Off has to
    /// survive the reload rather than be re-derived from the server.
    func testAManualSubtitlePickSurvivesTheReloadAfterThePlayer() {
        let offered: Set<Int> = [2, 3]
        func keeps(_ index: Int?, pickedOn picked: Int? = 10, reloaded: Int? = 10) -> Bool {
            DetailPlaybackFormatting.keepsManualSubtitlePick(
                index,
                pickedFileId: picked,
                reloadedFileId: reloaded
            ) { offered.contains($0) }
        }
        XCTAssertTrue(keeps(-1), "Off")
        XCTAssertTrue(keeps(nil), "Auto")
        XCTAssertTrue(keeps(3))
        XCTAssertFalse(keeps(7), "a track the reloaded version no longer has")
        // The reload can show another version, for example the default one
        // after a play too short to record the file. The same index there is
        // another stream, so the pick is reseeded; Off and Auto still stay.
        XCTAssertFalse(keeps(3, pickedOn: 11), "a track picked on another file")
        XCTAssertTrue(keeps(-1, pickedOn: 11, reloaded: 10))
        XCTAssertTrue(keeps(nil, pickedOn: nil, reloaded: 10))
        // What the reload would otherwise show instead of that Off.
        XCTAssertNil(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: subtitleVersion(),
            signature: nil,
            mode: SubtitleMode.off.rawValue,
            showForced: true,
            usesDeviceSettings: false
        ))
    }

    /// Two files of one title rarely number their subtitle streams alike. A
    /// track picked on one file becomes the other file's matching track, not
    /// whatever sits at the same stream index there.
    func testASubtitlePickFollowsItsTrackToAnotherVersion() {
        let versions = decodedVersions("""
        [
          { "file_id": 14, "subtitle_tracks": [
            { "index": 2, "codec": "subrip", "language": "en", "title": "SUBRIP" },
            { "index": 3, "codec": "subrip", "language": "en", "title": "SDH" },
            { "index": 4, "codec": "subrip", "language": "fr", "title": "SUBRIP" },
            { "index": 5, "codec": "subrip", "language": "es", "title": "Latin American" },
            { "index": 6, "codec": "subrip", "language": "de", "forced": true },
            { "index": 7, "codec": "subrip", "language": "es", "title": "Castilian" }
          ] },
          { "file_id": 36, "subtitle_tracks": [
            { "index": 3, "codec": "hdmv_pgs_subtitle", "language": "en", "title": "English" },
            { "index": 4, "codec": "hdmv_pgs_subtitle", "language": "en", "title": "English (SDH)" },
            { "index": 5, "codec": "hdmv_pgs_subtitle", "language": "zh" },
            { "index": 6, "codec": "hdmv_pgs_subtitle", "language": "de" },
            { "index": 11, "codec": "hdmv_pgs_subtitle", "language": "fr", "title": "French (Canadian)" },
            { "index": 22, "codec": "hdmv_pgs_subtitle", "language": "es", "title": "Spanish (Castilian)" },
            { "index": 23, "codec": "hdmv_pgs_subtitle", "language": "es", "title": "Spanish (Latin American)" }
          ] }
        ]
        """)
        func moved(
            _ index: Int?,
            from: Int,
            to: Int,
            signature: SubtitleTrackSignature? = nil,
            manual: Bool = true
        ) -> Int? {
            DetailPlaybackFormatting.subtitleIndexAfterVersionPick(
                index,
                movingFrom: versions.first { $0.fileId == from },
                to: versions.first { $0.fileId == to },
                isManualPick: manual,
                signature: signature,
                mode: SubtitleMode.always.rawValue,
                showForced: true,
                usesDeviceSettings: false
            )
        }
        XCTAssertEqual(moved(4, from: 36, to: 14), 3, "English (SDH) stays English SDH, not stream 4 (French)")
        XCTAssertEqual(moved(4, from: 14, to: 36), 11, "French, not stream 4 (English SDH)")
        XCTAssertEqual(moved(5, from: 14, to: 36), 23, "the Spanish track with the same title")
        XCTAssertEqual(moved(23, from: 36, to: 14), 5, "and back, not the first Spanish track")
        XCTAssertEqual(moved(22, from: 36, to: 14), 7)
        XCTAssertEqual(moved(3, from: 36, to: 14), 2, "plain English, not the SDH track")
        XCTAssertNil(moved(6, from: 14, to: 36), "no forced German there: Auto, not stream 6")
        XCTAssertNil(moved(5, from: 36, to: 14), "no Chinese there: Auto")
        XCTAssertEqual(moved(-1, from: 14, to: 36), -1, "Off")
        XCTAssertNil(moved(nil, from: 14, to: 36), "Auto")
        XCTAssertEqual(moved(5, from: 14, to: 14), 5, "same file")
        // A track the server preference chose is chosen again on the other
        // file, as opening the page there would.
        let english = SubtitleTrackSignature(language: "en", label: "SDH")
        XCTAssertEqual(moved(3, from: 14, to: 36, signature: english, manual: false), 4)
    }

    /// The saved preference can resolve to a near match, here full English for
    /// a forced-English preference. A viewer who picks that track themselves
    /// keeps a full track on the next file; the preference alone moves to the
    /// forced one there. `und` names no language, so it matches nothing, and
    /// a regional tag prefers the same tag.
    func testAPickedTrackIsNotTakenForTheSavedPreference() {
        let versions = decodedVersions("""
        [
          { "file_id": 1, "subtitle_tracks": [
            { "index": 2, "codec": "subrip", "language": "en" },
            { "index": 3, "codec": "subrip", "language": "und", "title": "Commentary" },
            { "index": 5, "codec": "subrip", "language": "zh-Hant" }
          ] },
          { "file_id": 2, "subtitle_tracks": [
            { "index": 2, "codec": "subrip", "language": "en", "forced": true },
            { "index": 3, "codec": "subrip", "language": "en" },
            { "index": 4, "codec": "subrip", "language": "und", "title": "Spanish" },
            { "index": 5, "codec": "subrip", "language": "zh-Hans" },
            { "index": 6, "codec": "subrip", "language": "zh-Hant" }
          ] }
        ]
        """)
        func moved(_ index: Int, manual: Bool) -> Int? {
            DetailPlaybackFormatting.subtitleIndexAfterVersionPick(
                index,
                movingFrom: versions[0],
                to: versions[1],
                isManualPick: manual,
                signature: SubtitleTrackSignature(language: "en", forced: true),
                mode: SubtitleMode.always.rawValue,
                showForced: true,
                usesDeviceSettings: false
            )
        }
        XCTAssertEqual(moved(2, manual: true), 3)
        XCTAssertEqual(moved(2, manual: false), 2)
        XCTAssertNil(moved(3, manual: true))
        XCTAssertEqual(moved(5, manual: true), 6, "Traditional Chinese, not the first Chinese track")
    }

    /// A track moved to another version is numbered for that file. Its number
    /// must not be read on the file it was picked on when the page reloads
    /// there, as it does after Play clears the Version pin.
    func testAMovedSubtitlePickIsNotKeptByItsNumberOnReload() {
        let versions = decodedVersions("""
        [
          { "file_id": 14, "subtitle_tracks": [
            { "index": 3, "codec": "subrip", "language": "fr" },
            { "index": 4, "codec": "subrip", "language": "en" }
          ] },
          { "file_id": 36, "subtitle_tracks": [
            { "index": 3, "codec": "subrip", "language": "en" }
          ] }
        ]
        """)
        func fileAfterPick(_ index: Int?, from: Int, to: Int) -> Int? {
            DetailPlaybackFormatting.subtitlePickFileAfterVersionPick(
                14,
                index: index,
                movingFrom: versions.first { $0.fileId == from },
                to: versions.first { $0.fileId == to }
            )
        }
        // English, picked as stream 4 of file 14, is stream 3 of file 36.
        // Stream 3 of file 14 is French.
        let moved = fileAfterPick(4, from: 14, to: 36)
        for reloaded in [14, 36] {
            XCTAssertFalse(DetailPlaybackFormatting.keepsManualSubtitlePick(
                3, pickedFileId: moved, reloadedFileId: reloaded
            ) { _ in true }, "reloaded on file \(reloaded)")
        }
        XCTAssertEqual(fileAfterPick(4, from: 14, to: 14), 14, "same file")
        XCTAssertEqual(fileAfterPick(-1, from: 14, to: 36), 14, "Off")
        XCTAssertEqual(fileAfterPick(nil, from: 14, to: 36), 14, "Auto")
    }

    /// Server mode Off (profile or series) with show forced on is not an
    /// explicit Off: Play from the detail page lets the resolver start on the
    /// forced track in the audio language, like every other entry path. A
    /// stored signature does not turn dialogue subtitles back on.
    func testServerOffWithShowForcedLaunchesWithoutAnExplicitOff() {
        let version = subtitleVersion()
        let fullEnglish = SubtitleTrackSignature(language: "eng", forced: false)
        for signature in [nil, fullEnglish] {
            XCTAssertNil(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                version: version,
                signature: signature,
                mode: SubtitleMode.off.rawValue,
                showForced: true,
                usesDeviceSettings: false
            ))
            XCTAssertEqual(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                version: version,
                signature: signature,
                mode: SubtitleMode.off.rawValue,
                showForced: false,
                usesDeviceSettings: false
            ), -1)
        }
        // Outside Off a stored signature still seeds its track.
        XCTAssertEqual(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: version,
            signature: fullEnglish,
            mode: SubtitleMode.auto.rawValue,
            showForced: true,
            usesDeviceSettings: false
        ), 2)
    }

    /// The page seeds the track the player restores: a title the server made
    /// from the codec doesn't stand for another language's track.
    func testASavedUntitledTrackSeedsTheUntaggedTrack() {
        let version = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "index": 2, "codec": "subrip", "language": "kor", "title": "SUBRIP" },
              { "index": 3, "codec": "subrip", "title": "SUBRIP" }
            ]
          }
        ]
        """)[0]
        XCTAssertEqual(DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: version,
            signature: SubtitleTrackSignature(source: "embedded", codec: "subrip", label: "SUBRIP"),
            mode: SubtitleMode.always.rawValue, showForced: true, usesDeviceSettings: false
        ), 3)
    }

    /// The Auto preview names the track that launch then starts on: the
    /// forced track in the audio language, with the audio language resolved
    /// as the start request resolves it. The audio track here carries no
    /// language, so only the server's effective audio language says Spanish.
    func testAutoPreviewForServerOffWithShowForcedNamesTheForcedTrack() {
        let version = subtitleVersion(
            audioLanguage: nil,
            effectiveAudioLanguage: "spa",
            extraSubtitles: [Self.subtitle(5, "spa", forced: true)]
        )
        func label(showForced: Bool) -> String {
            DetailPlaybackFormatting.subtitleValueLabel(
                version: version,
                selectedSubtitleTrackIndex: nil,
                autoContext: .init(
                    version: version,
                    selectedAudioTrackIndex: nil,
                    preferredLanguage: "en", fallbackLanguage: nil,
                    mode: SubtitleMode.off.rawValue,
                    signature: nil,
                    showForced: showForced
                )
            )
        }
        let spanishForced = DetailPlaybackFormatting.subtitleValueLabel(
            version: version,
            selectedSubtitleTrackIndex: 5
        )
        XCTAssertEqual(label(showForced: true), "Auto: \(spanishForced)")
        XCTAssertEqual(label(showForced: false), "Auto: Off")
    }

    private static func subtitle(_ index: Int, _ language: String, forced: Bool = false) -> SubtitleTrack {
        SubtitleTrack(
            index: index, codec: "subrip", language: language, title: nil, embeddedTitle: nil,
            forced: forced, hearingImpaired: false, isDefault: false, external: false, externalPath: nil
        )
    }

    private func subtitleVersion(
        audioLanguage: String? = "eng",
        effectiveAudioLanguage: String? = nil,
        extraSubtitles: [SubtitleTrack] = []
    ) -> FileVersion {
        FileVersion(
            fileId: 7, fileName: "e1.mkv", resolution: "1280x720", codecVideo: "h264", codecAudio: "aac",
            hdr: false, container: "mkv", fileSize: 1_000, duration: 60, bitrate: 1_000_000,
            videoTracks: nil,
            audioTracks: [AudioTrack(
                index: 1, codec: "aac", channels: 2, channelLayout: "stereo", bitrate: 128_000,
                sampleRate: 48_000, language: audioLanguage, title: nil, embeddedTitle: nil, isDefault: true
            )],
            subtitleTracks: [
                Self.subtitle(2, "eng"), Self.subtitle(3, "spa"), Self.subtitle(4, "eng", forced: true),
            ] + extraSubtitles,
            chapters: nil,
            effectiveAudioTrackIndex: 0,
            effectiveAudioLanguage: effectiveAudioLanguage
        )
    }

    #if !os(tvOS)
    func testAutoDownloadPinsTheDisplayedVersion() {
        // Auto displays the best file of the last-played edition; sending nil
        // let the server pick its own default, another cut's file.
        let versions = decodedVersions("""
        [
          { "file_id": 1, "edition_raw": "Extended", "edition_key": "extended", "resolution": "2160p" },
          { "file_id": 3, "edition_raw": "Theatrical", "edition_key": "theatrical", "resolution": "1080p" },
          { "file_id": 2, "edition_raw": "Theatrical", "edition_key": "theatrical", "resolution": "720p" }
        ]
        """)

        XCTAssertEqual(DownloadRequestOptions.fileId(
            versions: versions,
            selectedFileId: nil,
            lastFileId: 2,
            lastFileInProgress: false,
            preferredQualityId: nil
        ), 3)
        XCTAssertEqual(DownloadRequestOptions.fileId(
            versions: versions,
            selectedFileId: nil,
            lastFileId: 2,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: "extended"
        ), 1)
    }

    func testDownloadPinsAnExplicitVersionOverLastPlayed() {
        let versions = [
            version(fileId: 1, resolution: "720p"),
            version(fileId: 2, resolution: "1080p")
        ]

        XCTAssertEqual(DownloadRequestOptions.fileId(
            versions: versions,
            selectedFileId: 2,
            lastFileId: 1,
            lastFileInProgress: false,
            preferredQualityId: nil
        ), 2)
    }

    func testDownloadLeavesTheFileToTheServerWithoutVersions() {
        XCTAssertNil(DownloadRequestOptions.fileId(
            versions: [],
            selectedFileId: nil,
            lastFileId: 1,
            lastFileInProgress: false,
            preferredQualityId: nil
        ))
    }
    #endif

    func testVersionSelectorUsesRichPrePlaySummary() {
        let version = decodedVersions("""
        [
          {
            "file_id": 1,
            "resolution": "2160p",
            "codec_video": "hevc",
            "codec_audio": "truehd",
            "hdr": true
          }
        ]
        """)[0]

        XCTAssertEqual(
            DetailPlaybackFormatting.versionShortLabel(version),
            "2160p · HEVC · HDR · TrueHD"
        )
    }

    func testVersionSelectorUsesDVForDolbyVisionMetadata() {
        let version = decodedVersions("""
        [
          {
            "file_id": 1,
            "resolution": "2160p",
            "codec_video": "hevc",
            "codec_audio": "eac3",
            "hdr": true,
            "video_tracks": [
              { "dolby_vision": "Profile 8.1", "color_range": "tv" }
            ]
          }
        ]
        """)[0]

        XCTAssertEqual(
            DetailPlaybackFormatting.versionShortLabel(version),
            "2160p · HEVC · DV · EAC3"
        )
        XCTAssertEqual(
            DetailPlaybackFormatting.versionCompactLabel(version),
            "2160p · DV"
        )
        XCTAssertEqual(
            DetailPlaybackFormatting.versionPrimaryText(version),
            "2160p · HEVC · DV · EAC3"
        )
    }

    private func decodedVersions(_ json: String) -> [FileVersion] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode([FileVersion].self, from: Data(json.utf8))
    }

    /// A channel plays the version the quality picks, among those that fill
    /// the slot laid out for the scheduled file.
    func testAChannelPlaysTheVersionTheQualityPicksForTheSlot() {
        func pick(_ versions: String, quality: String? = nil, scheduled: Int = 1) -> Int? {
            DetailVersionSelection.channelVersion(
                scheduledFileId: scheduled, in: decodedVersions(versions),
                preferredQualityId: quality
            )?.fileId
        }
        let slot = """
        [
          { "file_id": 1, "resolution": "2160p", "duration": 7200 },
          { "file_id": 2, "resolution": "1080p", "duration": 7204 },
          { "file_id": 3, "resolution": "720p", "duration": 7300 }
        ]
        """
        XCTAssertEqual(pick(slot), 1, "Auto is the first the server lists")
        XCTAssertEqual(pick(slot, quality: "1080p"), 2)
        XCTAssertEqual(pick(slot, quality: "720p"), 2, "720p is longer than the slot, so the closest one above plays")
        XCTAssertEqual(pick(slot, scheduled: 2), 1, "Auto picks the same whichever was added first")
        XCTAssertEqual(pick(slot, scheduled: 9), nil)

        XCTAssertEqual(pick("""
        [
          { "file_id": 1, "resolution": "2160p", "duration": 7200 },
          { "file_id": 2, "resolution": "1080p", "duration": 7200, "edition_raw": "Extended", "edition_key": "extended" },
          { "file_id": 3, "resolution": "1080p", "duration": 7200, "presentation_part_index": 1, "presentation_part_total": 2 }
        ]
        """, quality: "1080p"), 1, "Another cut and a part of a longer film are other programs")
        XCTAssertEqual(pick("""
        [
          { "file_id": 2, "resolution": "1080p", "duration": 7200 },
          { "file_id": 1, "resolution": "2160p" }
        ]
        """, quality: "1080p"), 1, "Without its length nothing can be compared to it")
    }

    /// A channel's start picks its version, not the last-played one. A file
    /// it names wins: the one playing, or the scheduled file as a fallback.
    func testAChannelsStartPicksAVersionUnlessItNamesOne() {
        let versions = decodedVersions("""
        [
          { "file_id": 1, "resolution": "2160p", "duration": 7200 },
          { "file_id": 2, "resolution": "1080p", "duration": 7200 }
        ]
        """)
        func start(_ fileId: Int?) -> PlaybackSessionBridge.StartSelection {
            PlaybackSessionBridge.startSelection(
                versions: versions, requestedFileId: fileId, lastFileId: 1, lastFileInProgress: true,
                prefersLastUsedVersion: true, startsAtFirstPart: false, preferredQualityOverride: nil,
                settingsQuality: AppleQualityAxes(resolution: "1080p", bitrateKbps: nil), scheduledFileId: 1
            )
        }
        XCTAssertEqual(start(nil).version.fileId, 2)
        XCTAssertEqual(start(1).version.fileId, 1)
        // The server can still play another version than either.
        XCTAssertFalse(start(nil).keepsVersion)
        XCTAssertFalse(start(1).keepsVersion)
    }

    func testEditionsGroupVersionsByEditionLabel() {
        let versions = decodedVersions("""
        [
          { "file_id": 1, "edition_raw": "Director's Cut", "edition_key": "directors_cut", "resolution": "4K" },
          { "file_id": 2, "edition_raw": "Director's Cut", "edition_key": "directors_cut", "resolution": "1080p" },
          { "file_id": 3, "resolution": "1080p" }
        ]
        """)

        let editions = PlaybackEditions.editions(from: versions)

        XCTAssertTrue(editions.count == 2, "Expected 2 editions; got \(editions.count)")
        XCTAssertTrue(editions[0].label == "Director's Cut", "First edition label wrong: \(editions[0].label)")
        XCTAssertTrue(editions[0].versions.count == 2, "Director's Cut should hold 2 versions")
        XCTAssertTrue(editions[1].label == "Standard", "Untitled edition should be labeled Standard; got \(editions[1].label)")
    }

    func testEditionForFileIdFindsOwningEdition() {
        let versions = decodedVersions("""
        [
          { "file_id": 1, "edition_raw": "Theatrical", "edition_key": "theatrical", "resolution": "1080p" },
          { "file_id": 2, "edition_raw": "Extended", "edition_key": "extended", "resolution": "1080p" }
        ]
        """)

        let edition = PlaybackEditions.edition(forFileId: 2, in: versions)

        XCTAssertTrue(edition?.label == "Extended", "fileId 2 should resolve to Extended; got \(edition?.label ?? "nil")")
    }

    func testSingleAudioAndVersionChoicesShowButOnlyMultipleChoicesEnable() {
        let singleChoiceVersion = decodedVersions("""
        [
          {
            "file_id": 1,
            "resolution": "4K",
            "audio_tracks": [
              { "codec": "aac", "language": "eng" }
            ],
            "subtitle_tracks": [
              { "index": 2, "codec": "srt", "language": "eng" }
            ]
          }
        ]
        """)[0]

        XCTAssertFalse(DetailPlaybackFormatting.shouldEnableVersionSelector(
            versions: [singleChoiceVersion],
            currentVersion: singleChoiceVersion
        ))
        XCTAssertTrue(DetailPlaybackFormatting.shouldShowAudioValue(version: singleChoiceVersion))
        XCTAssertFalse(DetailPlaybackFormatting.shouldEnableAudioSelector(version: singleChoiceVersion))

        let multipleChoiceVersion = decodedVersions("""
        [
          {
            "file_id": 2,
            "resolution": "4K",
            "audio_tracks": [
              { "codec": "aac", "language": "eng" },
              { "codec": "ac3", "language": "spa" }
            ],
            "subtitle_tracks": [
              { "index": 2, "codec": "srt", "language": "eng" },
              { "index": 3, "codec": "srt", "language": "spa" }
            ]
          }
        ]
        """)[0]

        XCTAssertTrue(DetailPlaybackFormatting.shouldEnableAudioSelector(version: multipleChoiceVersion))
        XCTAssertTrue(DetailPlaybackFormatting.shouldEnableSubtitleSelector(version: multipleChoiceVersion))
    }

    /// silo-apple#337 C10: a file's only subtitle track (an ASS track without
    /// the default flag) starts Off under Auto. The row must not name it as if
    /// it will play, and it must stay selectable so the viewer can turn it on.
    func testSingleSubtitleTrackIsSelectableAndNotLabelledAsPlaying() throws {
        let version = decodedVersions("""
        [
          {
            "file_id": 1,
            "resolution": "720p",
            "audio_tracks": [
              { "codec": "opus" }
            ],
            "subtitle_tracks": [
              { "index": 2, "codec": "ass", "language": "eng" }
            ]
          }
        ]
        """)[0]

        XCTAssertTrue(DetailPlaybackFormatting.shouldShowSubtitleValue(version: version))
        XCTAssertTrue(DetailPlaybackFormatting.shouldEnableSubtitleSelector(version: version))
        XCTAssertEqual(
            DetailPlaybackFormatting.subtitleValueLabel(version: version, selectedSubtitleTrackIndex: nil),
            "Auto"
        )
        XCTAssertEqual(
            DetailPlaybackFormatting.subtitleValueLabel(version: version, selectedSubtitleTrackIndex: -1),
            "Off"
        )
        let option = DetailPlaybackFormatting.subtitleOptions(
            version: version,
            selectedSubtitleTrackIndex: nil,
            preferredLanguage: nil
        ).first
        XCTAssertEqual(option?.isSelectable, true)
        let picked = try XCTUnwrap(option?.selectionIndex)
        XCTAssertEqual(
            DetailPlaybackFormatting.subtitleValueLabel(version: version, selectedSubtitleTrackIndex: picked),
            "English · ASS"
        )
        XCTAssertFalse(DetailPlaybackFormatting.shouldEnableSubtitleSelector(version: nil))
    }

    func testVersionSelectorScopesChoicesToCurrentEdition() {
        let versions = decodedVersions("""
        [
          { "file_id": 1, "edition_raw": "Theatrical", "edition_key": "theatrical", "resolution": "4K" },
          { "file_id": 2, "edition_raw": "Extended", "edition_key": "extended", "resolution": "4K" },
          { "file_id": 3, "edition_raw": "Extended", "edition_key": "extended", "resolution": "1080p" }
        ]
        """)

        XCTAssertFalse(DetailPlaybackFormatting.shouldEnableVersionSelector(
            versions: versions,
            currentVersion: versions[0]
        ))
        XCTAssertTrue(DetailPlaybackFormatting.shouldEnableVersionSelector(
            versions: versions,
            currentVersion: versions[2]
        ))
        XCTAssertTrue(
            DetailPlaybackFormatting.versionSelectorVersions(
                versions: versions,
                currentVersion: versions[2]
            ).map(\.fileId) == [2, 3]
        )
    }

    func testAudioOptionsUseOrdinalIndexes() {
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "audio_tracks": [
              { "codec": "aac", "language": "eng", "default": true },
              { "codec": "truehd", "language": "jpn", "layout": "7.1" }
            ]
          }
        ]
        """)

        let options = DetailPlaybackFormatting.audioOptions(
            version: versions[0],
            selectedAudioTrackIndex: 1
        )

        XCTAssertTrue(options.count == 2)
        XCTAssertTrue(options[0].ordinal == 0)
        XCTAssertTrue(options[1].ordinal == 1)
        XCTAssertTrue(options[1].isSelected)
    }

    func testEffectiveAudioLabelPrefersServerEffectiveTrack() {
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "effective_audio_track_index": 1,
            "audio_tracks": [
              { "codec": "aac", "language": "eng", "default": true },
              { "codec": "truehd", "language": "jpn", "layout": "7.1" }
            ]
          }
        ]
        """)

        let version = versions[0]
        let effectiveLabel = DetailPlaybackFormatting.audioValueLabel(
            version: version,
            selectedAudioTrackIndex: nil
        )
        let selectedLabel = DetailPlaybackFormatting.audioValueLabel(
            version: version,
            selectedAudioTrackIndex: 0
        )
        let annotatedAutoLabel = DetailPlaybackFormatting.audioValueLabel(
            version: version,
            selectedAudioTrackIndex: nil,
            annotateAuto: true
        )

        XCTAssertTrue(version.effectiveAudioTrackIndex == 1)
        XCTAssertTrue(effectiveLabel == "Japanese · TrueHD · 7.1", "Expected effective track label; got \(effectiveLabel)")
        XCTAssertTrue(selectedLabel == "English · AAC", "Selected ordinal should override effective track; got \(selectedLabel)")
        XCTAssertEqual(annotatedAutoLabel, "Auto: Japanese · TrueHD · 7.1")

        let defaultFallback = decodedVersions("""
        [
          {
            "file_id": 2,
            "audio_tracks": [
              { "codec": "aac", "language": "eng" },
              { "codec": "ac3", "language": "spa", "default": true }
            ]
          }
        ]
        """)[0]
        let defaultLabel = DetailPlaybackFormatting.audioValueLabel(
            version: defaultFallback,
            selectedAudioTrackIndex: nil
        )
        XCTAssertTrue(defaultLabel == "Spanish · AC3", "Expected default track label; got \(defaultLabel)")

        let firstFallback = decodedVersions("""
        [
          {
            "file_id": 3,
            "audio_tracks": [
              { "codec": "aac", "language": "eng" },
              { "codec": "ac3", "language": "spa" }
            ]
          }
        ]
        """)[0]
        let firstLabel = DetailPlaybackFormatting.audioValueLabel(
            version: firstFallback,
            selectedAudioTrackIndex: nil
        )
        XCTAssertTrue(firstLabel == "English · AAC", "Expected first track fallback; got \(firstLabel)")
    }

    func testAudioLabelsSimplifyTechnicalTitles() {
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "effective_audio_track_index": 0,
            "audio_tracks": [
              {
                "title": "atsc a/52b (ac-3, e-ac-3)",
                "codec": "eac3",
                "channels": 6,
                "language": "eng",
                "default": true
              }
            ]
          }
        ]
        """)

        let label = DetailPlaybackFormatting.audioValueLabel(
            version: versions[0],
            selectedAudioTrackIndex: nil
        )
        let options = DetailPlaybackFormatting.audioOptions(
            version: versions[0],
            selectedAudioTrackIndex: nil
        )

        XCTAssertTrue(label == "English · EAC3 · 5.1", "Expected simplified audio label; got \(label)")
        XCTAssertTrue(options[0].title == "English")
        XCTAssertTrue(options[0].detail == "EAC3 · 5.1 · Default · Preferred")
    }

    func testSubtitleNilIndexDoesNotCollideWithOff() {
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              {
                "codec": "srt",
                "language": "eng",
                "file_name": "/subs/English.srt",
                "external": true
              }
            ]
          }
        ]
        """)

        XCTAssertTrue(
            versions[0].subtitleTracks?.first?.id == "-1|/subs/English.srt",
            "external subtitle id should incorporate the decoded path so it stays unique"
        )

        let options = DetailPlaybackFormatting.subtitleOptions(
            version: versions[0],
            selectedSubtitleTrackIndex: -1,
            preferredLanguage: nil
        )

        XCTAssertTrue(options.count == 1)
        XCTAssertTrue(options[0].selectionIndex == nil)
        XCTAssertTrue(options[0].title == "English")
        XCTAssertTrue(options[0].detail == "SRT · External · Available in player")
        XCTAssertFalse(options[0].isSelectable)
        XCTAssertFalse(options[0].isSelected)
        XCTAssertTrue(
            DetailPlaybackFormatting.subtitleValueLabel(
                version: versions[0],
                selectedSubtitleTrackIndex: -1
            ) == "Off"
        )
    }

    func testAutoSubtitlePreviewPrefersEmbeddedOverExternal() {
        // Protocol V3 resolves in combined order (externals first), and this
        // used to start the external ASS file. Playback now prefers the
        // embedded track (silo-server #1849: a sidecar may be out of sync with
        // this release), and the detail "Auto:" preview must name that same
        // track. The external row comes first here so list order can't decide.
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "index": 7, "codec": "ass", "language": "eng", "external": true, "external_path": "movie.en.ass" },
              { "index": 2, "codec": "subrip", "language": "eng" }
            ]
          }
        ]
        """)
        let label = DetailPlaybackFormatting.subtitleValueLabel(
            version: versions[0],
            selectedSubtitleTrackIndex: nil,
            autoContext: .init(preferredLanguage: "en", mode: "always", audioLanguage: "ja")
        )
        XCTAssertEqual(label, "Auto: English · SRT", "preview must name the embedded track playback starts on; got \(label)")
    }

    func testAutoSubtitlePreviewNamesTheDefaultTrackPlaybackStarts() {
        // With no track in the preferred language the resolver leaves the
        // choice to the file, and playback starts its default track. The
        // preview must name that track, not promise "Off".
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "index": 2, "codec": "subrip", "language": "eng" },
              { "index": 3, "codec": "subrip", "language": "fre", "default": true }
            ]
          }
        ]
        """)
        let label = DetailPlaybackFormatting.subtitleValueLabel(
            version: versions[0],
            selectedSubtitleTrackIndex: nil,
            autoContext: .init(preferredLanguage: "de", mode: "auto", audioLanguage: "ja")
        )
        let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: versions[0],
            explicitFFmpegIndex: nil,
            explicitCombinedIndex: nil,
            preferredLanguage: "de",
            mode: .auto,
            showForced: false,
            trackSignature: nil,
            currentAudioLanguage: "ja"
        )
        XCTAssertEqual(intent.ffmpegStreamIndex, 3)
        let french = DetailPlaybackFormatting.subtitleValueLabel(
            version: versions[0],
            selectedSubtitleTrackIndex: 3
        )
        XCTAssertEqual(label, "Auto: \(french)")
    }

    func testFallbackSubtitleLanguagePreviewsAndStartsTheSameTrack() {
        // Dutch preferred, English as the fallback.
        func check(
            _ tracks: String, mode: SubtitleMode = .auto, showForced: Bool = false, audio: String,
            starts index: Int?, line: UInt = #line
        ) {
            let version = decodedVersions(#"[{ "file_id": 1, "subtitle_tracks": [\#(tracks)] }]"#)[0]
            let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: nil, explicitCombinedIndex: nil,
                preferredLanguage: "nl", fallbackLanguage: "en", mode: mode, showForced: showForced,
                trackSignature: nil, currentAudioLanguage: audio
            )
            XCTAssertEqual(intent.ffmpegStreamIndex, index, line: line)
            let label = DetailPlaybackFormatting.subtitleValueLabel(
                version: version, selectedSubtitleTrackIndex: nil,
                autoContext: .init(preferredLanguage: "nl", fallbackLanguage: "en", mode: mode.rawValue,
                                   audioLanguage: audio, showForced: showForced)
            )
            let expected = index.map {
                DetailPlaybackFormatting.subtitleValueLabel(version: version, selectedSubtitleTrackIndex: $0)
            } ?? "Off"
            XCTAssertEqual(label, "Auto: \(expected)", line: line)
        }
        let english = #"{ "index": 3, "codec": "subrip", "language": "eng", "default": true }"#
        let dutch = #"{ "index": 4, "codec": "subrip", "language": "dut" }"#
        let dutchForced = #"{ "index": 5, "codec": "subrip", "language": "dut", "forced": true }"#
        let englishForced = #"{ "index": 6, "codec": "subrip", "language": "eng", "forced": true }"#
        let frenchForced = #"{ "index": 7, "codec": "subrip", "language": "fre", "forced": true }"#

        check("\(english), \(dutch)", audio: "kor", starts: 4)
        check(english, audio: "kor", starts: 3)
        // English audio needs no English subtitles, even the file's default.
        check(english, audio: "eng", starts: nil)
        check("\(frenchForced), \(english), \(englishForced)", showForced: true, audio: "eng", starts: 6)
        check(english, mode: .always, audio: "eng", starts: 3)
        // Dutch signs alone don't replace English dialogue the viewer needs.
        check("\(english), \(dutchForced)", audio: "kor", starts: 3)
        check("\(english), \(dutchForced)", audio: "eng", starts: 5)
        check("\(englishForced), \(dutchForced)", audio: "kor", starts: 5)
        // A full Dutch track counts even when a forced one ranks above it,
        // as text does over one that needs a burn-in.
        let dutchBurnIn = #"{ "index": 8, "codec": "xsub", "language": "dut" }"#
        check("\(english), \(dutchForced), \(dutchBurnIn)", audio: "kor", starts: 5)
    }

    func testOnlyTheSavedTrackItselfKeepsForcedSubtitlesOverTheFallback() {
        // The viewer picked Dutch subtitles, full unless `savedForced`, on
        // another episode.
        func check(
            _ tracks: String, savedForced: Bool = false, savedCodec: String = "subrip", savedLabel: String = "",
            fallback: String? = "en",
            mode: SubtitleMode = .always, audio: String = "kor", seeds: Int?, starts: Int?, line: UInt = #line
        ) {
            let version = decodedVersions(#"[{ "file_id": 1, "subtitle_tracks": [\#(tracks)] }]"#)[0]
            let signature = SubtitleTrackSignature(source: "embedded", language: "nl", codec: savedCodec,
                                                   label: savedLabel, forced: savedForced, hearingImpaired: false)
            let seed = DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                version: version, signature: signature, fallbackLanguage: fallback, mode: mode.rawValue,
                showForced: false, usesDeviceSettings: false
            )
            XCTAssertEqual(seed, seeds, line: line)
            let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: seed, explicitCombinedIndex: nil,
                preferredLanguage: "nl", fallbackLanguage: fallback, mode: mode, showForced: false,
                trackSignature: signature, currentAudioLanguage: audio
            )
            XCTAssertEqual(intent.ffmpegStreamIndex, starts, line: line)
        }
        let english = #"{ "index": 3, "codec": "subrip", "language": "eng" }"#
        let dutchForced = #"{ "index": 5, "codec": "subrip", "language": "dut", "forced": true }"#
        let dutch = #"{ "index": 4, "codec": "subrip", "language": "dut" }"#

        check("\(english), \(dutchForced)", seeds: nil, starts: 3)
        check("\(english), \(dutchForced)", mode: .auto, seeds: nil, starts: 3)
        check("\(english), \(dutchForced), \(dutch)", seeds: 4, starts: 4)
        // No full fallback track, or audio the viewer understands: as before.
        check(dutchForced, seeds: nil, starts: 5)
        check("\(english), \(dutchForced)", mode: .auto, audio: "eng", seeds: nil, starts: 5)
        check("\(english), \(dutchForced)", mode: .auto, audio: "dut", seeds: nil, starts: 5)
        // The saved forced track itself, whose codec has two names, and which
        // the server names after its language when it has no title.
        check("\(english), \(dutchForced)", savedForced: true, seeds: 5, starts: 5)
        check("\(english), \(dutchForced)", savedForced: true, savedCodec: "srt", savedLabel: "dut", seeds: 5, starts: 5)
        // Another forced track, by codec or by label.
        for mode in [SubtitleMode.always, .auto] {
            check("\(english), \(dutchForced)", savedForced: true, savedCodec: "ass", mode: mode, seeds: nil, starts: 3)
            check("\(english), \(dutchForced)", savedForced: true, savedLabel: "Signs", mode: mode, seeds: nil, starts: 3)
        }
        // A fallback that is no language, or the pick's own, is none.
        check("\(english), \(dutchForced)", savedForced: true, savedCodec: "ass", fallback: "und", seeds: 5, starts: 5)
        check("\(english), \(dutchForced)", savedForced: true, savedCodec: "ass", fallback: "nl-BE", seeds: 5, starts: 5)
        // Without a fallback, a loose match still counts.
        check("\(english), \(dutchForced)", fallback: nil, seeds: 5, starts: 5)
        check("\(english), \(dutchForced)", savedForced: true, savedCodec: "ass", fallback: nil, seeds: 5, starts: 5)
    }

    /// The page and the start request agree in Auto and Always on: the file's
    /// default track doesn't start, only the forced one in the audio's language.
    func testWithoutALanguagePreviewsAndStartsOnlyForcedSubtitles() {
        let version = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "index": 2, "codec": "subrip", "language": "eng", "default": true },
              { "index": 3, "codec": "subrip", "language": "kor", "forced": true }
            ]
          }
        ]
        """)[0]
        for mode in [SubtitleMode.auto, .always] {
            for (audio, stream) in [("kor", 3), ("jpn", nil), ("und", nil)] as [(String, Int?)] {
                let intent = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                    version: version, explicitFFmpegIndex: nil, explicitCombinedIndex: nil, preferredLanguage: nil,
                    mode: mode, showForced: true, trackSignature: nil, currentAudioLanguage: audio
                )
                XCTAssertEqual(intent.ffmpegStreamIndex, stream, audio)
                let label = DetailPlaybackFormatting.subtitleValueLabel(
                    version: version, selectedSubtitleTrackIndex: nil,
                    autoContext: .init(preferredLanguage: nil, mode: mode.rawValue, audioLanguage: audio, showForced: true)
                )
                let named = stream.map {
                    DetailPlaybackFormatting.subtitleValueLabel(version: version, selectedSubtitleTrackIndex: $0)
                }
                XCTAssertEqual(label, "Auto: \(named ?? "Off")", audio)
            }
        }
    }

    func testAutoSubtitlePreviewKeepsEmbeddedStreamZero() {
        // The wire omits a zero stream index. An embedded row with no index is
        // FFmpeg stream 0, which the plan can select, so the preview must
        // still name it rather than falling through to a later track.
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "codec": "subrip", "language": "eng" },
              { "index": 3, "codec": "ass", "language": "jpn" }
            ]
          }
        ]
        """)
        let label = DetailPlaybackFormatting.subtitleValueLabel(
            version: versions[0],
            selectedSubtitleTrackIndex: nil,
            autoContext: .init(preferredLanguage: "en", mode: "always", audioLanguage: "ja")
        )
        XCTAssertEqual(label, "Auto: English · SRT", "embedded stream 0 must remain a preview candidate; got \(label)")
    }

    func testDetailNeverOffersOrStartsOnASubtitleTheServerCannotDeliver() {
        // An embedded track the server stored with no codec (a Matroska
        // S_TEXT/WEBVTT track) is refused when a start asks for it, so the
        // detail page can't offer it, Auto can't land on it even as the
        // file's default, and an explicit pick of it starts without
        // subtitles instead of failing the start.
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "index": 2, "language": "eng", "default": true },
              { "codec": "srt", "language": "eng", "file_name": "/subs/en.srt", "external": true }
            ]
          }
        ]
        """)
        let version = versions[0]
        XCTAssertEqual(version.subtitleTracks?[0].hasUnsupportedFormat, true)
        XCTAssertEqual(version.subtitleTracks?[1].hasUnsupportedFormat, false)

        let options = DetailPlaybackFormatting.subtitleOptions(
            version: version, selectedSubtitleTrackIndex: nil, preferredLanguage: nil
        )
        guard let embedded = options.first(where: { $0.selectionIndex == 2 }) else {
            return XCTFail("missing embedded option")
        }
        XCTAssertFalse(embedded.isSelectable)
        XCTAssertTrue(embedded.detail.contains("Unsupported format"), embedded.detail)

        func intent(mode: SubtitleMode, explicitFFmpeg: Int? = nil, explicitCombined: Int? = nil) -> PlaybackSessionBridge.InitialProtocolV3SubtitleIntent {
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: version, explicitFFmpegIndex: explicitFFmpeg, explicitCombinedIndex: explicitCombined,
                preferredLanguage: "en", mode: mode, showForced: false, trackSignature: nil,
                currentAudioLanguage: "ja"
            )
        }
        // Auto in English lands on the external sidecar, the only English
        // track the server can deliver.
        XCTAssertEqual(intent(mode: .always).combinedIndex, 0)
        XCTAssertEqual(
            DetailPlaybackFormatting.subtitleValueLabel(
                version: version, selectedSubtitleTrackIndex: nil,
                autoContext: .init(preferredLanguage: "en", mode: "always", audioLanguage: "ja")
            ),
            "Auto: English · SRT"
        )
        // Left to the file, playback would start its default track; that one
        // can't be delivered, so it starts without subtitles.
        let fileDefault = PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
            version: version, explicitFFmpegIndex: nil, explicitCombinedIndex: nil,
            preferredLanguage: "de", mode: .auto, showForced: false, trackSignature: nil,
            currentAudioLanguage: "ja"
        )
        XCTAssertNil(fileDefault.ffmpegStreamIndex)
        XCTAssertNil(fileDefault.combinedIndex)
        XCTAssertEqual(
            DetailPlaybackFormatting.subtitleValueLabel(
                version: version, selectedSubtitleTrackIndex: nil,
                autoContext: .init(preferredLanguage: "de", mode: "auto", audioLanguage: "ja")
            ),
            "Auto: Off"
        )
        // A saved explicit pick of it, by stream or by combined ordinal.
        for explicit in [intent(mode: .always, explicitFFmpeg: 2), intent(mode: .always, explicitCombined: 1)] {
            XCTAssertNil(explicit.ffmpegStreamIndex)
            XCTAssertNil(explicit.combinedIndex)
        }
        // A remembered pick of it doesn't seed the selector with it.
        XCTAssertNotEqual(
            DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                version: version,
                signature: SubtitleTrackSignature(source: "embedded", language: "eng"),
                mode: "always", showForced: false, usesDeviceSettings: false
            ),
            2
        )
    }

    func testSubtitleOptionsKeepEmbeddedStreamZeroSelectable() {
        // The wire omits a zero stream index. The selector, sanitization and
        // persistence paths must all read an embedded nil index as stream 0
        // so the user can pick it manually, not just via auto-resolution.
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "codec": "subrip", "language": "eng" },
              { "codec": "srt", "language": "fra", "file_name": "/subs/fr.srt", "external": true }
            ]
          }
        ]
        """)
        XCTAssertEqual(versions[0].subtitleTracks?[0].selectionIndex, 0)
        XCTAssertNil(versions[0].subtitleTracks?[1].selectionIndex)

        let options = DetailPlaybackFormatting.subtitleOptions(
            version: versions[0],
            selectedSubtitleTrackIndex: 0,
            preferredLanguage: nil
        )
        guard let embedded = options.first(where: { $0.title == "English" }) else {
            return XCTFail("missing embedded option")
        }
        XCTAssertEqual(embedded.selectionIndex, 0)
        XCTAssertTrue(embedded.isSelectable)
        XCTAssertTrue(embedded.isSelected)
        XCTAssertFalse(embedded.detail.contains("Available in player"))

        XCTAssertEqual(
            DetailPlaybackFormatting.subtitleValueLabel(version: versions[0], selectedSubtitleTrackIndex: 0),
            "English · SRT"
        )
        XCTAssertEqual(
            TrackSelectionPersistence.subtitleRequest(version: versions[0], ffIndex: 0)?.subtitleTrackIndex,
            0
        )
    }

    func testSignatureSubtitlePreviewConsidersExternalTracks() {
        // A persisted signature that ties between an embedded and an external
        // track resolves to the external one in playback (combined order).
        // The preview's signature pass must consider externals too.
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              { "index": 2, "codec": "subrip", "language": "eng" },
              { "index": 9, "codec": "ass", "language": "eng", "external": true, "external_path": "movie.en.ass" }
            ]
          }
        ]
        """)
        let signature = SubtitleTrackSignature(source: nil, language: "en", codec: nil, label: nil, forced: false, hearingImpaired: false)
        let label = DetailPlaybackFormatting.subtitleValueLabel(
            version: versions[0],
            selectedSubtitleTrackIndex: nil,
            autoContext: .init(preferredLanguage: "en", mode: "auto", signature: signature, audioLanguage: "ja")
        )
        XCTAssertEqual(label, "Auto: English · ASS", "signature preview must include external tracks; got \(label)")
    }

    func testSubtitleLabelsIncludeTypeAndLanguage() {
        let versions = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              {
                "index": 2,
                "title": "sdh",
                "codec": "subrip",
                "language": "eng",
                "default": true
              },
              {
                "index": 3,
                "codec": "srt",
                "language": "jpn"
              }
            ]
          }
        ]
        """)

        let options = DetailPlaybackFormatting.subtitleOptions(
            version: versions[0],
            selectedSubtitleTrackIndex: 2,
            preferredLanguage: nil
        )
        let selectedLabel = DetailPlaybackFormatting.subtitleValueLabel(
            version: versions[0],
            selectedSubtitleTrackIndex: 2
        )

        XCTAssertTrue(options.count == 2)
        XCTAssertTrue(options[0].title == "English", "Expected language-first subtitle label; got \(options[0].title)")
        XCTAssertTrue(options[0].detail == "SRT · SDH · Default", "Expected subtitle type detail; got \(options[0].detail)")
        XCTAssertTrue(options[1].title == "Japanese", "Expected language-first subtitle label; got \(options[1].title)")
        XCTAssertTrue(options[1].detail == "SRT", "Expected subtitle format detail; got \(options[1].detail)")
        XCTAssertTrue(selectedLabel == "English (SDH) · SRT", "Expected selected subtitle label; got \(selectedLabel)")
    }

    func testSubtitleLabelsDoNotDuplicateTitleBasedMarkers() {
        let version = decodedVersions("""
        [
          {
            "file_id": 1,
            "subtitle_tracks": [
              {
                "index": 2,
                "title": "Signs and Songs Forced",
                "codec": "srt",
                "language": "eng",
                "forced": false
              },
              {
                "index": 3,
                "title": "Director's Commentary (Hearing Impaired)",
                "codec": "srt"
              }
            ]
          }
        ]
        """)[0]

        let options = DetailPlaybackFormatting.subtitleOptions(
            version: version,
            selectedSubtitleTrackIndex: 2,
            preferredLanguage: nil
        )

        XCTAssertTrue(options[0].detail == "Signs and Songs Forced · SRT · Forced")
        XCTAssertTrue(
            DetailPlaybackFormatting.subtitleValueLabel(
                version: version,
                selectedSubtitleTrackIndex: 3
            ) == "Director's Commentary (Hearing Impaired) · SRT",
            "The hearing-impaired marker is already present in the detail title and should not be repeated"
        )
    }

    private func version(fileId: Int, resolution: String?) -> FileVersion {
        FileVersion(
            fileId: fileId,
            fileName: nil,
            resolution: resolution,
            codecVideo: "hevc",
            codecAudio: nil,
            hdr: nil,
            container: nil,
            fileSize: nil,
            duration: nil,
            bitrate: nil,
            videoTracks: nil,
            audioTracks: nil,
            subtitleTracks: nil,
            chapters: nil,
            intro: nil,
            credits: nil
        )
    }

    func testAudiobookMediaTypeNormalization() {
        XCTAssertTrue(SiloMediaType.isAudiobook("audiobook"))
        XCTAssertTrue(SiloMediaType.isAudiobook("audiobooks"))
        XCTAssertTrue(SiloMediaType.isAudiobook("book"))
        XCTAssertTrue(SiloMediaType.isAudiobook("books"))
        XCTAssertFalse(SiloMediaType.isAudiobook("movies"))

        let library = Library(
            id: 10,
            name: "Audiobooks",
            type: "audiobooks",
            sortOrder: nil,
            posterUrl: nil
        )
        XCTAssertTrue(library.isAudiobookLibrary)
    }

    func testAudioPlaybackTimelineMapsGlobalAndLocalTime() {
        let tracks = [
            AudioPlaybackTrack(
                index: 0,
                fileId: 7,
                fileName: nil,
                version: version(fileId: 7, resolution: nil),
                durationSeconds: 120,
                startOffsetSeconds: 0
            ),
            AudioPlaybackTrack(
                index: 1,
                fileId: 8,
                fileName: nil,
                version: version(fileId: 8, resolution: nil),
                durationSeconds: 180,
                startOffsetSeconds: 120
            ),
        ]

        XCTAssertTrue(AudioPlaybackTimeline.trackIndex(at: -10, tracks: tracks) == 0)
        XCTAssertTrue(AudioPlaybackTimeline.trackIndex(at: 119.9, tracks: tracks) == 0)
        XCTAssertTrue(AudioPlaybackTimeline.trackIndex(at: 120, tracks: tracks) == 1)
        XCTAssertTrue(AudioPlaybackTimeline.trackIndex(at: 500, tracks: tracks) == 1)

        let second = tracks[1]
        XCTAssertTrue(AudioPlaybackTimeline.localTime(for: 135, in: second) == 15)
        XCTAssertTrue(AudioPlaybackTimeline.localTime(for: 999, in: second) == 180)
        XCTAssertTrue(AudioPlaybackTimeline.globalTime(for: 45, in: second) == 165)
        XCTAssertTrue(AudioPlaybackTimeline.globalTime(for: -1, in: second) == 120)
    }

    func testRealtimeMarkersUpdatedEventDecodesPayload() {
        let json = """
        {
          "type": "event",
          "session_id": "session-1",
          "name": "markers_updated",
          "payload": {
            "session_id": "session-1",
            "file_id": 42,
            "intro": { "start": 12.0, "end": 75.0 },
            "credits": null,
            "recap": { "start": 80.0, "end": 92.0 }
          }
        }
        """

        guard case .event(let event)? = parsePlaybackRealtimeInboundMessage(Data(json.utf8)) else {
            XCTFail("Expected markers_updated event")
            return
        }

        XCTAssertTrue(event.sessionId == "session-1")
        XCTAssertTrue(event.name == .markersUpdated)

        guard let payload = PlaybackRealtimeMarkersUpdatedPayload(payload: event.payload) else {
            XCTFail("Expected markers_updated payload")
            return
        }
        XCTAssertTrue(payload.sessionId == "session-1")
        XCTAssertTrue(payload.fileId == 42)
        XCTAssertTrue(payload.intro?.start == 12.0)
        XCTAssertTrue(payload.intro?.end == 75.0)
        XCTAssertTrue(payload.credits == nil)
        XCTAssertTrue(payload.introUpdate == .set(TimeRange(start: 12.0, end: 75.0)))
        XCTAssertTrue(payload.creditsUpdate == .clear)
        XCTAssertEqual(payload.recapUpdate, .set(TimeRange(start: 80, end: 92)))

        let missingMarkersPayload = PlaybackRealtimeMarkersUpdatedPayload(
            payload: ["file_id": .number(42)]
        )
        XCTAssertTrue(missingMarkersPayload?.introUpdate == .unchanged)
        XCTAssertTrue(missingMarkersPayload?.creditsUpdate == .unchanged)
        XCTAssertEqual(missingMarkersPayload?.recapUpdate, .unchanged)
        let clearRecap = PlaybackRealtimeMarkersUpdatedPayload(payload: ["file_id": .number(42), "recap": .null])
        XCTAssertEqual(clearRecap?.recapUpdate, .clear)
    }
}
