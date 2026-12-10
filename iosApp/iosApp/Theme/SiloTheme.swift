import SwiftUI

/// Central design token repository.
/// On tvOS, spacing/radius tokens are scaled up to match 10-foot viewing distance.
enum SiloTheme {

    // MARK: - Corner Radii

    #if os(tvOS)
    /// Standard card/poster corner radius (12pt on tvOS, larger so focus rings read well)
    static let cornerRadius: CGFloat = 12
    /// Smaller elements like episode thumbnail corners
    static let smallCornerRadius: CGFloat = 8
    /// Card container radius
    static let cardCornerRadius: CGFloat = 18
    #else
    /// Standard card/poster corner radius (8pt)
    static let cornerRadius: CGFloat = 8
    /// Smaller elements like episode thumbnail corners (6pt)
    static let smallCornerRadius: CGFloat = 6
    /// Card container radius (14pt)
    static let cardCornerRadius: CGFloat = 14
    #endif

    // MARK: - Top Bar

    /// Tap-target frame for chrome-free top-bar icon buttons (Search / Cast).
    /// The glyph stays small; the frame keeps a comfortable 44pt hit area and
    /// sets the rhythm for the evenly spaced top-right cluster.
    static let topBarIconHitSize: CGFloat = 44
    /// Gap between top-bar action items (cast / search / profile).
    static let topBarIconSpacing: CGFloat = 2

    #if os(macOS)
    // MARK: - Sidebar (macOS)

    /// Width range of the Mac sidebar column.
    static let macSidebarMinWidth: CGFloat = 240
    static let macSidebarIdealWidth: CGFloat = 260
    static let macSidebarMaxWidth: CGFloat = 280
    /// Width of the Silo logo pinned above the sidebar rows.
    static let macSidebarWordmarkWidth: CGFloat = 84
    /// Letter spacing of the sidebar's caps group headings.
    static let macSidebarHeadingTracking: CGFloat = 1.5
    /// Diameter of the profile avatar in the sidebar's bottom row.
    static let macSidebarAvatarSize: CGFloat = 32
    // MARK: - Featured hero (macOS)

    /// Share of the window's height Home's featured hero takes, within
    /// web's limits (`HERO_BANNER_SIZE`: 66vh, 380–760 px), so the next row
    /// stays in view.
    static let macHeroWindowFraction: CGFloat = 0.66
    static let macHeroMinHeight: CGFloat = 380
    static let macHeroMaxHeight: CGFloat = 760
    /// Largest a title's logo artwork is drawn in the hero.
    static let macHeroLogoWidth: CGFloat = 320
    static let macHeroLogoHeight: CGFloat = 110
    /// Outline around the selected item in a row of chips.
    static let macHeroSelectionRingWidth: CGFloat = 2
    /// The hero's title when it is drawn as text.
    static let macHeroTitleSize: CGFloat = 56
    /// Widest the hero's title, metadata and synopsis column may grow.
    static let macHeroTextWidth: CGFloat = 768
    /// Widest the hero's synopsis may grow.
    static let macHeroOverviewWidth: CGFloat = 672
    static let macHeroOverviewBottomPadding: CGFloat = 28
    /// Space under the hero's buttons.
    static let macHeroContentBottomPadding: CGFloat = 64
    /// Distance of the slideshow counter from the hero's trailing and
    /// bottom edges.
    static let macHeroIndicatorInset: CGFloat = 48
    static let macHeroIndicatorBottomInset: CGFloat = 32
    static let macHeroProgressRailWidth: CGFloat = 144
    static let macHeroPauseButtonSize: CGFloat = 28
    static let macHeroArrowSize: CGFloat = 36
    /// Seconds a featured title stays up before the hero advances.
    static let macHeroAdvanceSeconds: Double = 8
    /// Seconds one title's backdrop takes to cross-fade into the next.
    static let macHeroCrossFadeSeconds: Double = 1

    /// The featured hero's height in a window `windowHeight` tall.
    static func macHeroHeight(forWindowHeight windowHeight: CGFloat) -> CGFloat {
        min(macHeroMaxHeight, max(macHeroMinHeight, windowHeight * macHeroWindowFraction))
    }

    // MARK: - Detail page (macOS)

