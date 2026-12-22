import XCTest
@testable import Silo

/// Pause and a load that is still under way.
@MainActor
final class PlayerLoadPauseTests: DownloadScopeTestCase {
    /// Pressed in the short time between choosing the stream and opening it.
    func testPauseCountsWhileTheStreamIsRequested() async throws {
        try await withLoadedScope(contentId: "pause-test") { serverId, record in
            func file(_ name: String) -> URL {
                DownloadFilePaths.fileURLForWriting(serverId: serverId, localAccountId: accountA, profileId: profileOne,
                                                    downloadId: record.id, filename: name)
            }
            let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "authored", withExtension: "mkv"))
            try FileManager.default.copyItem(at: video, to: file(XCTUnwrap(record.mediaFilename)))
            try Data("""
            {"downloadId":"\(record.id)","contentId":"pause-test","type":"movie","quality":"original","mediaFileId":"42","title":"Test","durationSeconds":8}
            """.utf8).write(to: file("manifest.json"))

            let player = PlayerViewModel()
            defer { player.cleanup() }
            var pressed = false
            // The last word before the request goes out.
            player.onSiloControlStateChange = { [weak player] in
                guard !pressed, player?.duration == 8 else { return }
                pressed = true
                Task { @MainActor in try? player?.applySiloControlCommand(.init(name: .pause)) }
            }
            player.loadAndPlay(contentId: "pause-test", startFromBeginning: true, offlineDownloadId: record.id)
            try await waitUntil("loaded", timeout: .seconds(15)) {
                await MainActor.run { player.error != nil || player.aetherPlaybackController.hasCommittedActiveLoad }
            }
            XCTAssertNil(player.error)
            XCTAssertTrue(pressed)
            XCTAssertFalse(player.aetherPlaybackController.shouldPlayWhenReady)
            XCTAssertNotEqual(player.aetherPlaybackController.engine.state, .playing)
        }
    }
}
