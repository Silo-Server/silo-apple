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
        // Tent Mode (cover display propped in landscape) takes the StandBy
        // nightstand stage even when a side status column is reported.
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 678, height: 466),
                horizontalSizeClass: .regular,
                verticalSizeClass: .compact,
                hasStatusColumn: true,
                hasTabletop: false
            ),
            .tentLandscape
        )
        // Open Duo landscape reports a trailing status column on iOS 27.2 as
        // well, yet must still pick the split landscape player over folded mode.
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
        // Open Duo portrait and iPad portrait use the Big-Art Stage + dock.
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 669, height: 951),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .expandedPortrait
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 834, height: 1194),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .expandedPortrait
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 1376, height: 1032),
                horizontalSizeClass: .regular,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .splitLandscape
        )
        // Standard iPhone and narrow iPad Split View keep compact portrait.
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 393, height: 852),
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .portrait
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.mode(
                size: CGSize(width: 375, height: 1024),
                horizontalSizeClass: .compact,
                verticalSizeClass: .regular,
                hasStatusColumn: false,
                hasTabletop: false
            ),
            .portrait
        )
    }

    @MainActor
    func testAudioTentLandscapeUnlockAndOrientationCoordinator() {
        // Cover screen propped open (partially open, no inner division fold) unlocks Tent landscape.
        XCTAssertTrue(AudioFullPlayerLayout.allowsTentLandscape(
            isPhoneIdiom: true,
            isHingePartiallyOpen: true,
            hasActiveDivisionFold: false,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        // Stays unlocked once rotated into Tent landscape (compact height).
        XCTAssertTrue(AudioFullPlayerLayout.allowsTentLandscape(
            isPhoneIdiom: true,
            isHingePartiallyOpen: true,
            hasActiveDivisionFold: false,
            horizontalSizeClass: .regular,
            verticalSizeClass: .compact
        ))
        // Flat Closed Duo stays portrait-locked.
        XCTAssertFalse(AudioFullPlayerLayout.allowsTentLandscape(
            isPhoneIdiom: true,
            isHingePartiallyOpen: false,
            hasActiveDivisionFold: false,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        // Inner unfolded bent posture (Laptop / Book) never triggers Tent unlock.
        XCTAssertFalse(AudioFullPlayerLayout.allowsTentLandscape(
            isPhoneIdiom: true,
            isHingePartiallyOpen: true,
            hasActiveDivisionFold: true,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertFalse(AudioFullPlayerLayout.allowsTentLandscape(
            isPhoneIdiom: false,
            isHingePartiallyOpen: true,
            hasActiveDivisionFold: false,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))

        // Coordinator unlocks landscape for Tent posture on iPhone, relocks when off,
        // and always gives an active video player priority.
        XCTAssertEqual(
            PlayerOrientationCoordinator.orientationMask(
                isPlayerActive: false,
                allowsTentLandscape: false,
                browsingOrientations: .portrait
            ),
            .portrait
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.orientationMask(
                isPlayerActive: false,
                allowsTentLandscape: true,
                browsingOrientations: .portrait
            ),
            .allButUpsideDown
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.geometryMask(
                isPlayerActive: false,
                preferredOrientation: .landscapeRight,
                allowsTentLandscape: true,
                browsingOrientations: .portrait
            ),
            .landscapeRight
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.orientationMask(
                isPlayerActive: true,
                lockedOrientation: .landscapeLeft,
                allowsTentLandscape: true,
                browsingOrientations: .portrait
            ),
            .landscapeLeft
        )

        // Exiting video while Tent Mode landscape is active preserves the propped
        // device orientation instead of snapping back to portrait; covering the
        // player on iPad preserves `.allButUpsideDown` without rotating to portrait.
        XCTAssertEqual(
            PlayerOrientationCoordinator.nonPlayerPreferredOrientation(
                allowsTentLandscape: true,
                deviceOrientation: .landscapeLeft,
                preferPortrait: true,
                browsingOrientations: .portrait
            ),
            .landscapeLeft
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.nonPlayerPreferredOrientation(
                allowsTentLandscape: false,
                deviceOrientation: .landscapeLeft,
                preferPortrait: true,
                browsingOrientations: .portrait
            ),
            .portrait
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.nonPlayerPreferredOrientation(
                allowsTentLandscape: false,
                deviceOrientation: .landscapeLeft,
                preferPortrait: false,
                browsingOrientations: .allButUpsideDown
            ),
            .allButUpsideDown
        )

        // Closing Tent through an unfolded state stores `false` without
        // requesting portrait; once folded to compact browsing while still
        // landscape, the follow-up disable call still requests portrait.
        XCTAssertEqual(
            PlayerOrientationCoordinator.tentLandscapeUpdateAction(
                wasAllowed: true,
                isAllowed: false,
                requestPortraitOnDisable: false,
                isPlayerActive: false,
                currentInterfaceOrientation: .landscapeLeft,
                browsingOrientations: .portrait
            ),
            .notifyControllersOnly
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.tentLandscapeUpdateAction(
                wasAllowed: false,
                isAllowed: false,
                requestPortraitOnDisable: true,
                isPlayerActive: false,
                currentInterfaceOrientation: .landscapeLeft,
                browsingOrientations: .portrait
            ),
            .requestOrientation(.portrait)
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.tentLandscapeUpdateAction(
                wasAllowed: false,
                isAllowed: false,
                requestPortraitOnDisable: true,
                isPlayerActive: false,
                currentInterfaceOrientation: .portrait,
                browsingOrientations: .portrait
            ),
            .none
        )
        XCTAssertEqual(
            PlayerOrientationCoordinator.tentLandscapeUpdateAction(
                wasAllowed: false,
                isAllowed: false,
                requestPortraitOnDisable: true,
                isPlayerActive: false,
                currentInterfaceOrientation: .landscapeLeft,
                browsingOrientations: .allButUpsideDown
            ),
            .none
        )
    }

    func testAudioPlayerPresentationCoversWindowAndLatchesAcrossTransitions() {
        // Standard iPhone stays a native pull-down sheet.
        XCTAssertFalse(AudioPlayerPresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: false,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        // Closed Duo, Open Duo, and iPad cover the full window.
        XCTAssertTrue(AudioPlayerPresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: true,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(AudioPlayerPresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: false,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ))
        XCTAssertTrue(AudioPlayerPresentation.coversWindow(
            isPhoneIdiom: false,
            presentsDetailFullWindow: false,
            hasStatusColumn: false,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ))
        // Latched presentation stays stable while visible even if traits fluctuate mid-fold.
        XCTAssertTrue(AudioPlayerPresentation.effectiveCoversWindow(
            isPresented: true,
            liveCoversWindow: false,
            latchedCoversWindow: true
        ))
        XCTAssertFalse(AudioPlayerPresentation.effectiveCoversWindow(
            isPresented: false,
            liveCoversWindow: false,
            latchedCoversWindow: true
        ))

        // Stale sheet callback from an earlier presentation cannot dismiss an active fullScreenCover.
        let staleToken = UUID()
        let activeToken = UUID()
        XCTAssertFalse(AudioPlayerPresentation.shouldDismiss(
            forCoversWindow: false,
            currentCoversWindow: true,
            capturedToken: staleToken,
            currentToken: activeToken,
            isTopmostHost: true
        ))
        XCTAssertFalse(AudioPlayerPresentation.shouldDismiss(
            forCoversWindow: true,
            currentCoversWindow: true,
            capturedToken: staleToken,
            currentToken: activeToken,
            isTopmostHost: true
        ))
        XCTAssertTrue(AudioPlayerPresentation.shouldDismiss(
            forCoversWindow: true,
            currentCoversWindow: true,
            capturedToken: activeToken,
            currentToken: activeToken,
            isTopmostHost: true
        ))
    }

    func testAudioBookSplitGeometryClearsVerticalFoldAndCapsIPadInspector() throws {
        // Book Mode on Open Duo Landscape (951 x 669) with vertical crease at x = 470..481.
        let bookSize = CGSize(width: 951, height: 669)
        let foldFrame = CGRect(x: 470, y: 0, width: 11, height: 669)
        let bookFold = try XCTUnwrap(ActiveFoldDivision(containerSize: bookSize, foldFrame: foldFrame, isActive: true))

        for showsInspector in [false, true] {
            let metrics = AudioBookSplitGeometry.resolve(
                containerSize: bookSize,
                activeVerticalFold: bookFold,
                showsInspector: showsInspector
            )
            let leadingMaxX = AudioBookSplitGeometry.horizontalMargin + metrics.leadingWidth
            let trailingMinX = leadingMaxX + metrics.gapWidth
            XCTAssertLessThanOrEqual(leadingMaxX, foldFrame.minX - ActiveFoldDivision.clearance)
            XCTAssertGreaterThanOrEqual(trailingMinX, foldFrame.maxX + ActiveFoldDivision.clearance)
            XCTAssertLessThanOrEqual(
                AudioBookSplitGeometry.horizontalMargin * 2 + metrics.leadingWidth + metrics.gapWidth + metrics.trailingWidth,
                bookSize.width
            )
        }

        // Open Duo landscape with a 64pt status column leaves 887pt safe width:
        // neither cinema nor inspector mode may overflow the available width.
        let duoSafeSize = CGSize(width: 887, height: 669)
        for showsInspector in [false, true] {
            let metrics = AudioBookSplitGeometry.resolve(
                containerSize: duoSafeSize,
                activeVerticalFold: nil,
                showsInspector: showsInspector
            )
            XCTAssertLessThanOrEqual(
                AudioBookSplitGeometry.horizontalMargin * 2 + metrics.leadingWidth + metrics.gapWidth + metrics.trailingWidth,
                duoSafeSize.width
            )
        }

        // 13" iPad Landscape caps the inspector width instead of expanding to half the display.
        let ipadMetrics = AudioBookSplitGeometry.resolve(
            containerSize: CGSize(width: 1376, height: 1032),
            activeVerticalFold: nil,
            showsInspector: true
        )
        XCTAssertLessThanOrEqual(ipadMetrics.trailingWidth, AudioBookSplitGeometry.inspectorMaxWidth)
        XCTAssertGreaterThan(ipadMetrics.leadingWidth, ipadMetrics.trailingWidth)
        XCTAssertGreaterThanOrEqual(ipadMetrics.cinemaCoverSide, 320)

        // Asymmetric vertical folds near either edge keep both panes and artwork
        // strictly clear of the hinge instead of clamping past fold clearance.
        let asymmetricSize = CGSize(width: 800, height: 600)
        for foldFrame in [
            CGRect(x: 212, y: 0, width: 11, height: 600),
            CGRect(x: 577, y: 0, width: 11, height: 600),
        ] {
            let fold = try XCTUnwrap(ActiveFoldDivision(containerSize: asymmetricSize, foldFrame: foldFrame, isActive: true))
            for showsInspector in [false, true] {
                let metrics = AudioBookSplitGeometry.resolve(
                    containerSize: asymmetricSize,
                    activeVerticalFold: fold,
                    showsInspector: showsInspector
                )
                let leadingMaxX = AudioBookSplitGeometry.horizontalMargin + metrics.leadingWidth
                let trailingMinX = leadingMaxX + metrics.gapWidth
                XCTAssertLessThanOrEqual(leadingMaxX, foldFrame.minX - ActiveFoldDivision.clearance)
                XCTAssertGreaterThanOrEqual(trailingMinX, foldFrame.maxX + ActiveFoldDivision.clearance)
                XCTAssertLessThanOrEqual(
                    AudioBookSplitGeometry.horizontalMargin * 2 + metrics.leadingWidth + metrics.gapWidth + metrics.trailingWidth,
                    asymmetricSize.width
                )
                XCTAssertLessThanOrEqual(metrics.cinemaCoverSide, metrics.leadingWidth)
                XCTAssertLessThanOrEqual(metrics.splitCoverSide, metrics.leadingWidth)

                let inspectorDensity = AudioTransportControls.density(
                    forPaneWidth: metrics.leadingWidth,
                    preferCompactBelow: 460
                )
                XCTAssertLessThanOrEqual(
                    AudioTransportControls.minimumWidth(for: inspectorDensity),
                    metrics.leadingWidth
                )
                let cinemaDensity = AudioTransportControls.density(
                    forPaneWidth: metrics.trailingWidth,
                    preferCompactBelow: AudioTransportControls.regularMinimumWidth
                )
                XCTAssertLessThanOrEqual(
                    AudioTransportControls.minimumWidth(for: cinemaDensity),
                    metrics.trailingWidth
                )
            }
        }
    }

    func testAudioTabletopDeckAndMiniPlayerAdaptiveRules() {
        XCTAssertEqual(
            AudioFullPlayerLayout.availableTabletopDeckTabs(hasChapters: true),
            [.playback, .chapters, .sleep, .speed]
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.availableTabletopDeckTabs(hasChapters: false),
            [.playback, .sleep, .speed]
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.resolvedTabletopDeckTab(.chapters, hasChapters: false),
            .playback
        )
        XCTAssertEqual(
            AudioFullPlayerLayout.resolvedTabletopDeckTab(.sleep, hasChapters: false),
            .sleep
        )

        XCTAssertTrue(AudioMiniPlayerLayout.showsExpandedControls(isRegularWidth: true, isInline: false))
        XCTAssertFalse(AudioMiniPlayerLayout.showsExpandedControls(isRegularWidth: true, isInline: true))
        XCTAssertFalse(AudioMiniPlayerLayout.showsExpandedControls(isRegularWidth: false, isInline: false))

        // Open Duo Landscape moves top bar actions into the native vertical side toolbar.
        XCTAssertTrue(AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: .splitLandscape,
            verticalToolbarEdge: .trailing,
            hasStatusColumn: true
        ))
        XCTAssertTrue(AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: .splitLandscape,
            verticalToolbarEdge: nil,
            hasStatusColumn: true
        ))
        // iPad Landscape (no vertical side bar or status column) keeps its top bar.
        XCTAssertFalse(AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: .splitLandscape,
            verticalToolbarEdge: nil,
            hasStatusColumn: false
        ))
        // Other Duo poses keep their own dedicated controls.
        XCTAssertFalse(AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: .foldedStatusColumn,
            verticalToolbarEdge: .trailing,
            hasStatusColumn: true
        ))
        XCTAssertFalse(AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: .expandedPortrait,
            verticalToolbarEdge: nil,
            hasStatusColumn: false
        ))
        XCTAssertFalse(AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: .tabletop,
            verticalToolbarEdge: nil,
            hasStatusColumn: false
        ))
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

    @MainActor
    func testAudioFullPlayerRapidFoldUnfoldAndRotationLayoutCompletesCleanly() async throws {
        let store = AudioPlaybackStore()
        let chaptersJSON = (0..<30).map { idx in
            "{\"index\":\(idx),\"title\":\"Chapter \(idx + 1)\",\"start_seconds\":\(idx * 600),\"end_seconds\":\((idx + 1) * 600)}"
        }.joined(separator: ",")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(OfflineManifest.self, from: Data("""
        {"download_id":"stress-1","content_id":"stress-book","type":"audiobook","title":"Long-Form Rotation Stress Test","quality":"original","media_file_id":"1",
         "chapters":[\(chaptersJSON)]}
        """.utf8))
        let record = DownloadRecord(
            id: "stress-1", contentId: "stress-book", episodeId: nil, batchId: nil, mediaFileId: "1",
            format: "original", serverStatus: "ready", localStatus: .completed, fileSize: 1, bytesDownloaded: 1,
            mediaFilename: "media.m4a", manifestFilename: "manifest.json", posterFilename: nil,
            backdropFilename: nil, logoFilename: nil, subtitleFilenames: [:], title: "Long-Form Rotation Stress Test",
            subtitle: "Test Author", type: "audiobook", seriesId: nil, posterThumbhash: nil,
            container: "mp4", stableIdentity: nil, registeredAt: Date(), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
        let context = try XCTUnwrap(AudiobookPlaybackContext(
            download: record, manifest: manifest, posterUrl: nil, resumePositionSeconds: 15_300
        ))
        store.player.installPreviewSession(context: context, currentTime: 15_300, isPlaying: true)

        let host = UIHostingController(
            rootView: AudioFullPlayerView()
                .environment(store)
                .modifier(DuoTentOrientationModifier())
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 466, height: 678))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let poses: [(CGSize, UIUserInterfaceSizeClass, UIUserInterfaceSizeClass, UIEdgeInsets)] = [
            (CGSize(width: 466, height: 678), .compact, .regular, UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 64)),
            (CGSize(width: 678, height: 466), .compact, .compact, .zero),
            (CGSize(width: 669, height: 951), .regular, .regular, .zero),
            (CGSize(width: 951, height: 669), .regular, .regular, UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 64)),
            (CGSize(width: 466, height: 678), .compact, .regular, UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 64)),
            (CGSize(width: 951, height: 669), .regular, .regular, UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 64)),
            (CGSize(width: 669, height: 951), .regular, .regular, .zero),
            (CGSize(width: 1194, height: 834), .regular, .regular, .zero),
        ]

        let start = ContinuousClock.now
        for (size, hClass, vClass, insets) in poses {
            host.traitOverrides.horizontalSizeClass = hClass
            host.traitOverrides.verticalSizeClass = vClass
            host.additionalSafeAreaInsets = insets
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            window.setNeedsLayout()
            window.layoutIfNeeded()
            await Task.yield()
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(5), "Rapid fold/unfold/rotation layout transitions must not stall AttributeGraph")
        XCTAssertEqual(store.player.currentChapterIndex, 25)
    }
}
#endif
