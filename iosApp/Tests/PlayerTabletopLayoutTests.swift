#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// The iPhone Duo's open display in portrait is 669 x 951pt; half-folded, its
/// fold runs across the middle.
final class PlayerTabletopLayoutTests: XCTestCase {
    private let portrait = CGRect(x: 0, y: 0, width: 669, height: 951)
    private let fold = CGRect(x: 0, y: 470, width: 669, height: 11)

    func testFoldAcrossTheScreenSplitsVideoAboveControls() throws {
        let layout = try XCTUnwrap(PlayerTabletopLayout(bounds: portrait, fold: fold, isActive: true))
        XCTAssertEqual(layout.videoMaxY, fold.minY - PlayerTabletopLayout.foldClearance)
        XCTAssertEqual(layout.controlsMinY, fold.maxY + PlayerTabletopLayout.foldClearance)
    }

    /// A flexible display can report its crease with no height; the panes
    /// still stay clear of it.
    func testZeroHeightFoldKeepsClearance() throws {
        let crease = CGRect(x: 0, y: 475, width: 669, height: 0)
        let layout = try XCTUnwrap(PlayerTabletopLayout(bounds: portrait, fold: crease, isActive: true))
        XCTAssertLessThan(layout.videoMaxY, crease.minY)
        XCTAssertGreaterThan(layout.controlsMinY, crease.maxY)
    }

    /// Flat open, or held as a book with the fold down the middle, the player
    /// keeps its full-screen layout.
    func testFlatOrBookPostureKeepsFullScreen() {
        XCTAssertNil(PlayerTabletopLayout(bounds: portrait, fold: fold, isActive: false))
        let landscape = CGRect(x: 0, y: 0, width: 951, height: 669)
        let bookFold = CGRect(x: 470, y: 0, width: 11, height: 669)
        XCTAssertNil(PlayerTabletopLayout(bounds: landscape, fold: bookFold, isActive: true))
    }

    /// A fold near an edge, or one that only crosses part of the player,
    /// leaves no useful pane on one side.
    func testFoldWithoutRoomForBothPanesKeepsFullScreen() {
        let nearTop = CGRect(x: 0, y: 120, width: 669, height: 11)
        XCTAssertNil(PlayerTabletopLayout(bounds: portrait, fold: nearTop, isActive: true))
        let partial = CGRect(x: 200, y: 470, width: 469, height: 11)
        XCTAssertNil(PlayerTabletopLayout(bounds: portrait, fold: partial, isActive: true))
    }

