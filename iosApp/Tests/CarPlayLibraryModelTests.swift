import CarPlay
import XCTest
@testable import Silo

final class CarPlayLibraryModelTests: XCTestCase {
    private let english = Locale(identifier: "en")

    @MainActor
    func testBookDetailWaitsForExplicitPlayAndReflectsProgress() throws {
        for progress: Double? in [nil, 0.4, 1] {
            let row = CarPlayBookRow(contentId: "book", editionId: "book", title: "The Odyssey", detail: "Homer",
                                     progress: progress, artworkURL: nil, libraryId: 7)
            var starts = 0
            var completions = 0
            let template = CarPlayTemplates.bookDetail(row) { item, finish in
                XCTAssertEqual(item.text, AppLanguage.string(progress == 0.4 ? .detailResume : .commonPlay))
                starts += 1
                finish()
            }
            let items = try XCTUnwrap(template.sections.first?.items as? [CPListItem])
            XCTAssertEqual(items.count, 2)
            let summary = try XCTUnwrap(items.first)
            XCTAssertEqual(summary.text, row.title)
            XCTAssertEqual(summary.detailText, row.detail)
            XCTAssertNil(summary.handler)
            XCTAssertEqual(starts, 0)
            let action = try XCTUnwrap(items.last)
            XCTAssertEqual(action.text, AppLanguage.string(progress == 0.4 ? .detailResume : .commonPlay))
            action.handler?(action) { completions += 1 }
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(completions, 1)
        }
    }

    func testAccountsDistinguishServersAndOnlyShowTheActiveProfileOnItsAccount() {
        let profile = AccountProfile(id: "p", name: "Reader", avatarEmoji: nil, avatarImageUrl: nil,
                                     hasPin: false, isChild: false)
        func account(_ id: String, server: String, expired: Bool = false) -> SavedAccountSummary {
            SavedAccountSummary(Account(localAccountId: id, serverId: server, origin: "https://example.com",
                                        username: "Alex", accessToken: "test", refreshToken: nil, epoch: UUID(),
                                        cachedProfiles: [profile], needsSignIn: expired))
        }
        let servers = ["East", "West"].map {
            ServerEntry(id: $0, url: "https://example.com", fetchedName: $0, lastUsedAt: .now)
        }
        let saved = ChangeAccountList.servers(
            servers, accounts: [account("a", server: "East"), account("b", server: "West"),
                                account("c", server: "West", expired: true)], openAccountId: "b"
        )
        let rows = CarPlayAccountRow.rows(servers: saved, profileId: "p")
        XCTAssertEqual(rows.map(\.serverName), ["West", "East"])
        XCTAssertEqual(rows.map(\.title), ["Reader · Alex", "Alex"])
        XCTAssertEqual(rows.map(\.account.id), ["b", "a"])
    }

    func testUnstartedBookShowsDurationWithoutResumeProgress() throws {
        var book = try browseItem("book")
        book.durationSeconds = 5400
        let row = try XCTUnwrap(CarPlayLibraryModel.libraryRows([book], libraryId: 1, locale: english).first)
        XCTAssertEqual(row.detail, MediaTextFormatting.runtime(minutes: 90, locale: english))
        XCTAssertNil(row.progress)
    }

    @MainActor
    func testCarPlayOnlyOffersDirectSelectionForProfilesWithoutAPIN() throws {
        var selections = 0
        var completions = 0
        for locked in [true, false] {
            let profile = UserProfile(id: "reader", name: "Reader", avatarEmoji: nil, hasPin: locked, isChild: false)
            let item = CarPlayTemplates.profileItem(profile, current: false) { selections += 1 }
            XCTAssertEqual(item.text, profile.name)
            if locked {
                XCTAssertFalse(item.isEnabled)
                XCTAssertNil(item.handler)
                XCTAssertEqual(item.detailText, AppLanguage.string(.profilesPinProtected))
            } else {
                let select = try XCTUnwrap(item.handler)
                select(item) { completions += 1 }
            }
        }
        XCTAssertEqual(selections, 1)
        XCTAssertEqual(completions, 1)
    }

