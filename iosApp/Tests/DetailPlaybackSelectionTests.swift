import XCTest
import Foundation
@testable import Silo

/// The selector picks both detail pages (iPhone, iPad and Mac; Apple TV)
/// share stay on streams of the file the page shows.
final class DetailPlaybackSelectionTests: XCTestCase {
    private struct Source: DetailPlaybackSource {
        var contentId = "movie"
        var seriesId: String? = nil
        var selectableVersions: [FileVersion]
        var userData: LeafItemUserData? = nil
        var playbackVariants: [PlaybackVariant]? = nil
        var effectiveSubtitleMode: String? = nil
        var effectiveSubtitleTrackSignature: SubtitleTrackSignature? = nil
        var showsForcedSubtitles = true
    }

    /// Theatrical in one 1080p file; a Director's Cut with a two-track 4K
    /// file. The 4K file's second subtitle has no codec, so the server
    /// can't deliver it.
    private let source = Source(selectableVersions: {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode([FileVersion].self, from: Data("""
        [
          { "file_id": 18, "edition_raw": "Theatrical", "edition_key": "theatrical", "resolution": "1080p",
            "audio_tracks": [ { "index": 1, "codec": "aac", "language": "en" } ],
            "subtitle_tracks": [ { "index": 2, "codec": "subrip", "language": "en" } ] },
          { "file_id": 32, "edition_raw": "Directors Cut", "edition_key": "director_cut", "resolution": "2160p",
            "audio_tracks": [ { "index": 1, "codec": "truehd", "language": "en" },
                              { "index": 2, "codec": "ac3", "language": "fr" } ],
            "subtitle_tracks": [ { "index": 3, "codec": "subrip", "language": "en" },
                                 { "index": 4, "language": "en" } ] }
        ]
        """.utf8))
    }())

    func testAnEditionPickThatChangesTheFileDropsTheAudioPick() {
        var selection = DetailPlaybackSelection()
        selection.selectEdition("director_cut", in: source, quality: "auto")
        XCTAssertEqual(selection.displayVersion(in: source, quality: "auto")?.fileId, 32)
        selection.audioTrackIndex = 1

        selection.selectEdition("theatrical", in: source, quality: "auto")

        XCTAssertNil(selection.versionFileId)
        XCTAssertNil(selection.audioTrackIndex)
        XCTAssertEqual(selection.displayVersion(in: source, quality: "auto")?.fileId, 18)
    }

    /// A Version pick records its cut, so Auto stays in it after the pin is
    /// cleared, and switching to a different file drops an explicit audio
    /// ordinal even if the new file also has a track at that index.
    func testAVersionPickRecordsItsCutAndClearsAudioWhenFileChanges() {
        var selection = DetailPlaybackSelection()
        selection.selectVersion(18, in: source, quality: "auto")
        selection.audioTrackIndex = 0
        XCTAssertEqual(selection.editionId, "theatrical")

        // File 32 also has an audio track at ordinal 0, but switching files
        // clears the explicit ordinal so saved audio preferences re-resolve.
        selection.selectVersion(32, in: source, quality: "auto")
        XCTAssertEqual(selection.editionId, "director_cut")
        XCTAssertNil(selection.audioTrackIndex)

        // Keeping the same displayed file preserves a valid audio pick.
        selection.audioTrackIndex = 1
        selection.selectVersion(32, in: source, quality: "auto")
        XCTAssertEqual(selection.audioTrackIndex, 1)

        selection.selectVersion(nil, in: source, quality: "auto")
        XCTAssertEqual(selection.displayVersion(in: source, quality: "auto")?.fileId, 32)
    }

    /// Both pages refuse a remembered subtitle the server can't deliver;
    /// Off always stands.
    func testUnsupportedSubtitlesFallBackToAutoAndOffStands() {
        var selection = DetailPlaybackSelection()
        selection.selectVersion(32, in: source, quality: "auto")

        XCTAssertEqual(selection.sanitizedSubtitleTrackIndex(3, in: source, quality: "auto"), 3)
        XCTAssertNil(selection.sanitizedSubtitleTrackIndex(4, in: source, quality: "auto"))
        XCTAssertEqual(selection.sanitizedSubtitleTrackIndex(-1, in: source, quality: "auto"), -1)
    }

    /// A new visit on Apple TV returns to the last-played cut, and playback
    /// can move a title to another part. Track numbers from the file before
    /// name other tracks there; on the same file they stay.
    func testTrackPicksLeaveWithTheFileTheyWereMadeOn() {
        var picked = DetailPlaybackSelection()
        picked.selectEdition("director_cut", in: source, quality: "auto")
        picked.audioTrackIndex = 1
        picked.audioFileId = 32
        picked.subtitleTrackIndex = 3
        picked.subtitleFileId = 32
        picked.subtitleWasManuallySelected = true

        var sameFile = picked
        sameFile.reconcileTracksAfterReload(in: source, quality: "auto")
        XCTAssertEqual(sameFile, picked)

        var newVisit = picked
        newVisit.editionId = nil
        newVisit.reconcileTracksAfterReload(in: source, quality: "auto")
        XCTAssertEqual(newVisit.displayVersion(in: source, quality: "auto")?.fileId, 18)
        XCTAssertNil(newVisit.audioTrackIndex)
        XCTAssertNil(newVisit.subtitleTrackIndex)
        XCTAssertFalse(newVisit.subtitleWasManuallySelected, "the saved preference seeds the new file")
    }

    /// A card's version overrides the page's own pick at Play.
    func testPlayPinsTheCardsVersionOverThePagePick() {
        var selection = DetailPlaybackSelection()
        selection.selectVersion(18, in: source, quality: "auto")
        let start = selection.pageStart(
            in: source,
            pinnedFileId: 32,
            startFromBeginning: true,
            resumePosition: nil,
            watchState: nil,
            quality: "auto"
        )
        XCTAssertEqual(start.fileId, 32)
    }
}
