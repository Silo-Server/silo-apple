import XCTest
@testable import Silo

final class CarPlayLibraryModelTests: XCTestCase {
    private let english = Locale(identifier: "en")

    // MARK: Home

    func testHomeShowsTheServersRowsInOrderAndOnlyTheirAudiobooks() throws {
        let shelves = CarPlayLibraryModel.homeShelves(
            sections: [
                try section("cl", type: "continue_watching", title: "Continue Listening",
                            items: [try sectionItem("a", position: 1_800, duration: 7_200), try sectionItem("m", type: "movie")]),
                try section("next", type: "next_in_series", title: "Next in Your Series", items: [try sectionItem("b")]),
                try section("empty", type: "recently_added", title: "Recently Added", items: []),
            ],
            libraryId: 7, resumedContentId: nil, shelfLimit: 10, locale: english
        )
        XCTAssertEqual(shelves.map(\.sectionId), ["cl", "next"])
        XCTAssertEqual(shelves.map(\.isListening), [true, false])
        XCTAssertEqual(shelves.first?.books.map(\.contentId), ["a"])
        let listening = try XCTUnwrap(shelves.first?.books.first)
        XCTAssertEqual(try XCTUnwrap(listening.progress), 0.25, accuracy: 0.0001)
        XCTAssertEqual(listening.libraryId, 7)
    }

    func testHomeStripsHoldNoMoreThanTheirLimitAndNoRowOfCollections() throws {
        let books = try (0..<14).map { try sectionItem("b\($0)") }
        let shelves = CarPlayLibraryModel.homeShelves(
            sections: [
                try section("ra", type: "recently_added", title: "Recently Added", items: books),
                try section("cols", type: ResolvedSection.collectionPostersType, title: "Collections", items: []),
            ],
            libraryId: 1, resumedContentId: nil, shelfLimit: 10, locale: english
        )
        XCTAssertEqual(shelves.map(\.sectionId), ["ra"])
        XCTAssertEqual(shelves.first?.books.count, 10)
    }

    func testResumeRowAppearsOnlyWhenTheServerListsNothingInProgress() throws {
        let last = LastPlayedAudiobook(contentId: "last", title: "Last", author: "Author", posterUrl: nil, startedAt: .now)
        let inProgress = [try section("cl", type: "continue_watching", title: "Continue Listening", items: [try sectionItem("a")])]
        let nothing = [try section("ra", type: "recently_added", title: "Recently Added", items: [try sectionItem("last")])]

        XCTAssertNil(CarPlayLibraryModel.resume(last, listingInProgress: CarPlayLibraryModel.listsInProgress(inProgress)))
        let resume = try XCTUnwrap(CarPlayLibraryModel.resume(last, listingInProgress: CarPlayLibraryModel.listsInProgress(nothing)))
        XCTAssertEqual(resume.detail, "Author")

        // A book just started shows under Resume only, not again in a row.
        let shelves = CarPlayLibraryModel.homeShelves(
            sections: nothing, libraryId: 1, resumedContentId: resume.contentId, shelfLimit: 10, locale: english
        )
        XCTAssertTrue(shelves.isEmpty)
    }

    // MARK: A–Z

    func testNamesFileUnderTheirFoldedFirstLetterWithOthersLast() {
        let lettered = CarPlayLibraryModel.lettered(["émile Zola", "Ada Lab", "42 Authors", "andrew", "Ada Lab", " "], locale: english)
        XCTAssertEqual(lettered.map(\.letter), ["A", "E", "#"])
        XCTAssertEqual(lettered.first?.names, ["Ada Lab", "andrew"])
    }

    func testLettersBecomeRunsWhenTheCarShowsFewerRows() {
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ#".map { (String($0), 2, Optional(0)) }
        let fits = CarPlayLibraryModel.letterGroups(letters, maximumRows: 100)
        XCTAssertEqual(fits.count, 27)
        XCTAssertEqual(fits.first?.label, "A")

        let runs = CarPlayLibraryModel.letterGroups(letters, maximumRows: 12)
        XCTAssertLessThanOrEqual(runs.count, 12)
        XCTAssertEqual(runs.first?.label, "A–C")
        XCTAssertEqual(runs.first?.count, 6)
        XCTAssertEqual(runs.flatMap(\.letters).count, 27, "every letter stays reachable")
    }