    func testAudioFullPlayerLayoutModes() {
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 669, height: 951),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: true
            ),
            .tabletop
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 466, height: 678),
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular,
                hasStatusColumn: true,
                hasTabletop: false
            ),
            .foldedStatusColumn
        )
        // Open Duo landscape reports a trailing status column on iOS 27.2 as
        // well, yet must still pick the two-pane split player over folded mode.
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 951, height: 669),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: true,
                hasTabletop: false
            ),
            .splitLandscape
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 669, height: 951),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .portrait
        )
    }

    func testVideoPlayerInspectorDrawerSelection() {
        XCTAssertTrue(MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: CGSize(width: 951, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            isTabletop: false
        ))
        XCTAssertFalse(MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular,
            isTabletop: true
        ))
        XCTAssertFalse(MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: CGSize(width: 852, height: 393),
            horizontalSizeClass: .regular,
            verticalSizeClass: .compact,
            isTabletop: false
        ))
    }

    func testSearchMasterDetailSplitSelection() {
        // Open Duo landscape beside the open sidebar (~693 x 669) and collapsed (951 x 669).
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 693, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 951, height: 669),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        // Open Duo portrait (669 x 951) and folded cover screen (382 x 678) stay single-column.
        XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 669, height: 951),
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertFalse(SearchMasterDetailLayout.usesSplitLayout(
            containerSize: CGSize(width: 382, height: 678),
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
    }

    func testAudioInspectorTabFallbacksWhenChaptersDisappear() {
        XCTAssertEqual(
            AudioFullPlayerLayout.resolvedInspectorTab(.chapters, hasChapters: true),
            .chapters
        )
        let afterChaptersRemoved = AudioFullPlayerLayout.resolvedInspectorTab(.chapters, hasChapters: false)
        XCTAssertEqual(afterChaptersRemoved, .sleep)
        // Once persisted as `.sleep`, reloading chapters keeps the user on `.sleep`.
        XCTAssertEqual(
            AudioFullPlayerLayout.resolvedInspectorTab(afterChaptersRemoved, hasChapters: true),
            .sleep
        )
    }

    @MainActor
    func testTabletopControlsPinSurvivesTransportAndResumesOnUnpin() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.controlsTapGrace = .zero
        model.isPlaying = true
        model.autoHideDelay = .milliseconds(25)

        // Pin controls for tabletop playback: transport interactions must keep
        // `showControls` true instead of re-arming auto-hide.
        model.keepsControlsPinned = true
        model.pinControlsVisible()
        model.revealControls()
        model.toggleControls()
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(model.showControls)

        // Leaving tabletop clears the pin and restores normal auto-hide.
        model.keepsControlsPinned = false
        model.resumeAutoHide()
        let deadline = ContinuousClock.now + .seconds(3)
        while model.showControls, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.showControls)
    }

    func testSearchQuickPreviewMediaTypesSpoilersAndLocaleFormatting() throws {
        XCTAssertTrue(SearchMasterDetailLayout.isDirectlyPlayable("movie"))
        XCTAssertTrue(SearchMasterDetailLayout.isDirectlyPlayable(" movies "))
        XCTAssertTrue(SearchMasterDetailLayout.isDirectlyPlayable("episode"))
        XCTAssertTrue(SearchMasterDetailLayout.isDirectlyPlayable("Episodes"))
        XCTAssertFalse(SearchMasterDetailLayout.isDirectlyPlayable("series"))
        XCTAssertFalse(SearchMasterDetailLayout.isDirectlyPlayable("audiobook"))

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let unwatchedEpisode = try decoder.decode(BrowseItem.self, from: Data(
            """
            {
              "content_id": "ep-1",
              "type": "episodes",
              "title": "The Reveal",
              "year": 2026,
              "runtime": 102,
              "content_rating": "TV-MA",
              "rating_imdb": 8.4,
              "overview": "Plot twist spoiler.",
              "poster_url": "https://example.com/still.jpg",
              "poster_is_episode_still": true,
              "backdrop_url": "https://example.com/backdrop-still.jpg",
              "backdrop_is_episode_still": true,
              "series_poster_url": "https://example.com/series-poster.jpg",
              "series_backdrop_url": "https://example.com/series-backdrop.jpg"
            }
            """.utf8
        ))

        let strictSpoilers = EpisodeSpoilerSettings(hidesImages: true, hidesOverviews: true)
        let rowArt = SearchMasterDetailLayout.rowArtwork(for: unwatchedEpisode, spoilers: strictSpoilers)
        XCTAssertEqual(rowArt.url, "https://example.com/series-poster.jpg")
        XCTAssertFalse(rowArt.shouldBlur)

        let heroArt = SearchMasterDetailLayout.previewHeroArtwork(for: unwatchedEpisode, spoilers: strictSpoilers)
        XCTAssertEqual(heroArt.url, "https://example.com/series-backdrop.jpg")
        XCTAssertFalse(heroArt.shouldBlur)

        XCTAssertNil(SearchMasterDetailLayout.previewOverview(for: unwatchedEpisode, spoilers: strictSpoilers))
        XCTAssertEqual(
            SearchMasterDetailLayout.previewOverview(for: unwatchedEpisode, spoilers: .off),
            "Plot twist spoiler."
        )

        let safeHints = SearchMasterDetailLayout.playerArtworkHints(for: unwatchedEpisode, spoilers: strictSpoilers)
        XCTAssertEqual(safeHints.posterURL, "https://example.com/series-poster.jpg")
        XCTAssertEqual(safeHints.backdropURL, "https://example.com/series-backdrop.jpg")

        // Without parent series artwork, hidden episode stills fall back to blur and nil hints.
        var noSeriesArtEpisode = unwatchedEpisode
        noSeriesArtEpisode.seriesPosterUrl = nil
        noSeriesArtEpisode.seriesBackdropUrl = nil
        let blurredHero = SearchMasterDetailLayout.previewHeroArtwork(for: noSeriesArtEpisode, spoilers: strictSpoilers)
        XCTAssertTrue(blurredHero.shouldBlur)
        let nilHints = SearchMasterDetailLayout.playerArtworkHints(for: noSeriesArtEpisode, spoilers: strictSpoilers)
        XCTAssertNil(nilHints.posterURL)
        XCTAssertNil(nilHints.backdropURL)

        // Locale-aware formatting respects German decimal separator and duration units.
        let germanFacts = SearchMasterDetailLayout.formattedFacts(
            for: unwatchedEpisode,
            locale: Locale(identifier: "de_DE")
        )
        XCTAssertTrue(germanFacts.contains("8,4"), "Expected German decimal rating in '\(germanFacts)'")
        XCTAssertFalse(germanFacts.contains("8.4"), "Did not expect US decimal dot in '\(germanFacts)'")
    }

    func testSearchOfflineResumeReconcilesSearchAndLocalProgressTimestamps() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var item = try decoder.decode(BrowseItem.self, from: Data(
            """
            {
              "content_id": "movie-1",
              "type": "movie",
              "title": "Example Movie",
              "position_seconds": 900,
              "progress_updated_at": "2026-12-03T18:30:00.211273Z"
            }
            """.utf8
        ))

        let olderLocal = LocalProgressEntry(
            position: 420,
            duration: 5400,
            completed: false,
            updatedAt: try XCTUnwrap(Date("2026-12-03T18:00:00Z", strategy: .iso8601))
        )
        let newerLocal = LocalProgressEntry(
            position: 1200,
            duration: 5400,
            completed: false,
            updatedAt: try XCTUnwrap(Date("2026-12-03T19:00:00Z", strategy: .iso8601))
        )
        let sameTimestampLocal = LocalProgressEntry(
            position: 900,
            duration: 5400,
            completed: false,
            updatedAt: try XCTUnwrap(Date(
                "2026-12-03T18:30:00.211273Z",
                strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            ))
        )

        // Newer timestamped search progress beats older or absent local progress.
        XCTAssertEqual(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: olderLocal), 900)
        XCTAssertEqual(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: nil), 900)

        // Newer or equal local progress stays authoritative (nil defers to OfflinePlaybackBuilder).
        XCTAssertNil(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: newerLocal))
        XCTAssertNil(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: sameTimestampLocal))

        // Whole-second ISO-8601 timestamps also parse cleanly.
        item.progressUpdatedAt = "2026-12-03T19:30:00Z"
        XCTAssertEqual(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: newerLocal), 900)

        // Undated or invalid search progress never overrides local state.
        item.progressUpdatedAt = nil
        XCTAssertNil(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: olderLocal))
        XCTAssertNil(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: nil))

        item.progressUpdatedAt = "2026-12-03T20:00:00Z"
        item.positionSeconds = -5
        XCTAssertNil(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: olderLocal))
        item.positionSeconds = .nan
        XCTAssertNil(SearchMasterDetailLayout.offlineResumePosition(for: item, localProgress: olderLocal))
    }
}
#endif
