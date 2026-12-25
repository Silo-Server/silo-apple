import XCTest
@testable import Silo

/// Which subtitle a start picks from the saved preferences, on the detail
/// page and in the start request.
final class SubtitleTrackChoiceTests: XCTestCase {
    private func version(_ subtitleTracks: String) throws -> FileVersion {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FileVersion.self, from: Data("""
        { "file_id": 1, "container": "mkv", "subtitle_tracks": [\(subtitleTracks)] }
        """.utf8))
    }

    /// Play sends the detail page's seed as an explicit pick, so the player's
    /// own ranking never gets to correct it.
    func testTheDetailPageDoesNotStartACommentaryForTheFilmsSubtitles() throws {
        let nextEpisode = try version("""
        { "index": 2, "codec": "hdmv_pgs_subtitle", "language": "eng", "title": "SDH", "hearing_impaired": true },
        { "index": 3, "codec": "hdmv_pgs_subtitle", "language": "eng", "title": "Commentary with the director" }
        """)
        let seed = DetailPlaybackFormatting.launchPreferredSubtitleIndex(
            version: nextEpisode,
            signature: SubtitleTrackSignature(
                source: "embedded", language: "eng", codec: "hdmv_pgs_subtitle", label: "English",
                forced: false, hearingImpaired: false
            ),
            mode: "auto",
            showForced: true,
            usesDeviceSettings: false
        )
        XCTAssertEqual(seed, 2)
    }

    /// Sidecars come first in the start request, so a tie would move a series
    /// watched with the file's own track to one next to it. All clients match
    /// the source and the language tag as saved before anything else.
    func testASavedPickStaysOnItsOwnSourceAndLanguageTag() throws {
        func seed(_ tracks: String, source: String, language: String, label: String? = nil) throws -> Int? {
            DetailPlaybackFormatting.launchPreferredSubtitleIndex(
                version: try version(tracks),
                signature: SubtitleTrackSignature(source: source, language: language, codec: "ass", label: label),
                mode: "auto", showForced: true, usesDeviceSettings: false
            )
        }
        let both = """
        { "index": 2, "codec": "ass", "language": "eng" },
        { "index": 7, "codec": "ass", "language": "eng", "external": true }
        """
        XCTAssertEqual(try seed(both, source: "embedded", language: "eng"), 2)
        XCTAssertEqual(try seed(both, source: "external", language: "eng"), 7)
        // Web saves the language as the label of an untitled track.
        let titled = both.replacingOccurrences(of: #""external": true"#, with: #""external": true, "title": "Dialogue""#)
        XCTAssertEqual(try seed(titled, source: "embedded", language: "eng", label: "eng"), 2)
        let variants = """
        { "index": 2, "codec": "ass", "language": "pt-PT" },
        { "index": 3, "codec": "ass", "language": "pt-BR" }
        """
        XCTAssertEqual(try seed(variants, source: "embedded", language: "pt-BR"), 3)
    }

    /// Discs often flag a forced track as the default one too. Neither flag
    /// makes it useful to a viewer who reads another language.
    func testAStartIgnoresForcedSubtitlesOutsideTheAudioLanguage() throws {
        func start(_ tracks: String, preferred: String, audio: String, showForced: Bool = true) throws -> Int? {
            PlaybackSessionBridge.initialProtocolV3SubtitleIntent(
                version: try version(tracks), explicitFFmpegIndex: nil, explicitCombinedIndex: nil,
                preferredLanguage: preferred, mode: .auto, showForced: showForced,
                trackSignature: nil, currentAudioLanguage: audio
            ).ffmpegStreamIndex
        }
        let english = #"{ "index": 2, "codec": "subrip", "language": "eng", "forced": true, "default": true }"#
        XCTAssertNil(try start(english, preferred: "es", audio: "ja"))
        XCTAssertNil(try start(english, preferred: "es", audio: "ja", showForced: false))

        let frenchThenGerman = """
        { "index": 2, "codec": "subrip", "language": "fre", "forced": true },
        { "index": 3, "codec": "subrip", "language": "ger", "forced": true }
        """
        XCTAssertEqual(try start(frenchThenGerman, preferred: "en", audio: "de"), 3)

        let fullDefault = #"{ "index": 2, "codec": "subrip", "language": "eng", "default": true }"#
        XCTAssertEqual(try start(fullDefault, preferred: "es", audio: "ja"), 2, "the file's own full default still starts")
    }

    /// The pass runs again after an audio switch, when a forced track picked
    /// for the earlier audio may still be on. Answering "leave it" would keep it.
    func testAForcedTrackForTheEarlierAudioGivesWayAfterAnAudioSwitch() throws {
        func pick(_ tracks: String, audio: String) throws -> SubtitleAutoSelection {
            SubtitleAutoResolver.resolve(.init(
                preferredLanguage: "es", mode: .auto, showForced: true, trackSignature: nil,
                availableSubtitles: SubtitleTrackCandidates.playerTracks(from: try version(tracks).subtitleTracks ?? []),
                currentAudioLanguage: audio
            ))
        }
        func chosen(_ selection: SubtitleAutoSelection) -> Int? {
            if case .select(let track) = selection { return track.ffIndex }
            return nil
        }
        let german = #"{ "index": 2, "codec": "subrip", "language": "ger", "forced": true }"#
        let english = #"{ "index": 3, "codec": "subrip", "language": "eng", "default": true }"#
        let both = "\(german), \(english)"
        XCTAssertEqual(chosen(try pick(both, audio: "de")), 2)
        XCTAssertEqual(chosen(try pick(both, audio: "ja")), 3)
        XCTAssertEqual(try pick(german, audio: "ja"), .disable)
    }
}