    /// Width of the poster beside a detail page's title and facts.
    static let macDetailPosterWidth: CGFloat = 230
    /// Widest the detail page's title, facts and synopsis column may grow.
    static let macDetailTextWidth: CGFloat = 620
    /// Space above the detail header's poster, clearing the window's title bar.
    static let macDetailTopInset: CGFloat = 72
    /// Where a detail page's details column would like to start, as a
    /// fraction of the page's height, when the title has a backdrop. The
    /// poster stays at `macDetailTopInset`.
    static let macDetailColumnTopFraction: CGFloat = 0.2
    /// The lowest the details column starts, for very tall windows.
    static let macDetailColumnMaxTop: CGFloat = 240
    /// Room the details column leaves below the header on the first screen:
    /// a series' season posters, its episode heading, and the top of the
    /// episode row.
    static let macDetailBelowHeaderReserve: CGFloat = 370
    /// How much slower than the page the detail backdrop scrolls away.
    static let macDetailBackdropParallax: CGFloat = 0.3
    /// Width of a season's poster card on a series detail page.
    static let macSeasonCardWidth: CGFloat = 130
    /// Dimming of the seasons that are not selected.
    static let macSeasonUnselectedOpacity: Double = 0.75

    /// Widest a settings page's column grows in a Mac window.
    static let macSettingsColumnWidth: CGFloat = 860
    /// Size of the monochrome switch on the Mac's settings pages.
    static let macSettingsSwitchSize = CGSize(width: 34, height: 18)

    /// Height of the soft fade below the scrolling header strip.
    static let macPageChromeFadeLength: CGFloat = 32
    #endif

    // MARK: - Spacing

    #if os(tvOS)
    /// Base spacing unit — scaled up for TV
    static let spacing: CGFloat = 24
    /// Standard content padding
    static let padding: CGFloat = 48
    /// Compact padding
    static let smallPadding: CGFloat = 16
    /// Large section spacing
    static let largePadding: CGFloat = 60
    /// Screen safe-area padding — tvOS always wants overscan
    static let safePadding: CGFloat = 80
    #else
    /// Base spacing unit (12pt)
    static let spacing: CGFloat = 12
    /// Standard content padding (16pt)
    static let padding: CGFloat = 16
    /// Compact padding (8pt)
    static let smallPadding: CGFloat = 8
    /// Large section spacing (24pt)
    static let largePadding: CGFloat = 24
    /// No extra overscan padding on iOS
    static let safePadding: CGFloat = 16
    #endif

    // MARK: - Media Card Dimensions

    #if os(tvOS)
    /// Poster card width in a media row
    static let posterCardWidth: CGFloat = 260
    /// Poster card height matching aspect ratio
    static let posterCardHeight: CGFloat = 390
    /// Episode/thumbnail card width
    static let thumbnailCardWidth: CGFloat = 360
    /// Episode/thumbnail card height
    static let thumbnailCardHeight: CGFloat = 200
    #elseif os(macOS)
    // Desktop cards sit between the phone and TV sizes: a phone-sized card
    // reads as a thumbnail in a Mac window. The poster is a true 2:3, so the
    // artwork is not cropped at the sides.
    static let posterCardWidth: CGFloat = 185
    static let posterCardHeight: CGFloat = 278
    static let thumbnailCardWidth: CGFloat = 260
    static let thumbnailCardHeight: CGFloat = 146
    #else
    // A true 2:3 at Home's poster size, so rows, grids, and collections all
    // show the whole poster at one shape. Grids shrink cards to fit three
    // columns on compact phones while keeping the shape.
    static let posterCardWidth: CGFloat = 140
    static let posterCardHeight: CGFloat = 210
    static let thumbnailCardWidth: CGFloat = 160
    static let thumbnailCardHeight: CGFloat = 90
    #endif

    // MARK: - Animation Durations

    /// Fast — focus state changes, hover effects (120ms)
    static let fastDuration: Double = 0.12

    /// Normal — tab transitions, chip selection (200ms)
    static let normalDuration: Double = 0.20

    /// Slow — image crossfades, content reveals (300ms)
    static let slowDuration: Double = 0.30

    /// Standard spring animation
    static let springAnimation = Animation.spring(response: 0.35, dampingFraction: 0.85)

    #if os(tvOS)
    // MARK: - Skyline chrome metrics (tvOS)

    /// Skyline navigation chrome tokens (design guide §4–§5). Values are
    /// mockup pixels at 1920×1080, which render 1:1 as points on tvOS.
    enum Skyline {
        /// Root horizontal inset for chrome and content — `safeArea.x`.
        static let safeAreaX: CGFloat = 88
        /// Top bar offset from the screen's top edge — `safeArea.top`.
        static let barTopInset: CGFloat = 56
        /// Top bar row height.
        static let barHeight: CGFloat = 64
        /// Gap between tab capsules in the bar's center cluster.
        static let tabSpacing: CGFloat = 8
        static let tabLabelSize: CGFloat = 26
        static let tabPaddingHorizontal: CGFloat = 29
        static let tabPaddingVertical: CGFloat = 12
        /// Square hit target of the search button and the profile avatar.
        static let barIconSize: CGFloat = 58
        /// Width of the logo asset in the top bar. The asset is ~1.9:1, so
        /// this renders about 50pt tall inside the 64pt bar row.
        static let wordmarkWidth: CGFloat = 96
        /// Bar opacity while focus is down in the content zone (§5.1).
        static let barDimmedOpacity: Double = 0.7

