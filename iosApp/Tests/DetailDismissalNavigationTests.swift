import SwiftUI
import Observation
import XCTest
@testable import Silo

private actor ContinueWatchingResponseGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@MainActor
final class DetailDismissalNavigationTests: XCTestCase {
    func testPartyReusesTheCurrentDetailPresenterAndRejectsOutgoingDismissal() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "movie", libraryId: 4)
        router.presentPlayer(contentId: "solo")
        let previous = try XCTUnwrap(router.presentedPlayer)
        let context = WatchPartyPlaybackContext(roomId: "room", selectionRevision: 1,
            contentId: "party-movie", fileId: 25, libraryId: 4, startPosition: 90)
        router.presentWatchParty(context)
        let party = try XCTUnwrap(router.presentedPlayer)
        XCTAssertEqual(party.detailPresentationID, previous.detailPresentationID)
        XCTAssertEqual(party.watchPartyContext, context)
        XCTAssertEqual(party.fileId, 25)
        router.dismissPlayerPresentation(id: previous.id)
        XCTAssertEqual(router.presentedPlayer?.id, party.id)
        // The room's next selection replaces the player inside the same cover;
        // a new cover would mount the next player in the outgoing one (#1358).
        let next = WatchPartyPlaybackContext(roomId: "room", selectionRevision: 2,
            contentId: "party-episode", fileId: 26, libraryId: 4, startPosition: 0)
        router.presentWatchParty(next)
        let switched = try XCTUnwrap(router.presentedPlayer)
        XCTAssertNotEqual(switched.id, party.id)
        XCTAssertEqual(switched.coverID, previous.coverID)
        // A Picture in Picture restore presents its cover again.
        XCTAssertNotEqual(switched.reopened().coverID, switched.coverID)
        router.presentWatchParty(nil)
        XCTAssertNil(router.presentedPlayer)
        XCTAssertNotNil(router.presentedItemDetail)
        router.presentPlayer(contentId: "later")
        XCTAssertNotEqual(try XCTUnwrap(router.presentedPlayer).coverID, previous.coverID)
    }

    func testUnfoldingRefitsTheDetailOnlyOnceNothingCoversIt() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "movie", libraryId: 4)
        let opened = try XCTUnwrap(router.presentedItemDetail)
        XCTAssertFalse(opened.fillsWindow)

        // The window grows while a player is up, then while the TV remote is.
        router.presentPlayer(contentId: "movie")
        router.presentsItemDetailFullWindow = true
        router.refitItemDetail()
        XCTAssertEqual(router.presentedItemDetail, opened)
        router.dismissPlayerPresentation(id: try XCTUnwrap(router.presentedPlayer).id)
        router.itemDetailShowsControl = true
        router.refitItemDetail()
        XCTAssertEqual(router.presentedItemDetail, opened)

        router.itemDetailShowsControl = false
        router.refitItemDetail()
        XCTAssertEqual(router.presentedItemDetail?.id, opened.id)
        XCTAssertEqual(router.presentedItemDetail?.fillsWindow, true)

        // A refit reopens a series on the season and episode chosen in it.
        let chosen = SeriesDetailContext(seriesContentId: "series", episodeContentId: "s2e3", seasonNumber: 2)
        router.itemDetailSeriesSelectionDidChange(chosen)
        router.presentsItemDetailFullWindow = false
        router.refitItemDetail()
        XCTAssertEqual(router.presentedItemDetail?.id, opened.id)
        XCTAssertEqual(router.presentedItemDetail?.contentId, "series")
        XCTAssertEqual(router.presentedItemDetail?.resumeContext, chosen)

        // Closing the detail can't leave the next one waiting.
        router.itemDetailShowsControl = true
        router.presentedItemDetail = nil
        router.itemDetailPresentationDidDismiss()
        XCTAssertFalse(router.itemDetailShowsControl)

        // Nor can a closed detail's selection carry into the next one.
        router.presentItemDetail(contentId: "movie", libraryId: 4)
        router.presentsItemDetailFullWindow = true
        router.refitItemDetail()
        XCTAssertEqual(router.presentedItemDetail?.contentId, "movie")
        XCTAssertNil(router.presentedItemDetail?.resumeContext)
    }

    func testRowPageOpensInTheDetailCardAndTitlesPushInsideIt() throws {
        let router = AppRouter()
        let target = SectionCatalogTarget(scope: .library(4), sectionId: "recent", title: "Recently Added")
        router.presentsItemDetailFullWindow = true
        router.navigate(to: .sectionCatalog(target))

        let card = try XCTUnwrap(router.presentedItemDetail)
        XCTAssertEqual(card.section, target)
        // Fills the open iPhone Duo instead of a capped centered card.
        XCTAssertTrue(card.fillsWindow)
        XCTAssertTrue(router.path.isEmpty)

        router.presentItemDetail(contentId: "movie", libraryId: 4)
        XCTAssertEqual(router.presentedItemDetail?.id, card.id)
        XCTAssertEqual(router.visibleItemDetailRoutes, [
            .sectionCatalog(target),
            .itemDetail(contentId: "movie", libraryId: 4, seriesContext: nil),
        ])
        XCTAssertTrue(router.path.isEmpty)
    }

    func testRequestDetailStaysASheetWhenTheWindowWouldSplit() throws {
        let router = AppRouter()
        router.presentsItemDetailFullWindow = true
        router.navigate(to: .requestDetail(mediaType: .movie, tmdbId: 603))
        XCTAssertFalse(try XCTUnwrap(router.presentedItemDetail).fillsWindow)
    }

    func testMoreLikeThisHopsReplaceEachOtherSoBackLeavesInTwoSteps() {
        let router = AppRouter()
        router.presentItemDetail(contentId: "a")
        for contentId in ["b", "c", "d"] {
            router.openRelatedTitle(contentId: contentId)
        }
        XCTAssertEqual(router.visibleItemDetailRoutes, [.itemDetail(contentId: "a"), .itemDetail(contentId: "d")])

        // A second tap on the card just opened opens nothing.
        router.openRelatedTitle(contentId: "d")
        XCTAssertEqual(router.visibleItemDetailRoutes, [.itemDetail(contentId: "a"), .itemDetail(contentId: "d")])

        // Picking the title the chain started from goes back to it, and a
        // second tap there opens no copy.
        router.openRelatedTitle(contentId: "a")
        router.openRelatedTitle(contentId: "a")
        XCTAssertEqual(router.visibleItemDetailRoutes, [.itemDetail(contentId: "a")])
    }

    func testTitlesOpenedAnotherWayKeepTheirPageUnderMoreLikeThis() {
        let router = AppRouter()
        router.presentItemDetail(contentId: "a")
        router.navigate(to: .personDetail(personId: "p"))
        // A title from the person's filmography, or from a link, is where
        // the viewer chose to go; the first recommendation pushes over it.
        router.presentItemDetail(contentId: "b")
        router.openRelatedTitle(contentId: "c")
        router.openRelatedTitle(contentId: "d")
        XCTAssertEqual(router.visibleItemDetailRoutes, [
            .itemDetail(contentId: "a"),
            .personDetail(personId: "p"),
            .itemDetail(contentId: "b"),
            .itemDetail(contentId: "d"),
        ])

        // Back from a person page reached from a recommendation returns to
        // that recommendation, which the next hop still replaces.
        router.navigate(to: .personDetail(personId: "q"))
        router.itemDetailPath.removeLast()
        router.openRelatedTitle(contentId: "e")
        XCTAssertEqual(router.visibleItemDetailRoutes.last, .itemDetail(contentId: "e"))
        XCTAssertEqual(router.visibleItemDetailRoutes.count, 4)
    }

    func testPartyWaitsForPickerDismissalAndCannotReopenAfterTermination() {
        let router = AppRouter()
        let context = WatchPartyPlaybackContext(roomId: "room", selectionRevision: 1,
            contentId: "movie", fileId: 25, libraryId: 4, startPosition: 90)
        router.watchPartySheetWillPresent()
        router.presentWatchParty(context)
        XCTAssertNil(router.presentedPlayer)
        router.watchPartySheetDidDismiss()
        XCTAssertEqual(router.presentedPlayer?.watchPartyContext, context)
        router.presentWatchParty(nil)
        router.watchPartySheetWillPresent()
        router.presentWatchParty(context)
        router.presentWatchParty(nil)
        router.watchPartySheetDidDismiss()
        XCTAssertNil(router.presentedPlayer)
    }

    func testPickerOverAnEndedPartyPlayerDoesNotHoldBackTheNextOne() {
        let router = AppRouter()
        let first = WatchPartyPlaybackContext(roomId: "room", selectionRevision: 1,
            contentId: "episode-1", fileId: 25, libraryId: 4, startPosition: 0)
        let next = WatchPartyPlaybackContext(roomId: "room", selectionRevision: 3,
            contentId: "episode-2", fileId: 26, libraryId: 4, startPosition: 0)
        router.presentWatchParty(first)
        // The host opens the picker from the room panel over the player, and
        // the room returns to the lobby before the picker reports dismissal.
        router.watchPartySheetWillPresent()
        router.presentWatchParty(nil)
        XCTAssertNil(router.presentedPlayer)
        router.presentWatchParty(next)
        XCTAssertEqual(router.presentedPlayer?.watchPartyContext, next)
    }

    func testServerResolutionClearsPresentationsEvenWhenAuthStateStaysAuthenticated() {
        let router = AppRouter()
        router.authState = .authenticated
        router.presentItemDetail(contentId: "old-server-detail")
        router.presentPlayer(contentId: "old-server-player")

        router.resetAfterServerResolution(to: .authenticated)

        XCTAssertNil(router.presentedItemDetail)
        XCTAssertNil(router.presentedPlayer)
        XCTAssertTrue(router.path.isEmpty)
    }

    func testCloseButtonWaitsForTapInEveryPhase() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        // Each phase taps twice in a row and expects the second tap to hide.
        model.controlsTapGrace = .zero
        for phase in ["loading", "playing", "next-up", "error"] {
            model.isLoading = phase == "loading"
            model.showNextUpScreen = phase == "next-up"
            model.error = phase == "error" ? "Synthetic playback error" : nil
            XCTAssertFalse(model.shouldShowMobilePlayerChrome, "Close stays hidden before a tap during \(phase)")
            model.toggleControls()
            XCTAssertTrue(model.shouldShowMobilePlayerChrome, "A tap reveals all chrome during \(phase)")
            model.toggleControls()
            XCTAssertFalse(model.shouldShowMobilePlayerChrome, "A second tap hides all chrome during \(phase)")
            model.revealControls()
            model.dismissControls()
            XCTAssertFalse(model.shouldShowMobilePlayerChrome, "Dismissal hides all chrome during \(phase)")
        }
        model.error = nil
        model.isPlaying = true
        model.autoHideDelay = .milliseconds(20)
        model.toggleControls()
        XCTAssertTrue(model.showControls)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.showControls, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.showControls)
        XCTAssertFalse(model.shouldShowMobilePlayerChrome, "Close auto-hides with transport")
    }

    func testContinueWatchingOpensTheExistingSeriesCardWithTheExactResumeContext() throws {
        let item = try JSONDecoder().decode(SectionItem.self, from: Data(
            #"{"contentId":"episode-s3e2","type":"episode","title":"Second chapter","seriesId":"series","seriesTitle":"A sample series","seasonNumber":3,"episodeNumber":2,"positionSeconds":450,"durationSeconds":2700}"#.utf8
        ))
        let router = AppRouter()
        router.presentContinueWatchingDetail(for: item)
        let presentation = try XCTUnwrap(router.presentedItemDetail)
        XCTAssertEqual(presentation.contentId, "series")
        XCTAssertEqual(presentation.resumeContext?.episodeContentId, "episode-s3e2")
        XCTAssertEqual(presentation.resumeContext?.seasonNumber, 3)
        XCTAssertTrue(router.itemDetailPath.isEmpty, "No intermediate episode page may be pushed")
        XCTAssertNil(router.presentedPlayer, "Opening the card must not start playback")
        router.dismissItemDetail()
        router.presentItemDetail(contentId: "series")
        XCTAssertEqual(router.presentedItemDetail?.contentId, presentation.contentId)
        XCTAssertNil(router.presentedItemDetail?.resumeContext, "A poster open retains its existing defaults")
    }

    func testContinueWatchingKeepsMoviesAndMissingParentFallbacksUnchanged() throws {
        let items = try JSONDecoder().decode([SectionItem].self, from: Data(#"""
        [
          {"contentId":"movie","type":"movie","title":"Movie"},
          {"contentId":"episode","type":"episode","title":"Episode","seriesId":"   "},
          {"contentId":"audio","type":"audiobook","title":"Audio"}
        ]
        """#.utf8))
        let router = AppRouter()
        for item in items {
            router.presentContinueWatchingDetail(for: item)
            XCTAssertEqual(router.presentedItemDetail?.contentId, item.contentId)
            XCTAssertNil(router.presentedItemDetail?.resumeContext)
            router.dismissItemDetail()
        }
    }

    func testContinueWatchingSeasonIntentWinsWithoutChangingPosterDefaults() throws {
        let seasons = try JSONDecoder().decode([Season].self, from: Data(#"""
        [
          {"contentId":"season-1","seasonNumber":1,"episodeCount":8},
          {"contentId":"season-3","seasonNumber":3,"episodeCount":8},
          {"contentId":"specials","seasonNumber":0,"episodeCount":1}
        ]
        """#.utf8))
        let model = ItemDetailViewModel()
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 1)
        model.initialResumeSeasonNumber = 3
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 3)
        model.initialResumeSeasonNumber = 0
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 0)
        model.initialResumeSeasonNumber = 99
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 1)
        model.initialResumeSeasonNumber = nil
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 1)
    }

    func testPreferredInitialSeasonFallsBackToUnplayedSpecials() throws {
        let seasons = try JSONDecoder().decode([Season].self, from: Data(#"""
        [
          {"contentId":"specials","seasonNumber":0,"isSpecials":true,"episodeCount":1},
          {"contentId":"season-1","seasonNumber":1,"episodeCount":8,"userData":{"played":true,"watchedCount":8}},
          {"contentId":"season-2","seasonNumber":2,"episodeCount":8,"userData":{"played":true,"watchedCount":8}}
        ]
        """#.utf8))
        let model = ItemDetailViewModel()
        XCTAssertEqual(model.preferredInitialSeason(seasons: seasons)?.seasonNumber, 0)
    }

    private func resumeLoadFixture() throws -> (ItemDetail, SeasonsResponse, EpisodesResponse) {
        let decoder = JSONDecoder()
        return (
            try decoder.decode(ItemDetail.self, from: Data(#"{"contentId":"resume-speed-series","type":"series","title":"Synthetic series"}"#.utf8)),
            SeasonsResponse(seasons: try decoder.decode([Season].self, from: Data(#"[{"contentId":"resume-speed-season","seasonNumber":3,"episodeCount":2}]"#.utf8))),
            EpisodesResponse(episodes: try decoder.decode([EpisodeListItem].self, from: Data(#"[{"contentId":"resume-speed-e2","seasonNumber":3,"episodeNumber":2},{"contentId":"resume-speed-e1","seasonNumber":3,"episodeNumber":1}]"#.utf8)))
        )
    }

    private func clearResumeLoadFixture() {
        ResponseCache.shared.removeAll(withPrefix: "item:resume-speed-series")
    }

    func testCurationRefreshReplacesVisibleEpisodesAndDropsOtherPagesDespiteLateReads() async throws {
        let (detail, seasons, fresh) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        let id = detail.contentId
        let model = ItemDetailViewModel()
        ResponseCache.shared.set(detail, for: CacheKey.itemDetail(id))
        ResponseCache.shared.set(seasons, for: CacheKey.itemSeasons(id))
        model.hydrateFromCache(contentId: id)
        model.selectedSeason = seasons.seasons[0]
        model.episodesBySeason = [1: [], 3: []]
        let gate = ContinueWatchingResponseGate()
        let started = expectation(description: "Read started before the change")
        let earlier = Task {
            await model.loadEpisodes(seriesId: id, seasonNumber: 3, refreshFavoriteStates: false) { _, _ in
                started.fulfill()
                await gate.wait()
                return EpisodesResponse(episodes: [])
            }
        }
        await fulfillment(of: [started], timeout: 2)
        ResponseCache.shared.removeItemMetadata(contentId: id)
        await model.reloadAfterCuration(contentId: id, fetchDetail: { _ in detail },
            fetchSeasons: { _ in seasons }, fetchEpisodes: { _, _ in fresh })
        await gate.open()
        await earlier.value
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertEqual(model.episodes.map(\.episodeNumber), [1, 2])
        XCTAssertNil(model.episodesBySeason[1])
        XCTAssertEqual(model.episodesBySeason[3], model.episodes)

        let remaining = try JSONDecoder().decode(Season.self, from: Data(#"{"contentId":"remaining","seasonNumber":1,"episodeCount":1}"#.utf8))
        ResponseCache.shared.removeItemMetadata(contentId: id)
        await model.reloadAfterCuration(contentId: id, fetchDetail: { _ in detail },
            fetchSeasons: { _ in SeasonsResponse(seasons: [remaining]) },
            fetchEpisodes: { _, number in
                XCTAssertNotEqual(number, 3, "A season that left the library has no episodes to read")
                return EpisodesResponse(episodes: [])
            })
        // The season stays selected without episodes. The season picker
        // returns a selection no list holds to a library season.
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertTrue(EpisodeGapRules.selectsUnavailableSeason(library: model.seasons, selected: model.selectedSeason))
        XCTAssertNil(model.episodesBySeason[3])
        XCTAssertTrue(model.episodes.isEmpty)
    }

    func testContinueWatchingCachedSeasonAndEpisodesPaintWithoutAwaitingNetwork() throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        ResponseCache.shared.set(detail, for: CacheKey.itemDetail(detail.contentId))
        ResponseCache.shared.set(seasons, for: CacheKey.itemSeasons(detail.contentId))
        ResponseCache.shared.set(episodes, for: CacheKey.itemEpisodes(seriesId: detail.contentId, seasonNumber: 3))
        let model = ItemDetailViewModel()
        model.initialResumeSeasonNumber = 3
        model.hydrateFromCache(contentId: detail.contentId)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertEqual(model.episodes.map(\.episodeNumber), [1, 2])
        XCTAssertEqual(model.episodesBySeason[3], model.episodes)
        XCTAssertFalse(model.isLoadingEpisodes)

        let posterModel = ItemDetailViewModel()
        posterModel.hydrateFromCache(contentId: detail.contentId)
        // Ordinary poster entry now hydrates the same cached hierarchy using
        // its normal initial-season policy, instead of painting an empty rail.
        XCTAssertEqual(posterModel.selectedSeason?.seasonNumber, 3)
        XCTAssertEqual(posterModel.episodes.map(\.episodeNumber), [1, 2])
        XCTAssertFalse(posterModel.isLoadingSeriesHierarchy)
    }

    func testContinueWatchingRequestsBothResourcesBeforeEitherResponseReturns() async throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        let seasonStarted = expectation(description: "Seasons dispatched")
        let episodesStarted = expectation(description: "Episodes dispatched")
        let gate = ContinueWatchingResponseGate()
        let model = ItemDetailViewModel()
        let load = Task {
            await model.loadContinueWatchingStructure(
                contentId: detail.contentId, seasonNumber: 3,
                fetchSeasons: { _ in
                    seasonStarted.fulfill()
                    await gate.wait()
                    return seasons
                },
                fetchEpisodes: { _, number in
                    XCTAssertEqual(number, 3)
                    episodesStarted.fulfill()
                    await gate.wait()
                    return episodes
                }
            )
        }
        await fulfillment(of: [seasonStarted, episodesStarted], timeout: 2)
        await gate.open()
        _ = await load.value
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertEqual(model.episodes.map(\.episodeNumber), [1, 2])
    }

    func testContinueWatchingRefreshDoesNotRebuildUnchangedScrollContent() async throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        let model = ItemDetailViewModel()
        model.seasons = seasons.seasons
        model.selectedSeason = seasons.seasons[0]
        model.episodes = episodes.episodes.sorted { $0.episodeNumber < $1.episodeNumber }
        model.episodesBySeason[3] = model.episodes
        let changed = expectation(description: "Unchanged scroll content must not be republished")
        changed.isInverted = true
        withObservationTracking {
            _ = model.seasons
            _ = model.selectedSeason
            _ = model.episodes
            _ = model.episodesBySeason
            _ = model.isLoadingEpisodes
        } onChange: {
            changed.fulfill()
        }
        await model.loadContinueWatchingStructure(
            contentId: detail.contentId, seasonNumber: 3,
            fetchSeasons: { _ in seasons }, fetchEpisodes: { _, _ in episodes }
        )
        await fulfillment(of: [changed], timeout: 0.05)
        XCTAssertFalse(model.isLoadingEpisodes)
    }

    func testContinueWatchingHierarchySuccessDoesNotConsumePendingCatalogIntent() async throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        let model = ItemDetailViewModel()
        model.initialResumeSeasonNumber = 3
        let loaded = await model.loadContinueWatchingStructure(
            contentId: detail.contentId, seasonNumber: model.initialResumeSeasonNumber,
            fetchSeasons: { _ in seasons }, fetchEpisodes: { _, _ in episodes }
        )
        XCTAssertTrue(loaded)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertEqual(model.initialResumeSeasonNumber, 3,
                       "Hierarchy success alone must not consume the intent while catalog can still fail")
        XCTAssertNil(model.detail, "This response arrived before a successful catalog load")
    }

    func testContinueWatchingHierarchyFailuresRetainTheRequestedSeasonForRetry() async throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        for failedResource in ["seasons", "episodes", "both"] {
            let model = ItemDetailViewModel()
            model.initialResumeSeasonNumber = 3
            let loaded = await model.loadContinueWatchingStructure(
                contentId: detail.contentId, seasonNumber: model.initialResumeSeasonNumber,
                fetchSeasons: { _ in
                    if failedResource != "episodes" { throw URLError(.notConnectedToInternet) }
                    return seasons
                },
                fetchEpisodes: { _, _ in
                    if failedResource != "seasons" { throw URLError(.notConnectedToInternet) }
                    return episodes
                }
            )
            XCTAssertFalse(loaded)
            XCTAssertEqual(model.initialResumeSeasonNumber, 3)
            let retried = await model.loadContinueWatchingStructure(
                contentId: detail.contentId, seasonNumber: model.initialResumeSeasonNumber,
                fetchSeasons: { _ in seasons }, fetchEpisodes: { _, _ in episodes }
            )
            XCTAssertTrue(retried)
            XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
            XCTAssertEqual(model.episodes.map(\.episodeNumber), [1, 2])
        }
    }

    func testContinueWatchingEntryCannotOverwriteASeasonTapWhileRequestsArePending() async throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        let started = expectation(description: "Entry request started")
        let gate = ContinueWatchingResponseGate()
        let model = ItemDetailViewModel()
        model.initialResumeSeasonNumber = 3
        // A cached manually selected page uses the existing instant tap path.
        let manualSeason = try JSONDecoder().decode(Season.self, from: Data(
            #"{"contentId":"manual-season","seasonNumber":1,"episodeCount":0}"#.utf8
        ))
        model.episodesBySeason[1] = []
        let load = Task {
            await model.loadContinueWatchingStructure(
                contentId: detail.contentId, seasonNumber: 3,
                fetchSeasons: { _ in
                    started.fulfill()
                    await gate.wait()
                    return seasons
                }, fetchEpisodes: { _, _ in episodes }
            )
        }
        await fulfillment(of: [started], timeout: 2)
        await model.selectSeason(manualSeason)
        await gate.open()
        _ = await load.value
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 1)
        XCTAssertTrue(model.episodes.isEmpty)
        XCTAssertNil(model.initialResumeSeasonNumber)
    }

    func testContinueWatchingFailedRefreshKeepsTheCachedPageAndCancellationPublishesNothing() async throws {
        let (detail, seasons, episodes) = try resumeLoadFixture()
        defer { clearResumeLoadFixture() }
        let model = ItemDetailViewModel()
        model.seasons = seasons.seasons
        model.selectedSeason = seasons.seasons[0]
        model.episodes = episodes.episodes
        await model.loadContinueWatchingStructure(
            contentId: detail.contentId, seasonNumber: 3,
            fetchSeasons: { _ in throw URLError(.notConnectedToInternet) },
            fetchEpisodes: { _, _ in throw URLError(.notConnectedToInternet) }
        )
        XCTAssertEqual(model.episodes, episodes.episodes)
        XCTAssertEqual(model.selectedSeason?.seasonNumber, 3)
        XCTAssertFalse(model.isLoadingEpisodes)

        let started = expectation(description: "Cancellable request started")
        let gate = ContinueWatchingResponseGate()
        let cancelledModel = ItemDetailViewModel()
        cancelledModel.initialResumeSeasonNumber = 3
        let load = Task {
            await cancelledModel.loadContinueWatchingStructure(
                contentId: detail.contentId, seasonNumber: 3,
                fetchSeasons: { _ in
                    started.fulfill()
                    await gate.wait()
                    return seasons
                }, fetchEpisodes: { _, _ in episodes }
            )
        }
        await fulfillment(of: [started], timeout: 2)
        load.cancel()
        await gate.open()
        _ = await load.value
        XCTAssertTrue(cancelledModel.seasons.isEmpty)
        XCTAssertTrue(cancelledModel.episodes.isEmpty)
        XCTAssertNil(cancelledModel.selectedSeason)
        XCTAssertEqual(cancelledModel.initialResumeSeasonNumber, 3,
                       "Cancellation must not consume the pending resume entry")
    }

    func testRotationLockCapturesTheExactScreenOrientation() {
        for orientation: UIInterfaceOrientationMask in [.portrait, .landscapeLeft, .landscapeRight] {
            var state = PlayerRotationState()
            state.activate()
            state.toggleLock(at: orientation)
            XCTAssertTrue(state.isLocked)
            XCTAssertEqual(PlayerOrientationCoordinator.orientationMask(
                isPlayerActive: state.isPlayerActive, lockedOrientation: state.lockedOrientation, browsingOrientations: .portrait
            ), orientation)
            XCTAssertEqual(PlayerOrientationCoordinator.geometryMask(
                isPlayerActive: state.isPlayerActive, preferredOrientation: .allButUpsideDown,
                lockedOrientation: state.lockedOrientation, browsingOrientations: .portrait
            ), orientation)
        }
    }

    func testManualRotationWorksWhileLockedAndKeepsTheNewOrientationLocked() {
        var state = PlayerRotationState()
        state.activate()
        state.toggleLock(at: .portrait)
        for target: UIInterfaceOrientationMask in [.landscapeRight, .portrait, .landscapeLeft, .portrait] {
            state.manuallyRotate(to: target)
            XCTAssertTrue(state.isLocked)
            XCTAssertEqual(PlayerOrientationCoordinator.geometryMask(
                isPlayerActive: state.isPlayerActive, preferredOrientation: target,
                lockedOrientation: state.lockedOrientation, browsingOrientations: .portrait
            ), target)
        }
    }

    func testUnlockingRestoresPhoneRotationAndClosingClearsTheSessionLock() {
        var state = PlayerRotationState()
        state.activate()
        state.toggleLock(at: .landscapeRight)
        state.toggleLock(at: .landscapeRight)
        XCTAssertFalse(state.isLocked)
        XCTAssertEqual(PlayerOrientationCoordinator.orientationMask(
            isPlayerActive: state.isPlayerActive, lockedOrientation: state.lockedOrientation, browsingOrientations: .portrait
        ), .allButUpsideDown)
        state.toggleLock(at: .landscapeLeft)
        state.deactivate()
        XCTAssertFalse(state.isLocked)
        XCTAssertEqual(PlayerOrientationCoordinator.orientationMask(
            isPlayerActive: state.isPlayerActive, lockedOrientation: state.lockedOrientation,
            browsingOrientations: .portrait
        ), .portrait)
        state.activate()
        XCTAssertFalse(state.isLocked)
    }

    func testPersistedLandscapeLockOpensTheSessionLockedAndMapsBackToTheRemoteMode() {
        var state = PlayerRotationState()
        state.activate(lockedOrientation: .landscapeRight)
        XCTAssertTrue(state.isLocked)
        XCTAssertEqual(state.persistedOrientationMode, .landscapeLocked)
        state.toggleLock(at: .landscapeRight)
        XCTAssertEqual(state.persistedOrientationMode, .rotateFreely)
        // A portrait lock has no remote representation; leave the stored mode alone.
        state.toggleLock(at: .portrait)
        XCTAssertNil(state.persistedOrientationMode)
        state.manuallyRotate(to: .landscapeLeft)
        XCTAssertEqual(state.persistedOrientationMode, .landscapeLocked)
    }

    func testCoveringPlayerRestoresBrowsingOrientationAndRetainsItsRotationLock() {
        for lock: UIInterfaceOrientationMask? in [nil, .portrait, .landscapeLeft, .landscapeRight] {
            var state = PlayerRotationState()
            state.activate(lockedOrientation: lock)
            state.setPlayerCovered(true)
            XCTAssertEqual(PlayerOrientationCoordinator.geometryMask(
                isPlayerActive: state.isPlayerActive, preferredOrientation: .landscape,
                lockedOrientation: state.lockedOrientation, browsingOrientations: .portrait
            ), .portrait, "A room panel must restore portrait even with a queued landscape request.")
            XCTAssertEqual(state.lockedOrientation, lock)
            state.setPlayerCovered(false)
            XCTAssertEqual(PlayerOrientationCoordinator.orientationMask(
                isPlayerActive: state.isPlayerActive, lockedOrientation: state.lockedOrientation, browsingOrientations: .portrait
            ), lock ?? .allButUpsideDown)
        }
    }

    func testDismissingRoomPanelAfterPlayerClosesCannotReactivateItsOrientation() {
        var state = PlayerRotationState()
        state.activate(lockedOrientation: .landscapeRight)
        state.setPlayerCovered(true)
        state.deactivate()
        state.setPlayerCovered(false)
        XCTAssertFalse(state.isPlayerActive)
        XCTAssertNil(state.lockedOrientation)
        XCTAssertEqual(PlayerOrientationCoordinator.orientationMask(
            isPlayerActive: state.isPlayerActive, browsingOrientations: .portrait
        ), .portrait)
    }

    func testBrowsingStaysPortraitOnPhoneAndRotatesOnPad() {
        XCTAssertEqual(PlayerOrientationCoordinator.browsingOrientations(isPad: false, hasHinge: false), .portrait)
        XCTAssertEqual(PlayerOrientationCoordinator.browsingOrientations(isPad: true, hasHinge: false), .allButUpsideDown)
        XCTAssertEqual(PlayerOrientationCoordinator.geometryMask(
            isPlayerActive: false, preferredOrientation: .landscape, browsingOrientations: .allButUpsideDown
        ), .landscape)
    }

    func testManualRotationDoesNotImplicitlyEnableTheLock() {
        var state = PlayerRotationState()
        state.activate()
        state.manuallyRotate(to: .landscapeRight)
        state.manuallyRotate(to: .portrait)
        XCTAssertFalse(state.isLocked)
        state.deactivate()
        state.toggleLock(at: .landscapeRight)
        state.manuallyRotate(to: .landscapeLeft)
        XCTAssertFalse(state.isLocked)
    }

    func testRotationPillFollowsTheActualInterfaceOrientation() {
        XCTAssertEqual(PlayerScreenOrientation(interfaceOrientation: .portrait)?.toggled, .landscape)
        XCTAssertEqual(PlayerScreenOrientation(interfaceOrientation: .landscapeLeft)?.toggled, .portrait)
        XCTAssertEqual(PlayerScreenOrientation(interfaceOrientation: .landscapeRight)?.toggled, .portrait)
        XCTAssertNil(PlayerScreenOrientation(interfaceOrientation: .unknown))
    }

    func testManualRotationRequestsDoNotLockSubsequentPhoneRotation() {
        for orientation in [PlayerScreenOrientation.portrait, .landscape] {
            XCTAssertEqual(PlayerOrientationCoordinator.geometryMask(
                isPlayerActive: true, preferredOrientation: orientation.mask, browsingOrientations: .portrait
            ), orientation.mask)
            XCTAssertEqual(PlayerOrientationCoordinator.orientationMask(isPlayerActive: true, browsingOrientations: .portrait), .allButUpsideDown)
        }
    }

    func testAQueuedVideoRotationCannotUnlockBrowsingPages() {
        for mask: UIInterfaceOrientationMask in [.portrait, .landscape, .landscapeLeft, .landscapeRight, .all] {
            XCTAssertEqual(PlayerOrientationCoordinator.geometryMask(
                isPlayerActive: false, preferredOrientation: mask, browsingOrientations: .portrait
            ), .portrait)
        }
    }

    func testVideoAllowsPortraitAndBothLandscapeDirections() {
        let playback = PlayerOrientationCoordinator.orientationMask(isPlayerActive: true, browsingOrientations: .portrait)
        XCTAssertTrue(playback.contains(.portrait))
        XCTAssertTrue(playback.contains(.landscapeLeft))
        XCTAssertTrue(playback.contains(.landscapeRight))
        XCTAssertFalse(playback.contains(.portraitUpsideDown))
    }

    func testLeavingVideoRestoresPortraitEvenWhenTheDeviceStaysLandscape() {
        let browsing = PlayerOrientationCoordinator.orientationMask(
            isPlayerActive: false, browsingOrientations: .portrait
        )
        XCTAssertEqual(browsing, .portrait)
        XCTAssertFalse(browsing.contains(.landscapeLeft))
        XCTAssertFalse(browsing.contains(.landscapeRight))
    }

    func testPlayerFromDetailHasOneOwnerAndReturnsToTheSameNestedPage() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "series")
        router.navigate(to: .personDetail(personId: "42"))
        router.presentItemDetail(contentId: "movie")
        let detail = try XCTUnwrap(router.presentedItemDetail)
        router.presentPlayer(contentId: "movie")
        let player = try XCTUnwrap(router.presentedPlayer)

        XCTAssertNil(router.playerPresentation(forDetailID: nil))
        XCTAssertEqual(router.playerPresentation(forDetailID: detail.id)?.id, player.id)
        XCTAssertNil(router.playerPresentation(forDetailID: UUID()))
        router.dismissPlayerPresentation(id: player.id)
        XCTAssertNil(router.presentedPlayer)
        XCTAssertEqual(router.presentedItemDetail?.id, detail.id)
        XCTAssertEqual(router.presentedItemDetail?.contentId, "series")
        XCTAssertEqual(router.itemDetailPath.count, 2)
    }

    func testRootPlayerDoesNotCreateOrDismissAnUnrelatedDetail() throws {
        let router = AppRouter()
        router.presentPlayer(contentId: "movie")
        let player = try XCTUnwrap(router.playerPresentation(forDetailID: nil))
        XCTAssertNil(player.detailPresentationID)
        router.dismissPlayerPresentation(id: player.id)
        XCTAssertNil(router.presentedItemDetail)
        XCTAssertTrue(router.itemDetailPath.isEmpty)
    }

    func testOfflinePlayerPreservesItsDetailOwner() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "movie")
        let detail = try XCTUnwrap(router.presentedItemDetail)
        router.presentOfflinePlayer(downloadId: "download", contentId: "movie")
        let player = try XCTUnwrap(router.presentedPlayer)
        XCTAssertEqual(player.detailPresentationID, detail.id)
        XCTAssertEqual(player.offlineDownloadId, "download")
        router.dismissPlayerPresentation(id: player.id)
        XCTAssertEqual(router.presentedItemDetail?.id, detail.id)
    }

    func testOutgoingPlayerCannotDismissANewerPresentation() throws {
        let router = AppRouter()
        router.presentPlayer(contentId: "first")
        let first = try XCTUnwrap(router.presentedPlayer)
        router.presentPlayer(contentId: "second")
        let second = try XCTUnwrap(router.presentedPlayer)
        router.dismissPlayerPresentation(id: first.id)
        XCTAssertEqual(router.presentedPlayer?.id, second.id)
    }

    func testReopenedPiPPayloadRetainsOwnerAndPlaybackChoices() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "series")
        router.presentPlayer(contentId: "episode", fileId: 7, audioTrackIndex: 2,
                             subtitleTrackIndex: 3, resumePosition: 120)
        let original = try XCTUnwrap(router.presentedPlayer)
        let reopened = original.reopened()
        XCTAssertNotEqual(reopened.id, original.id)
        XCTAssertEqual(reopened.detailPresentationID, original.detailPresentationID)
        XCTAssertEqual(reopened.contentId, original.contentId)
        XCTAssertEqual(reopened.fileId, original.fileId)
        XCTAssertEqual(reopened.audioTrackIndex, original.audioTrackIndex)
        XCTAssertEqual(reopened.subtitleTrackIndex, original.subtitleTrackIndex)
        XCTAssertEqual(reopened.resumePosition, original.resumePosition)
    }

    func testDetailRemembersTheCardThatOpenedItAndPushedPagesDoNotReplaceIt() throws {
        let router = AppRouter()
        let card = UUID()
        router.presentItemDetail(contentId: "series", zoomSourceID: card)
        router.presentItemDetail(contentId: "episode", zoomSourceID: UUID())
        XCTAssertEqual(router.presentedItemDetail?.zoomSourceID, card)
        XCTAssertEqual(router.itemDetailPath.count, 1)
    }

    func testBackFromAPersonPopsOnePageAndKeepsTheDetailOpen() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "series")
        let detail = try XCTUnwrap(router.presentedItemDetail)
        router.presentItemDetail(contentId: "episode")
        router.navigate(to: .personDetail(personId: "42"))
        router.goBackInItemDetail()
        XCTAssertEqual(router.itemDetailPath.count, 1)
        XCTAssertEqual(router.presentedItemDetail?.id, detail.id)
        router.goBackInItemDetail()
        router.goBackInItemDetail()
        XCTAssertTrue(router.itemDetailPath.isEmpty)
        XCTAssertEqual(router.presentedItemDetail?.id, detail.id)
    }

    func testLateSheetDismissCallbackCannotClearAnOpenDetailOrItsPlayer() throws {
        let router = AppRouter()
        router.presentItemDetail(contentId: "series")
        router.navigate(to: .personDetail(personId: "42"))
        router.presentPlayer(contentId: "episode")
        let detail = router.presentedItemDetail
        let player = router.presentedPlayer
        router.itemDetailPresentationDidDismiss()
        XCTAssertEqual(router.presentedItemDetail, detail)
        XCTAssertEqual(router.presentedPlayer, player)
        XCTAssertEqual(router.itemDetailPath.count, 1)
    }

    func testDismissedSheetClearsOnlyItsNestedPath() {
        let router = AppRouter()
        router.presentItemDetail(contentId: "series")
        router.navigate(to: .personDetail(personId: "42"))
        router.presentedItemDetail = nil // SwiftUI's sheet binding clears first.
        router.itemDetailPresentationDidDismiss()
        XCTAssertTrue(router.itemDetailPath.isEmpty)
    }

    func testRemotePullDownIncludesBounceAtTheTop() {
        for offset in [-95.0, -60.0, -59.0] {
            XCTAssertTrue(DetailDismissalPolicy.isAtTop(offset: offset, topInset: 60))
        }
        XCTAssertFalse(DetailDismissalPolicy.isAtTop(offset: -58, topInset: 60))
        XCTAssertFalse(DetailDismissalPolicy.isAtTop(offset: 400, topInset: 60))
    }

    func testRemotePullDownLeavesOtherScrollGesturesAlone() {
        XCTAssertTrue(DetailDismissalPolicy.canBeginBack(isAtTop: true, velocity: .init(x: 10, y: 200)))
        XCTAssertFalse(DetailDismissalPolicy.canBeginBack(isAtTop: false, velocity: .init(x: 0, y: 500)))
        XCTAssertFalse(DetailDismissalPolicy.canBeginBack(isAtTop: true, velocity: .init(x: 500, y: 20)))
        XCTAssertFalse(DetailDismissalPolicy.canBeginBack(isAtTop: true, velocity: .init(x: 0, y: -500)))
    }

    #if os(iOS)
    /// Back is a swipe to the right, or to the left in right-to-left layouts.
    func testSwipeBackStartsOnlyOnAMostlySidewaysSwipeTowardBack() {
        XCTAssertTrue(DetailSwipeBackPolicy.canBegin(velocity: .init(x: 500, y: 100), direction: 1))
        XCTAssertTrue(DetailSwipeBackPolicy.canBegin(velocity: .init(x: -500, y: 100), direction: -1))
        XCTAssertFalse(DetailSwipeBackPolicy.canBegin(velocity: .init(x: -500, y: 0), direction: 1))
        XCTAssertFalse(DetailSwipeBackPolicy.canBegin(velocity: .init(x: 200, y: 400), direction: 1))
    }

    func testSwipeBackNeedsADistanceOrAFlickAndAllowsCancel() {
        XCTAssertTrue(DetailSwipeBackPolicy.shouldComplete(translation: 170, velocity: 0, width: 466))
        XCTAssertTrue(DetailSwipeBackPolicy.shouldComplete(translation: 45, velocity: 900, width: 466))
        XCTAssertFalse(DetailSwipeBackPolicy.shouldComplete(translation: 120, velocity: 100, width: 466))
        XCTAssertFalse(DetailSwipeBackPolicy.shouldComplete(translation: 20, velocity: 1200, width: 466))
    }

    func testCatalogCoverAcceptsPullDownWithoutCompetingWithNativeDismissalOrRefresh() {
        let id = UUID()
        let title = AppRouter.ItemDetailPresentation(contentId: "movie", zoomSourceID: id)
        let boxSet = AppRouter.ItemDetailPresentation(boxSet: .init(id: "set", libraryId: 7))
        let section = AppRouter.ItemDetailPresentation(section: .init(
            scope: .library(7), sectionId: "recent", title: "Recently Added"
        ))
        let request = AppRouter.ItemDetailPresentation(request: .init(mediaType: .movie, tmdbId: 603))
        let mode = DetailSwipeBackMode.detail(title, usesSystemZoom: false)
        XCTAssertEqual(mode, .catalog(sourceID: id))
        XCTAssertTrue(DetailSwipeBackMode.detail(boxSet, usesSystemZoom: false).allowsVerticalPull)
        XCTAssertEqual(DetailSwipeBackMode.detail(title, usesSystemZoom: true), .systemZoom)
        XCTAssertEqual(DetailSwipeBackMode.detail(section, usesSystemZoom: false), .sideways)
        XCTAssertEqual(DetailSwipeBackMode.detail(request, usesSystemZoom: false), .sideways)
        XCTAssertEqual(
            DetailSwipeBackPolicy.beginAxis(velocity: .init(x: 20, y: 400), direction: 1,
                                            allowsVerticalPull: mode.allowsVerticalPull),
            .vertical
        )
    }

    func testCatalogPullKeepsArtworkAndLowerTouchPointsUnderTheFinger() {
        let bounds = CGRect(x: 0, y: 0, width: 466, height: 678)
        let drag = CGPoint(x: 18, y: 90)
        for origin in [CGPoint(x: 80, y: 70), CGPoint(x: 320, y: 560)] {
            let transform = DetailSwipeBackPolicy.catalogTransform(
                translation: drag, origin: origin, bounds: bounds, progress: 0.3
            )
            let point = CGPoint(x: origin.x - bounds.midX, y: origin.y - bounds.midY)
            let moved = point.applying(transform)
            XCTAssertEqual(moved.x, point.x + drag.x, accuracy: 0.01)
            XCTAssertEqual(moved.y, point.y + drag.y, accuracy: 0.01)
            XCTAssertLessThan(transform.a, 1)
            XCTAssertEqual(transform.a, transform.d)
        }
    }

    func testLowPullNeedsLessTravelAndAnUpwardReversalCancels() {
        func finishes(from y: CGFloat, distance: CGFloat, speed: CGFloat = 0) -> Bool {
            DetailSwipeBackPolicy.shouldFinish(
                mode: .catalog(sourceID: nil), axis: .vertical, distance: distance, speed: speed,
                origin: CGPoint(x: 180, y: y), bounds: CGRect(x: 0, y: 0, width: 466, height: 678)
            )
        }
        XCTAssertTrue(finishes(from: 540, distance: 85))
        XCTAssertFalse(finishes(from: 610, distance: 35))
        XCTAssertFalse(finishes(from: 100, distance: 85))
        XCTAssertTrue(finishes(from: 100, distance: 205))
        XCTAssertFalse(finishes(from: 100, distance: 205, speed: -700))
    }

    func testFullScreenRemoteAcceptsSidewaysSwipeAndPullDownFromTheTop() {
        XCTAssertEqual(
            DetailSwipeBackPolicy.beginAxis(velocity: .init(x: 400, y: 40), direction: 1, allowsVerticalPull: true),
            .horizontal
        )
        XCTAssertEqual(
            DetailSwipeBackPolicy.beginAxis(velocity: .init(x: 20, y: 400), direction: 1, allowsVerticalPull: true),
            .vertical
        )
        XCTAssertNil(
            DetailSwipeBackPolicy.beginAxis(velocity: .init(x: 0, y: -400), direction: 1, allowsVerticalPull: true)
        )
        XCTAssertTrue(DetailSwipeBackPolicy.shouldCompleteVertical(translation: 165, velocity: 0, height: 951))
        XCTAssertTrue(DetailSwipeBackPolicy.shouldCompleteVertical(translation: 40, velocity: 900, height: 951))
        XCTAssertFalse(DetailSwipeBackPolicy.shouldCompleteVertical(translation: 90, velocity: 100, height: 951))
        XCTAssertFalse(DetailSwipeBackPolicy.shouldCompleteVertical(translation: 20, velocity: 1200, height: 951))
    }
    #endif
}
