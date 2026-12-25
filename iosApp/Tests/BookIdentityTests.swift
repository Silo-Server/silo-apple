import XCTest
@testable import Silo

/// A book has an ID of its own and one for each edition. The server refuses
/// to play, download or save progress for the book's, and keeps favorites
/// and lists on it. These tests decode the server's own examples.
final class BookIdentityTests: XCTestCase {
    private typealias Support = APIv2FixtureTestSupport

    private let bookId = "book-ol-27448"
    private let firstRecording = "1840000000000000001"
    private let secondRecording = "1840000000000000003"
    private let ebook = "1840000000000000002"

    private func book() throws -> ItemDetail {
        try ItemDetail(catalog: Support.decode(
            APIv2CatalogRead.CatalogItemDetail.self, named: "get_catalog_item_book", bundleClass: Self.self
        ))
    }

    private func card(_ json: String) throws -> BrowseItem {
        try Support.decoder.decode(BrowseItem.self, from: Data(json.utf8))
    }

    // MARK: - Which ID goes where

    func testABookCardPlaysItsAudiobookAndKeepsListsOnTheBook() throws {
        let page = try Support.decode(APIv2CatalogPage.self, named: "list_catalog_items_books", bundleClass: Self.self)
        let title = try XCTUnwrap(page.items.first).identity

        XCTAssertEqual(title.playback, .audiobook(editionId: firstRecording))
        XCTAssertEqual(title.pageId, bookId)
        XCTAssertNil(title.pageEditionId)
        XCTAssertEqual(title.personalId, bookId)
        XCTAssertEqual(title.finishedId, bookId)
    }