        /// Upward drift of incoming sub-pill content on a pill switch
        /// (§4.2: "200 ms crossfade + 12 px upward drift of incoming
        /// content"). Paired with the shared 200 ms `normalDuration`.
        static let pillDriftY: CGFloat = 12

        /// A–Z alphabet rail letter size when expanded (§6.4: "mono 15").
        /// Rendered monospaced; the collapsed edge peek uses a smaller frame.
        static let alphabetRailLetterSize: CGFloat = 15

        /// Top inset for library-tab content that has no hero of its own
        /// (grids, chip clouds): clears the bar and the pill row.
        static let libraryContentTopInset: CGFloat = 216

        /// Anchored dropdown panel (§5.3/§5.8).
        static let dropdownWidth: CGFloat = 460
        static let dropdownCornerRadius: CGFloat = 22
        static let dropdownPadding: CGFloat = 14
        static let dropdownRowTextSize: CGFloat = 22
        static let dropdownHeaderSize: CGFloat = 14
        /// Panel top offset — anchored just under the bar.
        static let dropdownTopInset: CGFloat = 132

        // MARK: Cascading library selector (§5.3)

        /// Focus-dwell before a library tab (or the profile avatar) opens
        /// its anchored panel. Sweeping across the bar never opens it;
        /// resting this long does. Tuned per Open-Q5/Q7 on device.
        static let cascadeDwellMilliseconds: UInt64 = 120
        /// Cascade open scale-up start (§4.2: 0.96 → 1.0).
        static let cascadeOpenScale: CGFloat = 0.96
        /// Cascade panel scale/fade duration (§4.2, 180 ms).
        static let cascadeOpenDuration: Double = 0.18
        /// Top-menu panels settle quickly after the focus dwell.
        static let topMenuPanelOpenDuration: Double = 0.12
        /// Scrim fade duration behind the cascade (§4.2, 150 ms).
        static let cascadeScrimDuration: Double = 0.15

        /// Level-1 library row metrics (§5.3).
        static let cascadeRowTextSize: CGFloat = 22
        static let cascadeRowPaddingHorizontal: CGFloat = 18
        static let cascadeRowPaddingVertical: CGFloat = 16
        static let cascadeRowCornerRadius: CGFloat = 14
        static let cascadeRowIconSize: CGFloat = 30
        /// Library rows visible before the level-1 list scrolls internally.
        static let cascadeMaxVisibleRows = 6

        /// Sections flyout (§5.3, level 2).
        static let flyoutWidth: CGFloat = 300
        static let flyoutCornerRadius: CGFloat = 18
        static let flyoutPadding: CGFloat = 10
        /// Gap between the level-1 panel's right edge and the flyout.
        static let flyoutGap: CGFloat = 18
        static let flyoutRowTextSize: CGFloat = 20
        static let flyoutRowPaddingHorizontal: CGFloat = 16
        static let flyoutRowPaddingVertical: CGFloat = 13
        static let flyoutRowCornerRadius: CGFloat = 12
        static let flyoutHeaderSize: CGFloat = 13
        static let flyoutOpenDuration: Double = 0.16
        /// Rest debounce before the flyout follows focus to a new library
        /// row (§5.3) — rolling the list never thrashes the flyout.
        static let flyoutFollowDebounceMilliseconds: UInt64 = 150

        // MARK: Focus marquee (§5.4/§5.5)

        /// Shared vertical placement for the foreground marquee and row band
        /// on every Skyline landing. Keeping this in the shared feed prevents
        /// title logos from rising into the app-level top menu while Home and
        /// every library Recommended landing retain identical geometry.
        static let landingContentVerticalOffset: CGFloat = 56