    @MainActor
    func testLoadingSurvivesAnEarlierStartFinishingAndRestoresTheBookDetail() {
        let loading = CarPlayBookLoading()
        let item = CPListItem(text: "Book", detailText: "Author")
        let first = loading.begin(.list(item))
        let second = loading.begin(.list(item))
        first()
        XCTAssertEqual(item.detailText, AppLanguage.string(.commonLoading))
        second()
        XCTAssertEqual(item.detailText, "Author")
    }

    @MainActor
    func testLoadingMovesToTheSelectedCoverAndPreservesNewArtwork() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Cover strips require iOS 26") }
        let loading = CarPlayBookLoading()
        let first = CPListImageRowItemRowElement(image: UIImage(), title: "One", subtitle: nil)
        let second = CPListImageRowItemRowElement(image: UIImage(), title: "Two", subtitle: "10 min")
        let strip = CPListImageRowItem(text: "Books", elements: [first, second], allowsMultipleLines: false)
        let done = loading.begin(.cover(strip, 0))
        let finish = loading.begin(.cover(strip, 1))
        done()
        XCTAssertNil(first.subtitle)
        XCTAssertEqual(second.subtitle, AppLanguage.string(.commonLoading))
        let cover = try XCTUnwrap(UIImage(systemName: "book"))
        second.image = cover
        finish()
        XCTAssertEqual(second.subtitle, "10 min")
        XCTAssertTrue(second.image === cover)
    }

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

        // Offline Resume prefers a local downloaded cover when stored posterUrl is nil.
        let localCover = URL(fileURLWithPath: "/tmp/local-cover.jpg")
        let offlineResume = try XCTUnwrap(CarPlayLibraryModel.resume(
            last, listingInProgress: false, posterURL: localCover
        ))
        XCTAssertEqual(offlineResume.artworkURL, localCover)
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

    func testLetterRangesFollowSplitCollationRunsWithoutSpillingIntoNeighbors() throws {
        // Letter "E" appears in two non-contiguous runs (10..<14 and 20..<23) with "F" between them.
        let json = """
        {
          "letters": [
            {"letter": "E", "count": 7, "position": 10},
            {"letter": "F", "count": 6, "position": 14}
          ],
          "runs": [
            {"letter": "E", "position": 10},
            {"letter": "F", "position": 14},
            {"letter": "E", "position": 20}
          ],
          "total": 23
        }
        """
        let index = try HTTPClient.makeJSONDecoder().decode(APIv2CatalogLetters.self, from: Data(json.utf8))
        let ranges = CarPlayLibraryModel.letterRanges(for: ["E"], in: index)
        XCTAssertEqual(ranges, [10..<14, 20..<23])

        let first = CarPlayLibraryModel.letterRunSlices(ranges: ranges, offset: 0, limit: 5)
        XCTAssertEqual(first.slices, [10..<14, 20..<21])
        XCTAssertEqual(first.totalCount, 7)

        let second = CarPlayLibraryModel.letterRunSlices(ranges: ranges, offset: 5, limit: 5)
        XCTAssertEqual(second.slices, [21..<23])
    }

    func testLetterRangesHandlesOutOfRangeFallbackEntriesWithoutOverflow() throws {
        let json = """
        {
          "letters": [
            {"letter": "A", "count": \(Int.max), "position": 5},
            {"letter": "B", "count": 4, "position": \(Int.max)}
          ],
          "runs": [],
          "total": 10
        }
        """
        let index = try HTTPClient.makeJSONDecoder().decode(APIv2CatalogLetters.self, from: Data(json.utf8))
        XCTAssertEqual(CarPlayLibraryModel.letterRanges(for: ["A"], in: index), [5..<10])
        XCTAssertEqual(CarPlayLibraryModel.letterRanges(for: ["B"], in: index), [])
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

    func testChapterWindowPagesThroughAllChaptersAndWraps() {
        let initial = CarPlayChapterWindow.window(count: 30, currentIndex: 20, offset: nil, maximumItemCount: 12)
        XCTAssertEqual(initial.range, 18..<29)
        XCTAssertEqual(initial.nextOffset, 29)

        let tail = CarPlayChapterWindow.window(count: 30, currentIndex: 20, offset: 29, maximumItemCount: 12)
        XCTAssertEqual(tail.range, 29..<30)
        XCTAssertEqual(tail.nextOffset, 0)

        let wrapped = CarPlayChapterWindow.window(count: 30, currentIndex: 20, offset: 0, maximumItemCount: 12)
        XCTAssertEqual(wrapped.range, 0..<11)
        XCTAssertEqual(wrapped.nextOffset, 11)

        let fits = CarPlayChapterWindow.window(count: 10, currentIndex: 5, offset: nil, maximumItemCount: 12)
        XCTAssertEqual(fits.range, 0..<10)
        XCTAssertNil(fits.nextOffset)
    }

    // MARK: Bootstrap

    @MainActor
    func testBootstrapDoesNotBlockWhenAfterFirstUnlockKeychainIsReadable() async {
        var probes = 0
        await SessionBootstrap.waitForAfterFirstUnlockKeychain(
            isKeychainLocked: {
                probes += 1
                return false
            },
            unlockNotifications: AsyncStream { _ in }
        )
        XCTAssertEqual(probes, 1)
    }

    @MainActor
    func testBootstrapWaitsForUnlockOnlyWhenKeychainReportsBeforeFirstUnlock() async {
        var locked = true
        var probeCount = 0
        var finished = false
        var continuation: AsyncStream<Void>.Continuation?
        let stream = AsyncStream<Void> { continuation = $0 }
        var firstProbeContinuation: CheckedContinuation<Void, Never>?
        let waitTask = Task { @MainActor in
            await SessionBootstrap.waitForAfterFirstUnlockKeychain(
                isKeychainLocked: {
                    probeCount += 1
                    if probeCount == 1 {
                        firstProbeContinuation?.resume()
                        firstProbeContinuation = nil
                    }
                    return locked
                },
                unlockNotifications: stream
            )
            finished = true
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if probeCount >= 1 {
                cont.resume()
            } else {
                firstProbeContinuation = cont
            }
        }
        await Task.yield()
        XCTAssertEqual(probeCount, 1)
        XCTAssertFalse(finished, "bootstrap must stay suspended while the keychain is locked")

        locked = false
        continuation?.yield(())
        continuation?.finish()
        await waitTask.value
        XCTAssertTrue(finished)
        XCTAssertEqual(probeCount, 2)
    }

    // MARK: Last played

    @MainActor
    func testLastPlayedBookIsKeptPerProfileAndRemovedWithTheAccount() throws {
        let suiteName = "CarPlayLibraryModelTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let startedAt = Date(timeIntervalSinceReferenceDate: 1_000)
        let book = LastPlayedAudiobook(
            contentId: "book", title: "Book", author: nil, posterUrl: "https://img.example/a.jpg", startedAt: startedAt
        )
        LastPlayedAudiobookStore.save(book, serverId: "server", localAccountId: "account", profileId: "p1",
                                      defaults: defaults)

        XCTAssertEqual(LastPlayedAudiobookStore.book(for: identity(profile: "p1"), defaults: defaults), book)
        XCTAssertNil(LastPlayedAudiobookStore.book(for: identity(profile: "p2"), defaults: defaults))
        let key = try XCTUnwrap(LastPlayedAudiobookStore.key(serverId: "server", localAccountId: "account",
                                                             profileId: "p1"))
        XCTAssertTrue(AccountScopedKeyAdoption.isKey(key, ofAccount: "account", onServer: "server"))

        // Clearing only removes the matching book and preserves a newer start of the same book.
        LastPlayedAudiobookStore.clear(contentId: "other", for: identity(profile: "p1"), defaults: defaults)
        XCTAssertEqual(LastPlayedAudiobookStore.book(for: identity(profile: "p1"), defaults: defaults), book)
        LastPlayedAudiobookStore.clear(
            contentId: "book",
            for: identity(profile: "p1"),
            notNewerThan: startedAt.addingTimeInterval(-1),
            defaults: defaults
        )
        XCTAssertEqual(LastPlayedAudiobookStore.book(for: identity(profile: "p1"), defaults: defaults), book)
        LastPlayedAudiobookStore.clear(
            contentId: "book",
            for: identity(profile: "p1"),
            notNewerThan: startedAt,
            defaults: defaults
        )
        XCTAssertNil(LastPlayedAudiobookStore.book(for: identity(profile: "p1"), defaults: defaults))
    }

    @MainActor
    func testLastPlayedNeedsAProfileAndNeverStoresADeviceFilePath() {
        XCTAssertNil(LastPlayedAudiobookStore.key(serverId: "server", localAccountId: "account", profileId: nil))
        XCTAssertNil(LastPlayedAudiobookStore.storablePosterUrl("file:///var/mobile/Containers/a/poster.jpg"))
        XCTAssertEqual(LastPlayedAudiobookStore.storablePosterUrl("https://img.example/a.jpg"),
                       "https://img.example/a.jpg")
    }

    /// The car must play an audiobook, never the book, and mark the row of
    /// the book that plays whichever recording it is.
    @MainActor
    func testBookRowsPlayTheirAudiobook() async throws {
        func card(_ json: String) throws -> BrowseItem {
            try HTTPClient.makeJSONDecoder().decode(BrowseItem.self, from: Data(json.utf8))
        }
        let rows = CarPlayLibraryModel.libraryRows([
            try card(#"{"content_id":"b1","type":"book","title":"One","play_content_id":"e1","book":{"formats":["audiobook"],"format":"audiobook","duration_seconds":5400}}"#),
            try card(#"{"content_id":"b2","type":"book","title":"Two","play_content_id":"ebook","book":{"formats":["audiobook","ebook"],"format":"ebook","audiobook":{"content_id":"e2","duration_seconds":3600}}}"#),
            try card(#"{"content_id":"b3","type":"book","title":"Ebook","play_content_id":"ebook","book":{"formats":["ebook"],"format":"ebook"}}"#),
        ], libraryId: 1, locale: english)

        XCTAssertEqual(rows.map(\.contentId), ["b1", "b2"])
        XCTAssertEqual(rows.map(\.detail), [90, 60].map { MediaTextFormatting.runtime(minutes: $0, locale: english) })

        for (row, edition) in zip(rows, ["e1", "e2"]) {
            let stub = APIv2TestStub(fallback: .json(404, "{}"))
            let name = "CarPlayLibraryModelTests.\(UUID().uuidString)"
            let suite = try XCTUnwrap(UserDefaults(suiteName: name))
            addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
            let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                    defaults: SharedDefaults(suite: suite, standard: suite))
            await tokens.switchActiveServer(serverId: name)
            await tokens.setServerUrl("https://books.example")
            await tokens.setProfileId("profile-one")
            let store = AudioPlaybackStore(player: AudioPlayerViewModel(api: SiloAPI(
                http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens
            )))
            _ = await store.start(row, expectedScope: nil)
            XCTAssertEqual(stub.requestedPaths.filter { $0.hasPrefix("/api/v2/catalog/items/") }.first,
                           "/api/v2/catalog/items/\(edition)")
        }
    }

    func testAResumedAudiobookIsNotListedAgainAsItsBook() throws {
        let book = try HTTPClient.makeJSONDecoder().decode(SectionItem.self, from: Data(
            #"{"content_id":"b1","type":"book","title":"One","play_content_id":"e1","book":{"formats":["audiobook"],"format":"audiobook"}}"#.utf8))
        let shelves = CarPlayLibraryModel.homeShelves(
            sections: [try section("new", type: "recently_added", title: "New", items: [book, try sectionItem("e2")])],
            libraryId: 1, resumedContentId: "e1", shelfLimit: 5, locale: english
        )
        XCTAssertEqual(shelves.first?.books.map(\.contentId), ["e2"])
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
