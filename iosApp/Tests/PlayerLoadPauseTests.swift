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

    /// Pressed while the file is probed for the chosen audio track, which on a
    /// server file is a network open of its own.
    func testPauseCountsWhileTheAudioTrackIsLookedUp() async throws {
        try await withLoadedScope(contentId: "probe-test") { serverId, record in
            func file(_ name: String) -> URL {
                DownloadFilePaths.fileURLForWriting(serverId: serverId, localAccountId: accountA, profileId: profileOne,
                                                    downloadId: record.id, filename: name)
            }
            let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "authored", withExtension: "mkv"))
            let media = try file(XCTUnwrap(record.mediaFilename))
            // A pipe holds the probe open until it is written to, and says
            // when the probe has started: it opens for writing only then.
            XCTAssertEqual(mkfifo(media.path, 0o600), 0)
            try Data("""
            {"downloadId":"\(record.id)","contentId":"probe-test","type":"movie","quality":"original","mediaFileId":"42","title":"Test","durationSeconds":8,"selectedAudioTrackIndex":0}
            """.utf8).write(to: file("manifest.json"))

            let player = PlayerViewModel()
            defer { player.cleanup() }
            player.loadAndPlay(contentId: "probe-test", startFromBeginning: true, offlineDownloadId: record.id)
            var writer: Int32 = -1
            try await waitUntil("the probe", timeout: .seconds(15)) {
                writer = open(media.path, O_WRONLY | O_NONBLOCK)
                return writer >= 0
            }
            try player.applySiloControlCommand(.init(name: .pause))
            // The film itself opens from the real file.
            try FileManager.default.removeItem(at: media)
            try FileManager.default.copyItem(at: video, to: media)
            let bytes = try Data(contentsOf: video), handle = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
            _ = fcntl(writer, F_SETFL, 0)
            _ = fcntl(writer, F_SETNOSIGPIPE, 1)
            DispatchQueue.global().async {
                try? handle.write(contentsOf: bytes)
                try? handle.close()
            }
            try await waitUntil("loaded", timeout: .seconds(15)) {
                await MainActor.run { player.error != nil || player.aetherPlaybackController.hasCommittedActiveLoad }
            }
            XCTAssertNil(player.error)
            XCTAssertFalse(player.aetherPlaybackController.shouldPlayWhenReady)
            XCTAssertNotEqual(player.aetherPlaybackController.engine.state, .playing)
        }
    }
}