        /// Marquee block bottom inset — Home scale. On a 1080p tvOS canvas,
        /// this lands the marquee's bottom edge at the midpoint so the lower
        /// half can hold the focused row plus a peek of the next row.
        static let marqueeBottomInsetHome: CGFloat = 540
        /// Marquee block bottom inset — library (compact) scale. Matched to
        /// Home so the Skyline feed keeps a consistent 50/50 marquee-to-row
        /// split across Home and library landings.
        static let marqueeBottomInsetLibrary: CGFloat = 540
        /// Marquee content block width.
        static let marqueeContentWidth: CGFloat = 880
        static let marqueeTitleSizeHome: CGFloat = 84
        static let marqueeTitleSizeLibrary: CGFloat = 66
        static let marqueeMetaSizeHome: CGFloat = 20
        static let marqueeMetaSizeLibrary: CGFloat = 19
        static let marqueeSynopsisSize: CGFloat = 22
        /// Synopsis column cap (§4.1) — narrower than the content block.
        static let marqueeSynopsisMaxWidth: CGFloat = 780
        /// Cached server logo art caps in the marquee title slot. With
        /// the row stack owning the lower half of the screen, Home affords
        /// the full §5.4 cap; the library scale stays tighter because the
        /// pill row eats into its band. While a logo is shown the synopsis
        /// drops a line, like a wrapped title.
        static let marqueeLogoMaxWidth: CGFloat = 880
        static let marqueeLogoMaxHeightHome: CGFloat = 200
        static let marqueeLogoMaxHeightLibrary: CGFloat = 150
        /// Codec/HDR badge chip label size (§4.1).
        static let marqueeBadgeSize: CGFloat = 15
        /// Focus must rest this long before the backdrop swaps and uncached
        /// detail requests start (§4.2). Foreground text follows focus
        /// immediately; this gate only keeps a roll across a row from
        /// thrashing large backdrops. Matches Android's
        /// `TvMarqueeFocusRestMillis`.
        static let marqueeRestDebounceMilliseconds = 150
        /// Backdrop art crossfade between rested selections (§4.2).
        static let marqueeCrossfadeDuration: Double = 0.24
        /// The sampled-color wash behind the backdrop blends over longer
        /// than the art, so a change of focus drifts the page colors from
        /// one item to the next instead of switching them.
        static let marqueeWashCrossfadeDuration: Double = 0.7
        /// Longest a row-change scroll may hold the backdrop swap. The hold
        /// keeps the crossfade out of the row animation, but the band's
        /// scroll phase stays non-idle for over a second after a single
        /// move, so the swap releases once the visible motion has finished.
        static let marqueeBackdropHoldCapMilliseconds = 320
        /// Neighbouring cards on either side of a rested selection whose
        /// backdrop bytes are pulled into the disk cache at low priority,
        /// so the next rest skips the network round trip.
        static let marqueeNeighborBackdropPrefetchRadius = 2

        // MARK: Row band under the marquee (§5.7, revised)

        /// Portion of the screen reserved for the row stack. The focused row
        /// sits at the top of this lower-half band and the following row peeks
        /// below it.
        static let rowBandHeightFraction: CGFloat = 0.50

        /// Bottom inset for the row band, measured from the physical bottom
        /// edge. The row layers ignore the bottom safe area (the ~86pt tvOS
        /// overscan was leaving a dead band under the rail), so this is the
        /// small margin kept below the focused row's captions.
        static let rowBandBottomInset: CGFloat = 20
        /// Vertical gap between the focused row and the passive preview of
        /// the next row.
        static let rowBandPreviewSpacing: CGFloat = 10
        /// Tighter vertical breathing room for the focused Skyline card strip.
        /// Regular rows keep the wider tvOS padding so focus lift has more
        /// space in standard scroll layouts.
        static let rowBandCardVerticalPadding: CGFloat = 14
        /// Dense poster card (§5.6) for Home + Browse poster rows. Sized so
        /// a full poster row (header + 2:3 poster + title/year) fits in the
        /// top of the lower-half row band while leaving a preview of the next
        /// row below it.
        static let densePosterCardWidth: CGFloat = 176

        /// Card width for a Skyline row of `layout`. Square audiobook covers
        /// are as tall as a dense poster, so cover rows match poster rows and
        /// fit the same band. Episode thumbs keep their own width.
        static func denseCardWidth(for layout: MediaRowLayout) -> CGFloat {
            guard layout == .square else { return densePosterCardWidth }
            return densePosterCardWidth * SiloTheme.posterCardHeight / SiloTheme.posterCardWidth
        }

        // MARK: Collections poster grid (§6.3)

        /// Collections render as standard 2:3 poster tiles (the canonical
        /// `posterCardWidth` poster) in a grid that mirrors the library Browse
        /// grid, so a collection reads as a first-class browseable card.
        /// 6 flexible columns within the safe area.
        static let collectionGridColumnCount = 6
        static let collectionGridColumnSpacing: CGFloat = 40
        static let collectionGridRowSpacing: CGFloat = 60
        /// Mono group-header size for the collections grid (§6.3, mono
        /// header style — the dropdown mono grammar at grid scale).
        static let collectionGridGroupHeaderSize: CGFloat = 22
    }
    #endif
}
