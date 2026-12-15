#if !os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// The detail page's download actions: a cancel confirmed after the download
/// finished, or after another download replaced it, deletes nothing.
@MainActor
final class DownloadActionsTests: XCTestCase {
    private func record(
        _ status: LocalDownloadStatus,
        id: String,
        contentId: String = "movie-1",
        episodeId: String? = nil,
        bytes: Int64 = 512
    ) -> DownloadRecord {
        DownloadRecord(
            id: id, contentId: contentId, episodeId: episodeId, batchId: nil, mediaFileId: "101", format: "original",
            serverStatus: "ready", localStatus: status, fileSize: 1_000, bytesDownloaded: bytes,
            mediaFilename: nil, manifestFilename: nil, posterFilename: nil, backdropFilename: nil,
            logoFilename: nil, subtitleFilenames: [:], title: "Title", subtitle: nil, type: "movie",
            seriesId: nil, seriesTitle: nil, posterThumbhash: nil, container: nil, stableIdentity: nil,
            registeredAt: Date(timeIntervalSinceReferenceDate: 1_000), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
    }

    private func target(_ json: String) throws -> DownloadTarget {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let detail = try decoder.decode(ItemDetail.self, from: Data(json.utf8))
        return DownloadTarget(detail: detail, versions: [], selectedVersionFileId: nil, selectedEditionId: nil)
    }

    func testConfirmingACancelDeletesOnlyTheSameRunningDownload() throws {
        let target = try target(#"{"content_id":"movie-1","type":"movie","title":"Title"}"#)
        var current: DownloadRecord? = record(.downloading, id: "dl-1")
        var deleted: [String] = []
        let actions = DownloadActions(lookupRecord: { _ in current }, deleteRecord: { deleted.append($0) })

        // It finished while the prompt was up.
        actions.requestCancel(current!, for: target)
        current = record(.completed, id: "dl-1", bytes: 1_000)
        actions.confirmCancel()
        XCTAssertNil(actions.pendingCancel)
        XCTAssertEqual(deleted, [])

        // Another download for the title replaced it.
        current = record(.downloading, id: "dl-1")
        actions.requestCancel(current!, for: target)
        current = record(.downloading, id: "dl-2")
        actions.confirmCancel()
        XCTAssertEqual(deleted, [])

        // Still the same one, paused meanwhile.
        actions.requestCancel(current!, for: target)
        current = record(.paused, id: "dl-2")
        actions.confirmCancel()
        XCTAssertEqual(deleted, ["dl-2"])
    }

    /// An episode's record can carry its series id; the prompt finds the
    /// download again by the episode, as the page looked it up.
    func testConfirmingAnEpisodeCancelFindsItByTheEpisode() throws {
        let target = try target(#"{"content_id":"ep-1","type":"episode","title":"Pilot","series_id":"series-1"}"#)
        let current = record(.downloading, id: "dl-1", contentId: "series-1", episodeId: "ep-1")
        var deleted: [String] = []
        let actions = DownloadActions(
            lookupRecord: { $0 == "ep-1" ? current : nil },
            deleteRecord: { deleted.append($0) }
        )

        actions.requestCancel(current, for: target)
        actions.confirmCancel()
        XCTAssertEqual(deleted, ["dl-1"])
    }
}
#endif
