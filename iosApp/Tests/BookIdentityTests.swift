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

    private typealias EditionsEdit = (_ editions: inout [[String: Any]]) -> Void

    /// The server's book, with its editions changed by `edit`.
    private func book(_ edit: EditionsEdit = { _ in }) throws -> ItemDetail {
        try ItemDetail(catalog: Support.decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: bookData(edit)))
    }

    private func bookData(_ edit: EditionsEdit = { _ in }) throws -> Data {
        let data = try Support.data(named: "get_catalog_item_book", bundleClass: Self.self)
        var item = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var book = try XCTUnwrap(item["book"] as? [String: Any])
        var editions = try XCTUnwrap(book["editions"] as? [[String: Any]])
        edit(&editions)
        book["editions"] = editions
        item["book"] = book
        return try JSONSerialization.data(withJSONObject: item)
    }

    private func card(_ json: String) throws -> BrowseItem {
        try Support.decoder.decode(BrowseItem.self, from: Data(json.utf8))
    }

    private func cards() throws -> [BrowseItem] {
        try Support.decode(APIv2CatalogPage.self, named: "list_catalog_items_books", bundleClass: Self.self).items
    }

    /// The apps' API on `stub`, for a signed-in profile of its own.
    private func client(_ stub: APIv2TestStub) async throws -> (api: SiloAPI, tokens: TokenStore) {
        let name = "BookIdentityTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: name)
        await tokens.setServerUrl("https://books.example")
        await tokens.setProfileId("profile-one")
        return (SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens), tokens)
    }

    // MARK: - Which ID goes where

    func testABookCardPlaysItsAudiobookAndKeepsListsOnTheBook() throws {
        let title = try XCTUnwrap(cards().first).identity

        XCTAssertEqual(title.playback, .audiobook(editionId: firstRecording))
        XCTAssertEqual(title.pageId, bookId)
        XCTAssertNil(title.pageEditionId)
        XCTAssertEqual(title.personalId, bookId)
        XCTAssertEqual(title.finishedId, firstRecording)
    }

    /// What toggling Finished in the menu of `item`'s card in library 4 sends,
    /// or nil without a Finished.
    @MainActor
    private func finishedRequest(_ item: BrowseItem, whenFinished finished: Bool) async throws -> String? {
        let stub = APIv2TestStub(fallback: .json(204, ""))
        let (api, tokens) = try await client(stub)
        let state = MediaCardPersonalState(writes: .init(
            watched: { target, played, _ in
                await PersonalStateSync.outcome {
                    try await PersonalStateSync.set(.watched, contentId: target.contentId, to: played,
                                                    bookLibraryId: target.bookLibraryId, api: api.apiV2Client, tokens: tokens)
                }
            },
            favorite: { _, _, _ in .skipped }, watchlist: { _, _, _ in .skipped }
        ))
        let userState = MediaItemUserState(played: finished)
        let menu = try XCTUnwrap(state.menuItems(title: item.identity, libraryId: 4, userState: userState))
        guard let toggle = menu.onToggleWatched else { return nil }
        toggle()
        for _ in 0..<500 where marks(stub).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(state.isPlayed(userState), !finished)
        let library = stub.requests.last?.query["library_id"].map { " in \($0)" } ?? ""
        return try XCTUnwrap(marks(stub).last) + library
    }

    /// The second card's Play button on the server names an ebook. Marking it
    /// finished goes to the recording the app plays. Its card shows Finished
    /// when any edition is, so taking that away names the book: with only the
    /// recording's ID, a finished ebook would keep it there.
    @MainActor
    func testABookCardMarksItsRecordingAndClearsTheWholeBook() async throws {
        let books = try cards()
        XCTAssertEqual(books.count, 2)
        for (item, recording) in zip(books, [firstRecording, "1840000000000000004"]) {
            let marked = try await finishedRequest(item, whenFinished: false)
            XCTAssertEqual(marked, "POST \(recording)")
            let cleared = try await finishedRequest(item, whenFinished: true)
            XCTAssertEqual(cleared, "DELETE \(item.contentId) in 4")
        }
    }

    /// A Continue Listening card shows one edition, and a movie is itself. A
    /// server without books refuses the library.
    @MainActor
    func testOtherCardsMarkAndClearWhatTheyShow() async throws {
        for json in [#"{"content_id":"e","type":"audiobook","title":"B","work_id":"b"}"#,
                     #"{"content_id":"e","type":"movie","title":"M"}"#] {
            let item = try card(json)
            let marked = try await finishedRequest(item, whenFinished: false)
            XCTAssertEqual(marked, "POST e", json)
            let cleared = try await finishedRequest(item, whenFinished: true)
            XCTAssertEqual(cleared, "DELETE e", json)
        }
    }

    @MainActor
    func testMissingRecordingHidesOnlyFinishedEvenWithAHostAction() throws {
        let title = try card(#"{"content_id":"b","type":"book","title":"B","play_content_id":"e","book":{"formats":["audiobook","ebook"],"format":"ebook"}}"#).identity
        XCTAssertNil(title.finishedId)
        let state = MediaCardPersonalState()
        let menu = try XCTUnwrap(state.menuItems(title: title, userState: .init(), onSetWatched: { _ in false }))
        XCTAssertNil(menu.onToggleWatched)
        XCTAssertNotNil(menu.onToggleFavorite)
        XCTAssertNotNil(menu.onToggleWatchlist)
    }

    /// A book read last as an ebook names the ebook, also in a list of
    /// audiobooks, and its audiobook beside it.
    func testACardThatNamesAnEbookPlaysAndDescribesTheAudiobookBesideIt() throws {
        let card = try XCTUnwrap(cards().last)
        XCTAssertEqual(card.identity.playback, .audiobook(editionId: "1840000000000000004"))
        XCTAssertEqual(card.identity.downloadId, "1840000000000000004")
        XCTAssertEqual(BookCardCaption.line(for: card, locale: Locale(identifier: "en_US")), "7h 12m left")
    }

    /// What Play on a card asks the server for.
    @MainActor
    func testPlayOnACardStartsItsAudiobook() async throws {
        for (card, edition) in zip(try cards(), [firstRecording, "1840000000000000004"]) {
            let stub = APIv2TestStub(fallback: .json(404, "{}"))
            let store = AudioPlaybackStore(player: AudioPlayerViewModel(api: try await client(stub).api))
            store.play(card.identity, named: card.title, posterUrl: nil, libraryId: nil,
                       openPage: { XCTFail("opened the page") }, video: { XCTFail("played a video") })
            let request = try await stub.handler.waitForRequest { $0.path.hasPrefix("/api/v2/catalog/items/") }
            XCTAssertEqual(request.path, "/api/v2/catalog/items/\(edition)")
            await store.close()
        }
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
            let title = try card(json).identity
            XCTAssertNil(title.finishedId, json)
            switch title.playback {
            case .video(let id): XCTFail("\(id) went to the video player: \(json)")
            case .audiobook(let id): XCTAssertNotEqual(id, "b", json)
            case .none: break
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

    func testAPlayLinkToABookPlaysTheAudiobookItNames() throws {
        XCTAssertEqual(PlayLinkTarget(detail: .success(try book()), download: nil),
                       .audiobook(editionId: firstRecording))
        let ebookOnly = try book { $0.removeAll { $0["format"] as? String == "audiobook" } }
        XCTAssertEqual(PlayLinkTarget(detail: .success(ebookOnly), download: nil), .page)
    }

    /// The last line: an ID of the wrong kind that gets this far opens no
    /// session and saves no position.
    @MainActor
    func testThePlayerRefusesABookAndAnEbook() async throws {
        let stub = APIv2TestStub()
        let player = AudioPlayerViewModel(api: try await client(stub).api)
        let ebookDetail = #"""
        {"content_id":"ebook-1","work_id":"book-1","type":"ebook","title":"Emma","genres":[],"status":"","cast":[],
         "crew":[],"subtitles":[],"versions":[{"file_id":"9","added_at":"2026-01-01T00:00:00Z","bitrate":0,"codec_audio":"",
         "codec_video":"","container":"epub","duration":0,"file_size":1,"hdr":false,"resolution":""}]}
        """#
        let bookDetail = String(decoding: try bookData(), as: UTF8.self)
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

    /// A recording can lose its file while the server still names it. The
    /// page then shows one that plays, and offers no Play for the other.
    @MainActor
    func testARecordingWithoutAFileIsNeitherChosenNorPlayed() throws {
        let detail = try book { $0[0]["files"] = [[String: Any]]() }
        let book = try XCTUnwrap(detail.book)
        XCTAssertEqual(book.shownAudiobook(preferring: nil)?.contentId, secondRecording)
        XCTAssertEqual(detail.audiobookToPlay, secondRecording)

        let asked = try XCTUnwrap(book.shownAudiobook(preferring: firstRecording))
        XCTAssertEqual(asked.contentId, firstRecording, "picked by the viewer")
        let page = try XCTUnwrap(detail.audiobookPage(of: asked))
        XCTAssertTrue(AudiobookPlaybackContext.audioParts(of: page).isEmpty)
        #if os(tvOS)
        let model = TVAudiobookViewModel(detail: page)
        XCTAssertFalse(model.canPlay)
        XCTAssertNil(model.resumePosition, "Start Over goes with it")
        #endif
    }

    /// The server sends a book's length once it knows it. Without one, the
    /// book still belongs to the series and to the row of similar books.
    func testABookWithoutALengthKeepsItsTile() throws {
        let detail = try book()
        let page = try XCTUnwrap(detail.audiobookPage(of: XCTUnwrap(detail.book?.audiobooks.first)))
        XCTAssertEqual(page.audiobook?.series?.entries.map(\.contentId), ["book-ol-27447", bookId, "book-ol-27449"])
        XCTAssertNil(page.audiobook?.series?.entries.last?.durationSeconds)
    }

    /// A place in a finished recording is a second listen: Play resumes it
    /// and the Edition menu says what is left. Marking it finished on the
    /// page starts it over.
    func testAFinishedRecordingHeardAgainResumes() throws {
        func page(played: Bool) throws -> (ItemDetail, BookEdition) {
            let detail = try book { $0[1]["played"] = played }
            let edition = try XCTUnwrap(detail.book?.shownAudiobook(preferring: secondRecording))
            return (try XCTUnwrap(detail.audiobookPage(of: edition)), edition)
        }
        func menuLine(_ edition: BookEdition, marks: [String: Bool]) throws -> String {
            let picker = BookEditionPicker(editions: [edition], shownId: edition.contentId, finishedMarks: marks) { _ in }
            return try XCTUnwrap(picker.selected(locale: Locale(identifier: "en_US"))).detail
        }

        let (heardAgain, edition) = try page(played: true)
        let presentation = BookDetailPresentation(detail: heardAgain, isMarkedFinished: true)
        XCTAssertEqual(presentation.primaryAction, .resume(at: 5760))
        XCTAssertFalse(presentation.startsOver)
        XCTAssertEqual(try menuLine(edition, marks: [:]), "3h 12m · Vale Stories, 2008 · 1h 36m left")
        XCTAssertEqual(try menuLine(edition, marks: [secondRecording: true]), "3h 12m · Vale Stories, 2008 · 1h 36m left")

        let (halfway, unfinished) = try page(played: false)
        let marked = BookDetailPresentation(detail: halfway, isMarkedFinished: true)
        XCTAssertEqual(marked.primaryAction, .playAgain)
        XCTAssertTrue(marked.startsOver)
        XCTAssertEqual(try menuLine(unfinished, marks: [secondRecording: true]), "3h 12m · Vale Stories, 2008 · Finished")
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
        XCTAssertEqual(AudiobookDetailFormatting.bookNumber(2.5), "2.5")
        XCTAssertEqual(AudiobookDetailFormatting.seriesLine(name: "S", index: 2.5, total: nil), "S · 2.5")
    }

    /// A server without books also sends a `work_id`, for editions linked by
    /// hand or by match. No item has that ID, so nothing may open it or put
    /// it in a list, from a card or from the page.
    func testTheWorkOfAnOlderServerIsNotABook() throws {
        let wire = try Support.decoder.decode(APIv2CatalogRead.CatalogItemDetail.self, from: Data(#"""
        {"content_id":"edition-1","work_id":"work-1","work_title":"Emma","type":"audiobook","title":"Emma",
         "work_formats":[{"type":"audiobook","content_id":"edition-1","library_id":"3"}],
         "genres":[],"status":"","cast":[],"crew":[],"versions":[],"subtitles":[]}
        """#.utf8))
        let detail = try ItemDetail(catalog: wire)
        XCTAssertNil(detail.workId)
        XCTAssertNil(BookDetailContext(detail: detail))

        let card = Data(#"{"content_id":"edition-1","work_id":"work-1","work_title":"Emma","type":"audiobook","title":"Emma"}"#.utf8)
        for title in [try Support.decoder.decode(BrowseItem.self, from: card).identity,
                      try Support.decoder.decode(SectionItem.self, from: card).identity] {
            XCTAssertEqual(title.pageId, "edition-1")
            XCTAssertEqual(title.personalId, "edition-1")
        }
    }

    // MARK: - Finished

    /// The page of the server's book on `stub`, and the marks it sent.
    @MainActor
    private func page(on stub: APIv2TestStub) async throws -> ItemDetailViewModel {
        stub.reply(path: "/api/v2/catalog/items/\(bookId)", 200, String(decoding: try bookData(), as: UTF8.self))
        for recording in [firstRecording, secondRecording] {
            stub.reply(path: "/api/v2/watched/\(recording)", 204, "")
        }
        let (api, tokens) = try await client(stub)
        let model = ItemDetailViewModel(api: api, tokenStore: tokens)
        model.publishRefetchedDetail(try book(), contentId: bookId)
        let key = CacheKey.itemDetail(bookId, libraryId: nil)
        addTeardownBlock { @MainActor in ResponseCache.shared.remove(key) }
        return model
    }

    private func marks(_ stub: APIv2TestStub) -> [String] {
        stub.requests.filter { $0.path.contains("/watched/") }.map { "\($0.method) \($0.path.split(separator: "/").last ?? "")" }
    }

    @MainActor
    func testFinishedStaysWithTheEditionItWasPressedFor() async throws {
        let stub = APIv2TestStub()
        let model = try await page(on: stub)
        // The page shows the other recording by the time the mark goes out.
        model.selectedEditionId = secondRecording
        await model.setEditionFinished(true, editionId: firstRecording)
        XCTAssertEqual(marks(stub), ["POST \(firstRecording)"])

        // The recording is gone after a refresh: a message, and no write.
        await model.setEditionFinished(true, editionId: "gone")
        XCTAssertEqual(marks(stub), ["POST \(firstRecording)"])
        XCTAssertNotNil(model.personalStateNotice)
    }

    /// A second tap while the first is sent waits its turn. If it fails, the
    /// page shows what the server last took, not what the book said before.
    @MainActor
    func testASecondFinishedTapFollowsTheFirstAndAFailureReturnsToIt() async throws {
        for secondFails in [false, true] {
            let stub = APIv2TestStub()
            let model = try await page(on: stub)
            let first = try XCTUnwrap(model.detail?.book?.audiobooks.first)
            let second = try XCTUnwrap(model.detail?.book?.audiobooks.last)
            // The reload that follows can't settle it.
            stub.reply(path: "/api/v2/catalog/items/\(bookId)", 503, "{}")
            let path = "/api/v2/watched/\(firstRecording)"
            stub.sequence(path: path, [.json(204, ""), .json(secondFails ? 422 : 204, "{}")])
            stub.hold(path: path)
            let mark = Task { await model.setEditionFinished(true, editionId: firstRecording) }
            await stub.waitUntilHeld()

            await model.setEditionFinished(false, editionId: firstRecording)
            XCTAssertFalse(model.isFinished(first), "shown at once")
            XCTAssertEqual(marks(stub), ["POST \(firstRecording)"], "one at a time")
            stub.release()
            await mark.value

            XCTAssertEqual(marks(stub), ["POST \(firstRecording)", "DELETE \(firstRecording)"])
            XCTAssertEqual(model.isFinished(first), secondFails)
            XCTAssertFalse(model.isFinished(second))
            XCTAssertEqual(model.personalStateNotice != nil, secondFails)
        }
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
        XCTAssertEqual(response.total, 2, "the whole list is here and can be counted")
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

    /// A shuffle plays movies and episodes, so the page of a row of books
    /// offers none.
    func testOnlyACollectionRowWithMoviesOrShowsCanBeShuffled() throws {
        func offersShuffle(_ types: String...) throws -> Bool {
            let cards = try types.map {
                try Support.decoder.decode(SectionItem.self, from: Data(#"{"content_id":"\#($0)","type":"\#($0)","title":"T"}"#.utf8))
            }
            let row = ResolvedSection(id: "row", sectionType: ResolvedSection.collectionType, title: "Row", featured: nil,
                                      itemLimit: nil, totalCount: nil, isCustom: nil, customized: nil, items: cards)
            return SectionCatalogTarget(row, scope: .home).isCollection
        }
        XCTAssertTrue(try offersShuffle("movie"))
        XCTAssertTrue(try offersShuffle("book", "movie"))
        XCTAssertFalse(try offersShuffle("book", "audiobook"))
    }

    /// Without Continue Listening, a Live TV row after it moves up by one
    /// section and not to the top of Home.
    func testALiveTVRowAfterHiddenContinueListeningKeepsItsPlace() {
        func section(_ id: String) -> ResolvedSection {
            ResolvedSection(id: id, sectionType: id, title: id, featured: nil, itemLimit: nil, totalCount: nil,
                            isCustom: nil, customized: nil, items: [])
        }
        func rail(_ id: String, after: String?) -> LiveTVHomeRail {
            LiveTVHomeRail(
                row: LiveTVHomeRow(id: id, title: "", source: "favorites", itemLimit: 1, after: after, hidden: false, available: true),
                destination: LiveTVHomeDestination(favoritesOnly: true), items: [], timeZone: .gmt, clockOffset: 0, refreshAt: .now
            )
        }
        func layout(_ rails: [LiveTVHomeRail], _ all: [String], shown: [String]) -> [String] {
            let shown = shown.map(section)
            return HomeFeedSlot.layout(shown, with: rails.map { $0.placed(in: all.map(section), shown: shown) }).map(\.id)
        }
        let rails = [rail("top", after: nil), rail("tv", after: "listening"), rail("last", after: "movies")]
        XCTAssertEqual(layout(rails, ["watching", "listening", "movies"], shown: ["watching", "movies"]),
                       ["tv-home/top", "watching", "tv-home/tv", "movies", "tv-home/last"])
        XCTAssertEqual(layout(rails, ["listening", "movies"], shown: ["movies"]),
                       ["tv-home/top", "tv-home/tv", "movies", "tv-home/last"], "nothing is shown before it")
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