    /// A book read last as an ebook names the ebook, also in a list of
    /// audiobooks. Neither that ID nor the book's may reach the player.
    func testACardThatNamesAnEbookAsksTheBookForItsAudiobook() throws {
        let title = try card(#"""
        {"content_id":"book-1","play_content_id":"ebook-1","type":"book","title":"Emma",
         "book":{"formats":["audiobook","ebook"],"format":"ebook","progress_ratio":0.33}}
        """#).identity
        XCTAssertEqual(title.playback, .audiobookOfBook(bookId: "book-1"))
        XCTAssertTrue(title.isOpenable)
    }

    func testABookIdIsNeverWhatPlays() throws {
        let cards = [
            #"{"content_id":"b","type":"book","title":"B"}"#,
            #"{"content_id":"b","type":"book","title":"B","play_content_id":""}"#,
            #"{"content_id":"b","type":"book","title":"B","play_content_id":"b","book":{"formats":["audiobook"],"format":"audiobook"}}"#,
            #"{"content_id":"b","type":" Book ","title":"B","book":{"formats":["audiobook"],"format":"audiobook"}}"#,
            #"{"content_id":"b","type":"book","title":"B","play_content_id":"e","book":{"formats":["ebook"],"format":"ebook"}}"#,
        ]
        for json in cards {
            switch try card(json).identity.playback {
            case .video(let id): XCTFail("\(id) went to the video player: \(json)")
            case .audiobook(let id): XCTAssertNotEqual(id, "b", json)
            case .audiobookOfBook, .none: break
            }
        }
    }

    func testAContinueCardPlaysItselfAndLeadsToItsBook() throws {
        let item = try Support.decoder.decode(SectionItem.self, from: Data(#"""
        {"content_id":"edition-1","work_id":"book-1","type":"audiobook","title":"Emma",
         "position_seconds":600,"duration_seconds":3600}
        """#.utf8))
        XCTAssertEqual(item.identity.playback, .audiobook(editionId: "edition-1"))
        XCTAssertEqual(item.identity.personalId, "book-1")
        XCTAssertEqual(item.identity.finishedId, "edition-1")
        guard case .itemDetail(let id, _, _, _, let editionId) = Route.itemDetail(
            destinationContentId: item.contentId, sectionItem: item
        ) else { return XCTFail("not a detail route") }
        XCTAssertEqual(id, "book-1")
        XCTAssertEqual(editionId, "edition-1")
        #if !os(tvOS)
        XCTAssertEqual(DetailPrewarmTarget.rowCard(item, libraryId: nil)?.contentId, "book-1")
        #endif
    }

    func testVideosKeepTheirOwnId() throws {
        XCTAssertEqual(try card(#"{"content_id":"m","type":"movie","title":"M"}"#).identity.playback, .video(contentId: "m"))
        XCTAssertEqual(try card(#"{"content_id":"s","type":"series","title":"S"}"#).identity.playback, .none)
    }

    func testTheBookNamesTheAudiobookToPlay() async throws {
        let detail = try book()
        let id = try await BookPlayback.editionId(ofBook: bookId, libraryId: nil) { _, _ in detail }
        XCTAssertEqual(id, firstRecording)

        let ebookOnly = try Support.decoder.decode(BookDetail.self, from: Data(
            #"{"editions":[{"content_id":"e","format":"ebook","files":[{"file_id":"1"}]}]}"#.utf8
        ))
        var unplayable = detail
        unplayable.book = ebookOnly
        do {
            let id = try await BookPlayback.editionId(ofBook: bookId, libraryId: nil) { [unplayable] _, _ in unplayable }
            XCTFail("played \(id)")
        } catch BookPlaybackError.noAudiobook {}
    }

    /// The last line: an ID of the wrong kind that gets this far opens no
    /// session and saves no position.
    @MainActor
    func testThePlayerRefusesABookAndAnEbook() async throws {
        let name = "BookIdentityTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: name)
        await tokens.setServerUrl("https://books.example")
        await tokens.setProfileId("profile-one")
        let stub = APIv2TestStub()
        let player = AudioPlayerViewModel(api: SiloAPI(
            http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens
        ))
        let ebookDetail = #"""
        {"content_id":"ebook-1","work_id":"book-1","type":"ebook","title":"Emma","genres":[],"status":"","cast":[],
         "crew":[],"subtitles":[],"versions":[{"file_id":"9","added_at":"2026-01-01T00:00:00Z","bitrate":0,"codec_audio":"",
         "codec_video":"","container":"epub","duration":0,"file_size":1,"hdr":false,"resolution":""}]}
        """#
        let bookDetail = String(decoding: try Support.data(named: "get_catalog_item_book", bundleClass: Self.self), as: UTF8.self)
        for (id, body) in [(bookId, bookDetail), ("ebook-1", ebookDetail)] {
            stub.reply(200, body)
            await player.start(contentId: id)
            XCTAssertNotNil(player.error, id)
            XCTAssertNil(player.context, id)
        }
        await player.close()
        XCTAssertEqual(
            stub.requests.map(\.path).filter { $0.contains("playback") || $0.contains("progress") || $0.contains("watch") }, []
        )
    }

    // MARK: - The page of an edition

    func testTheBookPageShowsOneRecordingUnderTheBooksTitle() throws {
        let detail = try book()
        let edition = try XCTUnwrap(detail.book?.shownAudiobook(preferring: secondRecording))
        let page = try XCTUnwrap(detail.audiobookPage(of: edition))

        XCTAssertEqual(page.contentId, secondRecording, "what plays, downloads and saves progress")
        XCTAssertEqual(page.type, "audiobook")
        XCTAssertEqual(page.title, "The Long Road")
        XCTAssertEqual(page.audiobook?.narrators.map(\.name), ["Sam Okoro"])
        XCTAssertEqual(page.audiobook?.publisher, "Vale Stories")
        XCTAssertEqual(page.userData?.positionSeconds, 5760)
        XCTAssertEqual(page.year, 2008)
        XCTAssertFalse(detail.supportsPlaybackMetadata, "the server refuses /watch for a book")
    }

    /// The server counts chapters from the start of the first file; the
    /// player adds each file's offset itself.
    func testChaptersKeepTheirPlaceAcrossFiles() throws {
        let detail = try book()
        let edition = try XCTUnwrap(detail.book?.shownAudiobook(preferring: nil))
        let context = try XCTUnwrap(AudiobookPlaybackContext(detail: XCTUnwrap(detail.audiobookPage(of: edition))))

        XCTAssertEqual(context.contentId, firstRecording)
        XCTAssertEqual(context.tracks.map(\.fileId), [301, 302])
        XCTAssertEqual(context.chapters.map(\.startSeconds), [0, 8400, 18000])
        XCTAssertEqual(context.chapters.map(\.trackIndex), [0, 0, 1])
        XCTAssertNil(context.chapters[2].title)
        XCTAssertEqual(context.totalDurationSeconds, 36000)
        XCTAssertEqual(context.resumePositionSeconds, 9000)
    }

    /// Showing the page falls back when the picked edition is gone.
    func testAPageWithoutThePickedEditionShowsTheServersChoice() throws {
        let book = try XCTUnwrap(try book().book)
        XCTAssertEqual(book.shownAudiobook(preferring: "gone")?.contentId, firstRecording)
        XCTAssertEqual(book.shownAudiobook(preferring: ebook)?.contentId, firstRecording, "an ebook can't open here")
        XCTAssertEqual(book.audiobooks.map(\.contentId), [firstRecording, secondRecording])
    }

    // MARK: - An edition's own address

    func testAnEditionLeadsToItsBookOnlyWhenItHasAnother() throws {
        func edition(_ extra: String) throws -> ItemDetail {
            try Support.decoder.decode(ItemDetail.self, from: Data(
                #"{"content_id":"edition-1","type":"audiobook","title":"Emma"\#(extra)}"#.utf8
            ))
        }
        XCTAssertEqual(
            BookDetailContext(detail: try edition(#","work_id":"book-1""#)),
            BookDetailContext(bookContentId: "book-1", editionContentId: "edition-1")
        )
        XCTAssertNil(BookDetailContext(detail: try edition("")), "not in a book yet: it shows itself")
        XCTAssertNil(BookDetailContext(detail: try edition(#","work_id":"edition-1""#)))
        XCTAssertNil(BookDetailContext(detail: try book()), "a book never leads on, so nothing loops")
    }

    /// The server dropped `other_narrations`, and a series can hold a book
    /// 2.5. Either used to fail the whole page.
    func testAnEditionsOwnPageDecodesFromTheNewServer() throws {
        let wire = try Support.decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(#"""
        {"content_id":"edition-1","work_id":"book-1","type":"audiobook","title":"Emma","genres":[],"status":"",
         "cast":[],"crew":[],"versions":[],"subtitles":[],
         "audiobook":{"authors":[],"narrators":[],"total_duration_seconds":60,
           "series":{"name":"S","entries":[{"content_id":"b","title":"Between","series_index":2.5}]},
           "related":{"also_by_author":[],"similar":[]}}}
        """#.utf8))
        let detail = try ItemDetail(catalog: wire)
        XCTAssertEqual(detail.workId, "book-1")
        XCTAssertEqual(detail.audiobook?.series?.entries.first?.seriesIndex, 2.5)
        XCTAssertEqual(AudiobookDetailFormatting.bookNumber(2.5), "Book 2.5")
        XCTAssertEqual(AudiobookDetailFormatting.seriesLine(name: "S", index: 2.5, total: nil), "S · Book 2.5")
    }

    // MARK: - Finished

    @MainActor
    func testFinishedStaysWithTheEditionItWasPressedFor() async throws {
        let model = ItemDetailViewModel()
        model.publishRefetchedDetail(try book(), contentId: bookId)
        addTeardownBlock { @MainActor in ResponseCache.shared.remove(CacheKey.itemDetail("book-ol-27448", libraryId: nil)) }
        var sent: [String] = []
        await model.setEditionFinished(true, editionId: firstRecording) { id, _ in
            // The viewer picks the other recording while the mark is sent.
            model.selectedEditionId = self.secondRecording
            sent.append(id)
            return .applied
        }
        XCTAssertEqual(sent, [firstRecording])
        let editions = try XCTUnwrap(model.detail?.book?.audiobooks)
        XCTAssertTrue(model.isFinished(editions[0]))
        XCTAssertFalse(model.isFinished(editions[1]))

        // The recording is gone after a refresh: a message, and no write.
        await model.setEditionFinished(true, editionId: "gone") { id, _ in
            sent.append(id)
            return .applied
        }
        XCTAssertEqual(sent, [firstRecording])
        XCTAssertNotNil(model.personalStateNotice)
    }

    // MARK: - Libraries and lists

    func testBooksLibrariesShowWhenTheyHoldAudiobooks() throws {
        func library(_ id: Int, _ formats: [BookFormat]?) -> Library {
            Library(id: id, name: "L", type: "books", sortOrder: nil, bookFormats: formats)
        }
        let shown = LibrariesResponse(libraries: [
            library(1, [.audiobook, .ebook]), library(2, [.audiobook]), library(3, [.ebook]), library(4, nil),
        ]).libraries
        XCTAssertEqual(shown.map(\.id), [1, 2, 4], "one that doesn't say what it holds must not disappear")
        XCTAssertTrue(shown.allSatisfy(\.isAudiobookLibrary))
    }

    /// A books library is read as audiobooks on every platform, or its count,
    /// letters and pages would include books that can't open.
    func testABooksLibraryIsReadAsAudiobooks() throws {
        XCTAssertEqual(BrowseMediaType.from(libraryType: "books"), .audiobook)
        XCTAssertEqual(BrowseMediaType.from(libraryType: "book"), .audiobook, "refined from the first card")
        for includeType in [true, false] {
            let query = CatalogQueryBuilder.build(.none, libraryId: 1, mediaType: .audiobook, limit: 1, includeType: includeType)
            XCTAssertEqual(query.type, "audiobook")
        }
        XCTAssertEqual(CatalogQueryBuilder.libraryProbe(libraryId: 1, mediaType: .audiobook).type, "audiobook")
    }

    func testListsLeaveOutBooksThatAreOnlyEbooks() throws {
        let page = try Support.decoder.decode(APIv2CatalogPage.self, from: Data(#"""
        {"items":[
          {"content_id":"b1","type":"book","title":"Both","book":{"formats":["audiobook","ebook"],"format":"ebook"}},
          {"content_id":"b2","type":"book","title":"Ebook","book":{"formats":["ebook"],"format":"ebook"}},
          {"content_id":"e1","type":"ebook","title":"Not in a book yet"},
          {"content_id":"m1","type":"movie","title":"Movie"}],
         "page":{"has_more":false},"total":4,"total_exact":true}
        """#.utf8))
        let response = CatalogResponse(catalogPage: page)
        XCTAssertEqual(response.items.map(\.contentId), ["b1", "m1"])
        XCTAssertEqual(response.total, 2)
    }

    func testTheCardLineSaysWhatIsLeftToHear() throws {
        let locale = Locale(identifier: "en_US")
        func line(_ fields: String) throws -> String? {
            BookCardCaption.line(for: try card(#"{"content_id":"b","type":"book","title":"B",\#(fields)}"#), locale: locale)
        }
        XCTAssertEqual(try line(#""position_seconds":15724,"duration_seconds":37440,"book":{"formats":["audiobook"],"format":"audiobook","duration_seconds":37440}"#), "6h 1m left")
        XCTAssertEqual(try line(#""book":{"formats":["audiobook"],"format":"audiobook","duration_seconds":37440}"#), "10h 24m")
        XCTAssertEqual(try line(#""authors":["Jane Austen"],"book":{"formats":["audiobook","ebook"],"format":"ebook"}"#), "Jane Austen")
    }

    func testTurningAudiobooksOffTakesContinueListeningAway() throws {
        func row(_ type: String, _ items: [(String, String)]) throws -> ResolvedSection {
            let cards = try items.map { id, type in
                try Support.decoder.decode(SectionItem.self, from: Data(#"{"content_id":"\#(id)","type":"\#(type)","title":"T"}"#.utf8))
            }
            return ResolvedSection(id: type, sectionType: type, title: type, featured: nil, itemLimit: nil, totalCount: nil,
                                   isCustom: nil, customized: nil, items: cards)
        }
        XCTAssertNil(try row("continue_watching", [("a", "audiobook")]).hidingContinueListening())
        XCTAssertEqual(
            try row("continue_watching", [("a", "audiobook"), ("m", "movie")]).hidingContinueListening()?.items.map(\.id), ["m"]
        )
        XCTAssertEqual(try row("recently_added", [("b", "book")]).hidingContinueListening()?.items.map(\.id), ["b"])
    }

    /// The same limits as the web: a square cover in an upright card is shown
    /// whole, one a little off 2:3 still fills it.
    func testOnlyCoversOfAnotherShapeAreShownWhole() {
        let card = CGSize(width: 100, height: 150)
        XCTAssertTrue(WholeCoverFit.isMisfit(CGSize(width: 500, height: 500), in: card))
        XCTAssertFalse(WholeCoverFit.isMisfit(CGSize(width: 500, height: 780), in: card))
        XCTAssertFalse(WholeCoverFit.isMisfit(.zero, in: card))
    }
}
