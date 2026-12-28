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

    /// The warning names one recording's size. Confirming it saves that
    /// recording, whichever the page shows by then, and says so if it fails.
    func testConfirmingALargeBookSavesTheRecordingTheWarningNamed() async throws {
        func recording(_ id: String, file: Int, size: Int64) throws -> DownloadTarget {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let book = try decoder.decode(ItemDetail.self, from: Data(#"""
            {"content_id":"book-1","type":"book","title":"Emma","book":{"formats":["audiobook"],"format":"audiobook",
             "editions":[{"content_id":"\#(id)","format":"audiobook",
                          "files":[{"file_id":"\#(file)","container":"m4b","file_size":\#(size),"duration_seconds":60}]}]}}
            """#.utf8))
            let page = try XCTUnwrap(book.audiobookPage(of: XCTUnwrap(book.book?.audiobooks.first)))
            let part = try XCTUnwrap(AudiobookPlaybackContext.audioParts(of: page).first)
            return DownloadTarget(audiobook: page, part: part, title: "Emma", author: nil)
        }
        struct Gone: Error {}
        var saved: [String] = []
        let actions = DownloadActions(lookupRecord: { _ in nil }, saveBook: { contentId, bookId, fileId, _, _, _, _, _ in
            saved.append("\(contentId) \(fileId) of \(bookId ?? "no book")")
            if saved.count > 1 { throw Gone() }
        })

        actions.download(try recording("edition-1", file: 11, size: 6_000_000_000))
        let warning = try XCTUnwrap(actions.largeDownloadWarning)
        XCTAssertEqual(saved, [])
        // The page shows another recording now, with a warning of its own.
        actions.download(try recording("edition-2", file: 22, size: 7_000_000_000))
        XCTAssertEqual(actions.largeDownloadWarning?.target.contentId, "edition-2")

        actions.confirmLargeDownload(warning)
        try await waitUntil("the download") { actions.startFeedbackCount == 1 }
        XCTAssertEqual(saved, ["edition-1 11 of book-1"])

        // It is gone from the server.
        actions.confirmLargeDownload(warning)
        try await waitUntil("the failure") { actions.failFeedbackCount == 1 }
        XCTAssertEqual(actions.failedContentId, "edition-1")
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
