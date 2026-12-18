import Foundation
import XCTest
@testable import Silo

#if DEBUG
/// A Direct-only device streams no audiobook: a start is refused with
/// ``DirectOnlyUnavailable``. A book that is already streaming when the
/// device is set to Direct only stops with the same error.
@MainActor
final class AudiobookDirectOnlyTests: XCTestCase {
    private func book() throws -> AudiobookPlaybackContext {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(OfflineManifest.self, from: Data("""
        {"download_id":"direct-only-1","content_id":"book-direct-only","type":"audiobook","title":"Dune","quality":"original",
         "media_file_id":"42",
         "chapters":[
           {"index":0,"title":"Chapter 1","start_seconds":0,"end_seconds":600},
           {"index":1,"title":"Chapter 2","start_seconds":600,"end_seconds":1800}
         ]}
        """.utf8))
        let record = DownloadRecord(
            id: "direct-only-1", contentId: "book-direct-only", episodeId: nil, batchId: nil, mediaFileId: "42",
            format: "original", serverStatus: "ready", localStatus: .completed, fileSize: 1, bytesDownloaded: 1,
            mediaFilename: "media.m4a", manifestFilename: "manifest.json", posterFilename: nil,
            backdropFilename: nil, logoFilename: nil, subtitleFilenames: [:], title: "Dune",
            subtitle: "Frank Herbert", type: "audiobook", seriesId: nil, posterThumbhash: nil,
            container: "mp4", stableIdentity: nil, registeredAt: Date(), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
        return try XCTUnwrap(AudiobookPlaybackContext(
            download: record, manifest: manifest, posterUrl: nil, resumePositionSeconds: 300))
    }

    /// The owner of a session on an account of the test's own, whose
    /// Connection path on this device is `path` until the test ends.
    private func owner(setTo path: DirectConnectionPath) -> PlaybackV2SessionAuthority {
        let account = AccountSelection(serverId: "server-\(UUID().uuidString)", localAccountId: "local")
        DirectConnectionPathStore().set(path, for: account)
        addTeardownBlock { DirectConnectionPathStore().set(.automatic, for: account) }
        return PlaybackV2SessionAuthority(
            owner: CapturedOrdinaryRequestAuth(
                account: RefreshAccountIdentity(serverId: account.serverId, serverURL: "https://silo.example",
                                                credentialGenerationID: UUID(), localAccountId: account.localAccountId),
                credentialOwner: .persistentServer(serverId: account.serverId), accessToken: "token", profileId: "p",
                profileToken: nil),
            installationID: "installation")
    }

    /// A player with the book playing. With `authority`, its current part
    /// streams in a session started under it; without, the part plays from
    /// a download and has no session.
    private func player(streamingUnder authority: PlaybackV2SessionAuthority?) throws -> AudioPlayerViewModel {
        let player = AudioPlayerViewModel()
        player.installPreviewSession(context: try book(), currentTime: 300, isPlaying: true)
        if let authority {
            player.installStreamedSessionForTesting(
                PlaybackSessionResponse(
                    sessionId: "session-1", userId: nil, profileId: "p", mediaFileId: 42, playMethod: "direct",
                    position: 300, isPaused: false, streamUrl: "/api/v2/stream/session-1", audioTrackIndex: nil,
                    durationSeconds: 1800, subtitleUrls: nil, playbackInfo: nil),
                authority: authority)
        }
        return player
    }

    private func announceDirectOnly() async {
        NotificationCenter.default.post(name: DirectConnections.directOnlyChosen, object: DirectConnections.shared)
        // The player hears on its own turn.
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(50))
    }

    func testABookThatIsStreamingStopsWhenTheDeviceIsSetToDirectOnly() async throws {
        let player = try player(streamingUnder: owner(setTo: .directOnly))
        XCTAssertTrue(player.isPlaying)

        await announceDirectOnly()

        XCTAssertEqual(player.error?.message, DirectOnlyUnavailable().localizedDescription,
                       "the sentence a start on a Direct-only device gives")
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.streamedSessionIDForTesting, "the stream's session is given up")
        XCTAssertTrue(player.hasActiveSession, "the book stays in the player")
        XCTAssertEqual(player.currentTime, 300, "at the position it stopped")
    }

    /// The choice is announced only when it becomes Direct only. One that
    /// was set back before a player heard of it holds nothing.
    func testABookOnAnAutomaticDevicePlaysOn() async throws {
        let player = try player(streamingUnder: owner(setTo: .automatic))

        await announceDirectOnly()

        XCTAssertNil(player.error)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.streamedSessionIDForTesting, "session-1")
    }

    /// A downloaded part plays from disk on a Direct-only device, and a
    /// player with no book has nothing to stop.
    func testNothingStopsWithoutABookThatIsStreaming() async throws {
        let downloaded = try player(streamingUnder: nil)
        let empty = AudioPlayerViewModel()

        await announceDirectOnly()

        XCTAssertNil(downloaded.error)
        XCTAssertTrue(downloaded.isPlaying)
        XCTAssertNil(empty.error)
        XCTAssertFalse(empty.hasActiveSession)
    }
}
#endif