    func testLetterRunsKeepTheFirstLettersPosition() {
        let groups = CarPlayLibraryModel.letterGroups([("A", 3, 0), ("B", 0, 3), ("C", 4, 3)], maximumRows: 1)
        XCTAssertEqual(groups, [CarPlayLetterGroup(label: "A–C", letters: ["A", "C"], count: 7, position: 0)])
    }

    // MARK: Library and downloads

    func testLibraryRowsKeepServerOrderAndCarryTheLibrary() throws {
        let rows = CarPlayLibraryModel.libraryRows(
            [try browseItem("b"), try browseItem("a"), try browseItem("b")],
            libraryId: 7,
            locale: english
        )
        XCTAssertEqual(rows.map(\.contentId), ["b", "a"])
        XCTAssertEqual(Set(rows.map(\.libraryId)), [7])
    }

    func testDownloadsListOnlyAudiobooksThatPlayWithoutTheServer() {
        let rows = CarPlayLibraryModel.downloadRows([
            record("book", type: "audiobook", mediaFilename: "book.m4b"),
            record("unfinished", type: "audiobook", mediaFilename: nil),
            record("movie", type: "movie", mediaFilename: "movie.mp4"),
        ], posterURL: { _ in nil }, locale: english)
        XCTAssertEqual(rows.map(\.contentId), ["content-book"])
        XCTAssertEqual(rows.first?.detail, "Author")
    }

    func testDownloadsShowTheProgressKeptOnThisDevice() throws {
        let row = try XCTUnwrap(CarPlayLibraryModel.downloadRows(
            [record("book", type: "audiobook", mediaFilename: "book.m4b")],
            posterURL: { _ in nil },
            localProgress: { _ in (position: 1_800, duration: 7_200) },
            locale: english
        ).first)
        XCTAssertEqual(try XCTUnwrap(row.progress), 0.25, accuracy: 0.0001)
        XCTAssertNotEqual(row.detail, "Author", "a started book shows its time left")
    }

    func testListWindowsPageThroughEveryRowAndWrap() {
        XCTAssertEqual(CarPlayLibraryModel.window(count: 5, offset: 0, maximumItemCount: 12).range, 0..<5)
        XCTAssertNil(CarPlayLibraryModel.window(count: 5, offset: 0, maximumItemCount: 12).nextOffset)
        let first = CarPlayLibraryModel.window(count: 30, offset: 0, maximumItemCount: 12)
        XCTAssertEqual(first.range, 0..<11)
        XCTAssertEqual(first.nextOffset, 11)
        let last = CarPlayLibraryModel.window(count: 30, offset: 22, maximumItemCount: 12)
        XCTAssertEqual(last.range, 22..<30)
        XCTAssertEqual(last.nextOffset, 0)
        XCTAssertEqual(CarPlayLibraryModel.window(count: 30, offset: 99, maximumItemCount: 12).range, 0..<11)
    }

    func testPageSizeLeavesRoomForMoreRow() {
        XCTAssertEqual(CarPlayLibraryModel.pageSize(maximumItemCount: 12, reservingMoreRow: true), 11)
        XCTAssertEqual(CarPlayLibraryModel.pageSize(maximumItemCount: 12, reservingMoreRow: false), 12)
        XCTAssertEqual(CarPlayLibraryModel.pageSize(maximumItemCount: 0, reservingMoreRow: true), 1)
    }

    // MARK: Chapters

    func testChapterWindowShowsEveryChapterWhenTheyFit() {
        XCTAssertEqual(CarPlayChapterWindow.range(count: 5, currentIndex: 3, limit: 12), 0..<5)
    }

    func testChapterWindowStartsJustBeforeTheCurrentChapter() {
        XCTAssertEqual(CarPlayChapterWindow.range(count: 40, currentIndex: 20, limit: 12), 18..<30)
        XCTAssertEqual(CarPlayChapterWindow.range(count: 40, currentIndex: 1, limit: 12), 0..<12)
        XCTAssertEqual(CarPlayChapterWindow.range(count: 40, currentIndex: 39, limit: 12), 28..<40)
        XCTAssertEqual(CarPlayChapterWindow.range(count: 40, currentIndex: nil, limit: 12), 0..<12)
    }

