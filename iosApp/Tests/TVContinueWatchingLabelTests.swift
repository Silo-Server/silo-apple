#if os(tvOS)
import XCTest
@testable import Silo

/// Continue Watching first shows the server's summary of a title, then the
/// file it was last played from. The file's labels must be as exact as the
/// summary's, which the server writes as "Atmos", "DTS-HD" and "HDR10+".
@MainActor
final class TVContinueWatchingLabelTests: XCTestCase {
    func testTheSavedFileKeepsAtmosAndTheHDRFormat() async throws {
        let dolby = #"{"codec":"truehd","profile":"Dolby TrueHD + Dolby Atmos","title":"Surround 7.1","layout":"7.1","channels":8,"default":true}"#
        let titled = #"{"codec":"eac3","title":"English Atmos","layout":"5.1(side)","channels":6,"default":true}"#
        let dtsHD = #"{"codec":"dts","profile":"DTS-HD MA","title":"DTS-HD MA 7.1","layout":"7.1","channels":8,"default":true}"#
        let plain = #"{"codec":"truehd","profile":"Dolby TrueHD","title":"Surround 7.1","layout":"7.1","channels":8,"default":true}"#
        let cases: [(name: String, audio: String, video: String, audioLabel: String, hdr: String, badges: [String])] = [
            ("Atmos profile, HDR10+", dolby, #""video_range":"HDR","video_range_type":"HDR10Plus","hdr10_plus":true"#,
             "Atmos", "HDR10+", ["4K", "HDR10+", "ATMOS"]),
            ("Atmos title, HLG", titled, #""video_range":"HDR","video_range_type":"HLG""#,
             "Atmos", "HLG", ["4K", "HLG", "ATMOS"]),
            ("DD+ with an Atmos title",
             #"{"codec":"DD+","title":"English Atmos","layout":"5.1","channels":6,"default":true}"#,
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "Atmos", "HDR10", ["4K", "HDR10", "ATMOS"]),
            ("Atmos in the TrueHD codec alone",
             #"{"codec":"truehd atmos","layout":"7.1","channels":8,"default":true}"#,
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "Atmos", "HDR10", ["4K", "HDR10", "ATMOS"]),
            ("AAC with an incompatible Atmos title",
             #"{"codec":"aac","title":"English Atmos","layout":"5.1","channels":6,"default":true}"#,
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "AAC", "HDR10", ["4K", "HDR10", "AAC 5.1"]),
            ("no Atmos, HDR10", plain, #""video_range":"HDR","video_range_type":"HDR10""#,
             "TrueHD", "HDR10", ["4K", "HDR10", "TRUEHD 7.1"]),
            ("DTS-HD, HDR10", dtsHD, #""video_range":"HDR","video_range_type":"HDR10""#,
             "DTS-HD", "HDR10", ["4K", "HDR10", "DTS-HD 7.1"]),
            ("DTS-HD named only by the profile, as the card's DTS", dtsHD.replacingOccurrences(of: "DTS-HD MA 7.1", with: "Surround 7.1"),
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "DTS", "HDR10", ["4K", "HDR10", "DTS 7.1"]),
            ("AAC with an Atmos profile, as the card's Atmos",
             #"{"codec":"aac","profile":"LC + Dolby Atmos","layout":"5.1","channels":6,"default":true}"#,
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "Atmos", "HDR10", ["4K", "HDR10", "ATMOS"]),
            ("DTS-HD title on a track without a codec, before the file's TrueHD",
             #"{"title":"DTS-HD MA 7.1","layout":"7.1","channels":8,"default":true}"#,
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "DTS-HD", "HDR10", ["4K", "HDR10", "DTS-HD 7.1"]),
            ("DTS that names TrueHD beside DTS-HD, as the card's DTS",
             dtsHD.replacingOccurrences(of: "DTS-HD MA 7.1", with: "DTS-HD MA / TrueHD"),
             #""video_range":"HDR","video_range_type":"HDR10""#,
             "DTS", "HDR10", ["4K", "HDR10", "DTS 7.1"]),
            ("Dolby Vision", plain, #""video_range":"DolbyVision","video_range_type":"DOVIWithHDR10","dolby_vision":"Profile 8""#,
             "TrueHD", "DV HDR10", ["4K", "DOLBY VISION", "TRUEHD 7.1"]),
            ("Dolby Vision with an enhancement layer", plain,
             #""video_range":"DolbyVision","video_range_type":"DOVIWithEL","dolby_vision":"Profile 7","color_transfer":"smpte2084""#,
             "TrueHD", "DV HDR10", ["4K", "DOLBY VISION", "TRUEHD 7.1"]),
            ("a range the scan didn't name", plain, #""video_range":"HDR""#,
             "TrueHD", "HDR", ["4K", "HDR", "TRUEHD 7.1"]),
        ]
        for testCase in cases {
            let presentation = try await presentation(audio: testCase.audio, video: testCase.video)
            XCTAssertEqual(presentation.overlayData.audio, testCase.audioLabel, testCase.name)
            XCTAssertEqual(presentation.overlayData.hdr, testCase.hdr, testCase.name)
            XCTAssertEqual(presentation.badges, testCase.badges, testCase.name)
        }
    }

    private func presentation(audio: String, video: String) async throws -> TVContinueWatchingPlaybackPresentation {
        let contentId = "continue-\(UUID().uuidString)"
        let name = "TVContinueWatchingLabelTests.\(contentId)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(
            keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite)
        )
        await tokens.switchActiveServer(serverId: "labels-test")
        await tokens.setServerUrl("https://catalog.example")
        await tokens.setProfileId("profile-one")
        let stub = APIv2TestStub()
        stub.reply(200, """
        {"content_id":"\(contentId)","type":"movie","title":"Movie","status":"available","genres":[],"keywords":[],
         "cast":[],"crew":[],"subtitles":[],
         "user_data":{"played":false,"position_seconds":600,"duration_seconds":6000,"is_in_progress":true,"last_file_id":"71",
          "in_progress_count":1,"unplayed_count":1,"watched_count":0},
         "versions":[{"file_id":"71","resolution":"2160p","codec_video":"hevc","codec_audio":"truehd","hdr":true,
          "container":"mkv","file_size":123,"duration":6000,"bitrate":12,"added_at":"2026-09-05T12:00:00.123Z",
          "audio_tracks":[\(audio)],"video_tracks":[{"codec":"hevc",\(video)}]}]}
        """)
        let api = SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens)
        ResponseCache.shared.set(
            try await api.itemDetail(contentId: contentId), for: CacheKey.itemDetail(contentId, libraryId: nil)
        )
        defer { ResponseCache.shared.removeItemMetadata(contentId: contentId) }
        let store = TVContinueWatchingPlaybackMetadataStore.shared
        _ = await store.load(contentId: contentId, progressUpdatedAt: "1", baseOverlayData: OverlayData())
        return try XCTUnwrap(store.presentation(for: contentId))
    }
}
#endif
