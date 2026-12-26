import AetherEngine
import XCTest
@testable import Silo

/// What the TV is asked to switch to at the Play press. A wrong answer costs a
/// second mode switch, so anything the server leaves open must give none.
final class ExpectedVideoPresentationTests: XCTestCase {
    func testDolbyVisionKeepsItsProfileAndBaseLayer() {
        XCTAssertEqual(
            expected(range: "DOVIWithHDR10", rate: "23.976", dolbyVision: "Profile 8"),
            .init(format: .dolbyVision, frameRate: 23.976, dolbyVisionProfile: 8, dolbyVisionCompatibilityID: 1))
        XCTAssertEqual(expected(range: "DOVIWithHLG", rate: "25", dolbyVision: "Profile 8")?.dolbyVisionCompatibilityID, 4)
        XCTAssertEqual(expected(range: "DOVI", rate: "24", dolbyVision: "Profile 5")?.dolbyVisionProfile, 5)
    }

    func testPlainRanges() {
        XCTAssertEqual(expected(range: "HDR10", rate: "24000/1001")?.format, .hdr10)
        XCTAssertEqual(expected(range: "HLG", rate: "50")?.format, .hlg)
        XCTAssertEqual(expected(range: "SDR", rate: "23.976")?.format, .sdr)
    }

    func testAnythingLeftOpenGivesNoGuess() {
        XCTAssertNil(expected(range: nil, rate: "23.976"))
        XCTAssertNil(expected(range: "HDR10", rate: nil))
        XCTAssertNil(expected(range: "HDR10", rate: "0/0"))
        XCTAssertNil(expected(range: "DOVIWithSomethingNew", rate: "24", dolbyVision: "Profile 8"))
        XCTAssertNil(expected(range: "SDR", rate: "29.97", interlaced: true))
    }

    private func expected(
        range: String?, rate: String?, dolbyVision: String? = nil, interlaced: Bool? = nil
    ) -> ExpectedVideoPresentation? {
        let track = VideoTrack(
            index: nil, codec: "hevc", width: 3840, height: 2160, interlaced: interlaced, frameRate: rate, bitrate: nil,
            profile: nil, level: nil, bitDepth: nil, colorRange: nil, colorSpace: nil,
            colorPrimaries: nil, colorTransfer: nil, videoRange: nil, videoRangeType: range,
            dolbyVision: dolbyVision, hdr10Plus: nil, title: nil, language: nil
        )
        return ExpectedVideoPresentation(FileVersion(
            fileId: 1, fileName: nil, resolution: nil, codecVideo: "hevc", codecAudio: nil, hdr: nil, container: "mkv",
            fileSize: nil, duration: nil, bitrate: nil, videoTracks: [track], audioTracks: nil, subtitleTracks: nil, chapters: nil
        ))
    }
}