    // MARK: Last played

    @MainActor
    func testLastPlayedBookIsKeptPerProfileAndRemovedWithTheAccount() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "CarPlayLibraryModelTests.\(UUID().uuidString)"))
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let book = LastPlayedAudiobook(
            contentId: "book", title: "Book", author: nil, posterUrl: "https://img.example/a.jpg", startedAt: .now
        )
        LastPlayedAudiobookStore.save(book, serverId: "server", localAccountId: "account", profileId: "p1",
                                      defaults: defaults)

        XCTAssertEqual(LastPlayedAudiobookStore.book(for: identity(profile: "p1"), defaults: defaults), book)
        XCTAssertNil(LastPlayedAudiobookStore.book(for: identity(profile: "p2"), defaults: defaults))
        let key = try XCTUnwrap(LastPlayedAudiobookStore.key(serverId: "server", localAccountId: "account",
                                                             profileId: "p1"))
        XCTAssertTrue(AccountScopedKeyAdoption.isKey(key, ofAccount: "account", onServer: "server"))
    }

    @MainActor
    func testLastPlayedNeedsAProfileAndNeverStoresADeviceFilePath() {
        XCTAssertNil(LastPlayedAudiobookStore.key(serverId: "server", localAccountId: "account", profileId: nil))
        XCTAssertNil(LastPlayedAudiobookStore.storablePosterUrl("file:///var/mobile/Containers/a/poster.jpg"))
        XCTAssertEqual(LastPlayedAudiobookStore.storablePosterUrl("https://img.example/a.jpg"),
                       "https://img.example/a.jpg")
    }

    // MARK: Helpers

    private func section(_ id: String, type: String, title: String, items: [SectionItem]) throws -> ResolvedSection {
        let itemsJSON = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
        return try HTTPClient.makeJSONDecoder().decode(ResolvedSection.self, from: Data(
            #"{"id":"\#(id)","section_type":"\#(type)","title":"\#(title)","items":\#(itemsJSON)}"#.utf8))
    }

    private func sectionItem(
        _ id: String,
        type: String = "audiobook",
        listenedAt: String? = nil,
        position: Double? = nil,
        duration: Double? = nil
    ) throws -> SectionItem {
        var fields = #""content_id":"\#(id)","type":"\#(type)","title":"Title \#(id)""#
        if let listenedAt { fields += #","progress_updated_at":"\#(listenedAt)""# }
        if let position { fields += #","position_seconds":\#(position)"# }
        if let duration { fields += #","duration_seconds":\#(duration)"# }
        return try HTTPClient.makeJSONDecoder().decode(SectionItem.self, from: Data("{\(fields)}".utf8))
    }

    private func browseItem(_ id: String) throws -> BrowseItem {
        try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: Data(
            #"{"content_id":"\#(id)","type":"audiobook","title":"Title \#(id)"}"#.utf8))
    }

    private func record(_ id: String, type: String, mediaFilename: String?) -> DownloadRecord {
        DownloadRecord(
            id: id, contentId: "content-\(id)", episodeId: nil, batchId: nil, mediaFileId: "0", format: "original",
            serverStatus: "ready", localStatus: .completed, fileSize: 4, bytesDownloaded: 4,
            mediaFilename: mediaFilename, manifestFilename: nil, posterFilename: nil, backdropFilename: nil,
            logoFilename: nil, subtitleFilenames: [:], title: "Title", subtitle: "Author", type: type,
            seriesId: nil, seriesTitle: nil, posterThumbhash: nil, container: nil, stableIdentity: nil,
            registeredAt: Date(timeIntervalSinceReferenceDate: 1_000), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
    }

    private func identity(profile: String) -> HTTPRequestIdentity {
        HTTPRequestIdentity(serverId: "server", serverURL: "https://silo.example", profileId: profile,
                            clientFamily: "ios", localAccountId: "account")
    }
}
